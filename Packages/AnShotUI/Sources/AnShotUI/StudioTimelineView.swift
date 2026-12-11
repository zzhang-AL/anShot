//
//  StudioTimelineView.swift
//  AnShotUI
//
//  录屏演播室专业多轨时间轴（零原生灰按钮，直觉剪辑）：
//    - 顶部传输控制条：快退 2s / 播放暂停 / 快进 2s、精确时间码、倍速切换（0.5×~2×）、
//      当前运镜状态胶囊、添加缩放 / 自动跟镜 / 剪除片段 / 重置裁剪
//    - 时间刻度尺 + 悬停预览竖线与实时时间浮标 + 全轨红线播放头
//    - 视频缩略图主轨：首尾 Trim 蓝柄 + 自由拖拽左右边界的红色斜纹 Cut 删段（点 ✕ 一键恢复）
//    - 缩放运镜轨：空白处双击直接新建缩放、边缘拖拽伸缩自动切左右拉伸光标、中段拖动自动切抓手光标
//

import AnShotCore
import AppKit
import Foundation

@MainActor
final class StudioTimelineView: NSView {

    // MARK: - 回调

    var onTogglePlay: (() -> Void)?
    var onSkipBackward: (() -> Void)?
    var onSkipForward: (() -> Void)?
    var onCyclePlaybackRate: (() -> Void)?
    var onSeek: ((TimeInterval) -> Void)?
    var onSelectZoom: ((UUID?) -> Void)?
    var onAddZoomAtPlayhead: (() -> Void)?
    var onAddZoomAtTime: ((TimeInterval) -> Void)?
    var onCutAtPlayhead: (() -> Void)?
    var onCutRangeChanged: ((Int, TimeInterval, TimeInterval) -> Int?)?
    var onRemoveCut: ((Int) -> Void)?
    var onAddSpeedAtPlayhead: (() -> Void)?
    var onSpeedTimingChanged: ((UUID, TimeInterval, TimeInterval) -> Void)?
    var onCycleSpeedRate: ((UUID) -> Void)?
    var onRemoveSpeed: ((UUID) -> Void)?
    var onSpotlightRangeChanged: ((Int, TimeInterval, TimeInterval) -> Int?)?
    var onRemoveSpotlight: ((Int) -> Void)?
    var onResetTrimAndCuts: (() -> Void)?
    var onTrimChanged: ((TimeInterval, TimeInterval) -> Void)?
    var onZoomTimingChanged: ((UUID, TimeInterval, TimeInterval) -> Void)?
    var onBeginEditTransaction: (() -> Void)?
    var onEndEditTransaction: (() -> Void)?

    // MARK: - 子视图（全部采用 StudioControls 精工自绘组件）

    private let backButton = StudioPillButton(title: "", symbol: "gobackward.5", style: .ghost, height: 26, horizontalPad: 6)
    private let playButton = StudioPillButton(title: "", symbol: "play.fill", style: .secondary, height: 28, horizontalPad: 10)
    private let forwardButton = StudioPillButton(title: "", symbol: "goforward.5", style: .ghost, height: 26, horizontalPad: 6)
    private let rateButton = StudioPillButton(title: "1×", style: .ghost, height: 24, horizontalPad: 7)
    private let timeLabel = NSTextField(labelWithString: "00:00.0 / 00:00.0")
    private let zoomBadgeView = TimelineStatusBadge()

    private let addZoomButton = StudioPillButton(title: "缩放", symbol: "plus.magnifyingglass", style: .secondary, height: 26, horizontalPad: 8)
    private let speedButton = StudioPillButton(title: "变速", symbol: "forward.fill", style: .secondary, height: 26, horizontalPad: 8)
    private let cutButton = StudioPillButton(title: "剪除", symbol: "scissors", style: .secondary, height: 26, horizontalPad: 8)
    private let resetCutButton = StudioPillButton(title: "还原", symbol: "arrow.counterclockwise", style: .ghost, height: 26, horizontalPad: 7)
    private let trackCanvas = StudioTimelineTrackCanvas()

