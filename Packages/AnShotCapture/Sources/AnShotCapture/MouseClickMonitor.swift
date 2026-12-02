//
//  MouseClickMonitor.swift
//  AnShotCapture
//
//  录屏可选鼠标点击事件采集与高亮波纹叠加辅助（P2-5）。
//

import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os

/// 一次鼠标点击事件记录。
public struct RecordedMouseClick: Equatable, Sendable {
    /// 全局左上原点屏幕坐标（与 `SCWindow.frame` / `DisplayGeometry` 同坐标系）。
    public let globalPoint: CGPoint
    /// 事件发生的系统单调运行时间（`ProcessInfo.processInfo.systemUptime`）。
    public let uptime: TimeInterval
    /// 鼠标按键编号（0 = 左键，1 = 右键，2 = 中键）。
    public let buttonNumber: Int

    public init(globalPoint: CGPoint, uptime: TimeInterval, buttonNumber: Int) {
        self.globalPoint = globalPoint
        self.uptime = uptime
        self.buttonNumber = buttonNumber
    }
}

/// 鼠标点击事件采集器。
///
/// 使用全局事件监听器捕获系统内点击坐标，并按动画生命周期维护近期点击队列，
/// 平时无活跃点击波纹时对视频帧零拷贝、零开销。
public final class MouseClickMonitor: Sendable {

    private struct State {
        var clicks: [RecordedMouseClick] = []
        var globalToken: Any?
        var localToken: Any?
        var isRunning = false
    }

    /// 由于 `NSEvent` monitor token 非 `Sendable`，状态封装在受锁保护的盒子里。
    private final class TokenBox: @unchecked Sendable {
        var globalToken: Any?
        var localToken: Any?
    }

    private let clicksLock = OSAllocatedUnfairLock<[RecordedMouseClick]>(initialState: [])
    private let tokenBox = TokenBox()
    private let lifecycleLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// 单次点击高亮动画持续时长（秒）。
    public let highlightDuration: TimeInterval

    public init(highlightDuration: TimeInterval = 0.45) {
        self.highlightDuration = max(0.1, highlightDuration)
    }

    deinit {
        stop()
    }

    /// 开始监听全局鼠标点击（确保在主线程注册 AppKit 事件监听）。
    public func start() {
        let shouldStart = lifecycleLock.withLock { running -> Bool in
            guard !running else { return false }
            running = true
            return true
        }
        guard shouldStart else { return }

        let register: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let stillRunning = self.lifecycleLock.withLock { $0 }
            guard stillRunning else { return }

            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            self.tokenBox.globalToken = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                self?.recordAppKitClick(buttonNumber: event.buttonNumber)
            }
            self.tokenBox.localToken = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.recordAppKitClick(buttonNumber: event.buttonNumber)
                return event
            }
        }

        if Thread.isMainThread {
            register()
        } else {
            DispatchQueue.main.async(execute: register)
        }
    }

    /// 停止监听并清空缓存事件。
    public func stop() {
        let wasRunning = lifecycleLock.withLock { running -> Bool in
            guard running else { return false }
            running = false
            return true
        }
        guard wasRunning else { return }

        let unregister: @Sendable () -> Void = { [tokenBox = self.tokenBox] in
            if let token = tokenBox.globalToken {
                NSEvent.removeMonitor(token)
                tokenBox.globalToken = nil
            }
            if let token = tokenBox.localToken {
                NSEvent.removeMonitor(token)
                tokenBox.localToken = nil
            }
        }

        if Thread.isMainThread {
            unregister()
        } else {
            DispatchQueue.main.async(execute: unregister)
        }

        clicksLock.withLock { $0.removeAll() }
    }

    /// 手动记录一次点击事件（供测试与内部桥接调用）。
    public func record(_ click: RecordedMouseClick) {
        clicksLock.withLock { clicks in
            clicks.append(click)
            let cutoff = click.uptime - highlightDuration
            clicks.removeAll { $0.uptime < cutoff }
        }
    }

    /// 读取指定时刻仍处于动画周期内的全部点击及归一化进度 `0...1`。
    public func activeHighlights(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [(click: RecordedMouseClick, progress: Double)] {
        let duration = highlightDuration
        return clicksLock.withLock { clicks in
            clicks.removeAll { uptime - $0.uptime > duration }
            return clicks.compactMap { click in
                let elapsed = uptime - click.uptime
                guard elapsed >= 0, elapsed <= duration else { return nil }
                return (click, min(1.0, max(0.0, elapsed / duration)))
            }
        }
    }

    /// 将 AppKit 鼠标位置（主屏左下原点）转换为全局左上原点坐标后写入队列。
    private func recordAppKitClick(buttonNumber: Int) {
        let location = NSEvent.mouseLocation
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let globalTopLeft = CGPoint(x: location.x, y: mainBounds.height - location.y)
        record(
            RecordedMouseClick(
                globalPoint: globalTopLeft,
                uptime: ProcessInfo.processInfo.systemUptime,
                buttonNumber: buttonNumber
            )
        )
    }
}

