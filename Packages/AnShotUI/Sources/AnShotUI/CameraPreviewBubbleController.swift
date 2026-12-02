//
//  CameraPreviewBubbleController.swift
//  AnShotUI
//
//  实时悬浮摄像头自拍预览气泡：
//    - 在准备面板打开摄像头图标瞬间即刻弹出，让你实时看到自己构图与表情；
//    - 整个录制过程持续悬浮并共享同一 `AVCaptureSession`（零黑屏闪断、零硬件抢占冲突）；
//    - 支持鼠标拖拽、悬停滚轮无级缩放、圆形/圆角矩形切换、小/中/大 3 档切换；
//    - 录制期间支持光标靠近自动缩小微淡并鼠标穿透避让（按住 ⌥ 可正常交互拖拽）；
//    - 支持一键/双击/快捷键 ⌃⌥C 丝滑放大居中「主讲模式」，再按一次缩回角落，并实时同步演播室遥测时间轴；
//    - 演播室模式下可将其 `windowID` 排除在主屏画面外，并把用户摆放的角落/形状/尺寸直接带入演播室初始样式；
//    - 关闭或录制结束立即停掉摄像头会话与监听，熄灭绿灯、零窗口零定时器残留。
//

import AnShotCapture
import AnShotCore
import AppKit
import AVFoundation
import Foundation

@MainActor
public final class CameraPreviewBubbleController: NSObject {

    /// 用户点击气泡上的关闭按钮时回调（通知准备面板同步取消勾选摄像头）。
    public var onUserClosed: (() -> Void)?
    /// 主讲居中放大模式切换回调（用于同步录制控制条高亮与写入演播室遥测时间轴）。
    public var onSpotlightChanged: ((Bool) -> Void)?

    /// 共享摄像头会话（同时驱动实时预览与旁路 MP4 录盘）。
    public let capturer = CameraCapturer()

    private var panel: NSPanel?
    private var bubbleView: CameraBubbleContentView?
    private var isStarting = false
    private var activeTask: Task<Void, Never>?

    public private(set) var shape: CameraBubbleShape = .circle
    public private(set) var sizeTierIndex: Int = 1 // 0 = 小(142), 1 = 中(194), 2 = 大(248)
    public private(set) var isMirrored: Bool = true
    /// 当前是否处于居中大镜头「主讲模式」。
    public private(set) var isSpotlightActive: Bool = false
    /// 当前是否正处于光标靠近自动避让缩小态。
    public private(set) var isCursorDodging: Bool = false
    /// 录制期间光标靠近气泡时是否自动缩小并鼠标穿透避让（按住 ⌥ 可临时抑制避让以拖拽气泡）。
    public var autoAvoidsCursorDuringRecording: Bool = true

    /// 滚轮无级缩放时的自定义高度；为 `nil` 时按 `sizeTierIndex` 档位高度计算。
    private var customHeight: CGFloat?
    private var preferredCorner: CameraBubbleCorner = .bottomRight
    private let preferencesStore: RecordingPreferencesStore?
    private var windowMoveObserver: NSObjectProtocol?
    private var isRecordingActive: Bool = false
    private var recordingReferenceRect: CGRect?
    /// 进入主讲模式或光标避让前保存的正常角落 Frame（AppKit 屏幕坐标）。
    private var nominalCornerFrame: CGRect?
    private var proximityTimer: Timer?
    private var globalSpotlightKeyMonitor: Any?
    private var localSpotlightKeyMonitor: Any?

    /// 创建实时摄像头气泡控制器。
    ///
    /// - Parameter persistsPreferences: 为 `true` 时读取并持续记住用户偏好的气泡形状、尺寸、镜像与停靠角落；
    ///   默认 `false` 以确保单元测试始终从干净默认态起步。
    public convenience init(persistsPreferences: Bool) {
        self.init(preferences: persistsPreferences ? .shared : nil)
    }

