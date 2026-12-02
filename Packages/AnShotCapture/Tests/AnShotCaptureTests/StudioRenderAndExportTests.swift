//
//  StudioRenderAndExportTests.swift
//  AnShotCaptureTests
//
//  演播室 GPU 同源渲染与离线硬件导出端到端测试：
//    - 验证裁剪缩放坐标方向（左上原点遥测 → 左下原点 CoreImage 绝不倒置）；
//    - 验证渐变背景、留白圆角、矢量光标与点击波纹像素落地；
//    - 合成真实临时 MP4，端到端跑通 `StudioVideoExporter`（9:16 竖屏 + 粗剪 + 跟镜导出）并解码验证。
//

import AnShotCapture
import AnShotCore
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing

@Suite("演播室渲染与导出管线")
struct StudioRenderAndExportTests {

    /// 生成一张 4 分区色块测试图（左上红、右上绿、左下蓝、右下黄，均为左上视觉语义）。
    private static func makeQuadrantTestImage(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info
        )!
        let hw = width / 2
        let hh = height / 2
        // CoreGraphics 原点在左下，因此视觉左上对应 y >= hh
        ctx.setFillColor(CGColor(red: 0.95, green: 0.12, blue: 0.12, alpha: 1)) // 视觉左上：红
        ctx.fill(CGRect(x: 0, y: hh, width: hw, height: hh))
        ctx.setFillColor(CGColor(red: 0.12, green: 0.90, blue: 0.20, alpha: 1)) // 视觉右上：绿
        ctx.fill(CGRect(x: hw, y: hh, width: hw, height: hh))
        ctx.setFillColor(CGColor(red: 0.12, green: 0.25, blue: 0.95, alpha: 1)) // 视觉左下：蓝
        ctx.fill(CGRect(x: 0, y: 0, width: hw, height: hh))
        ctx.setFillColor(CGColor(red: 0.96, green: 0.85, blue: 0.12, alpha: 1)) // 视觉右下：黄
        ctx.fill(CGRect(x: hw, y: 0, width: hw, height: hh))
        return ctx.makeImage()!
    }

    /// 读取图像中心点 RGB（0...255）。
    private static func samplePixelRGB(_ image: CGImage, x: Int, yFromTop: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixel: [UInt8] = [0, 0, 0, 0]
        let ctx = CGContext(
            data: &pixel, width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CGContext.draw 原点左下，先将目标像素平移到 (0,0)
        let cgY = image.height - 1 - yFromTop
        ctx.draw(image, in: CGRect(x: -x, y: -cgY, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    @Test("渲染器对左上/右下缩放焦点裁剪方向完全准确（不上下翻转）")
    func rendererCropsExactQuadrantWithoutVerticalFlip() {
        let source = Self.makeQuadrantTestImage(width: 400, height: 400)
        let telemetry = RecordingTelemetry(duration: 4.0, frameWidth: 400, frameHeight: 400)

        // 1. 聚焦视觉左上红区 (0.15, 0.15)
        let projectTopLeft = RecordingStudioProject(
            sourceVideoPath: "/tmp/unused.mp4",
            telemetry: telemetry,
            zoomSegments: [ZoomSegment(startTime: 0, endTime: 4, scale: 2.2, focusMode: .fixedPoint(NormalizedPoint(x: 0.15, y: 0.15)))],
            canvas: StudioCanvasStyle(aspectRatio: .original, background: .none, paddingRatio: 0, cornerRadius: 0, shadowIntensity: 0),
            cursor: StudioCursorStyle(showsCursor: false, highlightsClicks: false, showsKeystrokes: false)
        )
        let renderer = StudioFrameRenderer()
        let layout = StudioCanvasLayout.compute(sourcePixelSize: CGSize(width: 400, height: 400), style: projectTopLeft.canvas)
        let evalTL = RecordingCameraEngine(project: projectTopLeft).evaluate(atSourceTime: 2.0)
        let renderedTL = renderer.renderImage(sourceCGImage: source, evaluated: evalTL, project: projectTopLeft, layout: layout)!
        let centerTL = Self.samplePixelRGB(renderedTL, x: 200, yFromTop: 200)
        #expect(centerTL.r > 200 && centerTL.g < 80 && centerTL.b < 80, "聚焦视觉左上应呈红色，实际 \(centerTL)")

        // 2. 聚焦视觉右下黄区 (0.85, 0.85)
        let projectBottomRight = RecordingStudioProject(
            sourceVideoPath: "/tmp/unused.mp4",
            telemetry: telemetry,
            zoomSegments: [ZoomSegment(startTime: 0, endTime: 4, scale: 2.2, focusMode: .fixedPoint(NormalizedPoint(x: 0.85, y: 0.85)))],
            canvas: StudioCanvasStyle(aspectRatio: .original, background: .none, paddingRatio: 0, cornerRadius: 0, shadowIntensity: 0),
            cursor: StudioCursorStyle(showsCursor: false, highlightsClicks: false, showsKeystrokes: false)
        )
        let evalBR = RecordingCameraEngine(project: projectBottomRight).evaluate(atSourceTime: 2.0)
        let renderedBR = renderer.renderImage(sourceCGImage: source, evaluated: evalBR, project: projectBottomRight, layout: layout)!
        let centerBR = Self.samplePixelRGB(renderedBR, x: 200, yFromTop: 200)
        #expect(centerBR.r > 200 && centerBR.g > 180 && centerBR.b < 80, "聚焦视觉右下应呈黄色，实际 \(centerBR)")
    }

    @Test("端到端演播室导出产出可解码的 9:16 竖屏成片并应用粗剪时长")
    func studioVideoExporterProducesPlayableTrimmedPortraitMovie() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source.mp4")
        try await Self.writeSyntheticMP4(to: sourceURL, width: 320, height: 240, fps: 30, durationSeconds: 1.5)

        let telemetry = RecordingTelemetry(
            duration: 1.5,
            frameWidth: 320,
            frameHeight: 240,
            frameRate: 30,
            cursorHiddenInSourceVideo: true,
            cursorSamples: [
                RecordedCursorSample(time: 0.0, position: NormalizedPoint(x: 0.2, y: 0.3)),
                RecordedCursorSample(time: 1.5, position: NormalizedPoint(x: 0.8, y: 0.7))
            ],
            clicks: [
                RecordedClickEvent(time: 0.7, position: NormalizedPoint(x: 0.5, y: 0.5))
            ],
            keystrokes: [
                RecordedKeystrokeEvent(time: 0.6, displayText: "⌘ S", isShortcutCombo: true)
            ]
        )

        let project = RecordingStudioProject(
            sourceVideoPath: sourceURL.path,
            telemetry: telemetry,
            trimStart: 0.3,
            trimEnd: 1.3,
            zoomSegments: [ZoomSegment(startTime: 0.3, endTime: 1.2, scale: 1.8, focusMode: .followCursor)],
            canvas: StudioCanvasStyle(aspectRatio: .ratio9x16, background: .gradient(.auroraViolet), paddingRatio: 0.08, cornerRadius: 14)
        )

        let exportURL = tempDir.appendingPathComponent("exported-studio.mp4")
        let result = try await StudioVideoExporter.export(
            project: project,
            to: exportURL,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 640, frameRate: 30)
        )

        #expect(FileManager.default.fileExists(atPath: exportURL.path))
        #expect(result.fileSize > 1000)
        #expect(abs(result.duration - 1.0) < 0.15)
        // 9:16 竖屏：高度应显著大于宽度且宽高均为偶数
        let outW = Int(result.pixelSize.width)
        let outH = Int(result.pixelSize.height)
        #expect(outH > outW && outW % 2 == 0 && outH % 2 == 0)

        // 真正解码导出视频的首帧确认可用
        let asset = AVURLAsset(url: exportURL)
        let generator = AVAssetImageGenerator(asset: asset)
        let decoded = try await generator.image(at: .zero).image
        #expect(decoded.width == outW && decoded.height == outH)
    }

    @Test("含双轨音视频的 4 秒 60fps 演播室导出零死锁极速完成，且 GIF 直出无需中间 MP4")
    func studioVideoExporterMultitrackAVNeverDeadlocksAndExportsDirectGIF() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-av-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 4.0 秒 1280×720 @ 60fps（240 帧）含真实 48kHz AAC 音轨：
        // 在旧版串行写视频再写音频的架构下必然在 ~6%（约第 60 帧）永久死锁卡死！
        let sourceURL = tempDir.appendingPathComponent("source-av.mp4")
        try await Self.writeSyntheticAVMP4(to: sourceURL, width: 1280, height: 720, fps: 60, durationSeconds: 4.0)

        let telemetry = RecordingTelemetry(
            duration: 4.0,
            frameWidth: 1280,
            frameHeight: 720,
            frameRate: 60,
            cursorHiddenInSourceVideo: true,
            hasSystemAudio: true,
            hasMicrophone: false,
            cursorSamples: [
                RecordedCursorSample(time: 0.0, position: NormalizedPoint(x: 0.2, y: 0.3)),
                RecordedCursorSample(time: 2.0, position: NormalizedPoint(x: 0.65, y: 0.45)),
                RecordedCursorSample(time: 4.0, position: NormalizedPoint(x: 0.8, y: 0.75))
            ],
            clicks: [
                RecordedClickEvent(time: 1.0, position: NormalizedPoint(x: 0.42, y: 0.38)),
                RecordedClickEvent(time: 2.6, position: NormalizedPoint(x: 0.70, y: 0.55), buttonNumber: 1)
            ],
            keystrokes: [
                RecordedKeystrokeEvent(time: 0.8, displayText: "⌘ ⇧ A", isShortcutCombo: true),
                RecordedKeystrokeEvent(time: 2.5, displayText: "⌫ ×3", isShortcutCombo: false)
            ]
        )

        let project = RecordingStudioProject(
            sourceVideoPath: sourceURL.path,
            telemetry: telemetry,
            trimStart: 0.0,
            trimEnd: 4.0,
            zoomSegments: [ZoomSegment(startTime: 0.8, endTime: 3.2, scale: 1.85, focusMode: .followCursor)],
            canvas: StudioCanvasStyle(aspectRatio: .original, background: .gradient(.auroraViolet), paddingRatio: 0.08, cornerRadius: 18, shadowIntensity: 0.65)
        )

        // 1. 音视频并发导出 MP4（H.264 60fps）
        let mp4URL = tempDir.appendingPathComponent("exported-av.mp4")
        let t0 = Date()
        let mp4Result = try await StudioVideoExporter.export(
            project: project,
            to: mp4URL,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 1280, frameRate: 60)
        )
        let mp4Elapsed = Date().timeIntervalSince(t0)

        #expect(FileManager.default.fileExists(atPath: mp4URL.path))
        #expect(mp4Result.frameCount >= 220)
        #expect(mp4Result.fileSize > 10_000)
        #expect(mp4Elapsed < 15.0, "240 帧 720p60 全特效导出耗时过长：\(String(format: "%.2f", mp4Elapsed))s")

        let outAsset = AVURLAsset(url: mp4URL)
        let outVideoTracks = try await outAsset.loadTracks(withMediaType: .video)
        let outAudioTracks = try await outAsset.loadTracks(withMediaType: .audio)
        #expect(outVideoTracks.count == 1)
        #expect(outAudioTracks.count == 1, "音视频并发导出必须完整保留混音后音频轨")

        // 2. GIF 零中间文件直出验证
        let gifURL = tempDir.appendingPathComponent("exported-direct.gif")
        let gifResult = try await StudioVideoExporter.export(
            project: project,
            to: gifURL,
            options: StudioExportOptions(
                format: .gif(GIFSettings(frameRate: 10, maximumDuration: 2.0, maximumPixelDimension: 480)),
                maxLongSide: 480,
                frameRate: 10
            )
        )
        #expect(FileManager.default.fileExists(atPath: gifURL.path))
        #expect(gifResult.frameCount > 0)
        #expect(gifResult.fileSize > 2000)
        #expect(max(gifResult.pixelSize.width, gifResult.pixelSize.height) <= 480)
    }

    @Test("切换渐变或纯色背景后导出的真实 MP4 成片四角像素严格保留所选背景")
    func studioVideoExporterPreservesSelectedBackgroundInExportedMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-bg-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source.mp4")
        try await Self.writeSyntheticMP4(to: sourceURL, width: 320, height: 240, fps: 30, durationSeconds: 0.6)
        let telemetry = RecordingTelemetry(duration: 0.6, frameWidth: 320, frameHeight: 240, frameRate: 30)

        // 1. 纯正珊瑚红背景导出校验
        let solidProject = RecordingStudioProject(
            sourceVideoPath: sourceURL.path,
            telemetry: telemetry,
            canvas: StudioCanvasStyle(
                aspectRatio: .original,
                background: .solid(RGBAColor(r: 0.90, g: 0.16, b: 0.18, a: 1.0)),
                paddingRatio: 0.10,
                cornerRadius: 16,
                shadowIntensity: 0.5
            )
        )
        let solidOut = tempDir.appendingPathComponent("solid-bg.mp4")
        _ = try await StudioVideoExporter.export(
            project: solidProject,
            to: solidOut,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 480, frameRate: 30)
        )
        let solidImg = try await AVAssetImageGenerator(asset: AVURLAsset(url: solidOut))
            .image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image
        let solidCorner = Self.samplePixelRGB(solidImg, x: 4, yFromTop: 4)
        #expect(solidCorner.r > 180 && solidCorner.g < 85 && solidCorner.b < 85, "纯色背景导出丢失，实测角像素=\(solidCorner)")

        // 2. 深空靛蓝预设渐变背景导出校验
        let oceanProject = RecordingStudioProject(
            sourceVideoPath: sourceURL.path,
            telemetry: telemetry,
            canvas: StudioCanvasStyle(
                aspectRatio: .original,
                background: .gradient(.midnightOcean),
                paddingRatio: 0.08,
                cornerRadius: 18,
                shadowIntensity: 0.65
            )
        )
        let oceanOut = tempDir.appendingPathComponent("ocean-bg.mp4")
        _ = try await StudioVideoExporter.export(
            project: oceanProject,
            to: oceanOut,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 480, frameRate: 30)
        )
        let oceanImg = try await AVAssetImageGenerator(asset: AVURLAsset(url: oceanOut))
            .image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image
        let oceanCorner = Self.samplePixelRGB(oceanImg, x: 4, yFromTop: 4)
        #expect(oceanCorner.b > oceanCorner.r && oceanCorner.r < 75 && oceanCorner.b < 140, "深空靛蓝背景导出丢失，实测角像素=\(oceanCorner)")
    }

    @Test("GPU 渲染器支持摄像头居中主讲放大与光标靠近微淡避让零重绘合成")
    func rendererCompositesDynamicCameraSpotlightAndProximityFade() {
        let source = Self.makeQuadrantTestImage(width: 400, height: 300)
        // 纯绿摄像头测试帧，便于与源画面区分
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let camCtx = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
        camCtx.setFillColor(CGColor(red: 0.08, green: 0.92, blue: 0.35, alpha: 1.0))
        camCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        let camImage = camCtx.makeImage()!

        let telemetry = RecordingTelemetry(duration: 5.0, frameWidth: 400, frameHeight: 300)
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/cam-render.mp4",
            telemetry: telemetry,
            canvas: StudioCanvasStyle(aspectRatio: .original, background: .none, paddingRatio: 0, cornerRadius: 0, shadowIntensity: 0),
            cursor: StudioCursorStyle(showsCursor: false, highlightsClicks: false, showsKeystrokes: false),
            cameraOverlay: StudioCameraOverlayStyle(isEnabled: true, corner: .bottomRight, shape: .circle, sizeRatio: 0.22),
            cameraSpotlightRanges: [StudioTimeRange(start: 1.0, end: 4.0)]
        )
        let layout = StudioCanvasLayout.compute(sourcePixelSize: CGSize(width: 400, height: 300), style: project.canvas)
        let renderer = StudioFrameRenderer()
        let engine = RecordingCameraEngine(project: project)

        // 主讲居中帧（t=2.5s）：画布正中应渲染出摄像头纯绿画面
        let spotEval = engine.evaluate(atSourceTime: 2.5)
        let spotRendered = renderer.renderImage(
            sourceCGImage: source,
            cameraCGImage: camImage,
            evaluated: spotEval,
            project: project,
            layout: layout
        )!
        let centerRGB = Self.samplePixelRGB(spotRendered, x: 200, yFromTop: 150)
        #expect(centerRGB.g > 190 && centerRGB.r < 70, "主讲居中放大应呈绿色摄像头画面，实测=\(centerRGB)")

        // 半透明缩小避让帧：正常合成无异常
        let fadedEval = EvaluatedStudioFrame(
            sourceTime: 0.2,
            zoomScale: 1.0,
            cropRectNormalized: CGRect(x: 0, y: 0, width: 1, height: 1),
            cursorPositionInViewport: nil,
            cursorPositionInSource: nil,
            cursorKind: .arrow,
            cursorOpacity: 0,
            cursorPressScale: 1,
            activeClicks: [],
            activeKeystrokes: [],
            cameraBubble: EvaluatedCameraBubble(sizeScale: 0.60, spotlightProgress: 0.0, opacity: 0.62)
        )
        let fadedRendered = renderer.renderImage(
            sourceCGImage: source,
            cameraCGImage: camImage,
            evaluated: fadedEval,
            project: project,
            layout: layout
        )
        #expect(fadedRendered != nil)

        // 圆角矩形摄像头（16:9 摄像头画面裁成 4:3 气泡 + 镜像）：右下角与主讲居中都必须清晰可见！
        let cam16x9Ctx = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
        cam16x9Ctx.setFillColor(CGColor(red: 0.08, green: 0.92, blue: 0.35, alpha: 1.0))
        cam16x9Ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let cam16x9 = cam16x9Ctx.makeImage()!

        var rrProject = project
        rrProject.cameraOverlay.shape = .roundedRect
        rrProject.cameraOverlay.isMirrored = true
        let rrCornerEval = EvaluatedStudioFrame(
            sourceTime: 0.2,
            zoomScale: 1.0,
            cropRectNormalized: CGRect(x: 0, y: 0, width: 1, height: 1),
            cursorPositionInViewport: nil,
            cursorPositionInSource: nil,
            cursorKind: .arrow,
            cursorOpacity: 0,
            cursorPressScale: 1,
            activeClicks: [],
            activeKeystrokes: [],
            cameraBubble: .neutral
        )
        let rrRect = layout.cameraBubbleRectCG(style: rrProject.cameraOverlay, evaluated: rrCornerEval.cameraBubble)
        let rrRendered = renderer.renderImage(
            sourceCGImage: source,
            cameraCGImage: cam16x9,
            evaluated: rrCornerEval,
            project: rrProject,
            layout: layout
        )!
        let rrCenterX = Int(rrRect.midX.rounded())
        let rrCenterYFromTop = Int((layout.canvasSize.height - rrRect.midY).rounded())
        let rrRGB = Self.samplePixelRGB(rrRendered, x: rrCenterX, yFromTop: rrCenterYFromTop)
        #expect(rrRGB.g > 190 && rrRGB.r < 70, "圆角矩形摄像头气泡中心应呈绿色人像，实测=\(rrRGB) rect=\(rrRect)")

        // 圆角矩形 + 光标靠近半透明避让（Premultiplied Alpha 同步缩放，绝不消失或泛白）
        let rrFadedRendered = renderer.renderImage(
            sourceCGImage: source,
            cameraCGImage: cam16x9,
            evaluated: fadedEval,
            project: rrProject,
            layout: layout
        )!
        let rrFadedRect = layout.cameraBubbleRectCG(style: rrProject.cameraOverlay, evaluated: fadedEval.cameraBubble)
        let rrFadedRGB = Self.samplePixelRGB(
            rrFadedRendered,
            x: Int(rrFadedRect.midX.rounded()),
            yFromTop: Int((layout.canvasSize.height - rrFadedRect.midY).rounded())
        )
        #expect(rrFadedRGB.g > 110, "圆角矩形光标避让半透明气泡仍应清晰可见且无泛白消失，实测=\(rrFadedRGB)")
    }

    @Test("广播响度均衡面对安静房间底噪与鼠标点击绝不产生忽大忽小的抽吸杂声，面对真实语音则平稳抬升")
    func broadcastLoudnessNeverPumpsQuietRoomNoiseAndBoostsRealSpeechCleanly() {
        let sr = 48_000.0
        let n = 48_000 * 3 // 3 秒单声道
        // 1. 模拟真实安静房间底噪（-45 dBFS ≈ 0.0056）+ 每 0.5 秒一次鼠标咔哒脉冲（-22 dBFS ≈ 0.08）
        var roomNoise = [Float](repeating: 0, count: n)
        var rng: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<n {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(Double(rng >> 33) / Double(UInt32.max)) * 2.0 - 1.0
            roomNoise[i] = u * 0.0095 // RMS ≈ 0.0055 (-45 dBFS)
        }
        // 在 0.5s / 1.5s / 2.5s 注入短促鼠标咔哒脉冲
        for clickSec in [0.5, 1.5, 2.5] {
            let start = Int(clickSec * sr)
            for k in 0..<480 where start + k < n {
                let env = Float(exp(-Double(k) / 120.0))
                roomNoise[start + k] += 0.08 * env * Float(sin(2.0 * Double.pi * 1200.0 * Double(k) / sr))
            }
        }
        let rawRMS = sqrt(roomNoise.reduce(0.0) { $0 + Double($1 * $1) } / Double(n))
        let rawPeak = roomNoise.reduce(Float(0)) { max($0, abs($1)) }

        // 无语音画像：recommendedStaticGainDb 必须严格返回 0 dB
        let quietProfile = StudioVoiceProfile(
            noisePowerSpectrum: [Float](repeating: 1e-4, count: 257),
            noiseFloorRMS: Float(rawRMS),
            speechReferenceRMS: 0,
            hasDetectedSpeech: false
        )
        #expect(quietProfile.recommendedStaticGainDb(withNoiseReduction: false) == 0.0)
        #expect(quietProfile.recommendedStaticGainDb(withNoiseReduction: true) == 0.0)

        // 流式广播响度均衡（即使无画像）：绝不放大纯房间底噪或点击声！
        var processed = roomNoise
        let normalizer = StudioVoiceEnhancer(noiseReduction: false, loudnessNormalize: true, sampleRate: sr, channelCount: 1, profile: nil)
        normalizer.processInterleavedFloats(&processed)
        let procRMS = sqrt(processed.reduce(0.0) { $0 + Double($1 * $1) } / Double(n))
        let procPeak = processed.reduce(Float(0)) { max($0, abs($1)) }
        #expect(procRMS <= rawRMS * 1.08, "纯房间底噪开启广播响度均衡绝不可被放大：raw=\(rawRMS), proc=\(procRMS)")
        #expect(procPeak <= rawPeak * 1.08, "房间内鼠标咔哒声绝不可被抽吸拉爆：rawPeak=\(rawPeak), procPeak=\(procPeak)")

        // 2. 存在真实轻声人声（RMS 0.045，底噪 0.004）时，静态画像增益应平稳抬升且锁住底噪天花板
        let speechProfile = StudioVoiceProfile(
            noisePowerSpectrum: [Float](repeating: 1e-5, count: 257),
            noiseFloorRMS: 0.004,
            speechReferenceRMS: 0.045,
            hasDetectedSpeech: true
        )
        let gainNoDenoise = speechProfile.recommendedStaticGainDb(withNoiseReduction: false)
        let gainWithDenoise = speechProfile.recommendedStaticGainDb(withNoiseReduction: true)
        #expect(gainNoDenoise > 4.0 && gainNoDenoise <= 7.5, "未开降噪时应受底噪天花板保护温和抬升：\(gainNoDenoise) dB")
        #expect(gainWithDenoise > gainNoDenoise && gainWithDenoise <= 10.0, "开启降噪后允许更充分抬升轻声人声：\(gainWithDenoise) dB")
    }

    @Test("人声一键降噪有效消除低频嗡鸣与底噪，响度均衡提升弱人声且防削波爆音")
    func voiceEnhancerReducesLowFreqNoiseAndNormalizesLoudnessWithoutClipping() {
        let sr = 48_000.0
        let n = 48_000 // 1.0 秒单声道
        // 1. 测试 50Hz 低频嗡鸣（幅值 0.3）降噪衰减 > 75%
        var hum = [Float](repeating: 0, count: n)
        for i in 0..<n {
            hum[i] = Float(0.30 * sin(2.0 * Double.pi * 50.0 * Double(i) / sr))
        }
        let rawHumRMS = sqrt(hum.suffix(24_000).reduce(0.0) { $0 + Double($1 * $1) } / 24_000.0)
        let denoiser = StudioVoiceEnhancer(noiseReduction: true, loudnessNormalize: false, sampleRate: sr, channelCount: 1)
        denoiser.processInterleavedFloats(&hum)
        let cleanHumRMS = sqrt(hum.suffix(24_000).reduce(0.0) { $0 + Double($1 * $1) } / 24_000.0)
        #expect(cleanHumRMS < rawHumRMS * 0.25, "85Hz 高通 + 噪声门应大幅消除 50Hz 嗡鸣：raw=\(rawHumRMS), clean=\(cleanHumRMS)")

        // 2. 测试轻声人声（1kHz 0.08 幅值）被响度均衡提升，同时极端过载尖峰（1.8 幅值）被软限幅钳制 <= 0.90
        var speech = [Float](repeating: 0, count: n)
        for i in 0..<n {
            speech[i] = Float(0.08 * sin(2.0 * Double.pi * 1000.0 * Double(i) / sr))
        }
        speech[30_000] = 1.8
        speech[30_001] = -1.8
        let rawSpeechRMS = sqrt(speech[10_000..<25_000].reduce(0.0) { $0 + Double($1 * $1) } / 15_000.0)
        let normalizer = StudioVoiceEnhancer(noiseReduction: false, loudnessNormalize: true, sampleRate: sr, channelCount: 1)
        normalizer.processInterleavedFloats(&speech)
        let boostedRMS = sqrt(speech[10_000..<25_000].reduce(0.0) { $0 + Double($1 * $1) } / 15_000.0)
        let maxAbs = speech.reduce(Float(0)) { max($0, abs($1)) }
        #expect(boostedRMS > rawSpeechRMS * 1.4, "响度均衡应明显抬升轻声人声：raw=\(rawSpeechRMS), boosted=\(boostedRMS)")
        #expect(maxAbs <= 0.90, "真峰值软限幅绝不可超过 -1 dBFS 爆音：maxAbs=\(maxAbs)")
    }

    @Test("局部 2× 变速快进 + 人声增强 + 图片壁纸端到端 MP4 导出时长精确且音频波形可提取")
    func speedSegmentVoiceEnhanceWallpaperExportAndWaveformExtraction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-p2-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source-av.mp4")
        try await Self.writeSyntheticAVMP4(to: sourceURL, width: 320, height: 240, fps: 30, durationSeconds: 4.0)

        // 1. 验证真实音频波形提取返回非空归一化包络
        let waveform = await StudioAudioWaveformExtractor.extract(from: sourceURL, bucketCount: 80)
        #expect(waveform.count == 80)
        #expect(waveform.contains(where: { $0 > 0.2 }), "含音轨源视频应提取出有效音频波形振幅")

        // 2. 写出本地测试纯橙色壁纸图片验证 .image 背景端到端渲染
        let wallURL = tempDir.appendingPathComponent("wallpaper.png")
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let wallCtx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        wallCtx.setFillColor(CGColor(red: 0.96, green: 0.55, blue: 0.12, alpha: 1.0))
        wallCtx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let wallImg = wallCtx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(wallURL as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, wallImg, nil)
        CGImageDestinationFinalize(dest)

        let telemetry = RecordingTelemetry(
            duration: 4.0,
            frameWidth: 320,
            frameHeight: 240,
            frameRate: 30,
            hasSystemAudio: true,
            cursorSamples: [
                RecordedCursorSample(time: 0.0, position: NormalizedPoint(x: 0.3, y: 0.3), kind: .pointingHand),
                RecordedCursorSample(time: 4.0, position: NormalizedPoint(x: 0.7, y: 0.7), kind: .iBeam)
            ]
        )
        // [1.0, 3.0) 设为 2.0× 快进（2s 压缩为 1s）→ 成片总长约 3.0s
        let project = RecordingStudioProject(
            sourceVideoPath: sourceURL.path,
            telemetry: telemetry,
            canvas: StudioCanvasStyle(
                aspectRatio: .original,
                background: .image(path: wallURL.path, blurRadius: 4.0),
                paddingRatio: 0.10,
                cornerRadius: 12,
                shadowIntensity: 0.5,
                motionBlurIntensity: 0.5
            ),
            audioMix: StudioAudioMix(
                systemVolume: 1.0,
                voiceNoiseReduction: true,
                voiceLoudnessNormalize: true
            ),
            speedSegments: [StudioSpeedSegment(startTime: 1.0, endTime: 3.0, rate: 2.0)]
        )

        let outURL = tempDir.appendingPathComponent("p2-exported.mp4")
        let result = try await StudioVideoExporter.export(
            project: project,
            to: outURL,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 480, frameRate: 30)
        )
        #expect(FileManager.default.fileExists(atPath: outURL.path))
        #expect(abs(result.duration - 3.0) < 0.15, "局部 2× 快进后成片总长应为 ~3.0s，实际=\(result.duration)")

        let outAsset = AVURLAsset(url: outURL)
        let audioTracks = try await outAsset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        let decoded = try await AVAssetImageGenerator(asset: outAsset).image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image
        let corner = Self.samplePixelRGB(decoded, x: 4, yFromTop: 4)
        #expect(corner.r > 180 && corner.g > 90 && corner.b < 90, "自定义图片壁纸导出应保留橙色背景，实测=\(corner)")
    }

    @Test("实时 AudioTap 非交错浮点处理可有效降噪，且双轨导出开启人声降噪不误伤系统声音低频")
    func realtimeAudioTapAndDualTrackVoiceEnhancePreserveSystemAudio() async throws {
        // 1. 验证实时预览 / 导出共享的 Non-Interleaved Float32 AudioBufferList 处理链
        #expect(StudioVoiceEnhancer.makeRealtimeAudioTap(noiseReduction: true, loudnessNormalize: true) != nil)
        #expect(StudioVoiceEnhancer.makeRealtimeAudioTap(noiseReduction: false, loudnessNormalize: false) == nil)

        let sr = 48_000.0
        let frames = 24_000
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let v = Float(0.30 * sin(2.0 * Double.pi * 50.0 * Double(i) / sr))
            left[i] = v
            right[i] = v
        }
        let rawRMS = sqrt(left.suffix(12_000).reduce(0.0) { $0 + Double($1 * $1) } / 12_000.0)
        let enhancer = StudioVoiceEnhancer(noiseReduction: true, loudnessNormalize: false, sampleRate: sr, channelCount: 2)
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let abl = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(abl.unsafeMutablePointer) }
                abl[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: lBuf.baseAddress
                )
                abl[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: rBuf.baseAddress
                )
                enhancer.processFloatAudioBufferList(abl, frameCount: frames, isNonInterleaved: true)
            }
        }
        let cleanRMS = sqrt(left.suffix(12_000).reduce(0.0) { $0 + Double($1 * $1) } / 12_000.0)
        #expect(cleanRMS < rawRMS * 0.25, "非交错 Float32 实时 Tap 应消除 50Hz 低频嗡鸣：raw=\(rawRMS), clean=\(cleanRMS)")

        // 2. 验证双轨录屏（Track 0 = 50Hz 系统低频音乐，Track 1 = 50Hz 麦克风嗡鸣）：
        //    开启「人声一键降噪」导出后，系统声轨的低频音乐必须 100% 保留，绝不被四阶高通误杀！
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-dualtrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("dual-audio.mp4")
        try await Self.writeSyntheticDualAudioMP4(to: srcURL, durationSeconds: 2.0)

        let telemetry = RecordingTelemetry(
            duration: 2.0,
            frameWidth: 320,
            frameHeight: 240,
            frameRate: 30,
            hasSystemAudio: true,
            hasMicrophone: true
        )
        let project = RecordingStudioProject(
            sourceVideoPath: srcURL.path,
            telemetry: telemetry,
            audioMix: StudioAudioMix(
                systemVolume: 1.0,
                microphoneVolume: 1.0,
                voiceNoiseReduction: true,
                voiceLoudnessNormalize: false
            )
        )
        let outURL = tempDir.appendingPathComponent("dual-exported.mp4")
        let res = try await StudioVideoExporter.export(
            project: project,
            to: outURL,
            options: StudioExportOptions(format: .mp4(codec: .h264), maxLongSide: 320, frameRate: 30)
        )
        #expect(res.frameCount > 30)
        let wf = await StudioAudioWaveformExtractor.extract(from: outURL, bucketCount: 32)
        #expect(wf.count == 32)
        // 若系统声 50Hz 低频被误过降噪高通，幅值会跌破 0.04；保留原汁原味系统声则波形显著活跃
        let midPeak = wf[8..<24].max() ?? 0
        #expect(midPeak > 0.35, "双轨导出开启人声降噪不应误伤系统声音低频 BGM：midPeak=\(midPeak)")
    }

    private static func writeSyntheticDualAudioMP4(to url: URL, durationSeconds: TimeInterval) async throws {
        let width = 320, height = 240, fps = 30, sampleRate = 48_000, chunk = 1024
        let totalFrames = Int(ceil(durationSeconds * Double(fps)))
        let totalSamples = Int(ceil(durationSeconds * Double(sampleRate)))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let sysInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        writer.add(vInput)
        writer.add(sysInput)
        writer.add(micInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmtDesc)

        let makeAudioSample: @Sendable (Int, Int, Double, Double, CMAudioFormatDescription) -> CMSampleBuffer? = { startSample, frames, freq, amp, fmt in
            let count = frames * 2
            let byteLen = count * 2
            var pcm = [Int16](repeating: 0, count: count)
            for f in 0..<frames {
                let t = Double(startSample + f) / Double(sampleRate)
                let v = Int16((sin(2.0 * Double.pi * freq * t) * amp * 32767.0).rounded())
                pcm[f * 2] = v
                pcm[f * 2 + 1] = v
            }
            var blk: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteLen, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: byteLen, flags: 0, blockBufferOut: &blk)
            guard let blk else { return nil }
            pcm.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blk, offsetIntoDestination: 0, dataLength: byteLen)
                }
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid
            )
            var sbuf: CMSampleBuffer?
            CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: blk, formatDescription: fmt, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sbuf)
            return sbuf
        }

        nonisolated(unsafe) let wRef = writer
        nonisolated(unsafe) let vIn = vInput
        nonisolated(unsafe) let vAd = adaptor
        nonisolated(unsafe) let sIn = sysInput
        nonisolated(unsafe) let mIn = micInput
        let fmt = fmtDesc

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let g = DispatchGroup()
            nonisolated(unsafe) var vf = 0, vDone = false
            g.enter()
            vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "com.anshot.test.dual.v")) {
                while vIn.isReadyForMoreMediaData {
                    if vDone { return }
                    if vf >= totalFrames || wRef.status != .writing {
                        vDone = true; vIn.markAsFinished(); g.leave(); return
                    }
                    if let pool = vAd.pixelBufferPool {
                        var pb: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
                        if let pb {
                            vAd.append(pb, withPresentationTime: CMTime(value: CMTimeValue(vf), timescale: CMTimeScale(fps)))
                        }
                    }
                    vf += 1
                }
            }
            nonisolated(unsafe) var sf = 0, sDone = false
            g.enter()
            sIn.requestMediaDataWhenReady(on: DispatchQueue(label: "com.anshot.test.dual.s")) {
                while sIn.isReadyForMoreMediaData {
                    if sDone { return }
                    if sf >= totalSamples || wRef.status != .writing || fmt == nil {
                        sDone = true; sIn.markAsFinished(); g.leave(); return
                    }
                    let n = min(chunk, totalSamples - sf)
                    if let fmt, let sb = makeAudioSample(sf, n, 50.0, 0.45, fmt) {
                        sIn.append(sb)
                    }
                    sf += n
                }
            }
            nonisolated(unsafe) var mf = 0, mDone = false
            g.enter()
            mIn.requestMediaDataWhenReady(on: DispatchQueue(label: "com.anshot.test.dual.m")) {
                while mIn.isReadyForMoreMediaData {
                    if mDone { return }
                    if mf >= totalSamples || wRef.status != .writing || fmt == nil {
                        mDone = true; mIn.markAsFinished(); g.leave(); return
                    }
                    let n = min(chunk, totalSamples - mf)
                    if let fmt, let sb = makeAudioSample(mf, n, 50.0, 0.30, fmt) {
                        mIn.append(sb)
                    }
                    mf += n
                }
            }
            g.notify(queue: DispatchQueue.global(qos: .userInitiated)) { c.resume() }
        }
        writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting { c.resume() }
        }
    }

    private static func writeSyntheticAVMP4(
        to url: URL,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: TimeInterval
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        writer.add(vInput)
        writer.add(aInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int(ceil(durationSeconds * Double(fps)))
        let sampleRate = 48_000
        let audioChunkFrames = 1024
        let totalAudioSamples = Int(ceil(durationSeconds * Double(sampleRate)))

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var audioFormatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFormatDesc
        )

        // 音视频采用官方事件驱动双轨并发写入（AVAssetWriter 自主交错调度，杜绝双轨互等死锁）
        let videoQueue = DispatchQueue(label: "com.anshot.test.synthetic.video")
        let audioQueue = DispatchQueue(label: "com.anshot.test.synthetic.audio")
        nonisolated(unsafe) let wRef = writer
        nonisolated(unsafe) let vIn = vInput
        nonisolated(unsafe) let vAdaptor = adaptor
        nonisolated(unsafe) let aIn = aInput
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()

            nonisolated(unsafe) var nextVideoFrame = 0
            nonisolated(unsafe) var videoDone = false
            group.enter()
            vIn.requestMediaDataWhenReady(on: videoQueue) {
                while vIn.isReadyForMoreMediaData {
                    if videoDone { return }
                    if nextVideoFrame >= totalFrames || wRef.status != .writing {
                        videoDone = true
                        vIn.markAsFinished()
                        group.leave()
                        return
                    }
                    if let pool = vAdaptor.pixelBufferPool {
                        var pb: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
                        if let pb {
                            CVPixelBufferLockBaseAddress(pb, [])
                            if let base = CVPixelBufferGetBaseAddress(pb) {
                                let bpr = CVPixelBufferGetBytesPerRow(pb)
                                memset(base, Int32((nextVideoFrame * 7) % 255), bpr * height)
                            }
                            CVPixelBufferUnlockBaseAddress(pb, [])
                            let pts = CMTime(value: CMTimeValue(nextVideoFrame), timescale: CMTimeScale(fps))
                            vAdaptor.append(pb, withPresentationTime: pts)
                        }
                    }
                    nextVideoFrame += 1
                }
            }

            nonisolated(unsafe) var nextAudioSample = 0
            nonisolated(unsafe) var audioDone = false
            let fmtDesc = audioFormatDesc
            group.enter()
            aIn.requestMediaDataWhenReady(on: audioQueue) {
                while aIn.isReadyForMoreMediaData {
                    if audioDone { return }
                    if nextAudioSample >= totalAudioSamples || wRef.status != .writing || fmtDesc == nil {
                        audioDone = true
                        aIn.markAsFinished()
                        group.leave()
                        return
                    }
                    let framesInChunk = min(audioChunkFrames, totalAudioSamples - nextAudioSample)
                    let sampleCount = framesInChunk * 2
                    let byteLen = sampleCount * 2
                    var pcm = [Int16](repeating: 0, count: sampleCount)
                    for f in 0..<framesInChunk {
                        let t = Double(nextAudioSample + f) / Double(sampleRate)
                        let val = Int16((sin(2.0 * Double.pi * 440.0 * t) * 9000.0).rounded())
                        pcm[f * 2] = val
                        pcm[f * 2 + 1] = val
                    }
                    var blockBuf: CMBlockBuffer?
                    CMBlockBufferCreateWithMemoryBlock(
                        allocator: kCFAllocatorDefault,
                        memoryBlock: nil,
                        blockLength: byteLen,
                        blockAllocator: kCFAllocatorDefault,
                        customBlockSource: nil,
                        offsetToData: 0,
                        dataLength: byteLen,
                        flags: 0,
                        blockBufferOut: &blockBuf
                    )
                    if let blockBuf, let fmt = fmtDesc {
                        pcm.withUnsafeBytes { raw in
                            if let base = raw.baseAddress {
                                CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: byteLen)
                            }
                        }
                        var timing = CMSampleTimingInfo(
                            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                            presentationTimeStamp: CMTime(value: CMTimeValue(nextAudioSample), timescale: CMTimeScale(sampleRate)),
                            decodeTimeStamp: .invalid
                        )
                        var sbuf: CMSampleBuffer?
                        CMSampleBufferCreateReady(
                            allocator: kCFAllocatorDefault,
                            dataBuffer: blockBuf,
                            formatDescription: fmt,
                            sampleCount: framesInChunk,
                            sampleTimingEntryCount: 1,
                            sampleTimingArray: &timing,
                            sampleSizeEntryCount: 0,
                            sampleSizeArray: nil,
                            sampleBufferOut: &sbuf
                        )
                        if let sbuf { aIn.append(sbuf) }
                    }
                    nextAudioSample += framesInChunk
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                continuation.resume()
            }
        }
        writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting { c.resume() }
        }
    }

    @Test("vDSP 单轨一体化波形与声学画像提取及导出画像透传复用")
    func singleTrackWaveformProfileAndExportReuse() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-vdsp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcURL = dir.appendingPathComponent("source-audio.mp4")
        let outURL = dir.appendingPathComponent("exported-reused.mp4")
        try await Self.writeSyntheticAVMP4(to: srcURL, width: 320, height: 180, fps: 30, durationSeconds: 1.5)

        let extracted = await StudioAudioWaveformExtractor.extractWaveformAndVoiceProfile(
            from: srcURL,
            hasMicrophone: true,
            hasSystemAudio: false,
            bucketCount: 64
        )
        #expect(extracted.waveform.count == 64)
        #expect(extracted.waveform.contains { $0 > 0.2 })
        let profile = try #require(extracted.voiceProfile)
        #expect(profile.noisePowerSpectrum.count == 257)
        // 恒定 440Hz 纯正弦波无高低起伏，应被精准识别为稳态信号而非人声（零误拉增益）
        #expect(profile.noiseFloorRMS > 0.05)
        #expect(!profile.hasDetectedSpeech)

        let telemetry = RecordingTelemetry(
            duration: 1.5,
            frameWidth: 320,
            frameHeight: 180,
            hasSystemAudio: false,
            hasMicrophone: true
        )
        var project = RecordingStudioProject(sourceVideoPath: srcURL.path, telemetry: telemetry)
        project.audioMix.voiceNoiseReduction = true
        project.audioMix.voiceLoudnessNormalize = true

        let result = try await StudioVideoExporter.export(
            project: project,
            to: outURL,
            options: StudioExportOptions(
                format: .mp4(codec: .hevc),
                maxLongSide: 320,
                frameRate: 30,
                precomputedVoiceProfile: profile
            )
        )
        #expect(result.frameCount >= 40)
        #expect(result.fileSize > 1_000)
        #expect(FileManager.default.fileExists(atPath: outURL.path))
    }

    private static func writeSyntheticMP4(
        to url: URL,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: TimeInterval
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let total = Int(ceil(durationSeconds * Double(fps)))
        for idx in 0..<total {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool!, &pb)
            if let pb {
                CVPixelBufferLockBaseAddress(pb, [])
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bpr = CVPixelBufferGetBytesPerRow(pb)
                    memset(base, Int32((idx * 5) % 255), bpr * height)
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                let pts = CMTime(value: CMTimeValue(idx), timescale: CMTimeScale(fps))
                adaptor.append(pb, withPresentationTime: pts)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting { c.resume() }
        }
    }
}
