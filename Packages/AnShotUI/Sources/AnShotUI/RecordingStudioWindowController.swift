//
//  RecordingStudioWindowController.swift
//  AnShotUI
//
//  录屏演播室独立窗口：
//    - 左侧上方：实时 GPU 合成预览舞台（支持点击画布锁定手动缩放定点 + 琥珀靶心实时预览）
//    - 左侧下方：多轨时间轴（视频缩略图 + 首尾裁剪 Trim + 中间剪切 Cut + 缩放段拖拽编辑）
//    - 右侧：292pt 属性检查器（画布/背景/比例、跟镜/光标/字幕、双音轨音量/摄像头、一键硬件导出）
//    - 严格遵守「空闲期零窗口」：关闭或 `discard()` 立即停播、取消任务、清理纹理缓存并触发 `IdleMemoryReclaimer`。
//

import AnShotCapture
import AnShotCore
import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import UniformTypeIdentifiers

private let studioUILogger = AnShotLog.recordingUI

/// 录屏演播室窗口控制器。
@MainActor
public final class RecordingStudioWindowController: NSWindowController, NSWindowDelegate {

    /// 窗口关闭或销毁时回调一次，供装配层释放控制器引用。
    public var onClose: (() -> Void)?

    /// 导出新成片完成后回调，供装配层写入历史记录。
    public var onExportedFile: ((URL) -> Void)?

    /// 一键导出默认目标目录提供者（通常返回设置页保存文件夹或桌面）。
    public var defaultExportDirectoryProvider: (() -> URL)?

    /// 用户在演播室窗内导入新视频/工程或拖入文件时回调。
    public var onOpenExternalFileRequested: ((URL) -> Void)?

    /// 用户从顶栏「最近工程」切换工程时回调。
    public var onOpenRecentProjectRequested: ((StudioProjectLibraryEntry) -> Void)?

    /// 用户在顶栏确认删除当前托管工程源素材时回调。
    public var onDeleteCurrentProjectRequested: ((URL) -> Void)?

    /// 用户未曾导出即关闭窗口时回调（携带已保存的工程文件 URL，供装配层提供防误关一键重开提示）。
    public var onClosedWithoutExport: ((URL?) -> Void)?

    public let viewModel: RecordingStudioViewModel

    private static let defaultContentSize = NSSize(width: 1220, height: 780)
    private static let minimumContentSize = NSSize(width: 980, height: 660)
    private static let inspectorWidth: CGFloat = 304
    private static let timelineHeight: CGFloat = 182
    private static let topBarHeight: CGFloat = 46
    private static let foregroundToken = "recordingStudio"

    // 视图树
    private var stageView: StudioPreviewStageView?
    private var timelineView: StudioTimelineView?
    private var inspectorView: StudioInspectorView?
    private var topBarSubtitleLabel: NSTextField?
    private var undoToolbarButton: StudioPillButton?
    private var redoToolbarButton: StudioPillButton?

    // 播放与实时取帧
    private var player: AVPlayer?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var cameraPlayer: AVPlayer?
    private var cameraOutput: AVPlayerItemVideoOutput?
    private var hasCameraVideoFile = false
    private var cameraAssetDuration: TimeInterval?
    private var lastLiveSourcePixelBuffer: CVPixelBuffer?
    private var lastLiveCameraPixelBuffer: CVPixelBuffer?
    private var displayTimer: Timer?
    private var audioTrackCount = 0
    private var lastAppliedAudioMix: StudioAudioMix?
    private var cachedVoiceProfile: StudioVoiceProfile?

    // 暂停态源帧缓存（修改样式/缩放/光标时零解码延迟、120fps 级跟手重绘）
    private var cachedSourceCGImage: CGImage?
    private var cachedCameraCGImage: CGImage?
    private var cachedFrameSourceTime: TimeInterval = -1
    private var sourcePixelSize: CGSize

    // 独立串行 GPU 渲染通道（单槽最新帧合并防内存积压，不阻塞主线程）
    private let renderBox = StudioRenderWorker()
    private var renderGeneration: UInt64 = 0
    /// 复用长生命周期静止帧解码器（避免拖动时间轴每帧新建/销毁 AVAssetImageGenerator）
    private let staticFrameDecoder = StudioStaticFrameDecoder()

    // 异步任务
    private var thumbnailTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?
    private var seekDecodeTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var localKeyMonitor: Any?

    private var didAcquireForeground = false
    private var isTearingDown = false
    private var didExportAtLeastOnce = false
    private var isProgrammaticDiscard = false
    private let resolvedSidecarURL: URL?

    // MARK: - 构造

    public init(project: RecordingStudioProject, sidecarURL: URL? = nil) {
        self.viewModel = RecordingStudioViewModel(project: project, sidecarURL: sidecarURL)
        self.resolvedSidecarURL = sidecarURL ?? RecordingStudioProject.sidecarURL(forVideoURL: project.sourceVideoURL)
        self.sourcePixelSize = CGSize(
            width: max(2, project.telemetry.frameWidth),
            height: max(2, project.telemetry.frameHeight)
        )
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: - 显示

    public func show() {
        guard !isTearingDown else { return }

        if window == nil {
            window = makeWindow()
            bindViewModel()
            setupPlayers()
            installKeyboardShortcuts()
            loadTimelineThumbnails()
            loadAudioWaveform()
            requestStaticFrame(at: viewModel.currentSourceTime)
            syncAllUI()
        }

        if !didAcquireForeground {
            didAcquireForeground = true
            ForegroundPolicyCoordinator.acquire(Self.foregroundToken)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 销毁（空闲零窗口纪律）

    public func discard() {
        isProgrammaticDiscard = true
        teardown(closeWindow: true)
    }

    public func windowWillClose(_ notification: Notification) {
        teardown(closeWindow: false)
    }

    private func teardown(closeWindow: Bool) {
        guard !isTearingDown else { return }
        isTearingDown = true

        stopPlaybackTimer()
        player?.pause()
        cameraPlayer?.pause()
        player = nil
        cameraPlayer = nil
        videoOutput = nil
        cameraOutput = nil

        thumbnailTask?.cancel()
        thumbnailTask = nil
        waveformTask?.cancel()
        waveformTask = nil
        seekDecodeTask?.cancel()
        seekDecodeTask = nil
        exportTask?.cancel()
        exportTask = nil

        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }

        cachedSourceCGImage = nil
        cachedCameraCGImage = nil
        lastLiveSourcePixelBuffer = nil
        lastLiveCameraPixelBuffer = nil
        cameraAssetDuration = nil
        cachedVoiceProfile = nil
        staticFrameDecoder.invalidate()
        renderBox.purgeCaches()
        viewModel.discard()

        let closingWindow = window
        window = nil
        stageView = nil
        timelineView = nil
        inspectorView = nil
        topBarSubtitleLabel = nil
        undoToolbarButton = nil
        redoToolbarButton = nil

        if closeWindow {
            closingWindow?.delegate = nil
            closingWindow?.orderOut(nil)
            closingWindow?.close()
        } else {
            closingWindow?.delegate = nil
        }

        if didAcquireForeground {
            didAcquireForeground = false
            ForegroundPolicyCoordinator.release(Self.foregroundToken)
        }

        let callback = onClose
        let closedWithoutExportCallback = (!isProgrammaticDiscard && !didExportAtLeastOnce) ? onClosedWithoutExport : nil
        let savedURL = resolvedSidecarURL
        onClose = nil
        onExportedFile = nil
        defaultExportDirectoryProvider = nil
        onOpenExternalFileRequested = nil
        onOpenRecentProjectRequested = nil
        onDeleteCurrentProjectRequested = nil
        onClosedWithoutExport = nil
        callback?()
        closedWithoutExportCallback?(savedURL)
        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: - 窗口与三区布局

    private func makeWindow() -> NSWindow {
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "录屏演播室"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.tabbingMode = .disallowed
        win.minSize = Self.minimumContentSize
        win.delegate = self
        win.center()

        // 遵循 anShot 全站设计语言：底层原生毛玻璃承托底座 + 8pt 呼吸边距大圆角舞台 + 同源侧栏检查器
        let root = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.defaultContentSize))
        root.material = .sidebar
        root.blendingMode = .behindWindow
        root.state = .active
        win.contentView = root

        // 顶部一体化自定义标题工具栏（与红绿灯完美水平居中对齐）
        let topBar = makeTopBar()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        // 舞台容器：延续设置窗与图片工作室同源大圆角无眩光舞台美学
        let stageFrame = StudioStageTrayView()
        stageFrame.translatesAutoresizingMaskIntoConstraints = false

        let stage = StudioPreviewStageView()
        stage.translatesAutoresizingMaskIntoConstraints = false
        stage.onCanvasFocusDragBegan = { [weak self] in
            self?.viewModel.beginUndoTransaction()
        }
        stage.onCanvasClickNormalizedSourcePoint = { [weak self] pt in
            self?.viewModel.setManualFocusPointOnCanvas(pt, recordUndo: false)
        }
        stage.onCanvasFocusDragEnded = { [weak self] in
            self?.viewModel.endUndoTransaction()
        }
        stage.onCameraCornerDragBegan = { [weak self] in
            self?.viewModel.beginUndoTransaction()
        }
        stage.onCameraCornerChanged = { [weak self] corner in
            self?.viewModel.updateCameraOverlay({ $0.corner = corner }, recordUndo: false)
        }
        stage.onCameraCornerDragEnded = { [weak self] in
            self?.viewModel.endUndoTransaction()
        }
        stage.onTogglePlay = { [weak self] in
            self?.togglePlayback()
        }
        stage.onFileDropped = { [weak self] url in
            self?.onOpenExternalFileRequested?(url)
        }
        stageFrame.addSubview(stage)
        NSLayoutConstraint.activate([
            stage.leadingAnchor.constraint(equalTo: stageFrame.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: stageFrame.trailingAnchor),
            stage.topAnchor.constraint(equalTo: stageFrame.topAnchor),
            stage.bottomAnchor.constraint(equalTo: stageFrame.bottomAnchor)
        ])

        let timeline = StudioTimelineView()
        timeline.translatesAutoresizingMaskIntoConstraints = false
        timeline.onTogglePlay = { [weak self] in self?.togglePlayback() }
        timeline.onSkipBackward = { [weak self] in
            guard let self else { return }
            self.seek(to: self.viewModel.currentSourceTime - 5.0)
        }
        timeline.onSkipForward = { [weak self] in
            guard let self else { return }
            self.seek(to: self.viewModel.currentSourceTime + 5.0)
        }
        timeline.onCyclePlaybackRate = { [weak self] in
            guard let self else { return }
            let nextRate = self.viewModel.cyclePlaybackRate()
            if self.viewModel.isPlaying {
                self.player?.rate = nextRate
                self.cameraPlayer?.rate = nextRate
            }
        }
        timeline.onSeek = { [weak self] t in self?.seek(to: t) }
        timeline.onSelectZoom = { [weak self] id in self?.viewModel.selectZoom(id: id) }
        timeline.onAddZoomAtPlayhead = { [weak self] in _ = self?.viewModel.addZoomSegment() }
        timeline.onAddZoomAtTime = { [weak self] t in _ = self?.viewModel.addZoomSegment(at: t) }
        timeline.onCutAtPlayhead = { [weak self] in self?.viewModel.cutAroundPlayhead() }
        timeline.onCutRangeChanged = { [weak self] idx, s, e in
            self?.viewModel.updateCutRange(at: idx, start: s, end: e, recordUndo: false)
        }
        timeline.onRemoveCut = { [weak self] idx in self?.viewModel.removeCut(at: idx) }
        timeline.onAddSpeedAtPlayhead = { [weak self] in _ = self?.viewModel.addSpeedSegment() }
        timeline.onSpeedTimingChanged = { [weak self] id, s, e in
            self?.viewModel.updateSpeedSegment(id: id, startTime: s, endTime: e, recordUndo: false)
        }
        timeline.onCycleSpeedRate = { [weak self] id in
            self?.viewModel.cycleSpeedSegmentRate(id: id)
        }
        timeline.onRemoveSpeed = { [weak self] id in
            self?.viewModel.removeSpeedSegment(id: id)
        }
        timeline.onSpotlightRangeChanged = { [weak self] idx, s, e in
            self?.viewModel.updateCameraSpotlightRange(at: idx, start: s, end: e, recordUndo: false)
        }
        timeline.onRemoveSpotlight = { [weak self] idx in
            self?.viewModel.removeCameraSpotlightRange(at: idx)
        }
        timeline.onResetTrimAndCuts = { [weak self] in self?.viewModel.resetTrimAndCuts() }
        timeline.onTrimChanged = { [weak self] s, e in
            self?.viewModel.setTrimRange(start: s, end: e, recordUndo: false)
        }
        timeline.onZoomTimingChanged = { [weak self] id, s, e in
            self?.viewModel.updateZoomTiming(id: id, startTime: s, endTime: e, recordUndo: false)
        }
        timeline.onBeginEditTransaction = { [weak self] in
            self?.viewModel.beginUndoTransaction()
        }
        timeline.onEndEditTransaction = { [weak self] in
            self?.viewModel.endUndoTransaction()
        }

        let inspector = StudioInspectorView(viewModel: viewModel)
        inspector.translatesAutoresizingMaskIntoConstraints = false
        inspector.exportDestinationDisplayName = resolvedExportDestinationDisplayName()
        inspector.onExportTapped = { [weak self] in self?.startQuickExportFlow() }
        inspector.onExportSaveAsTapped = { [weak self] in self?.startSaveAsExportFlow() }
        inspector.onCopyLastExportTapped = { [weak self] in
            guard let url = self?.viewModel.lastExportedURL else { return }
            self?.copyExportedFileToPasteboard(url)
        }
        inspector.onRevealLastExportTapped = { [weak self] in
            guard let url = self?.viewModel.lastExportedURL else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                ToastPresenter.show("导出文件已被移动或删除", tone: .warning, category: .recordingAndStudio)
            }
        }
        inspector.onCancelExportTapped = { [weak self] in self?.cancelExport() }
        inspector.onRevealSourceTapped = { [weak self] in
            guard let url = self?.viewModel.project.sourceVideoURL else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }

        let inset = AnShotTheme.stageInset
        root.addSubview(topBar)
        root.addSubview(stageFrame)
        root.addSubview(timeline)
        root.addSubview(inspector)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: Self.topBarHeight),