    init(preferences: RecordingPreferencesStore? = nil) {
        self.preferencesStore = preferences
        super.init()
        if let prefs = preferences {
            self.shape = prefs.cameraBubbleShape
            self.sizeTierIndex = prefs.cameraBubbleSizeTier
            self.customHeight = prefs.cameraBubbleCustomHeight.map { CGFloat($0) }
            self.preferredCorner = prefs.cameraBubbleCorner
            self.isMirrored = prefs.cameraBubbleMirrored
        }
    }

    private func savePreferencesIfNeeded() {
        guard let prefs = preferencesStore else { return }
        prefs.cameraBubbleShape = shape
        prefs.cameraBubbleSizeTier = sizeTierIndex
        prefs.cameraBubbleCustomHeight = customHeight.map { Double($0) }
        prefs.cameraBubbleCorner = preferredCorner
        prefs.cameraBubbleMirrored = isMirrored
    }

    /// 是否将气泡窗口从屏幕录制采集流中排除。
    ///
    /// - 演播室模式：设为 `true`（`sharingType = .none`），保证即便气泡在开录后异步延迟弹出
    ///   也不会被 ScreenCaptureKit 拍进主屏 MP4 产生重影；演播室导出时再合成无损可调气泡。
    /// - 快速 MP4 模式：保持 `false`（`sharingType = .readOnly`），让实时自拍气泡直接所见即所得录进视频。
    public var excludedFromScreenCapture: Bool = false {
        didSet {
            panel?.sharingType = excludedFromScreenCapture ? .none : .readOnly
        }
    }

    private static let sizeTiers: [CGFloat] = [142, 194, 248]
    private static let sizeRatios: [Double] = [0.16, 0.22, 0.28]
    private static let minCustomHeight: CGFloat = 112
    private static let maxCustomHeight: CGFloat = 320

    /// 气泡当前是否正在显示。
    public var isVisible: Bool {
        panel?.isVisible == true
    }

    /// 气泡窗口号（供演播室模式加入 `excludedWindowIDs` 防止与后期无损气泡重叠）。
    public var windowID: CGWindowID? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    /// 推导出当前气泡在所属屏幕上的演播室初始样式（让演播室打开后气泡恰好位于你刚才摆放的位置与样式）。
    public var currentStudioOverlayStyle: StudioCameraOverlayStyle {
        let refFrame = (isSpotlightActive || isCursorDodging) ? (nominalCornerFrame ?? panel?.frame) : panel?.frame
        var corner: CameraBubbleCorner = .bottomRight
        if let frame = refFrame,
           let screen = RecordingControlBar.screen(overlapping: frame) ?? NSScreen.screens.first {
            let isLeft = frame.midX < screen.frame.midX
            let isTop = frame.midY > screen.frame.midY
            switch (isLeft, isTop) {
            case (true, true):   corner = .topLeft
            case (false, true):  corner = .topRight
            case (true, false):  corner = .bottomLeft
            case (false, false): corner = .bottomRight
            }
        }
        let ratio: Double
        if let customHeight {
            let screenH = Double(
                (refFrame.flatMap(RecordingControlBar.screen(overlapping:)) ?? NSScreen.screens.first)?.frame.height ?? 900
            )
            ratio = min(0.34, max(0.12, Double(customHeight) / max(480, screenH)))
        } else {
            ratio = Self.sizeRatios[min(max(0, sizeTierIndex), Self.sizeRatios.count - 1)]
        }
        return StudioCameraOverlayStyle(
            isEnabled: true,
            corner: corner,
            shape: shape,
            sizeRatio: ratio,
            isMirrored: isMirrored,
            shrinksDuringZoom: true,
            avoidsCursorProximity: autoAvoidsCursorDuringRecording
        )
    }

