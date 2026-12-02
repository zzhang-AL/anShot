//
//  AnimatedImageAndKeystrokeTests.swift
//  AnShotCaptureTests
//
//  P2：APNG / 动画 WebP 容器逐字节校验 + 按键字幕隐私、时间窗与渲染测试。
//

import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing

@testable import AnShotCapture

// MARK: - 公共夹具

private func makeImage(
    width: Int = 16,
    height: Int = 12,
    red: CGFloat,
    green: CGFloat,
    blue: CGFloat,
    alpha: CGFloat = 1
) throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let context = try #require(
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: alpha))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

private func makeFrame(
    width: Int = 16,
    height: Int = 12,
    red: CGFloat,
    green: CGFloat,
    blue: CGFloat,
    alpha: CGFloat = 1,
    duration: TimeInterval
) throws -> AnimatedImageFrame {
    AnimatedImageFrame(
        image: try makeImage(
            width: width,
            height: height,
            red: red,
            green: green,
            blue: blue,
            alpha: alpha
        ),
        duration: duration
    )
}

private let expectedPNGSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

private struct ParsedPNGChunk {
    let type: String
    let payload: Data
    let crcIsValid: Bool
}

private func parsePNGChunks(_ data: Data) -> [ParsedPNGChunk]? {
    let bytes = [UInt8](data)
    guard bytes.count >= 8, Array(bytes[0..<8]) == expectedPNGSignature else { return nil }
    var chunks: [ParsedPNGChunk] = []
    var offset = 8
    while offset + 12 <= bytes.count {
        let length = Int(bytes[offset]) << 24
            | Int(bytes[offset + 1]) << 16
            | Int(bytes[offset + 2]) << 8
            | Int(bytes[offset + 3])
        guard offset + 12 + length <= bytes.count else { return nil }
        let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
        let payload = Data(bytes[(offset + 8)..<(offset + 8 + length)])
        let storedCRC = readBigEndian32(bytes, at: offset + 8 + length)
        let computedCRC = crc32(Array(bytes[(offset + 4)..<(offset + 8 + length)]))
        chunks.append(ParsedPNGChunk(type: type, payload: payload, crcIsValid: storedCRC == computedCRC))
        offset += 12 + length
    }
    return offset == bytes.count ? chunks : nil
}

private struct ParsedRIFFChunk {
    let fourCC: String
    let payload: Data
    let size: Int
}

private func parseRIFFWebP(_ data: Data) -> (chunks: [ParsedRIFFChunk], declaredSize: Int)? {
    let bytes = [UInt8](data)
    guard bytes.count >= 12,
          String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
          String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP" else {
        return nil
    }
    let declaredSize = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
    var chunks: [ParsedRIFFChunk] = []
    var offset = 12
    while offset + 8 <= bytes.count {
        let fourCC = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
        let size = Int(bytes[offset + 4])
            | Int(bytes[offset + 5]) << 8
            | Int(bytes[offset + 6]) << 16
            | Int(bytes[offset + 7]) << 24
        let paddedSize = size + (size & 1)
        guard offset + 8 + paddedSize <= bytes.count else { return nil }
        let payload = Data(bytes[(offset + 8)..<(offset + 8 + size)])
        // 奇数长度必须有一个补齐字节，否则 RIFF chunk 边界会错位。
        if size & 1 != 0 {
            guard bytes[offset + 8 + size] == 0 else { return nil }
        }
        chunks.append(ParsedRIFFChunk(fourCC: fourCC, payload: payload, size: size))
        offset += 8 + paddedSize
    }
    return offset == bytes.count ? (chunks, declaredSize) : nil
}

private let testCRC32Table: [UInt32] = (0..<256).map { index -> UInt32 in
    var value = UInt32(index)
    for _ in 0..<8 {
        value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
    }
    return value
}

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc = testCRC32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
}

private func readBigEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
    return UInt32(bytes[offset]) << 24
        | UInt32(bytes[offset + 1]) << 16
        | UInt32(bytes[offset + 2]) << 8
        | UInt32(bytes[offset + 3])
}

private func readBigEndian16(_ data: Data, at offset: Int) -> Int {
    let bytes = [UInt8](data)
    return Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
}

private func readLittleEndian16(_ bytes: [UInt8], at offset: Int) -> Int {
    Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
}

private func readLittleEndian24(_ bytes: [UInt8], at offset: Int) -> Int {
    Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16
}

private func readLittleEndian32(_ bytes: [UInt8], at offset: Int) -> Int {
    Int(bytes[offset])
        | Int(bytes[offset + 1]) << 8
        | Int(bytes[offset + 2]) << 16
        | Int(bytes[offset + 3]) << 24
}

