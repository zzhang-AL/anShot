//
//  RecordingControlBar.swift
//  AnShotUI
//
//  录制中的浮动控制条：状态指示、计时、暂停/继续、停止。
//
//  ── 为何是 NSPanel + .nonactivatingPanel ────────────────────
//
//  录制期间用户仍在操作别的应用，控制条绝不能抢走键盘焦点——
//  一旦抢焦点，用户的下一次按键就会落进控制条而不是他原本的应用。
//  `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded` 保证点击按钮不会激活本应用。
//
//  ── 为何自绘而不复用系统控件外观 ────────────────────────────
//
//  控制条浮在任意应用之上，系统的浅色/深色控件在浅底与深底上都会出现
//  对比度不足的问题（这与 M1 覆盖层遇到的是同一类问题），
//  故统一使用明确的深色半透明底 + 白字，在任何背景上都能看清。
//

import AnShotCore
import AppKit
import Foundation

@MainActor
public final class RecordingControlBar {

    /// 点击暂停/继续。
    public var onTogglePause: (() -> Void)?
    /// 点击停止。
    public var onStop: (() -> Void)?
    /// 点击取消并丢弃当前录制。
    public var onCancel: (() -> Void)?
    /// 点击开启/关闭边录边标注画布。
    public var onToggleLiveAnnotation: (() -> Void)?
    /// 点击切换摄像头「居中主讲放大 / 缩回角落」模式（仅开启摄像头时展示该按钮）。
    public var onToggleCameraSpotlight: (() -> Void)?

    private let panel: NSPanel
    private let statusDot = NSView()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let hintLabel = NSTextField(labelWithString: "")
    private let cameraSpotlightButton = RecordingGlassActionButton()
    private let annotateButton = RecordingGlassActionButton()
    private let pauseButton = RecordingGlassActionButton()
    private let stopButton = RecordingGlassActionButton()
    private let cancelButton = RecordingGlassActionButton()

    /// 当前状态与已录时长。`refreshHint` 依赖它们现算文案。
    private var state: RecordingState = .idle
    private var elapsed: TimeInterval = 0

    /// 本次会话的 GIF 时长上限。nil 表示非 GIF 输出（无上限、无导出进度）。
    private var gifLimit: TimeInterval?

    /// GIF 导出进度（0…1）。nil 表示尚未进入导出。
    private var exportProgress: Double?

    /// 准备倒计时剩余秒数（>0 时处于开拍前倒计时）。
    private var countdownRemaining: Int?

    /// 取消按钮的三种语义。
    private enum CancelMode: Equatable {
        /// 录制中：✕ 图标，首次点击进入二次确认，防误丢素材。
        case discard
        /// 二次确认态：「确认丢弃」。
        case confirmDiscard
        /// GIF 导出中：「停止导出」，单击立即中止转码并保留原始 MP4。
        case abortExport
    }

    /// 取消丢弃两步确认态：首次点击进入危险确认态，2.5s 内再次点击才真正丢弃（防误丢素材）。
    private var awaitingCancelConfirmation = false
    private var cancelConfirmResetTimer: Timer?
    /// 当前已应用的取消按钮语义；只在变化时重绘，避免 200ms tick 反复重建富文本。
    private var appliedCancelMode: CancelMode?
    private var containerView: RecordingControlBarContainerView?

    private static let barHeight: CGFloat = 42
    private static let barMinWidth: CGFloat = 286
    private static let barSize = CGSize(width: barMinWidth, height: barHeight)

    /// 供测试校验两步防误丢确认状态、层级与原生真毛玻璃外观。
    var isAwaitingCancelConfirmationForTesting: Bool { awaitingCancelConfirmation }
    var windowLevelForTesting: NSWindow.Level { panel.level }
    var panelAppearanceForTesting: NSAppearance? { panel.appearance }
    var usesGlassSurfaceForTesting: Bool {
        (panel.contentView as? AnShotGlassSurfaceView)?.hasRealBackdropBlurForTesting == true
    }
    var barHeightForTesting: CGFloat { panel.frame.height }
    func triggerCancelForTesting() { handleCancel() }