    /// 弹出并开启实时摄像头预览气泡。
    ///
    /// - Parameter referenceRect: 录制区域（AppKit 屏幕坐标），气泡默认停靠在其右下内角。
    public func show(near referenceRect: CGRect? = nil) {
        if let panel, panel.isVisible {
            panel.orderFrontRegardless()
            return
        }
        guard !isStarting else { return }
        isStarting = true

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isStarting = false }

            var status = CameraPermission.status
            if status == .notDetermined {
                _ = await CameraPermission.request()
                status = CameraPermission.status
            }
            guard !Task.isCancelled else { return }
            guard status.allowsCapture else {
                ToastPresenter.show("未获得摄像头权限，请在「系统设置 › 隐私与安全性 › 摄像头」开启", tone: .warning, category: .recordingAndStudio)
                self.onUserClosed?()
                return
            }

            do {
                try await self.capturer.startPreview()
                guard !Task.isCancelled else {
                    await self.capturer.stopPreviewSession()
                    return
                }
                self.presentBubbleWindow(near: referenceRect)
            } catch {
                ToastPresenter.show("无法开启摄像头预览：\(error.localizedDescription)", tone: .error, category: .recordingAndStudio)
                self.onUserClosed?()
            }
        }
    }

    /// 更新气泡样式（圆形 / 圆角矩形）并保持视觉中心不变。
    public func toggleShape() {
        shape = (shape == .circle) ? .roundedRect : .circle
        savePreferencesIfNeeded()
        if isSpotlightActive {
            applySpotlightGeometry(animated: !AnShotMotion.prefersReducedMotion)
        } else {
            applyGeometryKeepingCenter()
        }
    }

    /// 循环切换小 / 中 / 大尺寸并保持视觉中心不变。
    public func cycleSize() {
        customHeight = nil
        sizeTierIndex = (sizeTierIndex + 1) % Self.sizeTiers.count
        savePreferencesIfNeeded()
        if isSpotlightActive {
            setSpotlight(false)
        } else {
            applyGeometryKeepingCenter()
        }
    }

    /// 通过滚轮无级微调气泡高度（准备态悬停滚轮或录制期按住 ⌥ 滚轮）。
    public func adjustSizeByScrollDelta(_ deltaY: CGFloat) {
        guard abs(deltaY) > 0.01 else { return }
        if isSpotlightActive {
            // 主讲模式下向下大幅滚动可快捷缩回角落
            if deltaY < -8 {
                setSpotlight(false)
            }
            return
        }
        let baseH = customHeight ?? Self.sizeTiers[min(max(0, sizeTierIndex), Self.sizeTiers.count - 1)]
        let nextH = min(Self.maxCustomHeight, max(Self.minCustomHeight, baseH + deltaY * 2.4))
        guard abs(nextH - baseH) >= 0.5 else { return }
        customHeight = nextH
        savePreferencesIfNeeded()
        applyGeometryKeepingCenter(animated: false)
    }

    /// 切换「主讲聚焦」模式（平滑放大飞移至屏幕/录制区域中央，再按一次丝滑缩回原角落）。
    public func toggleSpotlight(in referenceRect: CGRect? = nil) {
        setSpotlight(!isSpotlightActive, in: referenceRect)
    }

    /// 显式开启或关闭「主讲聚焦」居中大镜头模式。
    public func setSpotlight(_ active: Bool, in referenceRect: CGRect? = nil) {
        guard isSpotlightActive != active else { return }
        if let referenceRect {
            recordingReferenceRect = referenceRect
        }
        if active {
            // 先退出避让缩小态并记录当前正常角落 Frame，确保退回时精准归位
            if isCursorDodging {
                restoreFromCursorDodge(animated: false)
            }
            if let frame = panel?.frame {
                nominalCornerFrame = frame
            }
            isSpotlightActive = true
            panel?.ignoresMouseEvents = false
            panel?.alphaValue = 1.0
            applySpotlightGeometry(animated: !AnShotMotion.prefersReducedMotion)
        } else {
            isSpotlightActive = false
            if let panel, let restored = nominalCornerFrame {
                let targetSize = bubbleSize()
                let anchored = anchoredCornerFrame(from: restored, newSize: targetSize)
                nominalCornerFrame = anchored
                animatePanel(panel, toFrame: anchored, alpha: 1.0, duration: 0.28)
            }
        }
        bubbleView?.updateSpotlightState(isSpotlightActive)
        onSpotlightChanged?(isSpotlightActive)
    }

    /// 切换是否处于「正式录制进行中」：
    /// - 进入录制时启用 30Hz 光标靠近自动缩小穿透避让 + 全局主讲快捷键 `⌃⌥C`；
    /// - 退出录制时立即停掉定时器与热键监听，并恢复气泡正常态。
    public func setRecordingModeActive(_ active: Bool, referenceRect: CGRect? = nil) {
        isRecordingActive = active
        if let referenceRect {
            recordingReferenceRect = referenceRect
        }
        if active {
            if let frame = panel?.frame, !isSpotlightActive, !isCursorDodging {
                nominalCornerFrame = frame
            }
            startProximityMonitoring()
            installSpotlightHotKeyMonitor()
        } else {
            stopProximityMonitoring()
            removeSpotlightHotKeyMonitor()
            if isCursorDodging {
                restoreFromCursorDodge(animated: false)
            }
        }
    }

    /// 关闭气泡并彻底停止摄像头会话（熄灭绿灯）。
    public func dismissAndStopCamera() {
        activeTask?.cancel()
        activeTask = nil
        isStarting = false
        isRecordingActive = false
        isSpotlightActive = false
        isCursorDodging = false
        nominalCornerFrame = nil
        stopProximityMonitoring()
        removeSpotlightHotKeyMonitor()
        if let obs = windowMoveObserver {
            NotificationCenter.default.removeObserver(obs)
            windowMoveObserver = nil
        }

        if let panel {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panel = nil
        bubbleView = nil

        let cap = capturer
        Task {
            await cap.stopPreviewSession()
        }
    }

    /// 仅隐藏销毁浮窗但不停止 `capturer`（在收尾已由录制器停掉会话时调用）。
    public func dismissWindowOnly() {
        activeTask?.cancel()
        activeTask = nil
        isStarting = false
        isRecordingActive = false
        isSpotlightActive = false
        isCursorDodging = false
        nominalCornerFrame = nil
        stopProximityMonitoring()
        removeSpotlightHotKeyMonitor()
        if let obs = windowMoveObserver {
            NotificationCenter.default.removeObserver(obs)
            windowMoveObserver = nil
        }
        if let panel {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panel = nil
        bubbleView = nil
    }

    // MARK: - 内部构建

    private func bubbleSize() -> CGSize {
        let h = customHeight ?? Self.sizeTiers[min(max(0, sizeTierIndex), Self.sizeTiers.count - 1)]
        let w = (shape == .circle) ? h : (h * (4.0 / 3.0)).rounded()
        return CGSize(width: w, height: h)
    }

    private func presentBubbleWindow(near referenceRect: CGRect?) {
        if let referenceRect {
            recordingReferenceRect = referenceRect
        }
        let size = bubbleSize()
        let win = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.isFloatingPanel = true
        win.becomesKeyOnlyIfNeeded = true
        win.hidesOnDeactivate = false
        // 高于截图覆盖层与录制范围框，让准备阶段与录制期间始终清晰可见
        win.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.isMovable = true
        win.isMovableByWindowBackground = true
        win.sharingType = excludedFromScreenCapture ? .none : .readOnly

        let previewLayer = capturer.makePreviewLayer()
        let content = CameraBubbleContentView(
            frame: NSRect(origin: .zero, size: size),
            previewLayer: previewLayer,
            shape: shape,
            isMirrored: isMirrored
        )
        content.onToggleShape = { [weak self] in self?.toggleShape() }
        content.onCycleSize = { [weak self] in self?.cycleSize() }
        content.onToggleSpotlight = { [weak self] in self?.toggleSpotlight() }
        content.onScrollResize = { [weak self] deltaY in self?.adjustSizeByScrollDelta(deltaY) }
        content.onClose = { [weak self] in
            self?.dismissAndStopCamera()
            self?.onUserClosed?()
        }

        win.contentView = content
        self.panel = win
        self.bubbleView = content

        // 默认停靠在参考区域或当前屏幕上次记住的偏好角落（默认右下角）
        let screen = referenceRect.flatMap(RecordingControlBar.screen(overlapping:))
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.screens.first
        let host = referenceRect ?? screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let margin: CGFloat = 28
        var origin: CGPoint
        switch preferredCorner {
        case .topLeft:
            origin = CGPoint(x: host.minX + margin, y: host.maxY - size.height - margin)
        case .topRight:
            origin = CGPoint(x: host.maxX - size.width - margin, y: host.maxY - size.height - margin)
        case .bottomLeft:
            origin = CGPoint(x: host.minX + margin, y: host.minY + margin)
        case .bottomRight:
            origin = CGPoint(x: host.maxX - size.width - margin, y: host.minY + margin)
        }
        if let visible = screen?.visibleFrame {
            origin.x = min(max(visible.minX + 12, origin.x), visible.maxX - size.width - 12)
            origin.y = min(max(visible.minY + 12, origin.y), visible.maxY - size.height - 12)
        }
        win.setFrameOrigin(origin)
        nominalCornerFrame = win.frame
        if let old = windowMoveObserver {
            NotificationCenter.default.removeObserver(old)
        }
        windowMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isSpotlightActive, !self.isCursorDodging, let frame = self.panel?.frame else { return }
                self.nominalCornerFrame = frame
                if let scr = RecordingControlBar.screen(overlapping: frame) ?? NSScreen.screens.first {
                    let isLeft = frame.midX < scr.frame.midX
                    let isTop = frame.midY > scr.frame.midY
                    let corner: CameraBubbleCorner = switch (isLeft, isTop) {
                    case (true, true):   .topLeft
                    case (false, true):  .topRight
                    case (true, false):  .bottomLeft
                    case (false, false): .bottomRight
                    }
                    if self.preferredCorner != corner {
                        self.preferredCorner = corner
                        self.savePreferencesIfNeeded()
                    }
                }
            }
        }
        win.orderFrontRegardless()
        AnShotMotion.animatePanelPresent(win, offsetY: 8)
        if isRecordingActive {
            startProximityMonitoring()
            installSpotlightHotKeyMonitor()
        }
    }

    private func applyGeometryKeepingCenter(animated: Bool = true) {
        guard let panel, let bubbleView else { return }
        let oldCenter = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let nextSize = bubbleSize()
        let nextFrame = NSRect(
            x: (oldCenter.x - nextSize.width * 0.5).rounded(),
            y: (oldCenter.y - nextSize.height * 0.5).rounded(),
            width: nextSize.width,
            height: nextSize.height
        )
        panel.setFrame(nextFrame, display: true, animate: animated && !AnShotMotion.prefersReducedMotion)
        if !isSpotlightActive && !isCursorDodging {
            nominalCornerFrame = nextFrame
        }
        bubbleView.updateStyle(shape: shape, isMirrored: isMirrored)
        panel.invalidateShadow()
    }

    private func applySpotlightGeometry(animated: Bool) {
        guard let panel, let bubbleView else { return }
        let host = resolvedSpotlightHostRect()
        let shortSide = min(host.width, host.height)
        var spotH = min(400, max(240, (shortSide * 0.50).rounded()))
        var spotW = (shape == .circle) ? spotH : (spotH * (4.0 / 3.0)).rounded()
        let maxW = host.width * 0.72
        if spotW > maxW {
            let k = maxW / max(1, spotW)
            spotW = (spotW * k).rounded()
            spotH = (spotH * k).rounded()
        }
        let target = CGRect(
            x: (host.midX - spotW * 0.5).rounded(),
            y: (host.midY - spotH * 0.5).rounded(),
            width: spotW,
            height: spotH
        )
        bubbleView.updateStyle(shape: shape, isMirrored: isMirrored)
        animatePanel(panel, toFrame: target, alpha: 1.0, duration: animated ? 0.30 : 0)
    }

    private func resolvedSpotlightHostRect() -> CGRect {
        if let ref = recordingReferenceRect, ref.width > 120, ref.height > 120 {
            return ref
        }
        let baseFrame = nominalCornerFrame ?? panel?.frame
        let screen = baseFrame.flatMap(RecordingControlBar.screen(overlapping:))
            ?? NSScreen.screens.first
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    /// 朝气泡所属象限角落锚点缩放，避免向中心傻缩导致离屏幕角落越缩越远。
    private func anchoredCornerFrame(from base: CGRect, newSize: CGSize) -> CGRect {
        let screen = RecordingControlBar.screen(overlapping: base) ?? NSScreen.screens.first
        let isLeft = screen.map { base.midX < $0.frame.midX } ?? false
        let isTop = screen.map { base.midY > $0.frame.midY } ?? false
        let x = isLeft ? base.minX : (base.maxX - newSize.width)
        let y = isTop ? (base.maxY - newSize.height) : base.minY
        return CGRect(x: x.rounded(), y: y.rounded(), width: newSize.width.rounded(), height: newSize.height.rounded())
    }

    private func animatePanel(_ panel: NSPanel, toFrame target: CGRect, alpha: CGFloat, duration: TimeInterval) {
        if duration > 0.01 && !AnShotMotion.prefersReducedMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
                panel.animator().alphaValue = alpha
            } completionHandler: {
                MainActor.assumeIsolated {
                    panel.invalidateShadow()
                }
            }
        } else {
            panel.setFrame(target, display: true, animate: false)
            panel.alphaValue = alpha
            panel.invalidateShadow()
        }
    }

    // MARK: - 录制期光标靠近自动避让缩小 & 全局 ⌃⌥C 主讲热键

    private func startProximityMonitoring() {
        stopProximityMonitoring()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateCursorProximityTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        proximityTimer = timer
    }

    private func stopProximityMonitoring() {
        proximityTimer?.invalidate()
        proximityTimer = nil
    }

    /// 按当前全局鼠标位置判定是否应自动缩小避让（带滞回区间防止边缘抖动）。
    func evaluateCursorProximityTick(mouseLocation: CGPoint? = nil, optionHeld: Bool? = nil) {
        guard isRecordingActive, autoAvoidsCursorDuringRecording, !isSpotlightActive, let panel else {
            if isCursorDodging {
                restoreFromCursorDodge(animated: true)
            }
            return
        }
        // 正常态下持续跟踪用户手动拖拽后的最新角落坐标
        if !isCursorDodging {
            nominalCornerFrame = panel.frame
        }
        guard let base = nominalCornerFrame else { return }

        let isOptionDown = optionHeld ?? NSEvent.modifierFlags.contains(.option)
        // 按住 ⌥ Option 键时临时取消避让，方便用户伸手拖拽气泡或滚轮微调
        if isOptionDown {
            if isCursorDodging {
                restoreFromCursorDodge(animated: true)
            }
            return
        }

        let pt = mouseLocation ?? NSEvent.mouseLocation
        // 滞回安全圈：进入外扩 26pt 时缩小避让，离开外扩 42pt 才弹回，彻底杜绝边缘高频抖动
        let enterZone = base.insetBy(dx: -26, dy: -26)
        let exitZone = base.insetBy(dx: -42, dy: -42)
        if !isCursorDodging && enterZone.contains(pt) {
            isCursorDodging = true
            let shrunkSize = CGSize(width: base.width * 0.58, height: base.height * 0.58)
            let target = anchoredCornerFrame(from: base, newSize: shrunkSize)
            panel.ignoresMouseEvents = true
            bubbleView?.setHoverBarSuppressed(true)
            animatePanel(panel, toFrame: target, alpha: 0.52, duration: 0.20)
        } else if isCursorDodging && !exitZone.contains(pt) {
            restoreFromCursorDodge(animated: true)
        }
    }

    private func restoreFromCursorDodge(animated: Bool) {
        guard isCursorDodging else { return }
        isCursorDodging = false
        guard let panel, let base = nominalCornerFrame else { return }
        panel.ignoresMouseEvents = false
        bubbleView?.setHoverBarSuppressed(false)
        animatePanel(panel, toFrame: base, alpha: 1.0, duration: animated ? 0.22 : 0)
    }

    private func installSpotlightHotKeyMonitor() {
        removeSpotlightHotKeyMonitor()
        let handler: @Sendable (NSEvent) -> Bool = { [weak self] event in
            guard !event.isARepeat else { return false }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // ⌃⌥C（keyCode 8 = C）一键切换摄像头主讲居中放大 / 缩回角落
            guard mods == [.control, .option], event.keyCode == 8 else { return false }
            Task { @MainActor [weak self] in
                self?.toggleSpotlight()
            }
            return true
        }
        globalSpotlightKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            _ = handler(event)
        }
        localSpotlightKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handler(event) ? nil : event
        }
    }

    private func removeSpotlightHotKeyMonitor() {
        if let token = globalSpotlightKeyMonitor {
            NSEvent.removeMonitor(token)
            globalSpotlightKeyMonitor = nil
        }
        if let token = localSpotlightKeyMonitor {
            NSEvent.removeMonitor(token)
            localSpotlightKeyMonitor = nil
        }
    }
}