            inspector.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            inspector.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            inspector.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            inspector.widthAnchor.constraint(equalToConstant: Self.inspectorWidth),

            timeline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: inspector.leadingAnchor),
            timeline.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            timeline.heightAnchor.constraint(equalToConstant: Self.timelineHeight),

            stageFrame.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            stageFrame.trailingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: -inset),
            stageFrame.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 2),
            stageFrame.bottomAnchor.constraint(equalTo: timeline.topAnchor, constant: -inset)
        ])

        self.stageView = stage
        self.timelineView = timeline
        self.inspectorView = inspector
        return win
    }

    /// 构建与红绿灯融为一体的克制顶栏（工程摘要 + 撤销/重做 + 工程管理；全页唯一主导出按钮归位右侧导出坞）。
    private func makeTopBar() -> NSView {
        let bar = StudioWindowDragBarView()

        let bottomDivider = NSView()
        bottomDivider.wantsLayer = true
        bottomDivider.layer?.backgroundColor = AnShotTheme.sidebarDivider.cgColor
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(bottomDivider)

        let titleLabel = NSTextField(labelWithString: "录屏演播室")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        let projectSubtitle = formattedProjectSubtitle()
        let fileLabel = NSTextField(labelWithString: projectSubtitle)
        fileLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        fileLabel.textColor = .secondaryLabelColor
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.topBarSubtitleLabel = fileLabel

        let undoBtn = StudioPillButton(title: "", symbol: "arrow.uturn.backward", style: .ghost, height: 26, horizontalPad: 7)
        undoBtn.toolTip = "撤销（⌘Z）"
        undoBtn.onClick = { [weak self] in self?.viewModel.undo() }
        self.undoToolbarButton = undoBtn

        let redoBtn = StudioPillButton(title: "", symbol: "arrow.uturn.forward", style: .ghost, height: 26, horizontalPad: 7)
        redoBtn.toolTip = "重做（⇧⌘Z）"
        redoBtn.onClick = { [weak self] in self?.viewModel.redo() }
        self.redoToolbarButton = redoBtn

        let projectMenuBtn = StudioPillButton(title: "工程 ▾", symbol: "folder", style: .ghost, height: 26, horizontalPad: 9)
        projectMenuBtn.toolTip = "导入视频 / 切换最近工程 / 查看或清理源素材"
        projectMenuBtn.onClick = { [weak self, weak projectMenuBtn] in
            guard let self, let btn = projectMenuBtn else { return }
            self.showProjectManagementMenu(anchoredTo: btn)
        }

        let leftStack = NSStackView(views: [titleLabel, fileLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [undoBtn, redoBtn, projectMenuBtn])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 6
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(leftStack)
        bar.addSubview(rightStack)

        NSLayoutConstraint.activate([
            bottomDivider.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 0.5),

            // 左侧避开红绿灯（78pt）
            leftStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 80),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -14),
            leftStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            rightStack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
            rightStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    /// 将内部工程目录名格式化为清爽易读的摘要（如 `12-01 19:48 · 00:26 · 2940×1912`），外部视频直接显示文件名。
    private func formattedProjectSubtitle() -> String {
        let baseName: String
        if let folder = StudioProjectLibrary.managedProjectFolder(for: viewModel.project.sourceVideoURL) {
            let raw = folder.lastPathComponent
            let prefix = "anShot-演播室-"
            if raw.hasPrefix(prefix) {
                let stamp = String(raw.dropFirst(prefix.count))
                // 解析 yyyyMMdd-HHmmss → MM-dd HH:mm
                if stamp.count >= 15 {
                    let chars = Array(stamp)
                    let month = String(chars[4...5])
                    let day = String(chars[6...7])
                    let hour = String(chars[9...10])
                    let minute = String(chars[11...12])
                    baseName = "\(month)-\(day) \(hour):\(minute)"
                } else {
                    baseName = stamp
                }
            } else {
                baseName = raw
            }
        } else {
            baseName = viewModel.project.sourceVideoURL.lastPathComponent
        }
        let durText = RecordingControlBar.format(viewModel.project.telemetry.duration)
        let w = Int(sourcePixelSize.width.rounded())
        let h = Int(sourcePixelSize.height.rounded())
        if w > 2, h > 2 {
            return "\(baseName) · \(durText) · \(w)×\(h)"
        }
        return "\(baseName) · \(durText)"
    }

    private func resolvedExportDestinationDisplayName() -> String {
        let dir = defaultExportDirectoryProvider?()
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let localized = FileManager.default.displayName(atPath: dir.path)
        return localized.isEmpty ? dir.lastPathComponent : localized
    }

    private func bindViewModel() {
        viewModel.onProjectChanged = { [weak self] in
            guard let self else { return }
            self.syncAllUI()
            if self.lastAppliedAudioMix != self.viewModel.project.audioMix {
                self.applyLiveAudioMixToPlayer()
            }
            // 播放过程中改摄像头形状/背景/缩放时直接基于当前实时帧重绘，避免被过期暂停帧覆盖或闪灭！
            if self.viewModel.isPlaying, let liveSrc = self.lastLiveSourcePixelBuffer {
                self.dispatchLivePixelBufferRender(
                    sourcePixelBuffer: liveSrc,
                    cameraPixelBuffer: self.lastLiveCameraPixelBuffer,
                    at: self.viewModel.currentSourceTime
                )
            } else {
                self.renderCurrentCachedPreviewFrame()
            }
        }
        viewModel.onAudioMixChanged = { [weak self] in
            self?.applyLiveAudioMixToPlayer()
        }
        viewModel.onSelectionChanged = { [weak self] in
            guard let self else { return }
            self.syncAllUI()
            self.renderCurrentCachedPreviewFrame()
        }
        viewModel.onPlayheadChanged = { [weak self] time in
            guard let self else { return }
            self.syncTimelineAndBadge()
            if !self.viewModel.isPlaying {
                self.requestStaticFrame(at: time)
            }
        }
        viewModel.onPlaybackStateChanged = { [weak self] _ in
            self?.syncTimelineAndBadge()
        }
        viewModel.onExportStateChanged = { [weak self] _, _ in
            self?.inspectorView?.updateExportProgress()
        }
    }

    private func syncAllUI() {
        inspectorView?.syncFromModel()
        undoToolbarButton?.isEnabled = viewModel.canUndo
        redoToolbarButton?.isEnabled = viewModel.canRedo
        syncTimelineAndBadge()
    }

    private func syncTimelineAndBadge() {
        let eval = viewModel.cameraEngine.evaluate(atSourceTime: viewModel.currentSourceTime)
        let activeFixed = activeZoomSegmentIsFixed(at: viewModel.currentSourceTime)
        let activeSpeed = viewModel.timelineMap.playbackRate(atSourceTime: viewModel.currentSourceTime)
        timelineView?.update(
            project: viewModel.project,
            timeline: viewModel.timelineMap,
            currentSourceTime: viewModel.currentSourceTime,
            selectedZoomID: viewModel.selectedZoomID,
            isPlaying: viewModel.isPlaying,
            playbackRate: viewModel.playbackRate,
            evaluatedZoomScale: eval.zoomScale,
            activeFocusIsFixed: activeFixed,
            activeSpotlight: eval.cameraBubble.isSpotlightActive,
            activeSpeedRate: activeSpeed
        )
        let manualFocus = activeManualFocusPointForOverlay()
        let layout = currentPreviewLayout()
        stageView?.updateOverlayMetadata(
            evaluated: eval,
            layout: layout,
            manualFocusPoint: manualFocus,
            draggableCameraRectInCanvas: draggableCameraBubbleRectInCanvas(evaluated: eval, layout: layout)
        )
    }

    /// 当存在可用摄像头轨且未处于主讲居中态时，返回画布内气泡矩形以允许用户直接在舞台拖拽切换角落。
    private func draggableCameraBubbleRectInCanvas(
        evaluated: EvaluatedStudioFrame,
        layout: StudioCanvasLayout
    ) -> CGRect? {
        guard viewModel.project.cameraOverlay.isEnabled,
              !evaluated.cameraBubble.isSpotlightActive,
              hasCameraVideoFile else {
            return nil
        }
        return layout.cameraBubbleRectCG(style: viewModel.project.cameraOverlay, evaluated: evaluated.cameraBubble)
    }

    private func activeZoomSegmentIsFixed(at time: TimeInterval) -> Bool {
        viewModel.project.zoomSegments.contains {
            time >= $0.startTime && time <= $0.endTime && !$0.focusMode.isFollowCursor
        }
    }

    private func activeManualFocusPointForOverlay() -> NormalizedPoint? {
        let now = viewModel.currentSourceTime
        // 1. 若播放头正处于某个手动定点段内，始终展示靶心便于直观调节
        if let sel = viewModel.selectedZoomSegment,
           now >= sel.startTime && now <= sel.endTime,
           case .fixedPoint(let pt) = sel.focusMode {
            return pt
        }
        if let active = viewModel.project.zoomSegments.first(where: {
            now >= $0.startTime && now <= $0.endTime
        }), case .fixedPoint(let pt) = active.focusMode {
            return pt
        }
        // 2. 若用户正在「运镜」页编辑某个手动定点段，也展示其锁定位置；
        //    而在「画布 / 声音」页且播放头并不在该段内时不显示，避免与状态栏的「跟随鼠标」冲突误导。
        if viewModel.activeTab == .motionAndCursor,
           let sel = viewModel.selectedZoomSegment,
           case .fixedPoint(let pt) = sel.focusMode {
            return pt
        }
        return nil
    }

    private func currentPreviewLayout() -> StudioCanvasLayout {
        StudioCanvasLayout.compute(
            sourcePixelSize: sourcePixelSize,
            style: viewModel.project.canvas,
            maxLongSide: 1280
        )
    }

    // MARK: - 播放器与实时混音预览

    private func setupPlayers() {
        let sourceURL = viewModel.project.sourceVideoURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }

        let asset = AVURLAsset(url: sourceURL)
        let item = AVPlayerItem(asset: asset)
        // 局部 1.5× / 2× 变速预览保持自然不变调人声
        item.audioTimePitchAlgorithm = .timeDomain
        // 使用硬件原生 NV12 (420v) + IOSurface + MetalCompatibility，预览解码内存带宽减半
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        item.add(output)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .pause
        self.player = avPlayer
        self.videoOutput = output

        let camURL = viewModel.project.cameraVideoURL
        staticFrameDecoder.configure(sourceURL: sourceURL, cameraURL: camURL)

        // 异步校正源分辨率与音轨数并应用独立音量混合
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
               let nat = try? await vTrack.load(.naturalSize),
               let tf = try? await vTrack.load(.preferredTransform) {
                let sz = nat.applying(tf)
                self.sourcePixelSize = CGSize(width: max(2, abs(sz.width)), height: max(2, abs(sz.height)))
                self.topBarSubtitleLabel?.stringValue = self.formattedProjectSubtitle()
            }
            if let aTracks = try? await asset.loadTracks(withMediaType: .audio) {
                self.audioTrackCount = aTracks.count
                self.applyLiveAudioMixToPlayer()
            }
            self.renderCurrentCachedPreviewFrame()
        }

        if let camURL, FileManager.default.fileExists(atPath: camURL.path) {
            hasCameraVideoFile = true
            let camAsset = AVURLAsset(url: camURL)
            let camItem = AVPlayerItem(asset: camAsset)
            let camOut = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ])
            camItem.add(camOut)
            let camPlayer = AVPlayer(playerItem: camItem)
            camPlayer.actionAtItemEnd = .pause
            camPlayer.isMuted = true
            self.cameraPlayer = camPlayer
            self.cameraOutput = camOut
            Task { @MainActor [weak self] in
                if let dur = try? await camAsset.load(.duration).seconds, dur.isFinite, dur > 0.05 {
                    self?.cameraAssetDuration = dur
                }
            }
        }
    }

    /// 将目标时间戳钳制在摄像头真实时长内（防止摄像头比主录屏短 0.1~0.3s 时尾帧越界导致消失）。
    private func clampedCameraCMTime(for seconds: TimeInterval) -> CMTime {
        let clamped: TimeInterval
        if let camDur = cameraAssetDuration, camDur > 0.08 {
            clamped = min(max(0, seconds), max(0, camDur - 0.05))
        } else {
            clamped = max(0, seconds)
        }
        return CMTime(seconds: clamped, preferredTimescale: 600)
    }

    /// 将右侧检查器中的「系统声音 / 麦克风音量与静音」与「实时人声降噪 / 广播响度均衡」即时作用于预览播放器。
    private func applyLiveAudioMixToPlayer() {
        guard let item = player?.currentItem, audioTrackCount > 0 else { return }
        let mix = viewModel.project.audioMix
        lastAppliedAudioMix = mix
        let telemetry = viewModel.project.telemetry
        let wantsEnhance = mix.voiceNoiseReduction || mix.voiceLoudnessNormalize
        let voiceProfile = cachedVoiceProfile

        Task { @MainActor [weak item] in
            guard let item,
                  let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  !tracks.isEmpty else { return }
            let audioMix = AVMutableAudioMix()
            var params: [AVMutableAudioMixInputParameters] = []
            for (index, track) in tracks.enumerated() {
                let gain: Float
                let isMicTrack: Bool
                if tracks.count >= 2 {
                    isMicTrack = (index >= 1)
                    gain = isMicTrack ? mix.effectiveMicrophoneGain : mix.effectiveSystemGain
                } else if telemetry.hasMicrophone && !telemetry.hasSystemAudio {
                    isMicTrack = true
                    gain = mix.effectiveMicrophoneGain
                } else {
                    // 纯系统声单轨录屏绝不对系统音乐/游戏音频跑人声降噪；仅导入外部未知单轨视频允许显式增强
                    isMicTrack = !telemetry.hasSystemAudio
                    gain = mix.effectiveSystemGain
                }
                let p = AVMutableAudioMixInputParameters(track: track)
                // AVPlayer 单轨实时音量上限 1.0；超过 100% 增益在导出时完整生效
                p.setVolume(min(1.0, gain), at: .zero)
                // 实时试听人声一键降噪与广播响度均衡：双轨仅作用于麦克风人声轨（系统音乐无损），共享声学画像零抽吸
                if wantsEnhance && isMicTrack && gain > 0.001,
                   let tap = StudioVoiceEnhancer.makeRealtimeAudioTap(
                       noiseReduction: mix.voiceNoiseReduction,
                       loudnessNormalize: mix.voiceLoudnessNormalize,
                       profile: voiceProfile
                   ) {
                    p.audioTapProcessor = tap
                }
                params.append(p)
            }
            audioMix.inputParameters = params
            item.audioMix = audioMix
        }
    }

    // MARK: - 播放、跳转与 60fps 渲染循环

    private func togglePlayback() {
        if viewModel.isPlaying {
            pausePlayback()
        } else {
            startPlayback()
        }
    }

    private func startPlayback() {
        guard let player else { return }
        let timeline = viewModel.timelineMap
        var startTime = viewModel.currentSourceTime
        if startTime >= viewModel.project.trimEnd - 0.05 || !timeline.isKept(sourceTime: startTime) {
            startTime = timeline.keptSegments.first?.start ?? viewModel.project.trimStart
        }

        let cmTime = CMTime(seconds: startTime, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        cameraPlayer?.seek(to: clampedCameraCMTime(for: startTime), toleranceBefore: .zero, toleranceAfter: .zero)
        let segRate = timeline.playbackRate(atSourceTime: startTime)
        let effectiveRate = Float(segRate) * viewModel.playbackRate
        // 同步导出逻辑：进入 ≥2.5× 高倍速快进段柔和压低预览音量，防止刺耳高频尖啸
        player.volume = segRate >= 2.5 ? 0.15 : 1.0
        player.playImmediately(atRate: effectiveRate)
        cameraPlayer?.playImmediately(atRate: effectiveRate)
        viewModel.setPlaying(true)
        startPlaybackTimer()
    }

    private func pausePlayback() {
        stopPlaybackTimer()
        player?.pause()
        cameraPlayer?.pause()
        lastLiveSourcePixelBuffer = nil
        lastLiveCameraPixelBuffer = nil
        viewModel.setPlaying(false)
        requestStaticFrame(at: viewModel.currentSourceTime)
    }

    private func seek(to sourceTime: TimeInterval) {
        let clamped = min(max(0, viewModel.project.telemetry.duration), max(0, sourceTime))
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        cameraPlayer?.seek(to: clampedCameraCMTime(for: clamped), toleranceBefore: .zero, toleranceAfter: .zero)
        viewModel.setCurrentSourceTime(clamped)
    }

    private func startPlaybackTimer() {
        stopPlaybackTimer()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePlaybackTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func stopPlaybackTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func handlePlaybackTick() {
        guard viewModel.isPlaying, let player, let output = videoOutput else { return }
        let itemTime = player.currentTime()
        guard itemTime.isValid, itemTime.seconds.isFinite else { return }
        let t = itemTime.seconds

        // 到达尾部裁剪点：停播并停稳在终点
        if t >= viewModel.project.trimEnd - 0.015 {
            viewModel.setCurrentSourceTime(viewModel.project.trimEnd, notify: false)
            pausePlayback()
            syncTimelineAndBadge()
            return
        }

        // 若播放进入中间被粗剪删除的区间，立即跳过到下一段保留区
        let timeline = viewModel.timelineMap
        if !timeline.isKept(sourceTime: t) {
            if let next = timeline.nextKeptSourceTime(after: t) {
                let jump = CMTime(seconds: next, preferredTimescale: 600)
                player.seek(to: jump, toleranceBefore: .zero, toleranceAfter: .zero)
                cameraPlayer?.seek(to: clampedCameraCMTime(for: next), toleranceBefore: .zero, toleranceAfter: .zero)
                viewModel.setCurrentSourceTime(next, notify: false)
                syncTimelineAndBadge()
                return
            } else {
                pausePlayback()
                return
            }
        }

        // 实时遵循局部变速段（如 2× / 4× 快进跳过等待区；≥2.5× 自动柔和压低音量防尖啸）
        let segRate = timeline.playbackRate(atSourceTime: t)
        let targetRate = Float(segRate) * viewModel.playbackRate
        let targetVolume: Float = segRate >= 2.5 ? 0.15 : 1.0
        if abs(player.volume - targetVolume) > 0.02 {
            player.volume = targetVolume
        }
        if abs(player.rate - targetRate) > 0.05 {
            player.rate = targetRate
            cameraPlayer?.rate = targetRate
        }

        viewModel.setCurrentSourceTime(t, notify: false)
        syncTimelineAndBadge()

        if output.hasNewPixelBuffer(forItemTime: itemTime),
           let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            lastLiveSourcePixelBuffer = pixelBuffer
            if let camOut = cameraOutput, let camPlayer = cameraPlayer {
                let ct = camPlayer.currentTime()
                // 摄像头通常为 30fps 而主录屏为 60fps：仅在有新帧时刷新，其余帧稳稳复用上一帧彻底消除 30Hz 频闪与消失！
                if camOut.hasNewPixelBuffer(forItemTime: ct),
                   let freshCam = camOut.copyPixelBuffer(forItemTime: ct, itemTimeForDisplay: nil) {
                    lastLiveCameraPixelBuffer = freshCam
                } else if lastLiveCameraPixelBuffer == nil,
                          let fallbackCam = camOut.copyPixelBuffer(forItemTime: ct, itemTimeForDisplay: nil) {
                    lastLiveCameraPixelBuffer = fallbackCam
                }
            }
            dispatchLivePixelBufferRender(
                sourcePixelBuffer: pixelBuffer,
                cameraPixelBuffer: lastLiveCameraPixelBuffer,
                at: t
            )
        }
    }

    /// 暂停/拖动时间轴时通过复用解码器异步抽取源帧（单槽防堆叠，零重复建解码器开销）。
    private func requestStaticFrame(at sourceTime: TimeInterval) {
        if cachedSourceCGImage != nil, abs(sourceTime - cachedFrameSourceTime) < 0.012 {
            renderCurrentCachedPreviewFrame()
            return
        }

        seekDecodeTask?.cancel()
        let targetTime = sourceTime
        let decoder = staticFrameDecoder

        seekDecodeTask = Task { @MainActor [weak self] in
            let decoded = await decoder.decodePair(at: targetTime)
            guard !Task.isCancelled, let self else { return }
            if let main = decoded.main {
                self.cachedSourceCGImage = main
                if let cam = decoded.camera {
                    self.cachedCameraCGImage = cam
                } else if self.viewModel.project.cameraVideoURL == nil {
                    self.cachedCameraCGImage = nil
                }
                self.cachedFrameSourceTime = targetTime
                self.renderCurrentCachedPreviewFrame()
            }
        }
    }

    private func renderCurrentCachedPreviewFrame() {
        guard let sourceCG = cachedSourceCGImage else { return }
        let camCG = cachedCameraCGImage
        let project = viewModel.project
        let evaluated = viewModel.cameraEngine.evaluate(atSourceTime: viewModel.currentSourceTime)
        let layout = currentPreviewLayout()
        renderGeneration &+= 1
        let gen = renderGeneration

        renderBox.render(
            sourceCGImage: sourceCG,
            cameraCGImage: camCG,
            evaluated: evaluated,
            project: project,
            layout: layout
        ) { [weak self] image in
            Task { @MainActor [weak self] in
                guard let self, self.renderGeneration == gen, let image else { return }
                self.stageView?.setRenderedImage(
                    image,
                    evaluated: evaluated,
                    layout: layout,
                    manualFocusPoint: self.activeManualFocusPointForOverlay(),
                    draggableCameraRectInCanvas: self.draggableCameraBubbleRectInCanvas(evaluated: evaluated, layout: layout)
                )
            }
        }
    }

    private func dispatchLivePixelBufferRender(
        sourcePixelBuffer: CVPixelBuffer,
        cameraPixelBuffer: CVPixelBuffer?,
        at time: TimeInterval
    ) {
        let project = viewModel.project
        let evaluated = viewModel.cameraEngine.evaluate(atSourceTime: time)
        let layout = currentPreviewLayout()
        renderGeneration &+= 1
        let gen = renderGeneration

        renderBox.render(
            sourcePixelBuffer: sourcePixelBuffer,
            cameraPixelBuffer: cameraPixelBuffer,
            evaluated: evaluated,
            project: project,
            layout: layout
        ) { [weak self] image in
            Task { @MainActor [weak self] in
                guard let self, self.renderGeneration == gen, let image else { return }
                self.stageView?.setRenderedImage(
                    image,
                    evaluated: evaluated,
                    layout: layout,
                    manualFocusPoint: self.activeManualFocusPointForOverlay(),
                    draggableCameraRectInCanvas: self.draggableCameraBubbleRectInCanvas(evaluated: evaluated, layout: layout)
                )
            }
        }
    }

    private func loadTimelineThumbnails() {
        let url = viewModel.project.sourceVideoURL
        let duration = max(0.5, viewModel.project.telemetry.duration)
        thumbnailTask?.cancel()
        thumbnailTask = Task { @MainActor [weak self] in
            let thumbs = await Task.detached(priority: .utility) { () -> [CGImage] in
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 180, height: 100)
                let count = 14
                var results: [CGImage] = []
                for i in 0..<count {
                    if Task.isCancelled { return [] }
                    let t = duration * (Double(i) + 0.5) / Double(count)
                    let cm = CMTime(seconds: t, preferredTimescale: 600)
                    var actual = CMTime.zero
                    if let img = try? generator.copyCGImage(at: cm, actualTime: &actual) {
                        results.append(img)
                    }
                }
                return results
            }.value
            guard !Task.isCancelled, let self else { return }
            self.timelineView?.setThumbnails(thumbs)
        }
    }

    private func loadAudioWaveform() {
        let url = viewModel.project.sourceVideoURL
        let hasMic = viewModel.project.telemetry.hasMicrophone
        let hasSys = viewModel.project.telemetry.hasSystemAudio
        waveformTask?.cancel()
        waveformTask = Task { @MainActor [weak self] in
            let result = await StudioAudioWaveformExtractor.extractWaveformAndVoiceProfile(
                from: url,
                hasMicrophone: hasMic,
                hasSystemAudio: hasSys,
                bucketCount: 180
            )
            guard !Task.isCancelled, let self else { return }
            if !result.waveform.isEmpty {
                self.timelineView?.setAudioWaveform(result.waveform)
            }
            if let profile = result.voiceProfile {
                self.cachedVoiceProfile = profile
                let mix = self.viewModel.project.audioMix
                if mix.voiceNoiseReduction || mix.voiceLoudnessNormalize {
                    self.applyLiveAudioMixToPlayer()
                }
            }
        }
    }

    // MARK: - 键盘快捷键

    private func installKeyboardShortcuts() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, event.window === win else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // ⌘Z / ⇧⌘Z 撤销重做
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
                self.viewModel.undo()
                return nil
            }
            if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
                self.viewModel.redo()
                return nil
            }
            // Space 播放/暂停
            if event.keyCode == 49, mods.isEmpty {
                self.togglePlayback()
                return nil
            }
            // Delete / Backspace 删除选中缩放片段
            if (event.keyCode == 51 || event.keyCode == 117), mods.isEmpty, self.viewModel.selectedZoomID != nil {
                self.viewModel.deleteZoom()
                return nil
            }
            // ⌘E 一键导出 / ⇧⌘E 另存为 / ⌘O 导入视频或工程
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "e" {
                self.startQuickExportFlow()
                return nil
            }
            if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "e" {
                self.startSaveAsExportFlow()
                return nil
            }
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "o" {
                self.presentImportPanel()
                return nil
            }
            // Z 快速在播放头添加缩放
            if event.charactersIgnoringModifiers?.lowercased() == "z", mods.isEmpty {
                _ = self.viewModel.addZoomSegment()
                return nil
            }
            // C 快速在播放头插入可调删段区间
            if event.charactersIgnoringModifiers?.lowercased() == "c", mods.isEmpty {
                self.viewModel.cutAroundPlayhead()
                return nil
            }
            // S 快速在播放头插入 2× 局部变速快进段
            if event.charactersIgnoringModifiers?.lowercased() == "s", mods.isEmpty {
                _ = self.viewModel.addSpeedSegment()
                return nil
            }
            // ← / → 微调播放头（加 ⇧ 跳 1 秒）
            let step: TimeInterval = mods.contains(.shift) ? 1.0 : 0.1
            if event.keyCode == 123 {
                self.seek(to: self.viewModel.currentSourceTime - step)
                return nil
            }
            if event.keyCode == 124 {
                self.seek(to: self.viewModel.currentSourceTime + step)
                return nil
            }
            return event
        }
    }

    // MARK: - 工程管理菜单与导入视频

    private func showProjectManagementMenu(anchoredTo anchorView: NSView) {
        let menu = NSMenu()

        let importItem = NSMenuItem(title: "导入视频或工程…", action: #selector(menuImportExternalVideo), keyEquivalent: "o")
        importItem.target = self
        importItem.image = NSImage(systemSymbolName: "plus.rectangle.on.folder", accessibilityDescription: nil)
        menu.addItem(importItem)

        // 最近演播室工程子菜单
        let recentEntries = StudioProjectLibrary.listProjects(limit: 8)
        let recentRoot = NSMenuItem(title: "切换最近演播室工程", action: nil, keyEquivalent: "")
        recentRoot.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        let recentSub = NSMenu()
        if recentEntries.isEmpty {
            let empty = NSMenuItem(title: "暂无其他已保存工程", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentSub.addItem(empty)
        } else {
            let mbFmt = ByteCountFormatter()
            mbFmt.countStyle = .file
            for entry in recentEntries {
                let isCurrent = entry.sourceVideoURL.standardizedFileURL == viewModel.project.sourceVideoURL.standardizedFileURL
                let durText = RecordingControlBar.format(entry.duration)
                let sizeText = mbFmt.string(fromByteCount: entry.totalBytes)
                let item = NSMenuItem(
                    title: "\(entry.displayName)  ·  \(durText)  (\(sizeText))",
                    action: #selector(menuOpenRecentProject(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry
                item.state = isCurrent ? .on : .off
                recentSub.addItem(item)
            }
        }
        recentRoot.submenu = recentSub
        menu.addItem(recentRoot)

        menu.addItem(.separator())

        let revealSourceItem = NSMenuItem(title: "在访达中查看源素材", action: #selector(menuRevealSource), keyEquivalent: "")
        revealSourceItem.target = self
        revealSourceItem.image = NSImage(systemSymbolName: "doc.viewfinder", accessibilityDescription: nil)
        menu.addItem(revealSourceItem)

        let revealLibraryItem = NSMenuItem(title: "打开演播室工程库目录", action: #selector(menuRevealProjectLibrary), keyEquivalent: "")
        revealLibraryItem.target = self
        revealLibraryItem.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: nil)
        menu.addItem(revealLibraryItem)

        if let folder = StudioProjectLibrary.managedProjectFolder(for: viewModel.project.sourceVideoURL) {
            menu.addItem(.separator())
            let deleteItem = NSMenuItem(title: "删除当前工程源素材…", action: #selector(menuDeleteCurrentProject(_:)), keyEquivalent: "")
            deleteItem.target = self
            deleteItem.representedObject = folder
            deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            menu.addItem(deleteItem)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 4), in: anchorView)
    }

    @objc private func menuImportExternalVideo() {
        presentImportPanel()
    }

    @objc private func menuOpenRecentProject(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? StudioProjectLibraryEntry else { return }
        viewModel.flushSaveNow()
        onOpenRecentProjectRequested?(entry)
    }

    /// 将导出成片写入系统剪贴板（文件引用，支持微信 / 飞书 / Slack / 访达直接 ⌘V 粘贴发送）。
    private func copyExportedFileToPasteboard(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            ToastPresenter.show("导出文件已被移动或删除", tone: .warning, category: .recordingAndStudio)
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        ToastPresenter.show("已复制成片：\(url.lastPathComponent)，可直接 ⌘V 粘贴", category: .recordingAndStudio)
    }

    @objc private func menuRevealSource() {
        NSWorkspace.shared.activateFileViewerSelecting([viewModel.project.sourceVideoURL])
    }

    @objc private func menuRevealProjectLibrary() {
        let root = StudioProjectLibrary.defaultRootDirectoryURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    @objc private func menuDeleteCurrentProject(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? URL, let win = window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除当前演播室工程源素材？"
        alert.informativeText = "将删除该工程的原始录屏、摄像头轨与工程配置以释放磁盘空间（已导出的成片不受影响）。"
        alert.addButton(withTitle: "删除源素材")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: win) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let deleteHandler = self.onDeleteCurrentProjectRequested
                self.didExportAtLeastOnce = true // 主动删除，不再弹防误关提示
                self.discard()
                deleteHandler?(folder)
            }
        }
    }

    private func presentImportPanel() {
        guard let win = window else { return }
        let openPanel = NSOpenPanel()
        openPanel.title = "导入视频或演播室工程"
        openPanel.prompt = "导入剪辑"
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        openPanel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .json]
        openPanel.beginSheetModal(for: win) { [weak self] response in
            guard response == .OK, let url = openPanel.url else { return }
            MainActor.assumeIsolated {
                self?.viewModel.flushSaveNow()
                self?.onOpenExternalFileRequested?(url)
            }
        }
    }

    // MARK: - 硬件合成导出流程（支持一键直出默认目录 & 另存为二次手动生成）

    private func suggestedExportFileName(extension ext: String) -> String {
        let base: String
        if let folder = StudioProjectLibrary.managedProjectFolder(for: viewModel.project.sourceVideoURL) {
            base = folder.lastPathComponent
        } else {
            let raw = viewModel.project.sourceVideoURL.deletingPathExtension().lastPathComponent
            base = raw.hasSuffix("-演播室") ? raw : "\(raw)-演播室"
        }
        return "\(base).\(ext)"
    }

    /// 一键高速导出到设置页默认保存目录（自动唯一化防覆盖，支持无限次二次生成）。
    private func startQuickExportFlow() {
        guard !viewModel.isExporting else { return }
        if viewModel.isPlaying { pausePlayback() }
        viewModel.flushSaveNow()

        let options = viewModel.currentExportOptions
        let ext = options.format.fileExtension
        let directory = defaultExportDirectoryProvider?()
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let targetURL = OutputPath.unique(base: directory.appendingPathComponent(suggestedExportFileName(extension: ext)))
        runExport(to: targetURL, options: options)
    }

    /// 「另存为…」手动自选导出目录与文件名。
    private func startSaveAsExportFlow() {
        guard !viewModel.isExporting else { return }
        if viewModel.isPlaying { pausePlayback() }
        viewModel.flushSaveNow()

        let options = viewModel.currentExportOptions
        let ext = options.format.fileExtension

        let savePanel = NSSavePanel()
        savePanel.title = "导出演播室成片"
        savePanel.nameFieldStringValue = suggestedExportFileName(extension: ext)
        savePanel.directoryURL = defaultExportDirectoryProvider?()
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        savePanel.allowedContentTypes = [ext == "gif" ? .gif : .mpeg4Movie]
        savePanel.canCreateDirectories = true

        guard let win = window else { return }
        savePanel.beginSheetModal(for: win) { [weak self] response in
            guard response == .OK, let targetURL = savePanel.url else { return }
            MainActor.assumeIsolated {
                self?.runExport(to: targetURL, options: options)
            }
        }
    }

    private func runExport(to url: URL, options: StudioExportOptions) {
        let project = viewModel.project
        var effectiveOptions = options
        if effectiveOptions.precomputedVoiceProfile == nil {
            effectiveOptions.precomputedVoiceProfile = cachedVoiceProfile
        }
        viewModel.setExportState(isExporting: true, progress: 0)

        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await StudioVideoExporter.export(
                    project: project,
                    to: url,
                    options: effectiveOptions,
                    progress: { [weak self] value in
                        Task { @MainActor [weak self] in
                            self?.viewModel.setExportState(isExporting: true, progress: value)
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.didExportAtLeastOnce = true
                self.viewModel.markExportCompleted(url: result.url)
                self.exportTask = nil
                self.onExportedFile?(result.url)
                IdleMemoryReclaimer.shared.schedule()
                // 演播室窗口当前可见时，底部导出坞已原地切换为「✓ 已导出 · 复制 / 访达」；仅窗口不可见时补一条全局气泡。
                if self.window?.isVisible != true {
                    ToastPresenter.show(
                        "演播室成片已导出：\(result.url.lastPathComponent)",
                        actionTitle: "复制文件 (⌘V)",
                        category: .recordingAndStudio
                    ) { [weak self] in
                        self?.copyExportedFileToPasteboard(result.url)
                    }
                }
            } catch is CancellationError {
                self.viewModel.setExportState(isExporting: false, progress: 0)
                self.exportTask = nil
                IdleMemoryReclaimer.shared.schedule()
            } catch {
                self.viewModel.setExportState(isExporting: false, progress: 0)
                self.exportTask = nil
                IdleMemoryReclaimer.shared.schedule()
                studioUILogger.error("演播室导出失败：\(error.localizedDescription, privacy: .public)")
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "演播室导出失败"
                alert.informativeText = error.localizedDescription
                if let win = self.window {
                    alert.beginSheetModal(for: win, completionHandler: nil)
                } else {
                    ToastPresenter.show("演播室导出失败：\(error.localizedDescription)", tone: .error, category: .recordingAndStudio)
                }
            }
        }
    }

    private func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
    }
}