/// 鼠标点击高亮渲染辅助：当存在活跃点击波纹时，在视频帧缓冲上绘制扩散圆环。
enum MouseClickHighlightRenderer {

    /// 若有活跃点击波纹，复制一份像素缓冲并绘制高亮圆环；无波纹时原样返回以保持零开销。
    static func overlayHighlights(
        _ highlights: [(click: RecordedMouseClick, progress: Double)],
        onto sampleBuffer: CMSampleBuffer,
        captureOrigin: CGPoint,
        scaleFactor: CGFloat
    ) -> CMSampleBuffer {
        guard !highlights.isEmpty,
              let sourceBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return sampleBuffer
        }

        let width = CVPixelBufferGetWidth(sourceBuffer)
        let height = CVPixelBufferGetHeight(sourceBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(sourceBuffer)
        guard width > 0, height > 0,
              pixelFormat == kCVPixelFormatType_32BGRA,
              scaleFactor > 0 else {
            return sampleBuffer
        }

        let localPoints: [(point: CGPoint, progress: Double, buttonNumber: Int)] = highlights.compactMap {
            item -> (point: CGPoint, progress: Double, buttonNumber: Int)? in
            let px = (item.click.globalPoint.x - captureOrigin.x) * scaleFactor
            let py = (item.click.globalPoint.y - captureOrigin.y) * scaleFactor
            // CoreGraphics 上下文左下原点，将左上原点 y 翻转。
            let cgY = CGFloat(height) - py
            let margin = 58.0 * scaleFactor
            guard px >= -margin, px <= CGFloat(width) + margin,
                  cgY >= -margin, cgY <= CGFloat(height) + margin else {
                return nil
            }
            return (CGPoint(x: px, y: cgY), item.progress, item.click.buttonNumber)
        }
        guard !localPoints.isEmpty else {
            return sampleBuffer
        }

        var copiedBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            attributes as CFDictionary,
            &copiedBuffer
        ) == kCVReturnSuccess, let dstBuffer = copiedBuffer else {
            return sampleBuffer
        }

        CVPixelBufferLockBaseAddress(sourceBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(dstBuffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dstBuffer, [])
            CVPixelBufferUnlockBaseAddress(sourceBuffer, .readOnly)
        }

        guard let srcBase = CVPixelBufferGetBaseAddress(sourceBuffer),
              let dstBase = CVPixelBufferGetBaseAddress(dstBuffer) else {
            return sampleBuffer
        }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(sourceBuffer)
        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(dstBuffer)
        let copyBytesPerRow = min(srcBytesPerRow, dstBytesPerRow)
        for row in 0 ..< height {
            memcpy(
                dstBase.advanced(by: row * dstBytesPerRow),
                srcBase.advanced(by: row * srcBytesPerRow),
                copyBytesPerRow
            )
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: dstBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: dstBytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return sampleBuffer
        }