// MARK: - APNG

@Suite("APNG 多帧编码")
struct APNGEncodingTests {

    @Test("三帧 APNG 含合法 acTL / fcTL / fdAT 与递增序列号")
    func encodesThreeFrameAPNG() throws {
        let frames = [
            try makeFrame(red: 1, green: 0, blue: 0, duration: 0.1),
            try makeFrame(red: 0, green: 1, blue: 0, duration: 0.2),
            try makeFrame(red: 0, green: 0, blue: 1, duration: 0.3)
        ]
        let data = try AnimatedImageExporter.encodeAPNG(frames: frames, loopCount: 2)

        #expect(Array([UInt8](data.prefix(8))) == expectedPNGSignature)
        let chunks = try #require(parsePNGChunks(data))
        let allChecksumsValid = chunks.allSatisfy(\.crcIsValid)
        #expect(allChecksumsValid)

        let animationControl = try #require(chunks.first { $0.type == "acTL" })
        #expect(animationControl.payload.count == 8)
        let acTLBytes = [UInt8](animationControl.payload)
        #expect(readBigEndian32(acTLBytes, at: 0) == 3)
        #expect(readBigEndian32(acTLBytes, at: 4) == 2)

        let frameControls = chunks.filter { $0.type == "fcTL" }
        let frameData = chunks.filter { $0.type == "fdAT" }
        #expect(frameControls.count == 3)
        #expect(frameData.count == 2)
        let controlPayloadSizesValid = frameControls.allSatisfy { $0.payload.count == 26 }
        let dataPayloadSizesValid = frameData.allSatisfy { $0.payload.count > 4 }
        #expect(controlPayloadSizesValid)
        #expect(dataPayloadSizesValid)

        // fcTL 与 fdAT 共享从 0 开始、按文件顺序递增的序列号。
        let sequenced = chunks.filter { $0.type == "fcTL" || $0.type == "fdAT" }
        for (expected, chunk) in sequenced.enumerated() {
            #expect(readBigEndian32([UInt8](chunk.payload), at: 0) == UInt32(expected))
        }

        // 首帧 fcTL 的画布与延迟字段。
        let firstControl = try #require(frameControls.first)
        #expect(readBigEndian32([UInt8](firstControl.payload), at: 4) == 16)  // width
        #expect(readBigEndian32([UInt8](firstControl.payload), at: 8) == 12)  // height
        #expect(readBigEndian16(firstControl.payload, at: 20) == 100)         // 0.1s
        #expect(readBigEndian16(firstControl.payload, at: 22) == 1000)

        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 3)
        for index in 0..<3 {
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            #expect(image.width == 16)
            #expect(image.height == 12)
        }