    public init() {
        panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.barSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // ARC 下必须显式关闭「关闭即释放」，否则 `discard()` 里的 close()
        // 会让窗口在被对象继续引用时提前释放。
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // 层级严格高于录制范围框（screenSaver + 1）与截图覆盖层（screenSaver），确保控制条始终在最顶层可点。
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = false

        configureContent()
    }

    // MARK: - 内容

    private func configureContent() {
        let container = RecordingControlBarContainerView(
            frame: CGRect(origin: .zero, size: Self.barSize),
            cornerRadius: AnShotTheme.toolbarRadius,
            isSecondaryPanel: false,
            showsDragHandle: true
        )
        containerView = container

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = CaptureFrameStyle.recording.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        timeLabel.textColor = .labelColor
        timeLabel.alignment = .left
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        hintLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        let divider = RecordingGlassDividerView()
        divider.translatesAutoresizingMaskIntoConstraints = false

        styleButton(cameraSpotlightButton, symbol: "viewfinder", toolTip: "切换摄像头主讲居中放大（⌃⌥C 或双击气泡）", action: #selector(handleToggleCameraSpotlight))
        cameraSpotlightButton.isHidden = true
        styleButton(annotateButton, symbol: "pencil.tip", toolTip: "边录边标注（画布内按 ` 键可穿透操作桌面）", action: #selector(handleToggleLiveAnnotation))
        styleButton(pauseButton, symbol: "pause.fill", toolTip: "暂停 / 继续录制", action: #selector(handlePause))
        styleButton(stopButton, symbol: "stop.fill", toolTip: "停止并保存录制", action: #selector(handleStop))
        styleCancelButton(.discard)
        appliedCancelMode = .discard

        let row = NSStackView(views: [statusDot, timeLabel, hintLabel, divider, cameraSpotlightButton, annotateButton, pauseButton, stopButton, cancelButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setCustomSpacing(8, after: hintLabel)
        row.setCustomSpacing(8, after: divider)
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)

        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 16),
            cameraSpotlightButton.widthAnchor.constraint(equalToConstant: 28),
            cameraSpotlightButton.heightAnchor.constraint(equalToConstant: 26),
            annotateButton.widthAnchor.constraint(equalToConstant: 28),
            annotateButton.heightAnchor.constraint(equalToConstant: 26),
            pauseButton.widthAnchor.constraint(equalToConstant: 28),
            pauseButton.heightAnchor.constraint(equalToConstant: 26),
            stopButton.widthAnchor.constraint(equalToConstant: 28),
            stopButton.heightAnchor.constraint(equalToConstant: 26),
            cancelButton.heightAnchor.constraint(equalToConstant: 26),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),

            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        panel.contentView = container
        resizeBarToFit()
    }

    private func styleButton(_ button: RecordingGlassActionButton, symbol: String, toolTip: String, action: Selector) {
        button.tone = .normal
        button.toolTip = toolTip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setSymbol(symbol, fallbackTitle: symbol == "stop.fill" ? "■" : "II")
    }

    /// 取消按钮独立危险红色视觉与文案切换（与截图工具栏关闭键同源双态浅/深配色）。
    private func styleCancelButton(_ mode: CancelMode) {
        cancelButton.target = self
        cancelButton.action = #selector(handleCancel)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        switch mode {
        case .discard:
            cancelButton.tone = .dangerGhost
            cancelButton.setSymbol("xmark", fallbackTitle: "✕")
            cancelButton.toolTip = "取消并丢弃当前录制（点击两次确认防误触）"
        case .confirmDiscard:
            cancelButton.tone = .solidDanger
            cancelButton.setLabel("确认丢弃")
            cancelButton.toolTip = "再次点击立即取消并丢弃当前录制"
        case .abortExport:
            cancelButton.tone = .dangerSoft
            cancelButton.setLabel("停止导出")
            cancelButton.toolTip = "中止 GIF 生成并保留原始 MP4"
        }
    }

    /// 仅在语义变化时重绘，并让控制条按新文案重新自适应宽度。
    private func applyCancelMode(_ mode: CancelMode) {
        guard appliedCancelMode != mode else { return }
        appliedCancelMode = mode
        styleCancelButton(mode)
        resizeBarToFit()
    }

    /// 按状态刷新取消按钮的可用性与语义。
    ///
    /// GIF 导出期间**不再置灰**：流虽已停止，但转码可以中止，
    /// 而且中止后原始 MP4 仍在——按钮此时表达的是「止损」，不是「丢弃」。
    private func refreshCancelAvailability() {
        let canAbortExport = state == .finishing && gifLimit != nil && exportProgress != nil
        cancelButton.isEnabled = canAbortExport
            || state == .preparing
            || state == .recording
            || state == .paused

        if canAbortExport {
            // 有产物可留，不存在「误丢素材」，因此不需要二次确认。
            awaitingCancelConfirmation = false
            cancelConfirmResetTimer?.invalidate()
            cancelConfirmResetTimer = nil
            applyCancelMode(.abortExport)
        } else {
            applyCancelMode(awaitingCancelConfirmation ? .confirmDiscard : .discard)
        }
    }

    private func resizeBarToFit() {
        guard let container = containerView else { return }
        container.layoutSubtreeIfNeeded()
        let desiredWidth = max(Self.barMinWidth, ceil(container.fittingSize.width))
        var frame = panel.frame
        let centerX = frame.midX
        frame.size = CGSize(width: desiredWidth, height: Self.barHeight)
        if frame.origin != .zero {
            frame.origin.x = centerX - desiredWidth / 2
        }
        panel.setFrame(frame, display: true)
    }

    private func resetCancelConfirmation() {
        cancelConfirmResetTimer?.invalidate()
        cancelConfirmResetTimer = nil
        if awaitingCancelConfirmation {
            awaitingCancelConfirmation = false
            applyCancelMode(.discard)
        }
    }

    // MARK: - 显示

    /// 显示控制条。
    ///
    /// - Parameters:
    ///   - recordingRect: 录制区域（**AppKit 屏幕坐标**）。
    ///   传入时控制条紧贴该区域上方外侧摆放——从截图工具栏进入录制时，
    ///   用户的视线停在选区上，控制条出现在同一位置附近才像是「就地替换」；
    ///   跳到屏幕顶部会让人以为会话已经结束。
    ///   传 nil（全屏录制）时退回到屏幕顶部中央。
    ///   - gifLimit: GIF 时长上限（秒）。非 GIF 输出传 nil。
    ///   传值后，录制期间会显示倒计时——上限到达会**自动停止**，
    ///   不显示就等于用户的内容被凭空截断且无人告知。
    ///   - screen: 录制所在的屏幕。nil 时取与 `recordingRect` 重叠最多的屏幕，
    ///   再退回主屏（菜单栏所在屏）。
    ///   **不能用 `NSScreen.main`**：它是「键盘焦点所在的屏幕」，多屏时与录制目标
    ///   无关——录副屏的选区时，控制条会被钳制到另一块屏幕上去。
    public func show(
        near recordingRect: CGRect? = nil,
        on screen: NSScreen? = nil,
        gifLimit: TimeInterval? = nil
    ) {
        self.gifLimit = gifLimit
        exportProgress = nil
        // 每次显示都从未导出态开始：上一会话的「停止导出」文案不得残留。
        applyCancelMode(.discard)
        let screen = screen
            ?? recordingRect.flatMap(Self.screen(overlapping:))
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            panel.orderFrontRegardless()
            return
        }

        var origin: CGPoint
        if let rect = recordingRect, rect.width > 1 {
            let gap: CGFloat = 10
            let above = CGPoint(
                x: rect.midX - Self.barSize.width / 2,
                y: rect.maxY + gap
            )
            let below = CGPoint(
                x: rect.midX - Self.barSize.width / 2,
                y: rect.minY - Self.barSize.height - gap
            )
            // 优先上方；上方放不下（顶到屏幕外）则放到下方
            origin = (above.y + Self.barSize.height <= visible.maxY) ? above : below
            // 水平方向钳制在可见区域内，避免贴边时被裁掉一半
            origin.x = min(
                max(visible.minX + 8, origin.x),
                visible.maxX - Self.barSize.width - 8
            )
            origin.y = min(max(visible.minY + 8, origin.y), visible.maxY - Self.barSize.height - 8)
        } else {
            origin = CGPoint(
                x: visible.midX - Self.barSize.width / 2,
                y: visible.maxY - Self.barSize.height - 16
            )
        }
        panel.setFrameOrigin(origin)
        // orderFrontRegardless：不激活应用也要显示在最前
        panel.orderFrontRegardless()
    }

    public func hide() {
        resetCancelConfirmation()
        panel.orderOut(nil)
    }

    /// 彻底销毁控制条窗口（录制会话结束后由装配层调用）。
    ///
    /// 先停掉二次确认计时器、解除全部动作闭包，再把窗口从窗口服务器摘除；
    /// 对象本身随 ARC 释放。调用方应已把本实例从存储中移除，并延迟一拍调用，
    /// 避免正在派发的按钮动作踩到已释放的宿主。
    public func discard() {
        resetCancelConfirmation()
        onTogglePause = nil
        onStop = nil
        onCancel = nil
        onToggleLiveAnnotation = nil
        onToggleCameraSpotlight = nil
        containerView = nil
        panel.orderOut(nil)
        panel.close()
    }

    /// 与 `rect` 重叠面积最大的屏幕；完全不重叠时为 nil。
    static func screen(overlapping rect: CGRect) -> NSScreen? {
        NSScreen.screens
            .map { screen -> (NSScreen, CGFloat) in
                let overlap = screen.frame.intersection(rect)
                return (screen, overlap.isNull ? 0 : overlap.width * overlap.height)
            }
            .filter { $0.1 > 0 }
            .max { $0.1 < $1.1 }?
            .0
    }

    /// 控制条当前是否在屏（诊断用）。
    public var isVisible: Bool {
        panel.isVisible
    }

    /// 控制条的窗口号，用于让捕获过滤器把它排除在成片之外。
    ///
    /// **只有 `orderFront` 之后才有值**——窗口尚未创建时 `windowNumber` 为 0。
    /// 因此录制启动必须晚于控制条显示，否则拿不到可排除的窗口号。
    public var windowID: CGWindowID? {
        let number = panel.windowNumber
        return number > 0 ? CGWindowID(number) : nil
    }

    // MARK: - 更新

    /// 按状态刷新显示。
    public func update(state: RecordingState, elapsed: TimeInterval) {
        self.state = state
        self.elapsed = elapsed
        if state != .preparing {
            countdownRemaining = nil
        }
        timeLabel.stringValue = Self.format(elapsed)

        switch state {
        case .preparing:
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            pauseButton.setSymbol("pause.fill", fallbackTitle: "II")
        case .recording:
            // 与录制范围框同源：控制条的圆点与屏幕上的边框必须看起来是同一种红，
            // 否则用户会怀疑这是两个不同状态。
            statusDot.layer?.backgroundColor = CaptureFrameStyle.recording.cgColor
            pauseButton.setSymbol("pause.fill", fallbackTitle: "II")
        case .paused:
            statusDot.layer?.backgroundColor = CaptureFrameStyle.paused.cgColor
            pauseButton.setSymbol("play.fill", fallbackTitle: "▶")
        case .finishing:
            statusDot.layer?.backgroundColor = NSColor.systemGray.cgColor
        case .idle, .finished, .failed:
            break
        }

        // 收尾期间暂停 / 停止仍置灰：流已停，转码既不可暂停也不可继续录。
        // 取消按钮例外——GIF 导出可中止，见 `refreshCancelAvailability()`。
        pauseButton.isEnabled = (state == .recording || state == .paused)
        stopButton.isEnabled = (state != .finishing && countdownRemaining == nil)
        refreshCancelAvailability()

        refreshHint()
    }

    /// 刷新录制前准备倒计时（如 3 → 2 → 1 秒）。
    public func updateCountdown(_ secondsRemaining: Int?) {
        countdownRemaining = secondsRemaining
        if let secondsRemaining, secondsRemaining > 0 {
            state = .preparing
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            timeLabel.stringValue = String(format: "00:%02d", secondsRemaining)
            pauseButton.isEnabled = false
            stopButton.isEnabled = false
            refreshCancelAvailability()
        }
        refreshHint()
    }

    /// 更新 GIF 导出进度（0…1）。
    ///
    /// 与 `update(state:elapsed:)` 分开：进度是**同一状态内的连续值**，
    /// 不是会话生命周期的一部分（见 `SCStreamRecorder.onExportProgress`）。
    /// 传入值已在 `GIFExporter` 里量化成整百分比，这里再做一次文案去重。
    public func updateExportProgress(_ value: Double) {
        exportProgress = min(max(0, value), 1)
        // 第一份进度到达时才把取消按钮切换成「停止导出」：
        // 此前的收尾（flush 写入器）没有可中止的转码，保持置灰以免误丢成片。
        refreshCancelAvailability()
        refreshHint()
    }

    /// 重算提示文案。只在**文案真的变了**时写 label。
    ///
    /// 200 ms 的 tick 意味着它每秒被调用 5 次；无脑赋值会让「剩 8s」
    /// 这类文案在 label 上反复重绘（GIF 导出 720 帧时尤其明显）。
    private func refreshHint() {
        let text: String
        switch state {
        case .preparing:
            if let countdownRemaining, countdownRemaining > 0 {
                text = "倒计时 \(countdownRemaining)s"
            } else {
                text = "准备中"
            }
        case .paused:
            text = "已暂停"
        case .recording:
            text = remainingText()
        case .finishing:
            text = exportProgress.map { "GIF \(Int(($0 * 100).rounded()))%" } ?? "收尾中"
        case .idle, .finished, .failed:
            // 这三个状态不改提示：保持既有行为（原先也不在此处赋值）
            text = hintLabel.stringValue
        }
        if hintLabel.stringValue != text {
            hintLabel.stringValue = text
            hintLabel.isHidden = text.isEmpty
            resizeBarToFit()
        }
    }

    /// GIF 的剩余时间文案。非 GIF 输出时为空。
    ///
    /// 向上取整：剩余 0.2 秒时显示「剩 1s」而不是「剩 0s」——
    /// 显示 0 而仍在录，看起来像是坏了。
    private func remainingText() -> String {
        guard let gifLimit else { return "" }
        let remaining = max(0, Int((gifLimit - elapsed).rounded(.up)))
        return "剩 \(remaining)s"
    }

    /// 把秒数格式化为 `MM:SS`（超过一小时显示 `H:MM:SS`）。
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: - 动作

    /// 更新边录边标注按钮的激活高亮状态。
    public func setLiveAnnotationActive(_ active: Bool) {
        annotateButton.tone = active ? .accentActive : .normal
    }

    /// 控制是否显示摄像头主讲放大按钮（仅本次录制开启摄像头时显示）。
    public func setCameraSpotlightControlsVisible(_ visible: Bool, active: Bool = false) {
        cameraSpotlightButton.isHidden = !visible
        setCameraSpotlightActive(active)
        resizeBarToFit()
    }

    /// 同步摄像头主讲居中放大按钮的激活高亮态。
    public func setCameraSpotlightActive(_ active: Bool) {
        cameraSpotlightButton.tone = active ? .accentActive : .normal
        cameraSpotlightButton.setSymbol(
            active ? "arrow.down.right.and.arrow.up.left" : "viewfinder",
            fallbackTitle: active ? "↘" : "◎"
        )
        cameraSpotlightButton.toolTip = active
            ? "缩回角落摄像头气泡（⌃⌥C 或双击气泡）"
            : "切换摄像头主讲居中放大（⌃⌥C 或双击气泡）"
    }

    @objc private func handleToggleCameraSpotlight() {
        onToggleCameraSpotlight?()
    }

    @objc private func handleToggleLiveAnnotation() {
        onToggleLiveAnnotation?()
    }

    @objc private func handlePause() {
        resetCancelConfirmation()
        onTogglePause?()
    }

    @objc private func handleStop() {
        resetCancelConfirmation()
        onStop?()
    }

    @objc private func handleCancel() {
        // GIF 导出阶段：一次点击即可中止转码——原始 MP4 会保留，不存在误丢素材。
        if state == .finishing {
            guard cancelButton.isEnabled else { return }
            resetCancelConfirmation()
            onCancel?()
            return
        }
        // 准备倒计时期间尚未录出素材，一次点击即可取消；已开始录制后须二次点击防误丢素材。
        if state == .preparing || awaitingCancelConfirmation {
            resetCancelConfirmation()
            onCancel?()
            return
        }
        awaitingCancelConfirmation = true
        applyCancelMode(.confirmDiscard)
        cancelConfirmResetTimer?.invalidate()
        let timer = Timer(timeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetCancelConfirmation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cancelConfirmResetTimer = timer
    }

    #if DEBUG
    // MARK: - 诊断

    /// 诊断用：当前提示文案（「准备中」/「剩 15s」/「GIF 42%」…）。
    ///
    /// 提示文案是**上限可见性**的唯一载体（导出进度同理），
    /// 而它们是用户可见的行为，因此不能只靠日志证明。
    public var hintTextForDiagnostics: String { hintLabel.stringValue }

    /// 诊断用：暂停按钮此刻是否可点。
    public var pauseEnabledForDiagnostics: Bool { pauseButton.isEnabled }

    /// 诊断用：停止按钮此刻是否可点。
    public var stopEnabledForDiagnostics: Bool { stopButton.isEnabled }

    /// 诊断用：取消按钮此刻是否可点。
    public var cancelEnabledForDiagnostics: Bool { cancelButton.isEnabled }

    /// 诊断用：取消按钮当前文案（空字符串表示图标态）。
    public var cancelTitleForDiagnostics: String { cancelButton.attributedTitle.string }

    /// 诊断用：取消按钮当前悬停提示。
    public var cancelToolTipForDiagnostics: String { cancelButton.toolTip ?? "" }
    #endif
}

/// 控制条背景容器视图：复用全域原生真毛玻璃并允许通过背景拖拽移动位置。
private final class RecordingControlBarContainerView: AnShotGlassSurfaceView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class RecordingGlassDividerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance).separator.cgColor
    }
}