// MARK: - 摄像头气泡内容视图（支持拖拽 + 滚轮无级缩放 + 双击主讲放大 + 悬停微控条）

@MainActor
private final class CameraBubbleContentView: NSView {

    var onToggleShape: (() -> Void)?
    var onCycleSize: (() -> Void)?
    var onToggleSpotlight: (() -> Void)?
    var onScrollResize: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?

    private let videoHostLayer = CALayer()
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let borderLayer = CAShapeLayer()
    private let hoverBar = NSView()
    private var spotlightButton: NSButton?

    private var shape: CameraBubbleShape
    private var isMirrored: Bool
    private var suppressHoverBar: Bool = false

    init(
        frame: NSRect,
        previewLayer: AVCaptureVideoPreviewLayer,
        shape: CameraBubbleShape,
        isMirrored: Bool
    ) {
        self.previewLayer = previewLayer
        self.shape = shape
        self.isMirrored = isMirrored
        super.init(frame: frame)
        wantsLayer = true
        setupLayers()
        setupHoverControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateStyle(shape: CameraBubbleShape, isMirrored: Bool) {
        self.shape = shape
        self.isMirrored = isMirrored
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func updateSpotlightState(_ active: Bool) {
        guard let btn = spotlightButton else { return }
        let sym = active ? "arrow.down.right.and.arrow.up.left" : "viewfinder"
        let tip = active ? "缩回角落气泡（⌃⌥C 或双击）" : "居中放大主讲模式（⌃⌥C 或双击）"
        btn.toolTip = tip
        if let img = NSImage(systemSymbolName: sym, accessibilityDescription: tip) {
            let color: NSColor = active ? .systemCyan : .white
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            btn.image = img.withSymbolConfiguration(cfg)
        }
    }

    func setHoverBarSuppressed(_ suppressed: Bool) {
        suppressHoverBar = suppressed
        if suppressed {
            hoverBar.alphaValue = 0
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onToggleSpotlight?()
            return
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? (event.scrollingDeltaY * 0.25) : (event.scrollingDeltaY * 3.0)
        onScrollResize?(delta)
    }

    private func setupLayers() {
        guard let root = layer else { return }
        root.masksToBounds = false

        videoHostLayer.masksToBounds = true
        videoHostLayer.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        root.addSublayer(videoHostLayer)

        previewLayer.videoGravity = .resizeAspectFill
        videoHostLayer.addSublayer(previewLayer)

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.86).cgColor
        borderLayer.lineWidth = 2.5
        root.addSublayer(borderLayer)
    }

    private func setupHoverControls() {
        hoverBar.wantsLayer = true
        hoverBar.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.78).cgColor
        hoverBar.layer?.cornerRadius = 11
        hoverBar.layer?.cornerCurve = .continuous
        hoverBar.alphaValue = 0
        hoverBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverBar)

        let shapeBtn = makeMicroIconButton(symbol: "square.on.circle", toolTip: "切换圆形 / 圆角矩形", action: #selector(shapeTapped))
        let sizeBtn = makeMicroIconButton(symbol: "arrow.up.left.and.arrow.down.right", toolTip: "切换尺寸（支持滚轮无级缩放）", action: #selector(sizeTapped))
        let spotBtn = makeMicroIconButton(symbol: "viewfinder", toolTip: "居中放大主讲模式（⌃⌥C 或双击）", action: #selector(spotlightTapped))
        let closeBtn = makeMicroIconButton(symbol: "xmark", toolTip: "关闭摄像头预览", action: #selector(closeTapped))
        self.spotlightButton = spotBtn

        let row = NSStackView(views: [shapeBtn, sizeBtn, spotBtn, closeBtn])
        row.orientation = .horizontal
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        hoverBar.addSubview(row)

        NSLayoutConstraint.activate([
            hoverBar.centerXAnchor.constraint(equalTo: centerXAnchor),
            hoverBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            hoverBar.heightAnchor.constraint(equalToConstant: 24),

            row.leadingAnchor.constraint(equalTo: hoverBar.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: hoverBar.trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: hoverBar.centerYAnchor)
        ])
    }

    private func makeMicroIconButton(symbol: String, toolTip: String, action: Selector) -> NSButton {
        let btn = FirstMouseIconButton()
        btn.isBordered = false
        btn.toolTip = toolTip
        btn.target = self
        btn.action = action
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            btn.image = img.withSymbolConfiguration(cfg)
        }
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 20),
            btn.heightAnchor.constraint(equalToConstant: 20)
        ])
        return btn
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let radius: CGFloat = (shape == .circle)
            ? min(bounds.width, bounds.height) * 0.5
            : min(bounds.width, bounds.height) * 0.18

        videoHostLayer.frame = bounds
        videoHostLayer.cornerRadius = radius
        videoHostLayer.cornerCurve = (shape == .circle) ? .circular : .continuous

        previewLayer.frame = videoHostLayer.bounds
        previewLayer.setAffineTransform(isMirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity)

        let strokeInset: CGFloat = 1.25
        let strokeRect = bounds.insetBy(dx: strokeInset, dy: strokeInset)
        if shape == .circle {
            borderLayer.path = CGPath(ellipseIn: strokeRect, transform: nil)
        } else {
            borderLayer.path = ContinuousCornerClip.continuousRoundedPath(
                in: strokeRect,
                cornerRadius: Double(max(0, radius - strokeInset))
            )
        }
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard !suppressHoverBar else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hoverBar.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hoverBar.animator().alphaValue = 0
        }
    }

    @objc private func shapeTapped() { onToggleShape?() }
    @objc private func sizeTapped() { onCycleSize?() }
    @objc private func spotlightTapped() { onToggleSpotlight?() }
    @objc private func closeTapped() { onClose?() }
}

private final class FirstMouseIconButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