        let properties = try #require(CGImageSourceCopyProperties(source, nil) as? [String: Any])
        let pngProperties = try #require(properties[kCGImagePropertyPNGDictionary as String] as? [String: Any])
        #expect((pngProperties[kCGImagePropertyAPNGLoopCount as String] as? NSNumber)?.intValue == 2)
    }

    @Test("单帧时 ImageIO 会退化为静态 PNG，编码器自动补出 acTL / fcTL")
    func singleFrameStillUsesAnimationChunks() throws {
        let data = try AnimatedImageExporter.encodeAPNG(
            frames: [try makeFrame(red: 0.2, green: 0.4, blue: 0.8, duration: 0.1)],
            loopCount: 0
        )
        let chunks = try #require(parsePNGChunks(data))
        #expect(chunks.contains { $0.type == "acTL" })
        #expect(chunks.filter { $0.type == "fcTL" }.count == 1)
        #expect(chunks.filter { $0.type == "fdAT" }.isEmpty)

        let animationControl = try #require(chunks.first { $0.type == "acTL" })
        #expect(readBigEndian32([UInt8](animationControl.payload), at: 0) == 1)
        #expect(readBigEndian32([UInt8](animationControl.payload), at: 4) == 0)

        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 1)
    }

    @Test("尺寸不一致的帧会等比居中归一化到首帧画布")
    func normalizesMismatchedFrameSizes() throws {
        let frames = [
            try makeFrame(width: 16, height: 12, red: 1, green: 0, blue: 0, duration: 0.1),
            try makeFrame(width: 8, height: 16, red: 0, green: 1, blue: 0, duration: 0.1),
            try makeFrame(width: 4, height: 3, red: 0, green: 0, blue: 1, duration: 0.1)
        ]
        let data = try AnimatedImageExporter.encodeAPNG(frames: frames, loopCount: 0)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 3)
        for index in 0..<3 {
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            #expect(image.width == 16)
            #expect(image.height == 12)
        }
    }

    @Test("手工拼装路径生成的多帧 APNG 结构与序列号同样合法")
    func manualAssemblerProducesValidAPNG() throws {
        let frames = [
            try makeFrame(red: 0.9, green: 0.1, blue: 0.1, duration: 0.1),
            try makeFrame(red: 0.1, green: 0.9, blue: 0.1, duration: 0.1),
            try makeFrame(red: 0.1, green: 0.1, blue: 0.9, duration: 0.1)
        ]
        let data = try AnimatedImageExporter.assembleAPNG(frames, loopCount: 1)
        let chunks = try #require(parsePNGChunks(data))
        let allChecksumsValid = chunks.allSatisfy(\.crcIsValid)
        #expect(allChecksumsValid)
        #expect(chunks.filter { $0.type == "acTL" }.count == 1)
        #expect(chunks.filter { $0.type == "fcTL" }.count == 3)
        #expect(chunks.filter { $0.type == "fdAT" }.count == 2)

        let sequenced = chunks.filter { $0.type == "fcTL" || $0.type == "fdAT" }
        for (expected, chunk) in sequenced.enumerated() {
            #expect(readBigEndian32([UInt8](chunk.payload), at: 0) == UInt32(expected))
        }

        let animationControl = try #require(chunks.first { $0.type == "acTL" })
        #expect(readBigEndian32([UInt8](animationControl.payload), at: 0) == 3)
        #expect(readBigEndian32([UInt8](animationControl.payload), at: 4) == 1)

        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 3)
    }

    @Test("空帧序列安全抛错")
    func emptyFramesThrow() {
        #expect(throws: AnimatedImageExportingError.emptyFrames) {
            try AnimatedImageExporter.encodeAPNG(frames: [], loopCount: 0)
        }
        #expect(throws: AnimatedImageExportingError.emptyFrames) {
            try AnimatedImageExporter.encodeAnimatedWebP(frames: [], loopCount: 0)
        }
    }

    @Test("导出参数把非法帧率 / 像素尺寸 / 循环次数收敛到安全范围")
    func normalizesInvalidOptions() {
        let options = AnimatedImageExportOptions(
            format: .animatedWebP,
            frameRate: 0,
            maximumPixelDimension: -24,
            loopCount: -3
        )
        #expect(options.normalized.frameRate == 1)
        #expect(options.normalized.maximumPixelDimension == 1)
        #expect(options.normalized.loopCount == 0)
        #expect(options.normalized.format == .animatedWebP)
    }
}

// MARK: - 动画 WebP

@Suite("动画 WebP 容器")
struct AnimatedWebPTests {