// MARK: - 独立串行 GPU 渲染工作器（单槽最新帧合并，零队列积压与零内存峰值暴走）

private struct UncheckedPixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

private final class StudioRenderWorker: @unchecked Sendable {

    private struct State: Sendable {
        var isRunning = false
        var pendingJob: (@Sendable () -> Void)?
    }

    private let queue = DispatchQueue(label: "com.anshot.studio.preview-render", qos: .userInteractive)
    private let renderer = StudioFrameRenderer()
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func render(
        sourceCGImage: CGImage,
        cameraCGImage: CGImage?,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout,
        completion: @escaping @Sendable (CGImage?) -> Void
    ) {
        enqueueLatest { [self] in
            let image = autoreleasepool {
                self.renderer.renderImage(
                    sourceCGImage: sourceCGImage,
                    cameraCGImage: cameraCGImage,
                    evaluated: evaluated,
                    project: project,
                    layout: layout
                )
            }
            completion(image)
        }
    }

    func render(
        sourcePixelBuffer: CVPixelBuffer,
        cameraPixelBuffer: CVPixelBuffer?,
        evaluated: EvaluatedStudioFrame,
        project: RecordingStudioProject,
        layout: StudioCanvasLayout,
        completion: @escaping @Sendable (CGImage?) -> Void
    ) {
        let sourceBox = UncheckedPixelBufferBox(buffer: sourcePixelBuffer)
        let cameraBox = cameraPixelBuffer.map(UncheckedPixelBufferBox.init(buffer:))
        enqueueLatest { [self] in
            let image = autoreleasepool {
                self.renderer.renderImage(
                    sourcePixelBuffer: sourceBox.buffer,
                    cameraPixelBuffer: cameraBox?.buffer,
                    evaluated: evaluated,
                    project: project,
                    layout: layout
                )
            }
            completion(image)
        }
    }