/// 录制控制条专用原生毛玻璃微按钮：共享 7pt 同心圆角、无边框微透质感与克制语义色。
private final class RecordingGlassActionButton: NSButton {
    enum Tone {
        case normal
        case accentActive
        case dangerGhost
        case dangerSoft
        case solidDanger
    }

    var tone: Tone = .normal {
        didSet { if oldValue != tone { needsDisplay = true } }
    }

    private var symbolName: String?
    private var labelText: String = ""
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    override var isHighlighted: Bool {
        didSet { if oldValue != isHighlighted { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setSymbol(_ name: String, fallbackTitle: String) {
        symbolName = name
        labelText = NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil ? fallbackTitle : ""
        title = labelText
        attributedTitle = NSAttributedString(string: labelText)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func setLabel(_ text: String) {
        symbolName = nil
        labelText = text
        title = text
        attributedTitle = NSAttributedString(string: text)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        if !labelText.isEmpty {
            let size = (labelText as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            ])
            return NSSize(width: ceil(size.width) + 16, height: 26)
        }
        return NSSize(width: 28, height: 26)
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

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let alpha: CGFloat = isEnabled ? (isHighlighted ? 0.76 : 1.0) : 0.38

        let bg: NSColor
        let fg: NSColor
        switch tone {
        case .normal:
            bg = isHovered ? palette.hoverFill : palette.controlFill
            fg = palette.primaryInk
        case .accentActive:
            bg = AnShotTheme.accent.withAlphaComponent(isHovered ? 0.92 : 1.0)
            fg = .white
        case .dangerGhost, .dangerSoft:
            bg = isHovered ? palette.dangerHoverFill : palette.dangerIdleFill
            fg = palette.dangerInk
        case .solidDanger:
            bg = AnShotTheme.danger.withAlphaComponent(isHovered ? 0.90 : 1.0)
            fg = .white
        }

        if bg.alphaComponent > 0 {
            AnShotTheme.fillRoundedRect(
                bounds,
                radius: AnShotTheme.controlRadius,
                color: bg.withAlphaComponent(bg.alphaComponent * alpha),
                in: ctx
            )
        }

        let resolvedInk = fg.withAlphaComponent(fg.alphaComponent * alpha)
        if let symbolName {
            let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [resolvedInk]))
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
                .withSymbolConfiguration(config) {
                let size = img.size
                img.draw(in: CGRect(
                    x: bounds.midX - size.width / 2,
                    y: bounds.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                ))
                return
            }
        }

        if !labelText.isEmpty {
            let attr = NSAttributedString(string: labelText, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: resolvedInk,
            ])
            let size = attr.size()
            attr.draw(at: CGPoint(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2
            ))
        }
    }
}