    @Test("三帧动画含合法 RIFF / VP8X / ANIM / ANMF 与内嵌 VP8L")
    func encodesThreeFrameWebP() throws {
        let frames = [
            try makeFrame(width: 24, height: 18, red: 1, green: 0, blue: 0, duration: 0.1),
            try makeFrame(width: 24, height: 18, red: 0, green: 1, blue: 0, duration: 0.2),
            try makeFrame(width: 24, height: 18, red: 0, green: 0, blue: 1, duration: 0.05)
        ]
        let data = try AnimatedImageExporter.encodeAnimatedWebP(frames: frames, loopCount: 3)
        let bytes = [UInt8](data)

        let parsed = try #require(parseRIFFWebP(data))
        #expect(parsed.declaredSize == data.count - 8)
        #expect(parsed.chunks.map(\.fourCC) == ["VP8X", "ANIM", "ANMF", "ANMF", "ANMF"])

        // VP8X：动画位 + 不透明帧不置 Alpha 位；画布 24×18。
        let vp8x = [UInt8](try #require(parsed.chunks.first).payload)
        #expect(vp8x.count == 10)
        #expect(vp8x[0] & 0x02 == 0x02)
        #expect(vp8x[0] & 0x10 == 0)
        #expect(readLittleEndian24(vp8x, at: 4) == 23)
        #expect(readLittleEndian24(vp8x, at: 7) == 17)

        // ANIM：透明背景 + 循环次数。
        let anim = [UInt8](parsed.chunks[1].payload)
        #expect(anim.count == 6)
        let backgroundIsTransparent = anim[0..<4].allSatisfy { $0 == 0 }
        #expect(backgroundIsTransparent)
        #expect(readLittleEndian16(anim, at: 4) == 3)

        // ANMF：16 字节帧头 + 完整 VP8L chunk。
        let expectedDurations = [100, 200, 50]
        let expectedVP8LSignatures: [UInt8] = [0x2F, 0x2F, 0x2F]
        for (index, chunk) in parsed.chunks.dropFirst(2).enumerated() {
            let payload = [UInt8](chunk.payload)
            #expect(payload.count == chunk.size)
            #expect(readLittleEndian24(payload, at: 0) == 0)   // Frame X
            #expect(readLittleEndian24(payload, at: 3) == 0)   // Frame Y
            #expect(readLittleEndian24(payload, at: 6) == 23)  // Width - 1
            #expect(readLittleEndian24(payload, at: 9) == 17)  // Height - 1
            #expect(readLittleEndian24(payload, at: 12) == expectedDurations[index])
            #expect(payload[15] == 0x02)

            #expect(String(bytes: payload[16..<20], encoding: .ascii) == "VP8L")
            let vp8lSize = readLittleEndian32(payload, at: 20)
            #expect(vp8lSize > 0)
            #expect(payload[24] == expectedVP8LSignatures[index])
            #expect(payload.count == 16 + 8 + vp8lSize + (vp8lSize & 1))
        }

        // 头部字节顺序也做一次字面校验：RIFF....WEBPVP8X....ANIM....ANMF
        #expect(String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF")
        #expect(String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP")
        #expect(String(bytes: bytes[12..<16], encoding: .ascii) == "VP8X")
        #expect(String(bytes: bytes[30..<34], encoding: .ascii) == "ANIM")
        #expect(String(bytes: bytes[44..<48], encoding: .ascii) == "ANMF")

        // ImageIO 能识别为 3 帧动画，说明容器结构真实可解码（而不只是字节看起来对）。
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 3)
        let properties = try #require(CGImageSourceCopyProperties(source, nil) as? [String: Any])
        let webpProperties = try #require(properties[kCGImagePropertyWebPDictionary as String] as? [String: Any])
        #expect((webpProperties[kCGImagePropertyWebPLoopCount as String] as? NSNumber)?.intValue == 3)
    }