        drawHighlights(localPoints, in: context, scaleFactor: scaleFactor)

        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sampleBuffer),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
        )
        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: dstBuffer,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return sampleBuffer
        }

        var outputBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: dstBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &outputBuffer
        ) == noErr, let outputBuffer else {
            return sampleBuffer
        }

        // 复制原有附件状态（含 SCStreamFrameInfo.status = .complete）
        if let srcAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let dstAttachments = CMSampleBufferGetSampleAttachmentsArray(outputBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let firstSrc = srcAttachments.first,
           let firstDst = dstAttachments.first {
            for (k, v) in firstSrc {
                firstDst[k] = v
            }
        }
        return outputBuffer
    }

    /// 在指定图形上下文中绘制电影级五层流体光学点击涟漪（快速直录与演播室渲染共享同一视觉标准）。
    ///
    /// 五层光学质感：
    /// 1. 触点瞬闪微核（0~34% 进度）：指尖轻触玻璃水面的瞬态高光微闪；
    /// 2. 径向空心雾晕折射：中心完全通透不糊字，外沿柔光渐显；
    /// 3. 主涟漪动态收细环：Out-Cubic 急起缓停物理水波曲线，线宽随扩散由精悍渐细至丝线；
    /// 4. 内侧冰白晶莹折射丝环：赋予苹果液态玻璃质感；
    /// 5. 错峰 16% 延迟次涟漪余韵环：形成克制优雅的二次回响。
    static func drawHighlights(
        _ items: [(point: CGPoint, progress: Double, buttonNumber: Int)],
        in context: CGContext,
        scaleFactor: CGFloat
    ) {
        for item in items {
            drawOpticalRipple(
                at: item.point,
                progress: item.progress,
                buttonNumber: item.buttonNumber,
                visualScale: scaleFactor,
                in: context
            )
        }
    }

    /// 电影级单点光学点击涟漪绘制原语（快速模式与 `StudioFrameRenderer` 100% 同源复用）。
    static func drawOpticalRipple(
        at center: CGPoint,
        progress rawProgress: Double,
        buttonNumber: Int,
        visualScale: CGFloat,
        in context: CGContext
    ) {
        let p = min(1.0, max(0.0, rawProgress))
        guard p < 0.998 else { return }
        let s = max(0.5, visualScale)
        let colorSpace = context.colorSpace ?? CGColorSpaceCreateDeviceRGB()

        // 现代苹果低饱和通透按键配色（左键清澈蓝 / 右键优雅珊瑚琥珀 / 中键清逸紫罗兰）
        let (r, g, b): (CGFloat, CGFloat, CGFloat)
        let (hr, hg, hb): (CGFloat, CGFloat, CGFloat)
        switch buttonNumber {
        case 1:
            (r, g, b) = (1.00, 0.42, 0.28)
            (hr, hg, hb) = (1.00, 0.92, 0.88)
        case 2:
            (r, g, b) = (0.55, 0.43, 1.00)
            (hr, hg, hb) = (0.94, 0.91, 1.00)
        default:
            (r, g, b) = (0.16, 0.56, 1.00)
            (hr, hg, hb) = (0.86, 0.94, 1.00)
        }

        // Out-Cubic 物理水波急起缓停曲线
        let easeOutCubic = 1.0 - pow(1.0 - p, 3.0)
        let primaryAlpha = CGFloat(pow(1.0 - p, 1.55))
        guard primaryAlpha > 0.008 else { return }

        context.saveGState()

        // Layer 1：点击瞬间光学微核闪光（前 34% 轻盈绽放后迅速收敛，不遮鼠标热点）
        if p < 0.34 {
            let coreT = p / 0.34
            let coreEase = 1.0 - pow(1.0 - coreT, 2.0)
            let coreAlpha = CGFloat(pow(1.0 - coreT, 1.8)) * 0.72
            let coreR = CGFloat(3.5 + coreEase * 8.5) * s
            let coreColors = [
                CGColor(red: hr, green: hg, blue: hb, alpha: coreAlpha),
                CGColor(red: r, green: g, blue: b, alpha: coreAlpha * 0.45),
                CGColor(red: r, green: g, blue: b, alpha: 0.0)
            ] as CFArray
            if let coreGrad = CGGradient(colorsSpace: colorSpace, colors: coreColors, locations: [0.0, 0.45, 1.0]) {
                context.drawRadialGradient(
                    coreGrad,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: coreR,
                    options: []
                )
            }
        }

        // 主涟漪几何
        let primaryR = CGFloat(6.5 + easeOutCubic * 29.0) * s
        let primaryW = max(0.85, CGFloat(2.55 - 1.60 * easeOutCubic) * s)

        // Layer 2：空心径向雾晕折射（中心透明，贴近环内缘泛起柔和光晕）
        if p < 0.88 {
            let haloAlpha = primaryAlpha * 0.16
            let haloColors = [
                CGColor(red: r, green: g, blue: b, alpha: 0.0),
                CGColor(red: r, green: g, blue: b, alpha: haloAlpha * 0.18),
                CGColor(red: r, green: g, blue: b, alpha: haloAlpha),
                CGColor(red: r, green: g, blue: b, alpha: 0.0)
            ] as CFArray
            if let haloGrad = CGGradient(colorsSpace: colorSpace, colors: haloColors, locations: [0.0, 0.56, 0.90, 1.0]) {
                context.drawRadialGradient(
                    haloGrad,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: primaryR + primaryW * 1.4,
                    options: []
                )
            }
        }

        // Layer 3：主涟漪动态收细精工外环
        let primaryRect = CGRect(
            x: center.x - primaryR,
            y: center.y - primaryR,
            width: primaryR * 2,
            height: primaryR * 2
        )
        context.saveGState()
        context.setShadow(
            offset: .zero,
            blur: 3.5 * s,
            color: CGColor(red: r, green: g, blue: b, alpha: primaryAlpha * 0.38)
        )
        context.setStrokeColor(CGColor(red: r, green: g, blue: b, alpha: primaryAlpha * 0.88))
        context.setLineWidth(primaryW)
        context.strokeEllipse(in: primaryRect)
        context.restoreGState()

        // Layer 4：内侧冰白晶莹折射细丝环
        let innerRimR = max(2.0, primaryR - primaryW * 0.62)
        let innerRimRect = CGRect(
            x: center.x - innerRimR,
            y: center.y - innerRimR,
            width: innerRimR * 2,
            height: innerRimR * 2
        )
        context.setStrokeColor(CGColor(red: hr, green: hg, blue: hb, alpha: primaryAlpha * 0.46))
        context.setLineWidth(max(0.6, 0.85 * s))
        context.strokeEllipse(in: innerRimRect)

        // Layer 5：错峰 16% 延迟的第二道优雅回响微环
        if p > 0.16 {
            let p2 = (p - 0.16) / 0.84
            let e2 = 1.0 - pow(1.0 - p2, 3.0)
            let alpha2 = CGFloat(pow(1.0 - p2, 1.5)) * 0.54
            if alpha2 > 0.01 {
                let r2 = CGFloat(5.5 + e2 * 22.0) * s
                let w2 = max(0.65, CGFloat(1.55 - 0.90 * e2) * s)
                let rect2 = CGRect(x: center.x - r2, y: center.y - r2, width: r2 * 2, height: r2 * 2)
                context.setStrokeColor(CGColor(red: r, green: g, blue: b, alpha: alpha2))
                context.setLineWidth(w2)
                context.strokeEllipse(in: rect2)
            }
        }

        context.restoreGState()
    }
}