    func purgeCaches() {
        lock.withLock { $0.pendingJob = nil }
        queue.async { [self] in
            self.renderer.purgeCaches()
        }
    }

    /// 单槽最新帧覆盖合并：渲染线程正忙时直接丢弃未开始执行的旧帧并释放其 `CVPixelBuffer`。
    private func enqueueLatest(_ job: @escaping @Sendable () -> Void) {
        let shouldStart = lock.withLock { state -> Bool in
            state.pendingJob = job
            if state.isRunning {
                return false
            }
            state.isRunning = true
            return true
        }
        guard shouldStart else { return }
        queue.async { [self] in
            self.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            let next = lock.withLock { state -> (@Sendable () -> Void)? in
                if let job = state.pendingJob {
                    state.pendingJob = nil
                    return job
                }
                state.isRunning = false
                return nil
            }
            guard let next else { return }
            next()
        }
    }
}

/// 复用长生命周期的静止帧解码器（避免拖动时间轴每帧新建/销毁 `AVURLAsset` 与解码器）。
private final class StudioStaticFrameDecoder: @unchecked Sendable {

    private let queue = DispatchQueue(label: "com.anshot.studio.static-decode", qos: .userInitiated)
    private var mainGenerator: AVAssetImageGenerator?
    private var cameraGenerator: AVAssetImageGenerator?
    private var mainDuration: TimeInterval = 0
    private var cameraDuration: TimeInterval = 0
    private var configGeneration: Int = 0
    private var durationLoadTask: Task<Void, Never>?