    @Test("含半透明帧时 VP8X 置 Alpha 位")
    func setsAlphaFlagForTransparentFrames() throws {
        let frames = [
            try makeFrame(width: 12, height: 10, red: 1, green: 0, blue: 0, alpha: 0.4, duration: 0.1),
            try makeFrame(width: 12, height: 10, red: 0, green: 1, blue: 0, alpha: 1, duration: 0.1)
        ]
        let data = try AnimatedImageExporter.encodeAnimatedWebP(frames: frames, loopCount: 0)
        let parsed = try #require(parseRIFFWebP(data))
        let vp8x = [UInt8](try #require(parsed.chunks.first).payload)
        #expect(vp8x[0] & 0x02 == 0x02)
        #expect(vp8x[0] & 0x10 == 0x10)
    }

    @Test("奇数长度的 VP8L chunk 会连同补位字节一起剥离")
    func extractsOddLengthVP8LChunkWithPadding() throws {
        var webp = Data("RIFF".utf8)
        webp.append(contentsOf: [0, 0, 0, 0]) // RIFF size 占位
        webp.append(contentsOf: "WEBP".utf8)

        var chunk: [UInt8] = Array("VP8L".utf8)
        chunk.append(contentsOf: [7, 0, 0, 0]) // payload 长度 7（奇数）
        chunk.append(contentsOf: [0x2F, 1, 2, 3, 4, 5, 6])
        chunk.append(0) // RIFF 规定的偶数补齐字节
        webp.append(contentsOf: chunk)

        // 后面再放一个 EXIF chunk：能正确越过补齐字节继续扫描，才算真的解析对了。
        webp.append(contentsOf: "EXIF".utf8)
        webp.append(contentsOf: [2, 0, 0, 0, 0xAA, 0xBB])

        let riffSize = UInt32(webp.count - 8)
        webp.replaceSubrange(
            4..<8,
            with: [
                UInt8(riffSize & 0xFF),
                UInt8((riffSize >> 8) & 0xFF),
                UInt8((riffSize >> 16) & 0xFF),
                UInt8((riffSize >> 24) & 0xFF)
            ]
        )

        let extracted = try #require(AnimatedImageExporter.extractVP8LChunk(from: webp))
        #expect([UInt8](extracted) == chunk)
    }

    @Test("超 16384px 的画布会等比缩放到 WebP 规格上限")
    func clampsOversizedCanvas() throws {
        let oversized = try makeImage(
            width: WebPEncoder.maximumDimension + 1,
            height: 1,
            red: 0.3,
            green: 0.6,
            blue: 0.9
        )
        let data = try AnimatedImageExporter.encodeAnimatedWebP(
            frames: [AnimatedImageFrame(image: oversized, duration: 0.1)],
            loopCount: 0
        )
        let parsed = try #require(parseRIFFWebP(data))
        let vp8x = [UInt8](try #require(parsed.chunks.first).payload)
        #expect(readLittleEndian24(vp8x, at: 4) == WebPEncoder.maximumDimension - 1)
        #expect(readLittleEndian24(vp8x, at: 7) == 0)
    }
}

// MARK: - 键帽格式化

@Suite("键帽格式化")
struct KeystrokeFormatterTests {

    @Test("修饰键组合按 Command → Control → Option → Shift 输出")
    func composesModifierSymbols() {
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.command, .shift],
                charactersIgnoringModifiers: "a"
            ) == "⌘ ⇧ A"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 49,
                modifiers: [.option],
                charactersIgnoringModifiers: " "
            ) == "⌥ Space"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 36,
                modifiers: [.control],
                charactersIgnoringModifiers: "\r"
            ) == "⌃ ↵"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.command, .control, .option, .shift],
                charactersIgnoringModifiers: "a"
            ) == "⌘ ⌃ ⌥ ⇧ A"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.shift],
                charactersIgnoringModifiers: "a"
            ) == "⇧ A"
        )
    }

    @Test("特殊键与方向键使用 Apple 键帽符号")
    func formatsSpecialKeys() {
        let expectations: [(UInt16, String)] = [
            (53, "Esc"),
            (51, "⌫"),
            (48, "⇥"),
            (117, "⌦"),
            (123, "←"),
            (124, "→"),
            (125, "↓"),
            (126, "↑")
        ]
        for (keyCode, expected) in expectations {
            #expect(
                KeystrokeFormatter.displayText(
                    keyCode: keyCode,
                    modifiers: [],
                    charactersIgnoringModifiers: nil
                ) == expected
            )
        }
    }

    @Test("F1–F12 全部映射正确")
    func formatsFunctionKeys() {
        let keyCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, keyCode) in keyCodes.enumerated() {
            #expect(
                KeystrokeFormatter.displayText(
                    keyCode: keyCode,
                    modifiers: [],
                    charactersIgnoringModifiers: nil
                ) == "F\(index + 1)"
            )
        }
    }

    @Test("快捷键判定只认 Command / Control / Option")
    func detectsShortcutCombos() {
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.command]))
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.control]))
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.option, .shift]))
        #expect(!KeystrokeFormatter.isShortcutCombo(modifiers: [.shift]))
        #expect(!KeystrokeFormatter.isShortcutCombo(modifiers: []))
    }
}

// MARK: - 按键字幕监控

private func makeMonitor(
    skipsSensitiveApplications: Bool = true,
    secureInput: Bool = false,
    bundleIdentifier: String? = "com.apple.Safari",
    processName: String? = "Safari"
) -> KeystrokeOverlayMonitor {
    KeystrokeOverlayMonitor(
        skipsSensitiveApplications: skipsSensitiveApplications,
        frontmostBundleIdentifier: bundleIdentifier,
        frontmostProcessName: processName,
        isSecureEventInputEnabled: secureInput
    )
}

@Suite("按键字幕隐私守卫与时间窗")
struct KeystrokeOverlayMonitorTests {