    private let toolbarContainer = NSView()
    private var lastPlaySymbol: String = ""
    private var lastRateTitle: String = ""
    private var lastTimeText: String = ""
    private var lastResetCutHidden: Bool = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.sidebarBackground.cgColor
    }

    // MARK: - 外部刷新

    func update(
        project: RecordingStudioProject,
        timeline: StudioTimelineMap,
        currentSourceTime: TimeInterval,
        selectedZoomID: UUID?,
        isPlaying: Bool,
        playbackRate: Float = 1.0,
        evaluatedZoomScale: Double,
        activeFocusIsFixed: Bool,
        activeSpotlight: Bool = false,
        activeSpeedRate: Double = 1.0
    ) {
        let nextPlaySymbol = isPlaying ? "pause.fill" : "play.fill"
        if lastPlaySymbol != nextPlaySymbol {
            lastPlaySymbol = nextPlaySymbol
            playButton.displaySymbol = nextPlaySymbol
        }
        let rateStr = playbackRate == floor(playbackRate)
            ? String(format: "%.0f×", playbackRate)
            : String(format: "%.1f×", playbackRate)
        if lastRateTitle != rateStr {
            lastRateTitle = rateStr
            rateButton.displayTitle = rateStr
        }

        let currentOut = timeline.outputTime(forSourceTime: currentSourceTime)
        let nextTimeText = "\(Self.formatTime(currentOut)) / \(Self.formatTime(timeline.outputDuration))"
        if lastTimeText != nextTimeText {
            lastTimeText = nextTimeText
            timeLabel.stringValue = nextTimeText
        }

        let speedTag: String? = activeSpeedRate > 1.05
            ? (activeSpeedRate == floor(activeSpeedRate)
                ? String(format: "⏩ %.0f×", activeSpeedRate)
                : String(format: "⏩ %.1f×", activeSpeedRate))
            : nil

        if activeSpotlight {
            let text = speedTag.map { "◎ 主讲聚焦 · \($0)" } ?? "◎ 主讲聚焦"
            zoomBadgeView.update(text: text, tint: .systemTeal, active: true)
        } else if evaluatedZoomScale > 1.03 {
            let modeText = activeFocusIsFixed ? "定点" : "跟随"
            let base = String(format: "%.1f× %@", evaluatedZoomScale, modeText)
            let text = speedTag.map { "\(base) · \($0)" } ?? base
            zoomBadgeView.update(
                text: text,
                tint: activeFocusIsFixed ? .systemOrange : AnShotTheme.accent,
                active: true
            )
        } else if let speedTag {
            zoomBadgeView.update(text: "\(speedTag) 快进", tint: .systemPurple, active: true)
        } else {
            zoomBadgeView.update(text: "1.0× 全景", tint: .secondaryLabelColor, active: false)
        }

        let hasTrimOrCut = project.trimStart > 0.05
            || project.trimEnd < max(0, project.telemetry.duration - 0.05)
            || !project.cutRanges.isEmpty
        let nextResetHidden = !hasTrimOrCut
        if lastResetCutHidden != nextResetHidden {
            lastResetCutHidden = nextResetHidden
            resetCutButton.isHidden = nextResetHidden
        }

        trackCanvas.update(
            project: project,
            timeline: timeline,
            currentSourceTime: currentSourceTime,
            selectedZoomID: selectedZoomID
        )
    }

    func setThumbnails(_ thumbnails: [CGImage]) {
        trackCanvas.thumbnails = thumbnails
        trackCanvas.needsDisplay = true
    }

    /// 注入后台抽取的归一化音频波形包络（`0...1`），在视频轨底部直观标出人声与停顿。
    func setAudioWaveform(_ samples: [Float]) {
        trackCanvas.audioWaveform = samples
        trackCanvas.needsDisplay = true
    }

    // MARK: - 布局构建

    private func setupSubviews() {
        let topDivider = NSView()
        topDivider.wantsLayer = true
        topDivider.layer?.backgroundColor = AnShotTheme.sidebarDivider.cgColor
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topDivider)

        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toolbarContainer)

        backButton.toolTip = "快退 5 秒（←）"
        backButton.onClick = { [weak self] in self?.onSkipBackward?() }

        playButton.toolTip = "播放 / 暂停（空格）"
        playButton.onClick = { [weak self] in self?.onTogglePlay?() }

        forwardButton.toolTip = "快进 5 秒（→）"
        forwardButton.onClick = { [weak self] in self?.onSkipForward?() }

        rateButton.toolTip = "切换预览播放倍速（0.5× / 1× / 1.5× / 2×）"
        rateButton.onClick = { [weak self] in self?.onCyclePlaybackRate?() }

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        timeLabel.textColor = .labelColor
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        zoomBadgeView.translatesAutoresizingMaskIntoConstraints = false

        addZoomButton.toolTip = "在播放头添加一段跟随鼠标缩放（快捷键 Z，也可双击运镜轨空白处）"
        addZoomButton.onClick = { [weak self] in self?.onAddZoomAtPlayhead?() }

        speedButton.toolTip = "在播放头插入 2× 局部快进段（快捷键 S；双击快进段可切换 1.5×/2×/4×/8×）"
        speedButton.onClick = { [weak self] in self?.onAddSpeedAtPlayhead?() }

        cutButton.toolTip = "在播放头插入一段可自由拖拽长短的粗剪删除区间（快捷键 C）"
        cutButton.onClick = { [weak self] in self?.onCutAtPlayhead?() }

        resetCutButton.toolTip = "还原首尾裁剪与所有中间剪切片段"
        resetCutButton.onClick = { [weak self] in self?.onResetTrimAndCuts?() }
        resetCutButton.isHidden = true

        let transportStack = NSStackView(views: [backButton, playButton, forwardButton])
        transportStack.orientation = .horizontal
        transportStack.alignment = .centerY
        transportStack.spacing = 3

        let leftStack = NSStackView(views: [transportStack, timeLabel, rateButton, zoomBadgeView])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [addZoomButton, speedButton, cutButton, resetCutButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 6
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        toolbarContainer.addSubview(leftStack)
        toolbarContainer.addSubview(rightStack)

        trackCanvas.translatesAutoresizingMaskIntoConstraints = false
        trackCanvas.onSeek = { [weak self] t in self?.onSeek?(t) }
        trackCanvas.onSelectZoom = { [weak self] id in self?.onSelectZoom?(id) }
        trackCanvas.onAddZoomAtTime = { [weak self] t in self?.onAddZoomAtTime?(t) }
        trackCanvas.onTrimChanged = { [weak self] s, e in self?.onTrimChanged?(s, e) }
        trackCanvas.onCutRangeChanged = { [weak self] idx, s, e in self?.onCutRangeChanged?(idx, s, e) }
        trackCanvas.onZoomTimingChanged = { [weak self] id, s, e in self?.onZoomTimingChanged?(id, s, e) }
        trackCanvas.onRemoveCut = { [weak self] idx in self?.onRemoveCut?(idx) }
        trackCanvas.onSpeedTimingChanged = { [weak self] id, s, e in self?.onSpeedTimingChanged?(id, s, e) }
        trackCanvas.onCycleSpeedRate = { [weak self] id in self?.onCycleSpeedRate?(id) }
        trackCanvas.onRemoveSpeed = { [weak self] id in self?.onRemoveSpeed?(id) }
        trackCanvas.onSpotlightRangeChanged = { [weak self] idx, s, e in self?.onSpotlightRangeChanged?(idx, s, e) }
        trackCanvas.onRemoveSpotlight = { [weak self] idx in self?.onRemoveSpotlight?(idx) }
        trackCanvas.onBeginEditTransaction = { [weak self] in self?.onBeginEditTransaction?() }
        trackCanvas.onEndEditTransaction = { [weak self] in self?.onEndEditTransaction?() }
        addSubview(trackCanvas)

        NSLayoutConstraint.activate([
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: topAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            toolbarContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            toolbarContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toolbarContainer.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 8),
            toolbarContainer.heightAnchor.constraint(equalToConstant: 30),

            playButton.widthAnchor.constraint(equalToConstant: 34),
            leftStack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),
            leftStack.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),
            rightStack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor),
            rightStack.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor),

            trackCanvas.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            trackCanvas.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            trackCanvas.topAnchor.constraint(equalTo: toolbarContainer.bottomAnchor, constant: 6),
            trackCanvas.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    #if DEBUG
    /// 供布局回归测试验证最小窗宽下时间轴工具栏左右两侧按钮零重叠。
    var toolbarHorizontalGapForTesting: CGFloat {
        layoutSubtreeIfNeeded()
        guard let left = toolbarContainer.subviews.first,
              let right = toolbarContainer.subviews.last,
              left !== right else { return 0 }
        return right.frame.minX - left.frame.maxX
    }
    #endif

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        return String(format: "%02d:%04.1f", mins, secs)
    }
}

// MARK: - 运镜状态柔和徽章

private final class TimelineStatusBadge: NSView {
    private var text: String = "1.0× 全景"
    private var tint: NSColor = .secondaryLabelColor
    private var isActiveBadge: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 84, height: 22))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    func update(text: String, tint: NSColor, active: Bool) {
        guard self.text != text || self.isActiveBadge != active else { return }
        self.text = text
        self.tint = tint
        self.isActiveBadge = active
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let w = ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold)]).width)
        return NSSize(width: w + 16, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let bg = isActiveBadge ? tint.withAlphaComponent(0.15) : AnShotTheme.insetBackground
        AnShotTheme.fillRoundedRect(bounds, radius: 6.5, color: bg, in: ctx)

        let attr = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: tint
        ])
        let s = attr.size()
        attr.draw(at: CGPoint(x: bounds.midX - s.width * 0.5, y: bounds.midY - s.height * 0.5))
    }
}