    func configure(sourceURL: URL, cameraURL: URL?) {
        queue.async { [self] in
            self.configGeneration &+= 1
            let generation = self.configGeneration
            self.durationLoadTask?.cancel()
            self.mainGenerator?.cancelAllCGImageGeneration()
            self.cameraGenerator?.cancelAllCGImageGeneration()
            self.mainGenerator = Self.makeGenerator(url: sourceURL, maxPixelSize: 1440)
            self.cameraGenerator = cameraURL.flatMap { Self.makeGenerator(url: $0, maxPixelSize: 720) }
            self.mainDuration = 0
            self.cameraDuration = 0

            // 使用现代异步 `load(.duration)` 加载精确媒体时长，避免 macOS 13+ 同步 `asset.duration` 废弃告警。
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let mainDur = await Self.loadSafeDuration(url: sourceURL)
                let camDur: TimeInterval
                if let cameraURL {
                    camDur = await Self.loadSafeDuration(url: cameraURL)
                } else {
                    camDur = 0
                }
                guard !Task.isCancelled, let self else { return }
                self.queue.async {
                    guard self.configGeneration == generation else { return }
                    self.mainDuration = mainDur
                    self.cameraDuration = camDur
                }
            }
            self.durationLoadTask = task
        }
    }

    func decodePair(at seconds: TimeInterval) async -> (main: CGImage?, camera: CGImage?) {
        let pendingLoad: Task<Void, Never>? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: self.durationLoadTask)
            }
        }
        await pendingLoad?.value
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let mainSec = Self.clampedTime(seconds, duration: self.mainDuration)
                let camSec = Self.clampedTime(seconds, duration: self.cameraDuration)
                let main = Self.decodeFrame(generator: self.mainGenerator, at: mainSec)
                let camera = Self.decodeFrame(generator: self.cameraGenerator, at: camSec)
                continuation.resume(returning: (main, camera))
            }
        }
    }

    func invalidate() {
        queue.async { [self] in
            self.configGeneration &+= 1
            self.durationLoadTask?.cancel()
            self.durationLoadTask = nil
            self.mainGenerator?.cancelAllCGImageGeneration()
            self.cameraGenerator?.cancelAllCGImageGeneration()
            self.mainGenerator = nil
            self.cameraGenerator = nil
            self.mainDuration = 0
            self.cameraDuration = 0
        }
    }

    private static func clampedTime(_ seconds: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let nonNegative = max(0, seconds.isFinite ? seconds : 0)
        guard duration > 0.08 else { return nonNegative }
        // 严密钳制在媒体真实尾帧安全边界内，杜绝尾帧越界触发 AVFoundation -11832 返回 nil 导致画面或摄像头消失
        return min(nonNegative, max(0, duration - 0.05))
    }

    private static func decodeFrame(generator: AVAssetImageGenerator?, at seconds: TimeInterval) -> CGImage? {
        guard let generator else { return nil }
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        var actual = CMTime.zero
        if let tight = autoreleasepool(invoking: { try? generator.copyCGImage(at: cmTime, actualTime: &actual) }) {
            return tight
        }
        // 小容差未命中关键帧或首尾微偏移时，自动退一步放宽容差抓取最近有效帧
        let prevBefore = generator.requestedTimeToleranceBefore
        let prevAfter = generator.requestedTimeToleranceAfter
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        defer {
            generator.requestedTimeToleranceBefore = prevBefore
            generator.requestedTimeToleranceAfter = prevAfter
        }
        return autoreleasepool {
            try? generator.copyCGImage(at: cmTime, actualTime: &actual)
        }
    }

    private static func makeGenerator(url: URL, maxPixelSize: CGFloat) -> AVAssetImageGenerator? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)
        gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        return gen
    }

    private static func loadSafeDuration(url: URL) async -> TimeInterval {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let asset = AVURLAsset(url: url)
        guard let loaded = try? await asset.load(.duration) else { return 0 }
        let sec = loaded.seconds
        return (sec.isFinite && sec > 0) ? sec : 0
    }
}