    @Test("敏感应用与安全输入态无条件丢弃按键")
    func privacyGuardsDropKeystrokes() {
        let passwordManager = makeMonitor(
            bundleIdentifier: "com.1password.1password",
            processName: "1Password"
        )
        #expect(
            passwordManager.suppressionReason()
                == .sensitiveApplication(
                    bundleIdentifier: "com.1password.1password",
                    processName: "1Password"
                )
        )
        #expect(
            passwordManager.recordKeyEvent(
                keyCode: 0,
                modifiers: [],
                charactersIgnoringModifiers: "a",
                uptime: 10
            ) == nil
        )
        #expect(passwordManager.activeEntries(at: 10).isEmpty)

        // 内核安全输入态优先级最高：即使前台是普通应用也必须丢弃。
        let secureInput = makeMonitor(secureInput: true, bundleIdentifier: "com.apple.Safari")
        #expect(secureInput.suppressionReason() == .secureEventInput)
        #expect(!secureInput.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(secureInput.activeEntries(at: 10).isEmpty)

        let normal = makeMonitor()
        #expect(normal.suppressionReason() == nil)
        #expect(normal.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(normal.activeEntries(at: 10).count == 1)
    }

    @Test("显式关闭守卫后才允许在敏感上下文记录")
    func disablingGuardAllowsSensitiveContexts() {
        let monitor = makeMonitor(
            skipsSensitiveApplications: false,
            secureInput: true,
            bundleIdentifier: "com.1password.1password",
            processName: "1Password"
        )
        #expect(monitor.suppressionReason() == nil)
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10)))
    }

    @Test("敏感应用名单覆盖密码管理器与系统设置")
    func detectsSensitiveApplications() {
        let sensitive: [(String?, String?)] = [
            ("com.1password.1password", "1Password"),
            ("com.bitwarden.desktop", "Bitwarden"),
            ("org.keepassxc.keepassxc", "KeePassXC"),
            ("com.apple.keychainaccess", "Keychain Access"),
            ("com.apple.systempreferences", "System Settings"),
            ("com.apple.Passwords", "Passwords")
        ]
        for (bundle, name) in sensitive {
            #expect(KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: bundle, processName: name))
        }
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: "com.apple.Safari", processName: "Safari"))
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: nil, processName: nil))
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: "  ", processName: ""))
    }

    @Test("驻留 1.4s，最后 0.35s smoothstep 淡出")
    func fadesOutSmoothly() {
        let monitor = makeMonitor()
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 100)))

        let opaque = monitor.activeEntries(at: 100)
        #expect(opaque.count == 1)
        #expect(opaque[0].alpha == 1)

        let halfFade = monitor.activeEntries(at: 100 + 1.4 - 0.175)
        #expect(halfFade.count == 1)
        #expect(abs(halfFade[0].alpha - 0.5) < 0.02)

        let lateFade = monitor.activeEntries(at: 101.3)
        #expect(lateFade.count == 1)
        #expect(lateFade[0].alpha > 0)
        #expect(lateFade[0].alpha < 0.35)

        #expect(monitor.activeEntries(at: 101.4).isEmpty)
        #expect(monitor.activeEntries(at: 102).isEmpty)
        // 未来时间（早于事件）不应误显示。
        #expect(monitor.activeEntries(at: 99).isEmpty)
    }

    @Test("同时最多展示 3 条，超出时淘汰最旧的一条")
    func limitsVisibleEntries() {
        let monitor = makeMonitor()
        for index in 0..<5 {
            #expect(
                monitor.record(
                    RecordedKeystroke(
                        displayText: "Key\(index)",
                        uptime: 10 + Double(index) * 0.1
                    )
                )
            )
        }
        let active = monitor.activeEntries(at: 10.4)
        #expect(active.count == 3)
        #expect(active.map(\.keystroke.displayText) == ["Key2", "Key3", "Key4"])
    }

    @Test("窗口内同键连击合并为 ×N，超窗后独立展示")
    func coalescesRepeatedKeys() {
        let monitor = makeMonitor()
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10.2)))

        let merged = monitor.activeEntries(at: 10.2)
        #expect(merged.count == 1)
        #expect(merged[0].keystroke.displayText == "A ×2")

        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10.9)))
        let separated = monitor.activeEntries(at: 10.9)
        #expect(separated.count == 2)
        #expect(separated.map(\.keystroke.displayText) == ["A ×2", "A"])
    }

    @Test("快捷键组合从不合并")
    func shortcutsNeverCoalesce() {
        let monitor = makeMonitor()
        #expect(
            monitor.record(
                RecordedKeystroke(displayText: "⌘ A", uptime: 10, isShortcutCombo: true)
            )
        )
        #expect(
            monitor.record(
                RecordedKeystroke(displayText: "⌘ A", uptime: 10.1, isShortcutCombo: true)
            )
        )
        #expect(monitor.activeEntries(at: 10.1).count == 2)
    }

    @Test("recordKeyEvent 自动格式化并生成键帽字幕")
    func recordsFormattedKeyEvent() {
        let monitor = makeMonitor()
        let recorded = monitor.recordKeyEvent(
            keyCode: 49,
            modifiers: [.option],
            charactersIgnoringModifiers: " ",
            uptime: 20
        )
        #expect(recorded?.displayText == "⌥ Space")
        #expect(recorded?.isShortcutCombo == true)
        #expect(monitor.activeEntries(at: 20).first?.keystroke.displayText == "⌥ Space")
    }

    @Test("默认仅快捷键模式过滤普通字母、拼音与大写 Shift+字母，放行组合快捷键与 Esc/F 键")
    func shortcutsOnlyFiltersPlainTypingWhileKeepingShortcuts() {
        let monitor = makeMonitor()
        #expect(monitor.shortcutsOnly)

        // 普通打字字母、Shift 大写字母、单独空格/退格一律过滤
        #expect(monitor.recordKeyEvent(keyCode: 0, modifiers: [], charactersIgnoringModifiers: "a", uptime: 10) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 0, modifiers: [.shift], charactersIgnoringModifiers: "A", uptime: 10.1) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 49, modifiers: [], charactersIgnoringModifiers: " ", uptime: 10.2) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 51, modifiers: [], charactersIgnoringModifiers: nil, uptime: 10.3) == nil)
        #expect(monitor.activeEntries(at: 10.4).isEmpty)

        // 组合快捷键、Shift+导航功能键、Esc 与 F 键精准保留
        #expect(monitor.recordKeyEvent(keyCode: 8, modifiers: [.command], charactersIgnoringModifiers: "c", uptime: 11.0)?.displayText == "⌘ C")
        #expect(monitor.recordKeyEvent(keyCode: 48, modifiers: [.shift], charactersIgnoringModifiers: nil, uptime: 11.1)?.displayText == "⇧ ⇥")
        #expect(monitor.recordKeyEvent(keyCode: 53, modifiers: [], charactersIgnoringModifiers: nil, uptime: 11.2)?.displayText == "Esc")
        #expect(monitor.activeEntries(at: 11.3).map(\.keystroke.displayText) == ["⌘ C", "⇧ ⇥", "Esc"])
    }
}

