//
//  RecordingTelemetryCollector.swift
//  AnShotCapture
//
//  演播室模式高频遥测采集器（60Hz 光标轨迹 + 鼠标点击 + 隐私安全按键字幕）。
//
//  ── 时间轴同步纪律 ──────────────────────────────────────────
//
//  遥测点的时间戳必须与最终落盘影片文件的时间轴严格一致：
//    - 首帧到达前不写入任何采样；
//    - 暂停期间冻结采集，恢复时累加暂停时长，使所有事件时间戳自动扣除暂停；
//    - 窗口录制期间每帧按窗口当前屏幕 frame 动态换算归一化坐标，拖窗也不漂移。
//

import AnShotCore
import AppKit
import CoreGraphics
import Foundation
import os

/// 录屏演播室行为遥测采集器。
public final class RecordingTelemetryCollector: Sendable {

    private struct TimelineState {
        var isRunning = false
        var isPaused = false
        var firstFrameUptime: TimeInterval?
        var pausedSinceUptime: TimeInterval?
        var accumulatedPause: TimeInterval = 0
        var cursorSamples: [RecordedCursorSample] = []
        var clicks: [RecordedClickEvent] = []
        var keystrokes: [RecordedKeystrokeEvent] = []
        var cameraSpotlightEvents: [RecordedCameraSpotlightEvent] = []
        var currentCursorKind: CursorIconKind = .arrow
    }

    private final class MonitorBox: @unchecked Sendable {
        var timer: DispatchSourceTimer?
        var cursorKindTimer: DispatchSourceTimer?
        var isTimerSuspended = false
        var isCursorKindTimerSuspended = false
        var globalClickToken: Any?
        var localClickToken: Any?
        var globalKeyToken: Any?
        var localKeyToken: Any?
    }

    private let stateLock = OSAllocatedUnfairLock<TimelineState>(initialState: TimelineState())
    private let monitors = MonitorBox()
    private let sampleQueue = DispatchQueue(label: "com.anshot.recording.telemetry")
    private let keystrokeGuard = KeystrokeOverlayMonitor(skipsSensitiveApplications: true)

    /// 捕获目标在全局左上原点坐标系下的逻辑矩形读取器（支持窗口移动实时跟随）。
    private let captureRectProvider: @Sendable () -> CGRect
    /// 采样频率（Hz，默认 60Hz）。
    private let sampleRateHz: Double
    /// 是否采集按键字幕事件。
    private let collectsKeystrokes: Bool

    public init(
        captureRectProvider: @escaping @Sendable () -> CGRect,
        sampleRateHz: Double = 60.0,
        collectsKeystrokes: Bool = true
    ) {
        self.captureRectProvider = captureRectProvider
        self.sampleRateHz = max(15.0, min(120.0, sampleRateHz))
        self.collectsKeystrokes = collectsKeystrokes
    }

    deinit {
        stopMonitors()
    }

    /// 启动事件监听与定时采样。首帧到达前不会落入有效时间轴。
    public func start() {
        let shouldStart = stateLock.withLock { state -> Bool in
            guard !state.isRunning else { return false }
            state.isRunning = true
            return true
        }
        guard shouldStart else { return }

        // 1. 启动 60Hz 轻量光标轨迹采样定时器
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        let intervalNs = UInt64((1.0 / sampleRateHz) * 1_000_000_000)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.sampleCursorTick()
        }
        monitors.timer = timer
        timer.resume()