// MARK: - 中央实时预览舞台（硬件 CALayer 零 CPU 重绘 + 支持点击锁定手动定点焦点）

@MainActor
private final class StudioPreviewStageView: NSView {

    var onCanvasFocusDragBegan: (() -> Void)?
    var onCanvasClickNormalizedSourcePoint: ((NormalizedPoint) -> Void)?
    var onCanvasFocusDragEnded: (() -> Void)?
    var onCameraCornerDragBegan: (() -> Void)?
    var onCameraCornerChanged: ((CameraBubbleCorner) -> Void)?
    var onCameraCornerDragEnded: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onFileDropped: ((URL) -> Void)?

    private var isDraggingFocus = false
    private var isDraggingCameraBubble = false
    private var hoveredDropCorner: CameraBubbleCorner?

    private var renderedImage: CGImage?
    private var currentEvaluated: EvaluatedStudioFrame?
    private var currentLayout: StudioCanvasLayout?
    private var manualFocusPoint: NormalizedPoint?
    private var draggableCameraRectInCanvas: CGRect?

    private let stagePadding: CGFloat = 20
    private let shadowLayer = CALayer()
    private let imageLayer = CALayer()
    private let focusOverlay = FocusReticleOverlayView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        registerForDraggedTypes([.fileURL])