// MARK: - 字幕渲染

@Suite("键帽字幕渲染")
struct KeystrokeOverlayRenderingTests {

    @Test("drawOverlay 在底部居中绘制可见胶囊，画布顶部保持透明")
    func drawsVisibleCapsulesAtBottomCenter() throws {
        let width = 240
        // 2x 缩放下两条胶囊 + 底边距约需 190px，画布必须够高才能验证「顶部不被触碰」。
        let height = 240
        let bytesPerRow = width * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * height)
        buffer.initialize(repeating: 0, count: bytesPerRow * height)
        defer { buffer.deallocate() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let entries: [(keystroke: RecordedKeystroke, alpha: Double)] = [
            (RecordedKeystroke(displayText: "⌘ ⇧ A", uptime: 10, isShortcutCombo: true), 1.0),
            (RecordedKeystroke(displayText: "A ×2", uptime: 10.1), 0.6)
        ]
        KeystrokeOverlayMonitor.drawOverlay(
            entries: entries,
            in: context,
            canvasSize: CGSize(width: width, height: height),
            backingScale: 2
        )

        var totalVisible = 0
        var visibleInBottomArea = 0
        var minX = width
        var maxX = 0
        for y in 0..<height {
            for x in 0..<width {
                let alpha = buffer[y * bytesPerRow + x * 4 + 3]
                guard alpha > 8 else { continue }
                totalVisible += 1
                if y > height / 2 { visibleInBottomArea += 1 }
                minX = min(minX, x)
                maxX = max(maxX, x)
            }
        }
        #expect(totalVisible > 0)
        #expect(visibleInBottomArea > 0)

        // 画布顶部（对应 CG 坐标的高 y）完全不应被触碰。
        var topRowsVisible = 0
        for y in 0..<16 {
            for x in 0..<width where buffer[y * bytesPerRow + x * 4 + 3] > 0 {
                topRowsVisible += 1
            }
        }
        #expect(topRowsVisible == 0)

        // 胶囊整体水平居中（允许 2px 的排版取整误差）。
        let centerX = (minX + maxX) / 2
        #expect(abs(centerX - width / 2) <= 2)
    }

    @Test("空条目与低透明度条目不产生任何像素")
    func emptyEntriesDrawNothing() throws {
        let width = 120
        let height = 80
        let bytesPerRow = width * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * height)
        buffer.initialize(repeating: 0, count: bytesPerRow * height)
        defer { buffer.deallocate() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        KeystrokeOverlayMonitor.drawOverlay(
            entries: [
                (RecordedKeystroke(displayText: "A", uptime: 0), 0.001)
            ],
            in: context,
            canvasSize: CGSize(width: width, height: height),
            backingScale: 1
        )
        var hasVisiblePixel = false
        for index in 0..<(bytesPerRow * height) where buffer[index] != 0 {
            hasVisiblePixel = true
            break
        }
        #expect(!hasVisiblePixel)
    }

    @Test("overlayKeystrokes 就地写入 32BGRA 像素缓冲")
    func overlaysIntoPixelBuffer() throws {
        let width = 240
        let height = 160
        var createdBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &createdBuffer
        )
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(createdBuffer)