// MARK: - 多轨时间轴交互画布

@MainActor
private final class StudioTimelineTrackCanvas: NSView {

    var thumbnails: [CGImage] = []
    var audioWaveform: [Float] = []

    var onSeek: ((TimeInterval) -> Void)?
    var onSelectZoom: ((UUID?) -> Void)?
    var onAddZoomAtTime: ((TimeInterval) -> Void)?
    var onTrimChanged: ((TimeInterval, TimeInterval) -> Void)?
    var onCutRangeChanged: ((Int, TimeInterval, TimeInterval) -> Int?)?
    var onZoomTimingChanged: ((UUID, TimeInterval, TimeInterval) -> Void)?
    var onRemoveCut: ((Int) -> Void)?
    var onSpeedTimingChanged: ((UUID, TimeInterval, TimeInterval) -> Void)?
    var onCycleSpeedRate: ((UUID) -> Void)?
    var onRemoveSpeed: ((UUID) -> Void)?
    var onSpotlightRangeChanged: ((Int, TimeInterval, TimeInterval) -> Int?)?
    var onRemoveSpotlight: ((Int) -> Void)?
    var onBeginEditTransaction: (() -> Void)?
    var onEndEditTransaction: (() -> Void)?

    private var duration: TimeInterval = 1
    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 1
    private var cutRanges: [StudioTimeRange] = []
    private var speedSegments: [StudioSpeedSegment] = []
    private var cameraSpotlightRanges: [StudioTimeRange] = []
    private var zoomSegments: [ZoomSegment] = []
    private var clicks: [RecordedClickEvent] = []
    private var currentSourceTime: TimeInterval = 0
    private var selectedZoomID: UUID?

    private enum DragMode {
        case none
        case scrubPlayhead
        case trimLeft
        case trimRight
        case resizeCutLeft(index: Int, fixedEnd: TimeInterval)
        case resizeCutRight(index: Int, fixedStart: TimeInterval)
        case moveSpeed(id: UUID, grabOffset: TimeInterval, duration: TimeInterval)
        case resizeSpeedLeft(id: UUID, fixedEnd: TimeInterval)
        case resizeSpeedRight(id: UUID, fixedStart: TimeInterval)
        case moveSpotlight(index: Int, grabOffset: TimeInterval, duration: TimeInterval)
        case resizeSpotlightLeft(index: Int, fixedEnd: TimeInterval)
        case resizeSpotlightRight(index: Int, fixedStart: TimeInterval)
        case moveZoom(id: UUID, grabOffset: TimeInterval, duration: TimeInterval)
        case resizeZoomLeft(id: UUID, fixedEnd: TimeInterval)
        case resizeZoomRight(id: UUID, fixedStart: TimeInterval)
    }

    private var dragMode: DragMode = .none
    private var hoverPoint: CGPoint?
    private var activeHoverCursor: NSCursor = .arrow

    private let trackGutterWidth: CGFloat = 26
    private let rulerHeight: CGFloat = 20
    private let trackGap: CGFloat = 8

    // 硬件合成叠加层：60fps 播放与鼠标悬停仅平移这两枚极轻量 CAShapeLayer，
    // 彻底避免每秒 60 次在 CPU 上重绘 14 张缩略图、180 根波形柱与全部片段！
    private let hoverGuideLayer = CAShapeLayer()
    private let playheadLineLayer = CAShapeLayer()
    private let playheadDotLayer = CAShapeLayer()
    private var lastOverlayHeight: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupOverlayLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupOverlayLayers() {
        hoverGuideLayer.lineWidth = 1
        hoverGuideLayer.lineDashPattern = [3, 3]
        hoverGuideLayer.fillColor = nil
        hoverGuideLayer.zPosition = 20
        hoverGuideLayer.isHidden = true
        layer?.addSublayer(hoverGuideLayer)

        playheadLineLayer.lineWidth = 1.8
        playheadLineLayer.fillColor = nil
        playheadLineLayer.zPosition = 30
        layer?.addSublayer(playheadLineLayer)

        playheadDotLayer.lineWidth = 1.2
        playheadDotLayer.zPosition = 31
        layer?.addSublayer(playheadDotLayer)
        updateOverlayAppearanceColors()
    }