        // 硬件阴影层与硬件图像直显层：60fps 播放只需替换 `imageLayer.contents`，
        // 彻底避免主线程每 16ms 在 CPU 上重算 `blur: 24` 阴影与整图软件缩放！
        shadowLayer.masksToBounds = false
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.22
        shadowLayer.shadowRadius = 16
        shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
        shadowLayer.zPosition = 1
        layer?.addSublayer(shadowLayer)

        imageLayer.cornerRadius = 11
        imageLayer.cornerCurve = .continuous
        imageLayer.masksToBounds = true
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        imageLayer.borderWidth = 0.75
        imageLayer.zPosition = 2
        layer?.addSublayer(imageLayer)

        focusOverlay.wantsLayer = true
        focusOverlay.layer?.zPosition = 10
        focusOverlay.isHidden = true
        focusOverlay.translatesAutoresizingMaskIntoConstraints = false
        focusOverlay.drawHandler = { [weak self] ctx in
            self?.drawManualFocusOverlay(in: ctx)
        }
        addSubview(focusOverlay)
        NSLayoutConstraint.activate([
            focusOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            focusOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            focusOverlay.topAnchor.constraint(equalTo: topAnchor),
            focusOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = AnShotTheme.stageBackground.cgColor
            imageLayer.borderColor = AnShotTheme.stageBorder.cgColor
        }
    }

    override func layout() {
        super.layout()
        updateImageLayerGeometry()
        if !focusOverlay.isHidden {
            focusOverlay.needsDisplay = true
        }
    }

    func setRenderedImage(
        _ image: CGImage,
        evaluated: EvaluatedStudioFrame,
        layout: StudioCanvasLayout,
        manualFocusPoint: NormalizedPoint?,
        draggableCameraRectInCanvas: CGRect? = nil
    ) {
        let aspectChanged = (self.currentLayout?.canvasSize != layout.canvasSize) || (self.renderedImage == nil)
        let cameraRectChanged = self.draggableCameraRectInCanvas != draggableCameraRectInCanvas
        self.renderedImage = image
        self.currentEvaluated = evaluated
        self.currentLayout = layout
        self.manualFocusPoint = manualFocusPoint
        self.draggableCameraRectInCanvas = draggableCameraRectInCanvas

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if aspectChanged {
            updateImageLayerGeometry()
        }
        imageLayer.contents = image
        CATransaction.commit()

        if cameraRectChanged {
            window?.invalidateCursorRects(for: self)
        }
        let hasOverlay = (manualFocusPoint != nil) || isDraggingCameraBubble
        focusOverlay.isHidden = !hasOverlay
        if hasOverlay {
            focusOverlay.needsDisplay = true
        }
    }

    func updateOverlayMetadata(
        evaluated: EvaluatedStudioFrame,
        layout: StudioCanvasLayout,
        manualFocusPoint: NormalizedPoint?,
        draggableCameraRectInCanvas: CGRect? = nil
    ) {
        let changedManual = (self.manualFocusPoint == nil) != (manualFocusPoint == nil)
        let aspectChanged = self.currentLayout?.canvasSize != layout.canvasSize
        let cameraRectChanged = self.draggableCameraRectInCanvas != draggableCameraRectInCanvas
        self.currentEvaluated = evaluated
        self.currentLayout = layout
        self.manualFocusPoint = manualFocusPoint
        self.draggableCameraRectInCanvas = draggableCameraRectInCanvas
        if aspectChanged {
            updateImageLayerGeometry()
        }
        if changedManual || cameraRectChanged {
            window?.invalidateCursorRects(for: self)
        }
        let hasOverlay = (manualFocusPoint != nil) || isDraggingCameraBubble
        focusOverlay.isHidden = !hasOverlay
        if hasOverlay {
            focusOverlay.needsDisplay = true
        }
    }

    private func updateImageLayerGeometry() {
        let drawRect = imageDrawRect()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if drawRect.width > 4, drawRect.height > 4, renderedImage != nil {
            shadowLayer.isHidden = false
            imageLayer.isHidden = false
            shadowLayer.frame = drawRect
            shadowLayer.shadowPath = ContinuousCornerClip.continuousRoundedPath(
                in: CGRect(origin: .zero, size: drawRect.size),
                cornerRadius: 11
            )
            imageLayer.frame = drawRect
        } else {
            shadowLayer.isHidden = true
            imageLayer.isHidden = true
        }
        CATransaction.commit()
    }

    /// 渲染成片在舞台视图中的等比居中矩形（AppKit 左下原点）。
    private func imageDrawRect() -> CGRect {
        let avail = bounds.insetBy(dx: stagePadding, dy: stagePadding)
        guard avail.width > 10, avail.height > 10 else { return .zero }
        let aspect: CGFloat
        if let layout = currentLayout, layout.canvasSize.height > 0 {
            aspect = layout.canvasSize.width / layout.canvasSize.height
        } else if let img = renderedImage, img.height > 0 {
            aspect = CGFloat(img.width) / CGFloat(img.height)
        } else {
            aspect = 16.0 / 9.0
        }
        let fitW: CGFloat
        let fitH: CGFloat
        if avail.width / avail.height >= aspect {
            fitH = avail.height
            fitW = fitH * aspect
        } else {
            fitW = avail.width
            fitH = fitW / aspect
        }
        return CGRect(
            x: (avail.midX - fitW * 0.5).rounded(),
            y: (avail.midY - fitH * 0.5).rounded(),
            width: fitW.rounded(),
            height: fitH.rounded()
        )
    }

    private func cameraBubbleRectInView() -> CGRect? {
        guard let camCanvasRect = draggableCameraRectInCanvas,
              let layout = currentLayout,
              layout.canvasSize.width > 1, layout.canvasSize.height > 1 else {
            return nil
        }
        let drawRect = imageDrawRect()
        guard drawRect.width > 4, drawRect.height > 4 else { return nil }
        return CGRect(
            x: drawRect.minX + (camCanvasRect.minX / layout.canvasSize.width) * drawRect.width,
            y: drawRect.minY + (camCanvasRect.minY / layout.canvasSize.height) * drawRect.height,
            width: (camCanvasRect.width / layout.canvasSize.width) * drawRect.width,
            height: (camCanvasRect.height / layout.canvasSize.height) * drawRect.height
        )
    }

    override func resetCursorRects() {
        if let camRect = cameraBubbleRectInView() {
            addCursorRect(camRect, cursor: .openHand)
        }
        if manualFocusPoint != nil {
            addCursorRect(imageDrawRect(), cursor: .crosshair)
        }
    }