        // 统一填入不透明中灰，方便识别「哪些像素被字幕改动了」。
        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        let writableBase = try #require(CVPixelBufferGetBaseAddress(pixelBuffer))
        memset(writableBase, 0x80, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        // 空条目：直接拒绝且不落笔。
        #expect(
            !KeystrokeOverlayMonitor.overlayKeystrokes(
                into: pixelBuffer,
                entries: [],
                backingScale: 1
            )
        )

        let drew = KeystrokeOverlayMonitor.overlayKeystrokes(
            into: pixelBuffer,
            entries: [
                (RecordedKeystroke(displayText: "⌘ ⇧ A", uptime: 10, isShortcutCombo: true), 1.0),
                (RecordedKeystroke(displayText: "A ×2", uptime: 10.1), 0.8)
            ],
            backingScale: 1
        )
        #expect(drew)

        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        func pixelDiffers(atX x: Int, y: Int) -> Bool {
            let offset = y * bytesPerRow + x * 4
            let blue = base.load(fromByteOffset: offset, as: UInt8.self)
            let green = base.load(fromByteOffset: offset + 1, as: UInt8.self)
            let red = base.load(fromByteOffset: offset + 2, as: UInt8.self)
            return !(blue == 0x80 && green == 0x80 && red == 0x80)
        }

        var changedInBottomArea = 0
        var changedInTopRows = 0
        for y in 0..<height {
            for x in 0..<width where pixelDiffers(atX: x, y: y) {
                if y > height / 2 {
                    changedInBottomArea += 1
                }
                if y < 16 {
                    changedInTopRows += 1
                }
            }
        }
        #expect(changedInBottomArea > 0)
        #expect(changedInTopRows == 0)
    }

    @Test("多键帽解析拆分组合成独立键帽与连击徽章，五层流体光学点击波纹支持三键绘制并在尾帧无残影")
    func keycapTokenParserAndOpticalClickRippleRenderCleanly() throws {
        let combo = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌘ ⇧ A")
        #expect(combo.keys == ["⌘", "⇧", "A"])
        #expect(combo.repeatBadge == nil)

        let repeated = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌫ ×3")
        #expect(repeated.keys == ["⌫"])
        #expect(repeated.repeatBadge == "×3")

        let spaceCombo = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌥ Space")
        #expect(spaceCombo.keys == ["⌥", "Space"])
        #expect(spaceCombo.repeatBadge == nil)

        // 验证左/右/中键流体光学涟漪在核心段、错峰双环段均可稳定绘制且末帧无残留
        let dim = 128
        let bpr = dim * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func renderedNonZeroPixels(progress: Double, button: Int) throws -> Int {
            var buf = [UInt8](repeating: 0, count: bpr * dim)
            try buf.withUnsafeMutableBytes { raw in
                let ctx = try #require(CGContext(
                    data: raw.baseAddress,
                    width: dim,
                    height: dim,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                MouseClickHighlightRenderer.drawOpticalRipple(
                    at: CGPoint(x: 64, y: 64),
                    progress: progress,
                    buttonNumber: button,
                    visualScale: 1.5,
                    in: ctx
                )
            }
            var count = 0
            for i in stride(from: 3, to: buf.count, by: 4) where buf[i] > 4 {
                count += 1
            }
            return count
        }

        #expect(try renderedNonZeroPixels(progress: 0.12, button: 0) > 80)
        #expect(try renderedNonZeroPixels(progress: 0.42, button: 1) > 120)
        #expect(try renderedNonZeroPixels(progress: 0.55, button: 2) > 80)
        #expect(try renderedNonZeroPixels(progress: 0.999, button: 0) == 0)
    }
}

// MARK: - 影片转码入口

@Suite("影片转码入口")
struct AnimatedImageVideoExportTests {

    @Test("不存在的影片会以可读错误结束")
    func rejectsMissingVideo() async {
        let missingURL = URL(
            fileURLWithPath: "/tmp/anshot-missing-\(UUID().uuidString).mov"
        )
        let outputURL = URL(
            fileURLWithPath: "/tmp/anshot-missing-\(UUID().uuidString).png"
        )
        let options = AnimatedImageExportOptions(
            format: .apng,
            frameRate: 12,
            maximumPixelDimension: 64,
            loopCount: 0
        )
        await #expect(throws: AnimatedImageExportingError.self) {
            _ = try await AnimatedImageExporter.export(
                fromVideoURL: missingURL,
                to: outputURL,
                options: options
            )
        }
        #expect(!FileManager.default.fileExists(atPath: outputURL.path))
    }
}