    private func updateOverlayAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverGuideLayer.strokeColor = NSColor.secondaryLabelColor.withAlphaComponent(0.35).cgColor
            playheadLineLayer.strokeColor = NSColor.systemRed.cgColor
            playheadDotLayer.fillColor = NSColor.systemRed.cgColor
            playheadDotLayer.strokeColor = NSColor.white.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateOverlayAppearanceColors()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        updateOverlayLayerPathsIfNeeded(force: true)
        updatePlayheadLayerPosition()
        updateHoverGuideLayerPosition()
    }

    func update(
        project: RecordingStudioProject,
        timeline: StudioTimelineMap,
        currentSourceTime: TimeInterval,
        selectedZoomID: UUID?
    ) {
        let nextDuration = max(0.1, project.telemetry.duration)
        let nextCuts = timeline.normalizedCuts
        let staticChanged =
            abs(self.duration - nextDuration) > 1e-6
            || abs(self.trimStart - project.trimStart) > 1e-6
            || abs(self.trimEnd - project.trimEnd) > 1e-6
            || self.cutRanges != nextCuts
            || self.speedSegments != project.speedSegments
            || self.cameraSpotlightRanges != project.cameraSpotlightRanges
            || self.zoomSegments != project.zoomSegments
            || self.clicks.count != project.telemetry.clicks.count
            || self.selectedZoomID != selectedZoomID

        self.duration = nextDuration
        self.trimStart = project.trimStart
        self.trimEnd = project.trimEnd
        self.cutRanges = nextCuts
        self.speedSegments = project.speedSegments
        self.cameraSpotlightRanges = project.cameraSpotlightRanges
        self.zoomSegments = project.zoomSegments
        self.clicks = project.telemetry.clicks
        self.currentSourceTime = currentSourceTime
        self.selectedZoomID = selectedZoomID

        if staticChanged {
            needsDisplay = true
            updateOverlayLayerPathsIfNeeded(force: true)
        } else {
            updateOverlayLayerPathsIfNeeded(force: false)
        }
        updatePlayheadLayerPosition()
    }

    private func updateOverlayLayerPathsIfNeeded(force: Bool) {
        let trackBottom = zoomTrackRect.maxY
        guard force || abs(trackBottom - lastOverlayHeight) > 0.5 else { return }
        lastOverlayHeight = trackBottom

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let hoverPath = CGMutablePath()
        hoverPath.move(to: CGPoint(x: 0, y: rulerHeight))
        hoverPath.addLine(to: CGPoint(x: 0, y: trackBottom))
        hoverGuideLayer.path = hoverPath

        let topY = rulerHeight - 3
        let linePath = CGMutablePath()
        linePath.move(to: CGPoint(x: 0, y: topY + 6))
        linePath.addLine(to: CGPoint(x: 0, y: trackBottom + 2))
        playheadLineLayer.path = linePath

        playheadDotLayer.path = CGPath(
            ellipseIn: CGRect(x: -4.5, y: topY - 2, width: 9, height: 9),
            transform: nil
        )
        CATransaction.commit()
    }

    private func updatePlayheadLayerPosition() {
        let x = xForTime(currentSourceTime)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playheadLineLayer.position = CGPoint(x: x, y: 0)
        playheadDotLayer.position = CGPoint(x: x, y: 0)
        CATransaction.commit()
    }

    private func updateHoverGuideLayerPosition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if case .none = dragMode,
           let pt = hoverPoint,
           pt.x >= trackLeftX && pt.x <= trackRightX {
            hoverGuideLayer.isHidden = false
            hoverGuideLayer.position = CGPoint(x: pt.x, y: 0)
        } else {
            hoverGuideLayer.isHidden = true
        }
        CATransaction.commit()
    }

    // MARK: - 几何区划

    private var trackLeftX: CGFloat { trackGutterWidth + 6 }
    private var trackRightX: CGFloat { max(trackLeftX + 40, bounds.width - 6) }
    private var trackContentWidth: CGFloat { max(40, trackRightX - trackLeftX) }

    private var videoTrackRect: CGRect {
        let availH = max(48, bounds.height - rulerHeight - trackGap - 4)
        let videoRatio: CGFloat = cameraSpotlightRanges.isEmpty ? 0.56 : 0.50
        let videoH = max(36, (availH * videoRatio).rounded())
        return CGRect(x: trackLeftX, y: rulerHeight + 3, width: trackContentWidth, height: videoH)
    }

    private var zoomTrackRect: CGRect {
        let v = videoTrackRect
        let y = v.maxY + trackGap
        return CGRect(x: trackLeftX, y: y, width: trackContentWidth, height: max(30, bounds.height - y - 2))
    }

    private func xForTime(_ t: TimeInterval) -> CGFloat {
        let ratio = CGFloat(min(1, max(0, t / duration)))
        return trackLeftX + ratio * trackContentWidth
    }

    private func timeForX(_ x: CGFloat) -> TimeInterval {
        let ratio = Double(min(1, max(0, (x - trackLeftX) / trackContentWidth)))
        return ratio * duration
    }

    private func rectForZoom(_ segment: ZoomSegment) -> CGRect {
        let track = zoomTrackRect
        let x1 = xForTime(segment.startTime)
        let x2 = xForTime(segment.endTime)
        if !cameraSpotlightRanges.isEmpty {
            // 有主讲聚焦段时将运镜轨上下分区：上 56% 缩放块、下 38% 青绿主讲条，整洁不重叠
            let h = max(14, (track.height - 7) * 0.56)
            return CGRect(x: x1, y: track.minY + 2, width: max(14, x2 - x1), height: h)
        }
        return CGRect(x: x1, y: track.minY + 3, width: max(14, x2 - x1), height: max(22, track.height - 6))
    }

    private func rectForSpotlight(_ range: StudioTimeRange) -> CGRect {
        let track = zoomTrackRect
        let x1 = xForTime(range.start)
        let x2 = xForTime(range.end)
        let zoomH = max(14, (track.height - 7) * 0.56)
        let y = track.minY + 4 + zoomH
        let h = max(12, track.maxY - y - 2)
        return CGRect(x: x1, y: y, width: max(18, x2 - x1), height: h)
    }

    private func spotlightRemoveBadgeRect(for range: StudioTimeRange) -> CGRect {
        let r = rectForSpotlight(range)
        let d: CGFloat = min(13, max(10, r.height - 2))
        return CGRect(x: r.maxX - d - 3, y: r.midY - d * 0.5, width: d, height: d)
    }

    private func rectForSpeed(_ segment: StudioSpeedSegment) -> CGRect {
        let track = videoTrackRect
        let x1 = xForTime(segment.startTime)
        let x2 = xForTime(segment.endTime)
        return CGRect(x: x1, y: track.minY + 3, width: max(22, x2 - x1), height: min(21, max(16, track.height * 0.42)))
    }

    private func speedRemoveBadgeRect(for segment: StudioSpeedSegment) -> CGRect {
        let r = rectForSpeed(segment)
        return CGRect(x: r.maxX - 15, y: r.midY - 6.5, width: 13, height: 13)
    }

    private func cutRemoveBadgeRect(for cut: StudioTimeRange) -> CGRect {
        let track = videoTrackRect
        let x1 = xForTime(cut.start)
        let x2 = xForTime(cut.end)
        let cx = (x1 + x2) * 0.5
        return CGRect(x: cx - 8.5, y: track.midY - 8.5, width: 17, height: 17)
    }

    // MARK: - 光标与悬停追踪

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoverPoint = pt
        updateHoverCursor(at: pt)
        updateHoverGuideLayerPosition()
    }

    override func mouseExited(with event: NSEvent) {
        hoverPoint = nil
        activeHoverCursor = .arrow
        NSCursor.arrow.set()
        updateHoverGuideLayerPosition()
    }

    private func updateHoverCursor(at pt: CGPoint) {
        var next: NSCursor = .arrow
        // 1. Cut / Speed / Spotlight ✕ 按钮
        for cut in cutRanges where cutRemoveBadgeRect(for: cut).insetBy(dx: -3, dy: -3).contains(pt) {
            next = .pointingHand
            applyCursor(next)
            return
        }
        for sp in speedSegments where speedRemoveBadgeRect(for: sp).insetBy(dx: -3, dy: -3).contains(pt) {
            next = .pointingHand
            applyCursor(next)
            return
        }
        for sp in cameraSpotlightRanges where spotlightRemoveBadgeRect(for: sp).insetBy(dx: -3, dy: -3).contains(pt) {
            next = .pointingHand
            applyCursor(next)
            return
        }
        // 2. 视频轨 Trim / Speed / Cut 左右边界
        if videoTrackRect.insetBy(dx: -8, dy: 0).contains(pt) {
            if abs(pt.x - xForTime(trimStart)) <= 10 || abs(pt.x - xForTime(trimEnd)) <= 10 {
                next = .resizeLeftRight
                applyCursor(next)
                return
            }
            for sp in speedSegments.reversed() {
                let r = rectForSpeed(sp)
                if r.insetBy(dx: -4, dy: -2).contains(pt) {
                    if abs(pt.x - r.minX) <= 7 || abs(pt.x - r.maxX) <= 7 {
                        next = .resizeLeftRight
                    } else {
                        next = .openHand
                    }
                    applyCursor(next)
                    return
                }
            }
            for cut in cutRanges {
                if abs(pt.x - xForTime(cut.start)) <= 7 || abs(pt.x - xForTime(cut.end)) <= 7 {
                    next = .resizeLeftRight
                    applyCursor(next)
                    return
                }
            }
        }
        // 3. 缩放轨 & 主讲轨悬停光标
        if zoomTrackRect.contains(pt) {
            for sp in cameraSpotlightRanges.reversed() {
                let r = rectForSpotlight(sp)
                if r.insetBy(dx: -4, dy: -1).contains(pt) {
                    next = (abs(pt.x - r.minX) <= 7 || abs(pt.x - r.maxX) <= 7) ? .resizeLeftRight : .openHand
                    applyCursor(next)
                    return
                }
            }
        }
        // 3. 缩放轨块左右缘或中段
        if zoomTrackRect.contains(pt) {
            for seg in zoomSegments.reversed() {
                let r = rectForZoom(seg)
                if r.insetBy(dx: -4, dy: 0).contains(pt) {
                    if abs(pt.x - r.minX) <= 8 || abs(pt.x - r.maxX) <= 8 {
                        next = .resizeLeftRight
                    } else {
                        next = .openHand
                    }
                    applyCursor(next)
                    return
                }
            }
        }
        applyCursor(next)
    }

    private func applyCursor(_ cursor: NSCursor) {
        if activeHoverCursor != cursor {
            activeHoverCursor = cursor
            cursor.set()
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        drawTrackGutterIcons(in: ctx)
        drawRuler(in: ctx)
        drawVideoTrack(in: ctx)
        drawZoomTrack(in: ctx)
        // 播放头与悬停竖线由独立硬件 CAShapeLayer 渲染（60fps 播放零底轨 CPU 重绘）
    }

    /// 左侧极简轨道图标标识（视频胶片 / 镜头运镜）。
    private func drawTrackGutterIcons(in ctx: CGContext) {
        let iconColor = NSColor.secondaryLabelColor.withAlphaComponent(0.75)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(.init(paletteColors: [iconColor]))

        if let film = NSImage(systemSymbolName: "film", accessibilityDescription: "视频轨")?.withSymbolConfiguration(cfg) {
            let s = film.size
            let v = videoTrackRect
            film.draw(in: CGRect(x: (trackGutterWidth - s.width) * 0.5, y: v.midY - s.height * 0.5, width: s.width, height: s.height))
        }
        if let zoom = NSImage(systemSymbolName: "scope", accessibilityDescription: "缩放运镜轨")?.withSymbolConfiguration(cfg) {
            let s = zoom.size
            let z = zoomTrackRect
            zoom.draw(in: CGRect(x: (trackGutterWidth - s.width) * 0.5, y: z.midY - s.height * 0.5, width: s.width, height: s.height))
        }
    }

    private func drawRuler(in ctx: CGContext) {
        let step: TimeInterval
        if duration <= 8 { step = 1 }
        else if duration <= 24 { step = 2 }
        else if duration <= 75 { step = 5 }
        else { step = 10 }

        let tickColor = NSColor.tertiaryLabelColor.withAlphaComponent(0.55)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        var t: TimeInterval = 0
        while t <= duration + 0.001 {
            let x = xForTime(t)
            ctx.setStrokeColor(tickColor.cgColor)
            ctx.setLineWidth(0.8)
            ctx.move(to: CGPoint(x: x, y: rulerHeight - 4))
            ctx.addLine(to: CGPoint(x: x, y: rulerHeight))
            ctx.strokePath()

            let label = String(format: "%ds", Int(t.rounded()))
            let attr = NSAttributedString(string: label, attributes: labelAttrs)
            let size = attr.size()
            let drawX = min(trackRightX - size.width, max(trackLeftX, x - size.width * 0.5))
            attr.draw(at: CGPoint(x: drawX, y: 1))
            t += step
        }
    }

    private func drawVideoTrack(in ctx: CGContext) {
        let track = videoTrackRect
        let bgPath = ContinuousCornerClip.continuousRoundedPath(in: track, cornerRadius: 8)
        ctx.addPath(bgPath)
        ctx.setFillColor(AnShotTheme.insetBackground.cgColor)
        ctx.fillPath()

        // 1. 铺画真实视频抽帧缩略图胶片带
        if !thumbnails.isEmpty {
            ctx.saveGState()
            ctx.addPath(bgPath)
            ctx.clip()

            let tileW = track.width / CGFloat(thumbnails.count)
            for (i, thumb) in thumbnails.enumerated() {
                let tileRect = CGRect(
                    x: track.minX + CGFloat(i) * tileW,
                    y: track.minY,
                    width: ceil(tileW) + 1,
                    height: track.height
                )
                let img = NSImage(cgImage: thumb, size: tileRect.size)
                img.draw(in: tileRect)
            }
            // 顶部极轻压暗带，提升边界清晰度
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.10).cgColor)
            ctx.fill(track)
            ctx.restoreGState()
        }

        // 1b. 真实音频波形带（贴合视频轨底部柔和渐隐玻璃带 + 圆头胶囊冰蓝波形，静音压平、人声晶莹）
        if !audioWaveform.isEmpty {
            ctx.saveGState()
            ctx.addPath(bgPath)
            ctx.clip()

            let waveH = max(12, track.height * 0.36)
            let waveRect = CGRect(x: track.minX, y: track.maxY - waveH, width: track.width, height: waveH)
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let grad = CGGradient(
                colorsSpace: cs,
                colors: [
                    NSColor.black.withAlphaComponent(0.0).cgColor,
                    NSColor.black.withAlphaComponent(0.32).cgColor
                ] as CFArray,
                locations: [0.0, 1.0]
               ) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: waveRect.minX, y: waveRect.minY),
                    end: CGPoint(x: waveRect.minX, y: waveRect.maxY),
                    options: []
                )
            }

            let barCount = audioWaveform.count
            let stepW = track.width / CGFloat(barCount)
            let barW = min(2.8, max(1.2, stepW * 0.62))
            for i in 0..<barCount {
                let rawAmp = CGFloat(min(1.0, max(0.0, audioWaveform[i])))
                let isQuiet = rawAmp < 0.08
                let h = isQuiet ? 1.5 : max(2.2, rawAmp * (waveH - 3.5))
                let bx = track.minX + CGFloat(i) * stepW + (stepW - barW) * 0.5
                let by = track.maxY - h - 1.5
                let barRect = CGRect(x: bx, y: by, width: barW, height: h)
                let barPath = CGPath(roundedRect: barRect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
                ctx.addPath(barPath)
                let barColor = isQuiet
                    ? NSColor.white.withAlphaComponent(0.28)
                    : NSColor(srgbRed: 0.44, green: 0.85, blue: 1.0, alpha: 0.62 + 0.34 * rawAmp)
                ctx.setFillColor(barColor.cgColor)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }

        // 1c. 局部变速快进段叠加胶囊（琉璃紫半透明条 + 左右微握点：支持拖拽边界、双击换倍速、点 ✕ 删除）
        if !speedSegments.isEmpty {
            ctx.saveGState()
            ctx.addPath(bgPath)
            ctx.clip()
            for sp in speedSegments {
                let r = rectForSpeed(sp)
                let spPath = ContinuousCornerClip.continuousRoundedPath(in: r, cornerRadius: 5.5)
                ctx.addPath(spPath)
                ctx.setFillColor(NSColor.systemPurple.withAlphaComponent(0.80).cgColor)
                ctx.fillPath()
                ctx.addPath(spPath)
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.72).cgColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()

                if r.width >= 26 {
                    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
                    ctx.setLineWidth(1.3)
                    ctx.setLineCap(.round)
                    ctx.move(to: CGPoint(x: r.minX + 4, y: r.midY - 3.5))
                    ctx.addLine(to: CGPoint(x: r.minX + 4, y: r.midY + 3.5))
                    ctx.strokePath()
                }

                if r.width >= 34 {
                    let badge = speedRemoveBadgeRect(for: sp)
                    ctx.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
                    ctx.fillEllipse(in: badge)
                    let xAttr = NSAttributedString(string: "✕", attributes: [
                        .font: NSFont.systemFont(ofSize: 7.5, weight: .bold),
                        .foregroundColor: NSColor.white
                    ])
                    let xs = xAttr.size()
                    xAttr.draw(at: CGPoint(x: badge.midX - xs.width * 0.5, y: badge.midY - xs.height * 0.5))

                    let labelText = "⏩ \(sp.shortRateLabel)"
                    let attr = NSAttributedString(string: labelText, attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
                        .foregroundColor: NSColor.white
                    ])
                    let ls = attr.size()
                    let availW = max(0, badge.minX - r.minX - 11)
                    if ls.width <= availW {
                        attr.draw(at: CGPoint(x: r.minX + 8, y: r.midY - ls.height * 0.5))
                    }
                }
            }
            ctx.restoreGState()
        }

        // 2. 鼠标点击时刻菱形标记
        for click in clicks {
            let cx = xForTime(click.time)
            let cy = track.maxY - 5.5
            let r: CGFloat = 2.6
            let diamond = CGMutablePath()
            diamond.move(to: CGPoint(x: cx, y: cy - r))
            diamond.addLine(to: CGPoint(x: cx + r, y: cy))
            diamond.addLine(to: CGPoint(x: cx, y: cy + r))
            diamond.addLine(to: CGPoint(x: cx - r, y: cy))
            diamond.closeSubpath()
            let color: NSColor = click.buttonNumber == 1 ? .systemOrange : .systemCyan
            ctx.addPath(diamond)
            ctx.setFillColor(color.withAlphaComponent(0.95).cgColor)
            ctx.fillPath()
        }

        // 3. 首尾裁掉区域的暗色遮罩与中间自由可调红色斜纹 Cut 删段
        let trimStartX = xForTime(trimStart)
        let trimEndX = xForTime(trimEnd)
        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.clip()

        let maskColor = NSColor.black.withAlphaComponent(0.62).cgColor
        if trimStartX > track.minX {
            ctx.setFillColor(maskColor)
            ctx.fill(CGRect(x: track.minX, y: track.minY, width: trimStartX - track.minX, height: track.height))
        }
        if trimEndX < track.maxX {
            ctx.setFillColor(maskColor)
            ctx.fill(CGRect(x: trimEndX, y: track.minY, width: track.maxX - trimEndX, height: track.height))
        }

        for cut in cutRanges {
            let x1 = xForTime(cut.start)
            let x2 = xForTime(cut.end)
            let cutRect = CGRect(x: x1, y: track.minY, width: max(12, x2 - x1), height: track.height)
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.42).cgColor)
            ctx.fill(cutRect)

            // 精致斜纹表达「此区间已删除，可拖拉左右缘调宽窄」
            ctx.saveGState()
            ctx.clip(to: cutRect)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
            ctx.setLineWidth(1.2)
            var sx = cutRect.minX - cutRect.height
            while sx < cutRect.maxX + cutRect.height {
                ctx.move(to: CGPoint(x: sx, y: cutRect.maxY))
                ctx.addLine(to: CGPoint(x: sx + cutRect.height, y: cutRect.minY))
                sx += 9
            }
            ctx.strokePath()
            ctx.restoreGState()

            // 左右红色微拖柄
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.92).cgColor)
            ctx.fill(CGRect(x: cutRect.minX, y: cutRect.minY, width: 3, height: cutRect.height))
            ctx.fill(CGRect(x: cutRect.maxX - 3, y: cutRect.minY, width: 3, height: cutRect.height))

            let badge = cutRemoveBadgeRect(for: cut)
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.95).cgColor)
            ctx.fillEllipse(in: badge)
            let xAttr = NSAttributedString(string: "✕", attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white
            ])
            let xs = xAttr.size()
            xAttr.draw(at: CGPoint(x: badge.midX - xs.width * 0.5, y: badge.midY - xs.height * 0.5))
        }
        ctx.restoreGState()

        // 4. 保留区强调蓝外框与左右裁剪手柄
        let activeRect = CGRect(
            x: trimStartX,
            y: track.minY,
            width: max(10, trimEndX - trimStartX),
            height: track.height
        )
        let borderPath = ContinuousCornerClip.continuousRoundedPath(in: activeRect, cornerRadius: 6)
        ctx.addPath(borderPath)
        ctx.setStrokeColor(AnShotTheme.accent.cgColor)
        ctx.setLineWidth(2)
        ctx.strokePath()

        drawTrimHandle(atX: trimStartX, track: track, isLeft: true, in: ctx)
        drawTrimHandle(atX: trimEndX, track: track, isLeft: false, in: ctx)
    }

    private func drawTrimHandle(atX x: CGFloat, track: CGRect, isLeft: Bool, in ctx: CGContext) {
        let w: CGFloat = 10
        let rect = CGRect(
            x: isLeft ? x : x - w,
            y: track.minY,
            width: w,
            height: track.height
        )
        let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 4)
        ctx.addPath(path)
        ctx.setFillColor(AnShotTheme.accent.cgColor)
        ctx.fillPath()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: rect.midX, y: rect.midY - 8))
        ctx.addLine(to: CGPoint(x: rect.midX, y: rect.midY + 8))
        ctx.strokePath()
    }

    private func drawZoomTrack(in ctx: CGContext) {
        let track = zoomTrackRect
        let bgPath = ContinuousCornerClip.continuousRoundedPath(in: track, cornerRadius: 8)
        ctx.addPath(bgPath)
        ctx.setFillColor(AnShotTheme.insetBackground.cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()

        if zoomSegments.isEmpty && cameraSpotlightRanges.isEmpty {
            let hint = NSAttributedString(
                string: "双击此处添加缩放，或点右侧「运镜 → 重算跟镜」",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]
            )
            let s = hint.size()
            hint.draw(at: CGPoint(x: track.midX - s.width * 0.5, y: track.midY - s.height * 0.5))
            return
        }

        for segment in zoomSegments {
            let rect = rectForZoom(segment)
            let isSelected = (segment.id == selectedZoomID)
            let isFixed = !segment.focusMode.isFollowCursor
            let baseColor: NSColor = isFixed ? .systemOrange : AnShotTheme.accent

            let pillPath = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 6.5)
            ctx.addPath(pillPath)
            ctx.setFillColor(baseColor.withAlphaComponent(isSelected ? 0.94 : 0.68).cgColor)
            ctx.fillPath()

            // 左右轻微白色微握点，暗示可以直接拖拽边界伸缩
            if rect.width >= 26 {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(isSelected ? 0.78 : 0.42).cgColor)
                ctx.setLineWidth(1.4)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: rect.minX + 4.5, y: rect.midY - 5))
                ctx.addLine(to: CGPoint(x: rect.minX + 4.5, y: rect.midY + 5))
                ctx.move(to: CGPoint(x: rect.maxX - 4.5, y: rect.midY - 5))
                ctx.addLine(to: CGPoint(x: rect.maxX - 4.5, y: rect.midY + 5))
                ctx.strokePath()
            }

            if isSelected {
                ctx.addPath(pillPath)
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
                ctx.setLineWidth(1.6)
                ctx.strokePath()
            }

            if rect.width >= 38 {
                let tag = isFixed ? "定点" : "跟随"
                let title = rect.width >= 78
                    ? String(format: "%.1f× %@", segment.scale, tag)
                    : String(format: "%.1f×", segment.scale)
                let attr = NSAttributedString(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: NSColor.white
                ])
                let s = attr.size()
                attr.draw(at: CGPoint(x: rect.midX - s.width * 0.5, y: rect.midY - s.height * 0.5))
            }
        }

        // 主讲居中聚焦段（青碧色胶囊，支持拖拽平移、左右伸缩与 ✕ 删除）
        for range in cameraSpotlightRanges {
            let rect = rectForSpotlight(range)
            let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 5.0)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.systemTeal.withAlphaComponent(0.86).cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(1.0)
            ctx.strokePath()

            if rect.width >= 26 {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.60).cgColor)
                ctx.setLineWidth(1.25)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: rect.minX + 4, y: rect.midY - 3.5))
                ctx.addLine(to: CGPoint(x: rect.minX + 4, y: rect.midY + 3.5))
                ctx.strokePath()
            }

            if rect.width >= 30 {
                let badge = spotlightRemoveBadgeRect(for: range)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
                ctx.fillEllipse(in: badge)
                let xAttr = NSAttributedString(string: "✕", attributes: [
                    .font: NSFont.systemFont(ofSize: 7.0, weight: .bold),
                    .foregroundColor: NSColor.white
                ])
                let xs = xAttr.size()
                xAttr.draw(at: CGPoint(x: badge.midX - xs.width * 0.5, y: badge.midY - xs.height * 0.5))

                let label = rect.width >= 66 ? "◎ 主讲聚焦" : "主讲"
                let attr = NSAttributedString(string: label, attributes: [
                    .font: NSFont.systemFont(ofSize: 9.0, weight: .semibold),
                    .foregroundColor: NSColor.white
                ])
                let ls = attr.size()
                if ls.width <= badge.minX - rect.minX - 10 {
                    attr.draw(at: CGPoint(x: rect.minX + 8, y: rect.midY - ls.height * 0.5))
                }
            }
        }
    }

    // 悬停辅助竖线与播放头已升级为硬件 CAShapeLayer（见 setupOverlayLayers / updatePlayheadLayerPosition）

    // MARK: - 鼠标交互

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        // 1. 优先命中 Cut / Speed / Spotlight 的 ✕ 删除按钮
        for (index, cut) in cutRanges.enumerated() {
            let badge = cutRemoveBadgeRect(for: cut).insetBy(dx: -4, dy: -4)
            if badge.contains(pt) {
                onRemoveCut?(index)
                return
            }
        }
        for sp in speedSegments.reversed() {
            if rectForSpeed(sp).width >= 34, speedRemoveBadgeRect(for: sp).insetBy(dx: -3, dy: -3).contains(pt) {
                onRemoveSpeed?(sp.id)
                return
            }
        }
        for (index, sp) in cameraSpotlightRanges.enumerated().reversed() {
            if rectForSpotlight(sp).width >= 30, spotlightRemoveBadgeRect(for: sp).insetBy(dx: -3, dy: -3).contains(pt) {
                onRemoveSpotlight?(index)
                return
            }
        }

        // 2. 命中视频轨左右 Trim 手柄、局部变速块（左右伸缩 / 平移 / 双击换倍速）或 中间剪切段左右伸缩手柄
        if videoTrackRect.insetBy(dx: -8, dy: 0).contains(pt) {
            let leftX = xForTime(trimStart)
            let rightX = xForTime(trimEnd)
            if abs(pt.x - leftX) <= 11 {
                onBeginEditTransaction?()
                dragMode = .trimLeft
                return
            }
            if abs(pt.x - rightX) <= 11 {
                onBeginEditTransaction?()
                dragMode = .trimRight
                return
            }
            for sp in speedSegments.reversed() {
                let r = rectForSpeed(sp)
                if r.insetBy(dx: -4, dy: -2).contains(pt) {
                    if event.clickCount == 2 {
                        onCycleSpeedRate?(sp.id)
                        return
                    }
                    onBeginEditTransaction?()
                    if abs(pt.x - r.minX) <= 7 {
                        dragMode = .resizeSpeedLeft(id: sp.id, fixedEnd: sp.endTime)
                    } else if abs(pt.x - r.maxX) <= 7 {
                        dragMode = .resizeSpeedRight(id: sp.id, fixedStart: sp.startTime)
                    } else {
                        let grabTime = timeForX(pt.x)
                        dragMode = .moveSpeed(id: sp.id, grabOffset: grabTime - sp.startTime, duration: sp.duration)
                        NSCursor.closedHand.set()
                    }
                    return
                }
            }
            for (index, cut) in cutRanges.enumerated() {
                if abs(pt.x - xForTime(cut.start)) <= 7 {
                    onBeginEditTransaction?()
                    dragMode = .resizeCutLeft(index: index, fixedEnd: cut.end)
                    return
                }
                if abs(pt.x - xForTime(cut.end)) <= 7 {
                    onBeginEditTransaction?()
                    dragMode = .resizeCutRight(index: index, fixedStart: cut.start)
                    return
                }
            }
        }

        // 3. 命中主讲聚焦段或缩放轨片段（左右缘伸缩 / 中段整体平移 / 空白处双击新建）
        if zoomTrackRect.contains(pt) {
            for (index, sp) in cameraSpotlightRanges.enumerated().reversed() {
                let r = rectForSpotlight(sp)
                if r.insetBy(dx: -4, dy: -1).contains(pt) {
                    onBeginEditTransaction?()
                    if abs(pt.x - r.minX) <= 7 {
                        dragMode = .resizeSpotlightLeft(index: index, fixedEnd: sp.end)
                    } else if abs(pt.x - r.maxX) <= 7 {
                        dragMode = .resizeSpotlightRight(index: index, fixedStart: sp.start)
                    } else {
                        let grabTime = timeForX(pt.x)
                        dragMode = .moveSpotlight(index: index, grabOffset: grabTime - sp.start, duration: sp.duration)
                        NSCursor.closedHand.set()
                    }
                    return
                }
            }
            for segment in zoomSegments.reversed() {
                let rect = rectForZoom(segment)
                if rect.insetBy(dx: -4, dy: 0).contains(pt) {
                    onSelectZoom?(segment.id)
                    onBeginEditTransaction?()
                    if abs(pt.x - rect.minX) <= 8 {
                        dragMode = .resizeZoomLeft(id: segment.id, fixedEnd: segment.endTime)
                    } else if abs(pt.x - rect.maxX) <= 8 {
                        dragMode = .resizeZoomRight(id: segment.id, fixedStart: segment.startTime)
                    } else {
                        let grabTime = timeForX(pt.x)
                        dragMode = .moveZoom(
                            id: segment.id,
                            grabOffset: grabTime - segment.startTime,
                            duration: segment.duration
                        )
                        NSCursor.closedHand.set()
                    }
                    return
                }
            }
            // 缩放轨空白处双击：在点击时刻直接添加一段缩放！
            if event.clickCount == 2 {
                onAddZoomAtTime?(timeForX(pt.x))
                return
            }
            onSelectZoom?(nil)
        }

        // 4. 其余位置一律拖动播放头
        dragMode = .scrubPlayhead
        updateHoverGuideLayerPosition()
        onSeek?(timeForX(pt.x))
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let t = timeForX(pt.x)

        switch dragMode {
        case .none:
            break
        case .scrubPlayhead:
            onSeek?(t)
        case .trimLeft:
            let nextStart = min(trimEnd - StudioTimelineMap.minimumKeptDuration, max(0, t))
            onTrimChanged?(nextStart, trimEnd)
        case .trimRight:
            let nextEnd = max(trimStart + StudioTimelineMap.minimumKeptDuration, min(duration, t))
            onTrimChanged?(trimStart, nextEnd)
        case .resizeCutLeft(let idx, let fixedEnd):
            let nextStart = min(fixedEnd - 0.15, max(trimStart, t))
            if let nextIdx = onCutRangeChanged?(idx, nextStart, fixedEnd) {
                dragMode = .resizeCutLeft(index: nextIdx, fixedEnd: fixedEnd)
            } else {
                dragMode = .none
            }
        case .resizeCutRight(let idx, let fixedStart):
            let nextEnd = max(fixedStart + 0.15, min(trimEnd, t))
            if let nextIdx = onCutRangeChanged?(idx, fixedStart, nextEnd) {
                dragMode = .resizeCutRight(index: nextIdx, fixedStart: fixedStart)
            } else {
                dragMode = .none
            }
        case .moveSpeed(let id, let grabOffset, let segDur):
            let newStart = min(trimEnd - segDur, max(trimStart, t - grabOffset))
            onSpeedTimingChanged?(id, newStart, newStart + segDur)
        case .resizeSpeedLeft(let id, let fixedEnd):
            let newStart = min(fixedEnd - StudioSpeedSegment.minimumDuration, max(trimStart, t))
            onSpeedTimingChanged?(id, newStart, fixedEnd)
        case .resizeSpeedRight(let id, let fixedStart):
            let newEnd = max(fixedStart + StudioSpeedSegment.minimumDuration, min(trimEnd, t))
            onSpeedTimingChanged?(id, fixedStart, newEnd)
        case .moveSpotlight(let idx, let grabOffset, let segDur):
            let newStart = min(trimEnd - segDur, max(trimStart, t - grabOffset))
            if let nextIdx = onSpotlightRangeChanged?(idx, newStart, newStart + segDur) {
                dragMode = .moveSpotlight(index: nextIdx, grabOffset: grabOffset, duration: segDur)
            } else {
                dragMode = .none
            }
        case .resizeSpotlightLeft(let idx, let fixedEnd):
            let newStart = min(fixedEnd - 0.35, max(trimStart, t))
            if let nextIdx = onSpotlightRangeChanged?(idx, newStart, fixedEnd) {
                dragMode = .resizeSpotlightLeft(index: nextIdx, fixedEnd: fixedEnd)
            } else {
                dragMode = .none
            }
        case .resizeSpotlightRight(let idx, let fixedStart):
            let newEnd = max(fixedStart + 0.35, min(trimEnd, t))
            if let nextIdx = onSpotlightRangeChanged?(idx, fixedStart, newEnd) {
                dragMode = .resizeSpotlightRight(index: nextIdx, fixedStart: fixedStart)
            } else {
                dragMode = .none
            }
        case .moveZoom(let id, let grabOffset, let segDur):
            let newStart = min(duration - segDur, max(0, t - grabOffset))
            onZoomTimingChanged?(id, newStart, newStart + segDur)
        case .resizeZoomLeft(let id, let fixedEnd):
            let newStart = min(fixedEnd - ZoomSegment.minimumDuration, max(0, t))
            onZoomTimingChanged?(id, newStart, fixedEnd)
        case .resizeZoomRight(let id, let fixedStart):
            let newEnd = max(fixedStart + ZoomSegment.minimumDuration, min(duration, t))
            onZoomTimingChanged?(id, fixedStart, newEnd)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasEditing: Bool
        switch dragMode {
        case .none, .scrubPlayhead:
            wasEditing = false
        default:
            wasEditing = true
        }
        dragMode = .none
        if wasEditing {
            onEndEditTransaction?()
        }
        let pt = convert(event.locationInWindow, from: nil)
        hoverPoint = bounds.contains(pt) ? pt : nil
        updateHoverCursor(at: pt)
        updateHoverGuideLayerPosition()
    }
}