    private func drawManualFocusOverlay(in ctx: CGContext) {
        let drawRect = imageDrawRect()
        guard drawRect.width > 4, drawRect.height > 4 else { return }

        // 1. 拖拽摄像头气泡换角时：在画布四角绘制半透明磁吸落点靶框与当前命中角高亮反馈
        if isDraggingCameraBubble {
            drawCameraCornerSnapOverlay(in: ctx, drawRect: drawRect)
            return
        }

        guard let focus = manualFocusPoint,
              let eval = currentEvaluated,
              let layout = currentLayout,
              layout.canvasSize.width > 0, layout.canvasSize.height > 0 else {
            return
        }

        let vp = RecordingCameraEngine.projectPoint(focus, into: eval.cropRectNormalized)
        let contentRectInView = CGRect(
            x: drawRect.minX + (layout.contentRectCG.minX / layout.canvasSize.width) * drawRect.width,
            y: drawRect.minY + (layout.contentRectCG.minY / layout.canvasSize.height) * drawRect.height,
            width: (layout.contentRectCG.width / layout.canvasSize.width) * drawRect.width,
            height: (layout.contentRectCG.height / layout.canvasSize.height) * drawRect.height
        )
        let cx = contentRectInView.minX + CGFloat(vp.x) * contentRectInView.width
        let cy = contentRectInView.minY + CGFloat(1.0 - vp.y) * contentRectInView.height
        if contentRectInView.insetBy(dx: -10, dy: -10).contains(CGPoint(x: cx, y: cy)) {
            drawFocusReticle(at: CGPoint(x: cx, y: cy), in: ctx)
        }

        let tipAttr = NSAttributedString(string: "手动定点模式 · 点击或拖拽画面锁定焦点", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ])
        let ts = tipAttr.size()
        let pill = CGRect(
            x: bounds.midX - (ts.width + 20) * 0.5,
            y: bounds.maxY - 34,
            width: ts.width + 20,
            height: 22
        )
        AnShotTheme.fillRoundedRect(pill, radius: 11, color: NSColor.black.withAlphaComponent(0.62), in: ctx)
        tipAttr.draw(at: CGPoint(x: pill.midX - ts.width * 0.5, y: pill.midY - ts.height * 0.5))
    }

    private func drawCameraCornerSnapOverlay(in ctx: CGContext, drawRect: CGRect) {
        let inset = max(14, min(drawRect.width, drawRect.height) * 0.045)
        let boxH = max(44, min(88, drawRect.height * 0.22))
        let boxW = boxH * 1.12
        let corners: [(CameraBubbleCorner, CGRect)] = [
            (.topLeft, CGRect(x: drawRect.minX + inset, y: drawRect.maxY - inset - boxH, width: boxW, height: boxH)),
            (.topRight, CGRect(x: drawRect.maxX - inset - boxW, y: drawRect.maxY - inset - boxH, width: boxW, height: boxH)),
            (.bottomLeft, CGRect(x: drawRect.minX + inset, y: drawRect.minY + inset, width: boxW, height: boxH)),
            (.bottomRight, CGRect(x: drawRect.maxX - inset - boxW, y: drawRect.minY + inset, width: boxW, height: boxH))
        ]
        for (corner, rect) in corners {
            let isTarget = (corner == hoveredDropCorner)
            let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 12)
            ctx.saveGState()
            ctx.addPath(path)
            let fill = isTarget
                ? AnShotTheme.accent.withAlphaComponent(0.24)
                : NSColor.black.withAlphaComponent(0.20)
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()

            ctx.addPath(path)
            if !isTarget {
                ctx.setLineDash(phase: 0, lengths: [5, 4])
            }
            ctx.setStrokeColor(
                isTarget
                    ? AnShotTheme.accent.withAlphaComponent(0.96).cgColor
                    : NSColor.white.withAlphaComponent(0.55).cgColor
            )
            ctx.setLineWidth(isTarget ? 2.4 : 1.3)
            ctx.strokePath()
            ctx.restoreGState()

            let label = NSAttributedString(string: corner.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: isTarget ? .semibold : .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(isTarget ? 0.98 : 0.78)
            ])
            let ls = label.size()
            label.draw(at: CGPoint(x: rect.midX - ls.width * 0.5, y: rect.midY - ls.height * 0.5))
        }

        let tipAttr = NSAttributedString(string: "拖向画布四角即可切换摄像头停靠位置", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ])
        let ts = tipAttr.size()
        let pill = CGRect(
            x: bounds.midX - (ts.width + 20) * 0.5,
            y: bounds.maxY - 34,
            width: ts.width + 20,
            height: 22
        )
        AnShotTheme.fillRoundedRect(pill, radius: 11, color: NSColor.black.withAlphaComponent(0.68), in: ctx)
        tipAttr.draw(at: CGPoint(x: pill.midX - ts.width * 0.5, y: pill.midY - ts.height * 0.5))
    }

    private final class FocusReticleOverlayView: NSView {
        var drawHandler: ((CGContext) -> Void)?
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            drawHandler?(ctx)
        }
    }

    private func drawFocusReticle(at center: CGPoint, in ctx: CGContext) {
        let radius: CGFloat = 14
        let ringRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        ctx.saveGState()
        ctx.setFillColor(NSColor.systemOrange.withAlphaComponent(0.18).cgColor)
        ctx.fillEllipse(in: ringRect)
        ctx.setStrokeColor(NSColor.systemOrange.cgColor)
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: ringRect)

        // 十字细线
        ctx.move(to: CGPoint(x: center.x - 6, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x + 6, y: center.y))
        ctx.move(to: CGPoint(x: center.x, y: center.y - 6))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y + 6))
        ctx.strokePath()
        ctx.restoreGState()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractSupportedDroppedURL(from: sender) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = extractSupportedDroppedURL(from: sender) else { return false }
        onFileDropped?(url)
        return true
    }

    private func extractSupportedDroppedURL(from info: NSDraggingInfo) -> URL? {
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return nil
        }
        return urls.first { url in
            let ext = url.pathExtension.lowercased()
            return ext == "mp4" || ext == "mov" || url.lastPathComponent.hasSuffix(RecordingStudioProject.sidecarSuffix)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onTogglePlay?()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        // 优先命中画布内摄像头气泡：直接按住即可拖拽磁吸切换四角，不误触发手动定点缩放！
        if let camRect = cameraBubbleRectInView(), camRect.insetBy(dx: -4, dy: -4).contains(pt) {
            isDraggingCameraBubble = true
            let drawRect = imageDrawRect()
            hoveredDropCorner = cornerForPoint(pt, in: drawRect)
            focusOverlay.isHidden = false
            focusOverlay.needsDisplay = true
            onCameraCornerDragBegan?()
            NSCursor.closedHand.set()
            return
        }
        isDraggingFocus = true
        onCanvasFocusDragBegan?()
        handleFocusPointerEvent(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isDraggingCameraBubble {
            let pt = convert(event.locationInWindow, from: nil)
            let drawRect = imageDrawRect()
            guard drawRect.width > 4, drawRect.height > 4 else { return }
            let targetCorner = cornerForPoint(pt, in: drawRect)
            if hoveredDropCorner != targetCorner {
                hoveredDropCorner = targetCorner
                focusOverlay.needsDisplay = true
            }
            onCameraCornerChanged?(targetCorner)
            return
        }
        guard isDraggingFocus else { return }
        handleFocusPointerEvent(event)
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingCameraBubble {
            isDraggingCameraBubble = false
            hoveredDropCorner = nil
            focusOverlay.isHidden = (manualFocusPoint == nil)
            focusOverlay.needsDisplay = true
            onCameraCornerDragEnded?()
            window?.invalidateCursorRects(for: self)
            NSCursor.arrow.set()
            return
        }
        guard isDraggingFocus else { return }
        isDraggingFocus = false
        onCanvasFocusDragEnded?()
    }

    private func cornerForPoint(_ pt: CGPoint, in drawRect: CGRect) -> CameraBubbleCorner {
        let isLeft = pt.x < drawRect.midX
        let isTop = pt.y > drawRect.midY
        switch (isLeft, isTop) {
        case (true, true):   return .topLeft
        case (false, true):  return .topRight
        case (true, false):  return .bottomLeft
        case (false, false): return .bottomRight
        }
    }

    private func handleFocusPointerEvent(_ event: NSEvent) {
        guard let eval = currentEvaluated,
              let layout = currentLayout,
              layout.canvasSize.width > 0, layout.canvasSize.height > 0 else {
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let drawRect = imageDrawRect()
        let contentRectInView = CGRect(
            x: drawRect.minX + (layout.contentRectCG.minX / layout.canvasSize.width) * drawRect.width,
            y: drawRect.minY + (layout.contentRectCG.minY / layout.canvasSize.height) * drawRect.height,
            width: (layout.contentRectCG.width / layout.canvasSize.width) * drawRect.width,
            height: (layout.contentRectCG.height / layout.canvasSize.height) * drawRect.height
        )
        guard contentRectInView.contains(pt),
              contentRectInView.width > 1, contentRectInView.height > 1 else {
            return
        }

        // 将点击点从 AppKit（左下原点）转到缩放视口归一化（左上原点），再反算回源视频归一化坐标
        let vpX = Double((pt.x - contentRectInView.minX) / contentRectInView.width)
        let vpY = Double(1.0 - (pt.y - contentRectInView.minY) / contentRectInView.height)
        let sourcePoint = RecordingCameraEngine.unproject(
            viewportPoint: NormalizedPoint(x: vpX, y: vpY),
            from: eval.cropRectNormalized
        )
        onCanvasClickNormalizedSourcePoint?(sourcePoint)
    }
}

/// 顶栏可拖拽移动窗口区域。
private final class StudioWindowDragBarView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 承托视频舞台的大圆角托盘（与设置窗 stageRadius / stageBorder 100% 同源）。
private final class StudioStageTrayView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = AnShotTheme.stageRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.stageBackground.cgColor
        layer?.borderColor = AnShotTheme.stageBorder.cgColor
    }
}

private extension RecordingCameraEngine {
    /// 静态投影便捷方法：将源图归一化坐标投影到缩放裁剪矩形内。
    static func projectPoint(_ sourcePoint: NormalizedPoint, into cropRect: CGRect) -> NormalizedPoint {
        let w = max(1e-6, Double(cropRect.width))
        let h = max(1e-6, Double(cropRect.height))
        return NormalizedPoint(
            x: (sourcePoint.x - Double(cropRect.minX)) / w,
            y: (sourcePoint.y - Double(cropRect.minY)) / h
        )
    }
}