        // 2. 在主线程注册全局/本地鼠标点击、键盘事件与 15Hz 系统光标形态探测（识别箭头/小手/I-Beam/十字）
        let registerAppKitMonitors: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ $0.isRunning }) else { return }

            let kindTimer = DispatchSource.makeTimerSource(queue: .main)
            kindTimer.schedule(deadline: .now(), repeating: .milliseconds(66), leeway: .milliseconds(16))
            kindTimer.setEventHandler { [weak self] in
                guard let self else { return }
                let active = self.stateLock.withLock { $0.isRunning && !$0.isPaused }
                guard active else { return }
                let detected = MainActor.assumeIsolated { SystemCursorKindProbe.currentKind() }
                self.stateLock.withLock { $0.currentCursorKind = detected }
            }
            self.monitors.cursorKindTimer = kindTimer
            if self.stateLock.withLock({ $0.isPaused }) {
                self.monitors.isCursorKindTimerSuspended = true
            } else {
                self.monitors.isCursorKindTimerSuspended = false
                kindTimer.resume()
            }

            let clickMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            self.monitors.globalClickToken = NSEvent.addGlobalMonitorForEvents(matching: clickMask) { [weak self] event in
                self?.recordClick(buttonNumber: event.buttonNumber)
            }
            self.monitors.localClickToken = NSEvent.addLocalMonitorForEvents(matching: clickMask) { [weak self] event in
                self?.recordClick(buttonNumber: event.buttonNumber)
                return event
            }

            if self.collectsKeystrokes {
                let keyMask: NSEvent.EventTypeMask = [.keyDown]
                self.monitors.globalKeyToken = NSEvent.addGlobalMonitorForEvents(matching: keyMask) { [weak self] event in
                    self?.recordKeyEvent(event)
                }
                self.monitors.localKeyToken = NSEvent.addLocalMonitorForEvents(matching: keyMask) { [weak self] event in
                    self?.recordKeyEvent(event)
                    return event
                }
            }
        }

        if Thread.isMainThread {
            registerAppKitMonitors()
        } else {
            DispatchQueue.main.async(execute: registerAppKitMonitors)
        }
    }

    /// 标记首帧已到达，正式锚定遥测时间轴原点。
    public func markFirstFrame(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        stateLock.withLock { state in
            if state.firstFrameUptime == nil {
                state.firstFrameUptime = uptime
            }
        }
        // 首帧瞬间立即采一个起始光标点，保证 t=0 处无空洞
        sampleCursorTick()
    }

    /// 录制进入暂停：同时挂起 60Hz 光标采样与 15Hz 光标形态定时器，暂停期间 0% CPU 唤醒。
    public func notePaused(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let shouldSuspend = stateLock.withLock { state -> Bool in
            guard !state.isPaused else { return false }
            state.isPaused = true
            state.pausedSinceUptime = uptime
            return state.isRunning
        }
        if shouldSuspend {
            sampleQueue.async { [weak self] in
                guard let self, let timer = self.monitors.timer, !self.monitors.isTimerSuspended else { return }
                self.monitors.isTimerSuspended = true
                timer.suspend()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let kindTimer = self.monitors.cursorKindTimer, !self.monitors.isCursorKindTimerSuspended else { return }
                self.monitors.isCursorKindTimerSuspended = true
                kindTimer.suspend()
            }
        }
    }

    /// 录制从暂停恢复：恢复 60Hz 光标采样与 15Hz 光标形态定时器。
    public func noteResumed(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let shouldResume = stateLock.withLock { state -> Bool in
            guard state.isPaused else { return false }
            state.isPaused = false
            if let since = state.pausedSinceUptime {
                state.accumulatedPause += max(0, uptime - since)
                state.pausedSinceUptime = nil
            }
            return state.isRunning
        }
        if shouldResume {
            sampleQueue.async { [weak self] in
                guard let self, let timer = self.monitors.timer, self.monitors.isTimerSuspended else { return }
                self.monitors.isTimerSuspended = false
                timer.resume()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let kindTimer = self.monitors.cursorKindTimer, self.monitors.isCursorKindTimerSuspended else { return }
                self.monitors.isCursorKindTimerSuspended = false
                kindTimer.resume()
            }
        }
    }

    /// 记录一次摄像头「主讲居中放大 / 缩回角落」切换事件（自动对齐已扣除暂停的影片有效时间轴）。
    public func recordCameraSpotlight(
        isSpotlight: Bool,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let time = activeTimelineSeconds(at: uptime) ?? 0
        stateLock.withLock { state in
            // 若在首帧到达前即已处于主讲模式，锚定到 t = 0 以便演播室从第 0 秒起平滑接管
            if state.firstFrameUptime == nil {
                guard state.isRunning else { return }
                if state.cameraSpotlightEvents.last?.isSpotlight == isSpotlight { return }
                state.cameraSpotlightEvents.append(RecordedCameraSpotlightEvent(time: 0, isSpotlight: isSpotlight))
                return
            }
            if state.cameraSpotlightEvents.last?.isSpotlight == isSpotlight { return }
            state.cameraSpotlightEvents.append(RecordedCameraSpotlightEvent(time: time, isSpotlight: isSpotlight))
        }
    }

    /// 停止采集并封装完整的 `RecordingTelemetry`。
    public func finish(
        duration: TimeInterval,
        frameWidth: Int,
        frameHeight: Int,
        frameRate: Int,
        scaleFactor: Double,
        cursorHiddenInSourceVideo: Bool,
        hasSystemAudio: Bool,
        hasMicrophone: Bool
    ) -> RecordingTelemetry {
        stopMonitors()
        let (samples, clicks, keystrokes, spotlights) = stateLock.withLock { state in
            let s = state.cursorSamples
            let c = state.clicks
            let k = state.keystrokes
            let sp = state.cameraSpotlightEvents
            state.cursorSamples.removeAll()
            state.clicks.removeAll()
            state.keystrokes.removeAll()
            state.cameraSpotlightEvents.removeAll()
            return (s, c, k, sp)
        }
        return RecordingTelemetry(
            duration: duration,
            frameWidth: frameWidth,
            frameHeight: frameHeight,
            frameRate: frameRate,
            scaleFactor: scaleFactor,
            cursorHiddenInSourceVideo: cursorHiddenInSourceVideo,
            hasSystemAudio: hasSystemAudio,
            hasMicrophone: hasMicrophone,
            cursorSamples: samples,
            clicks: clicks,
            keystrokes: keystrokes,
            cameraSpotlightEvents: spotlights
        )
    }

    /// 手动注入采样点（供单元测试验证时间轴对齐与坐标转换）。
    public func injectCursorSampleForTesting(_ sample: RecordedCursorSample) {
        stateLock.withLock { $0.cursorSamples.append(sample) }
    }

    // MARK: - 内部采样逻辑

    private func stopMonitors() {
        let wasRunning = stateLock.withLock { state -> Bool in
            guard state.isRunning else { return false }
            state.isRunning = false
            return true
        }
        guard wasRunning else { return }

        sampleQueue.async { [monitors = self.monitors] in
            if let timer = monitors.timer {
                if monitors.isTimerSuspended {
                    monitors.isTimerSuspended = false
                    timer.resume()
                }
                timer.cancel()
                monitors.timer = nil
            }
        }

        let removeTokens: @Sendable () -> Void = { [monitors = self.monitors] in
            if let kindTimer = monitors.cursorKindTimer {
                if monitors.isCursorKindTimerSuspended {
                    monitors.isCursorKindTimerSuspended = false
                    kindTimer.resume()
                }
                kindTimer.cancel()
                monitors.cursorKindTimer = nil
            }
            if let token = monitors.globalClickToken {
                NSEvent.removeMonitor(token)
                monitors.globalClickToken = nil
            }
            if let token = monitors.localClickToken {
                NSEvent.removeMonitor(token)
                monitors.localClickToken = nil
            }
            if let token = monitors.globalKeyToken {
                NSEvent.removeMonitor(token)
                monitors.globalKeyToken = nil
            }
            if let token = monitors.localKeyToken {
                NSEvent.removeMonitor(token)
                monitors.localKeyToken = nil
            }
        }

        if Thread.isMainThread {
            removeTokens()
        } else {
            DispatchQueue.main.async(execute: removeTokens)
        }
    }

    /// 计算当前时刻在影片有效时间轴上的相对秒数；未到首帧或暂停中返回 nil。
    private func activeTimelineSeconds(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        stateLock.withLock { state in
            guard state.isRunning, !state.isPaused, let first = state.firstFrameUptime else {
                return nil
            }
            return max(0, uptime - first - state.accumulatedPause)
        }
    }

    private func sampleCursorTick() {
        guard let time = activeTimelineSeconds() else { return }
        guard let globalTopLeft = Self.currentCursorGlobalTopLeft() else { return }
        let rect = captureRectProvider()
        guard rect.width > 1, rect.height > 1 else { return }

        let norm = Self.normalize(globalPoint: globalTopLeft, in: rect)
        let isPressed = NSEvent.pressedMouseButtons != 0
        let kind = stateLock.withLock { $0.currentCursorKind }
        let sample = RecordedCursorSample(
            time: time,
            position: norm,
            isPressed: isPressed,
            kind: kind
        )

        stateLock.withLock { state in
            // 轻度去重：仅当坐标、按键与光标形态均未变化时才降频，避免静止悬停切换小手/文本光标产生延迟
            if let last = state.cursorSamples.last,
               last.isPressed == sample.isPressed,
               last.kind == sample.kind,
               last.position.distance(to: sample.position) < 0.0004,
               sample.time - last.time < 0.12 {
                return
            }
            state.cursorSamples.append(sample)
        }
    }

    private func recordClick(buttonNumber: Int) {
        guard let time = activeTimelineSeconds() else { return }
        guard let globalTopLeft = Self.currentCursorGlobalTopLeft() else { return }
        let rect = captureRectProvider()
        guard rect.width > 1, rect.height > 1 else { return }

        // 只记录落在捕获画面内（含极小边缘容差）的点击，避免点外部控制条或副屏触发误缩放
        let rawX = (globalTopLeft.x - rect.minX) / rect.width
        let rawY = (globalTopLeft.y - rect.minY) / rect.height
        guard rawX >= -0.02, rawX <= 1.02, rawY >= -0.02, rawY <= 1.02 else { return }

        let norm = NormalizedPoint(x: rawX, y: rawY).clamped
        let kind = stateLock.withLock { $0.currentCursorKind }
        let event = RecordedClickEvent(time: time, position: norm, buttonNumber: buttonNumber)
        let cursorSnap = RecordedCursorSample(time: time, position: norm, isPressed: true, kind: kind)
        stateLock.withLock { state in
            state.clicks.append(event)
            state.cursorSamples.append(cursorSnap)
        }
    }

    private func recordKeyEvent(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        guard let time = activeTimelineSeconds() else { return }
        // 严格复用隐私守卫：密码框（IsSecureEventInputEnabled）与密码管理器一律丢弃
        guard keystrokeGuard.suppressionReason() == nil else { return }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 默认在采集源头即过滤日常打字单字母与中文拼音敲击，仅保留高语义快捷键组合与 Esc / F1–F20，
        // 既避免字幕满屏刷乱，也避免将聊天/代码正文记录进工程 sidecar。
        guard KeystrokeFormatter.isNotableShortcutOrFunctionKey(keyCode: event.keyCode, modifiers: modifiers) else {
            return
        }
        let text = KeystrokeFormatter.displayText(
            keyCode: event.keyCode,
            modifiers: modifiers,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        )
        guard !text.isEmpty else { return }
        let isShortcut = KeystrokeFormatter.isShortcutCombo(modifiers: modifiers)
            || (modifiers.contains(.shift) && text.hasPrefix("⇧ "))
        stateLock.withLock { state in
            // 0.35s 短窗内非组合键同键连击合并为 `键 ×N`，避免连按退格/方向键在演播室里刷出三行重复字幕
            if !isShortcut,
               var last = state.keystrokes.last,
               !last.isShortcutCombo,
               time >= last.time,
               time - last.time <= 0.35 {
                let parsed = KeystrokeOverlayMonitor.parseKeycapTokens(from: last.displayText)
                let baseText = parsed.keys.joined(separator: " ")
                if baseText == text {
                    let prevCount = parsed.repeatBadge
                        .flatMap { Int($0.dropFirst()) } ?? 1
                    last = RecordedKeystrokeEvent(
                        time: time,
                        displayText: "\(text) ×\(prevCount + 1)",
                        isShortcutCombo: false
                    )
                    state.keystrokes[state.keystrokes.count - 1] = last
                    return
                }
            }
            state.keystrokes.append(RecordedKeystrokeEvent(time: time, displayText: text, isShortcutCombo: isShortcut))
        }
    }

    /// 读取当前全局鼠标位置（左上原点 CoreGraphics 显示坐标系）。
    static func currentCursorGlobalTopLeft() -> CGPoint? {
        if let cgEvent = CGEvent(source: nil) {
            return cgEvent.location
        }
        let appKit = NSEvent.mouseLocation
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: appKit.x, y: mainBounds.height - appKit.y)
    }

    /// 将全局左上原点屏幕坐标归一化到捕获矩形 `[0, 1] × [0, 1]`。
    static func normalize(globalPoint: CGPoint, in captureRect: CGRect) -> NormalizedPoint {
        NormalizedPoint(
            x: (globalPoint.x - captureRect.minX) / max(1, captureRect.width),
            y: (globalPoint.y - captureRect.minY) / max(1, captureRect.height)
        ).clamped
    }
}

/// 轻量系统光标形态指纹识别器（主线程独占，零私有 API：引用/图像身份缓存 + 图像签名 + 热区几何双重识别）。
@MainActor
private enum SystemCursorKindProbe {
    private static let iBeamSignature: Data? = signature(for: .iBeam)
    private static let pointingHandSignature: Data? = signature(for: .pointingHand)
    private static let openHandSignature: Data? = signature(for: .openHand)
    private static let closedHandSignature: Data? = signature(for: .closedHand)
    private static let crosshairSignature: Data? = signature(for: .crosshair)
    private static let arrowSignature: Data? = signature(for: .arrow)

    private static weak var lastCursorRef: NSCursor?
    private static weak var lastImageRef: NSImage?
    private static var lastHotSpot: CGPoint = .zero
    private static var lastSize: CGSize = .zero
    private static var lastResolvedKind: CursorIconKind = .arrow

    static func currentKind() -> CursorIconKind {
        guard let current = NSCursor.currentSystem else { return .arrow }
        if current === lastCursorRef {
            return lastResolvedKind
        }
        // 标准系统光标引用快路径（0 TIFF 编码）
        if current === NSCursor.arrow {
            return cache(current, kind: .arrow)
        }
        if current === NSCursor.iBeam {
            return cache(current, kind: .iBeam)
        }
        if current === NSCursor.pointingHand || current === NSCursor.openHand || current === NSCursor.closedHand {
            return cache(current, kind: .pointingHand)
        }
        if current === NSCursor.crosshair {
            return cache(current, kind: .crosshair)
        }
        let img = current.image
        if img === lastImageRef && current.hotSpot == lastHotSpot && img.size == lastSize {
            lastCursorRef = current
            return lastResolvedKind
        }
        if let sig = signature(for: current) {
            if sig == arrowSignature { return cache(current, kind: .arrow) }
            if sig == iBeamSignature { return cache(current, kind: .iBeam) }
            if sig == pointingHandSignature || sig == openHandSignature || sig == closedHandSignature {
                return cache(current, kind: .pointingHand)
            }
            if sig == crosshairSignature { return cache(current, kind: .crosshair) }
        }
        return cache(current, kind: inferKindFromGeometry(size: img.size, hotSpot: current.hotSpot))
    }

    private static func cache(_ cursor: NSCursor, kind: CursorIconKind) -> CursorIconKind {
        lastCursorRef = cursor
        lastImageRef = cursor.image
        lastHotSpot = cursor.hotSpot
        lastSize = cursor.image.size
        lastResolvedKind = kind
        return kind
    }

    /// 通用热区几何特征推断（覆盖浏览器及常见桌面应用自定义小手、缩放指针及高分屏变体）。
    static func inferKindFromGeometry(size: CGSize, hotSpot: CGPoint) -> CursorIconKind {
        guard size.width > 4, size.height > 4 else { return .arrow }
        let rx = hotSpot.x / size.width
        let ry = hotSpot.y / size.height
        let aspect = size.width / size.height

        // 1. 居中热区：细长纵条为文本输入 I-Beam，近正方形为十字准星
        if abs(rx - 0.5) < 0.14 && abs(ry - 0.5) < 0.14 {
            return aspect < 0.72 ? .iBeam : .crosshair
        }
        // 2. 顶部偏中热区（食指指尖特征：macOS / Chromium / WebKit 小手热点普遍在 x∈[0.24,0.56], y∈[0.0,0.28]）
        if rx >= 0.24 && rx <= 0.56 && ry >= 0.0 && ry <= 0.28 && aspect >= 0.65 && aspect <= 1.38 {
            return .pointingHand
        }
        return .arrow
    }

    private static func signature(for cursor: NSCursor) -> Data? {
        cursor.image.tiffRepresentation
    }
}
