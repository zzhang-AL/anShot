//
//  RecordingStudioViewModel.swift
//  AnShotUI
//
//  录屏演播室状态机、非破坏性编辑操作、撤销/重做栈与 sidecar 防抖落盘。
//

import AnShotCapture
import AnShotCore
import Foundation

/// 演播室检查器当前选中的标签页（四页各司其职：画布 / 运镜 / 镜头 / 声音）。
public enum StudioInspectorTab: Int, CaseIterable, Sendable {
    case canvas = 0
    case motionAndCursor = 1
    case camera = 2
    case audio = 3

    public var title: String {
        switch self {
        case .canvas:          return "画布"
        case .motionAndCursor: return "运镜"
        case .camera:          return "镜头"
        case .audio:           return "声音"
        }
    }
}

/// 演播室导出预设分辨率档位。
public enum StudioExportResolution: Int, CaseIterable, Sendable {
    case original = 0
    case uhd2K = 1
    case hd1080p = 2

    public var title: String {
        switch self {
        case .original: return "原始分辨率"
        case .uhd2K:    return "2K (2560px)"
        case .hd1080p:  return "1080p (1920px)"
        }
    }

    public var maxLongSide: Int? {
        switch self {
        case .original: return nil
        case .uhd2K:    return 2560
        case .hd1080p:  return 1920
        }
    }
}

/// 演播室主状态模型（主线程独占，所有编辑操作均为纯值快照变更）。
@MainActor
public final class RecordingStudioViewModel {

    // MARK: - 状态

    public private(set) var project: RecordingStudioProject
    public private(set) var selectedZoomID: UUID?
    public private(set) var currentSourceTime: TimeInterval
    public private(set) var isPlaying = false
    public private(set) var activeTab: StudioInspectorTab = .canvas

    /// 导出选项（纯 UI 状态，不写入工程 JSON）。
    public var exportFormatIndex: Int = 0 // 0 = MP4 H.264, 1 = MP4 HEVC, 2 = GIF
    public var exportResolution: StudioExportResolution = .original
    public var exportFrameRate: Int = 60

    public private(set) var isExporting = false
    public private(set) var exportProgress: Double = 0
    /// 最近一次成功导出的成片路径（供「一键复制到剪贴板」直接粘贴发送）。
    public private(set) var lastExportedURL: URL?

    // MARK: - 派生缓存（随工程改动自动失效重建）

    private var cachedEngine: RecordingCameraEngine?
    private var cachedTimeline: StudioTimelineMap?

    /// 撤销 / 重做历史栈（`telemetry` 底层采用 COW 共享存储，60 步快照仅增几十 KB 内存）。
    private var undoStack: [RecordingStudioProject] = []
    private var redoStack: [RecordingStudioProject] = []
    /// 拖拽/滑块/取色等连续手势开始时暂存的惰性事务起点：仅当后续真的产生可编辑变更时才入栈一次，
    /// 彻底杜绝点击未拖动产生的幽灵快照与高频 `mouseDragged` 挤爆撤销栈。
    private var pendingUndoSnapshot: RecordingStudioProject?
    private let maxUndoDepth = 60
    private var saveTask: Task<Void, Never>?
    private let sidecarURL: URL?

    /// 精确缓存失效范围：调整画布/圆角/光标/音频时绝不无谓重建整段 60Hz 镜头物理引擎！
    private struct InvalidationScope: OptionSet {
        let rawValue: Int
        static let cameraEngine = InvalidationScope(rawValue: 1 << 0)
        static let timeline     = InvalidationScope(rawValue: 1 << 1)
        static let audioMix     = InvalidationScope(rawValue: 1 << 2)
        static let visualFrame  = InvalidationScope(rawValue: 1 << 3)
        static let all: InvalidationScope = [.cameraEngine, .timeline, .audioMix, .visualFrame]
    }

    // MARK: - 回调

    public var onProjectChanged: (() -> Void)?
    /// 仅当音频增益或静音状态真正变化时触发，避免调整圆角/缩放时反复重建 `AVMutableAudioMix`。
    public var onAudioMixChanged: (() -> Void)?
    public var onSelectionChanged: (() -> Void)?
    public var onPlayheadChanged: ((TimeInterval) -> Void)?
    public var onPlaybackStateChanged: ((Bool) -> Void)?
    public var onExportStateChanged: ((Bool, Double) -> Void)?

    public init(project: RecordingStudioProject, sidecarURL: URL? = nil) {
        self.project = project
        self.sidecarURL = sidecarURL ?? RecordingStudioProject.sidecarURL(forVideoURL: project.sourceVideoURL)
        self.currentSourceTime = project.trimStart
        self.exportFrameRate = project.telemetry.frameRate >= 45 ? 60 : 30
        self.selectedZoomID = project.zoomSegments.first?.id
    }

    // MARK: - 派生查询

    #if DEBUG
    /// 用于诊断/性能测试验证缓存引擎是否被保留复用。
    var engineRebuildCountForTesting: Int = 0
    #endif

    public var cameraEngine: RecordingCameraEngine {
        if let cachedEngine { return cachedEngine }
        let engine = RecordingCameraEngine(project: project)
        cachedEngine = engine
        #if DEBUG
        engineRebuildCountForTesting += 1
        #endif
        return engine
    }

    public var timelineMap: StudioTimelineMap {
        if let cachedTimeline { return cachedTimeline }
        let map = StudioTimelineMap(project: project)
        cachedTimeline = map
        return map
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var selectedZoomSegment: ZoomSegment? {
        guard let id = selectedZoomID else { return nil }
        return project.zoomSegments.first { $0.id == id }
    }

    /// 构造当前导出参数。
    public var currentExportOptions: StudioExportOptions {
        let format: StudioExportFormat
        switch exportFormatIndex {
        case 1:
            format = .mp4(codec: .hevc)
        case 2:
            format = .gif(GIFSettings(
                frameRate: 12,
                maximumDuration: max(15, timelineMap.outputDuration),
                maximumPixelDimension: min(1600, exportResolution.maxLongSide ?? 1200)
            ))
        default:
            format = .mp4(codec: .h264)
        }
        return StudioExportOptions(
            format: format,
            maxLongSide: exportResolution.maxLongSide,
            frameRate: exportFrameRate
        )
    }

    // MARK: - 播放与时间头控制

    public func setCurrentSourceTime(_ time: TimeInterval, notify: Bool = true) {
        let clamped = min(max(0, project.telemetry.duration), max(0, time))
        currentSourceTime = clamped
        if notify {
            onPlayheadChanged?(clamped)
        }
    }

    public func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        onPlaybackStateChanged?(playing)
    }

    public func setActiveTab(_ tab: StudioInspectorTab) {
        guard activeTab != tab else { return }
        activeTab = tab
        onSelectionChanged?()
    }

    public func setExportState(isExporting: Bool, progress: Double) {
        self.isExporting = isExporting
        self.exportProgress = min(1.0, max(0.0, progress))
        onExportStateChanged?(self.isExporting, self.exportProgress)
    }

    public func markExportCompleted(url: URL) {
        self.lastExportedURL = url
        self.isExporting = false
        self.exportProgress = 1.0
        onExportStateChanged?(false, 1.0)
    }

    // MARK: - 缩放运镜编辑

    public func selectZoom(id: UUID?) {
        guard selectedZoomID != id else { return }
        selectedZoomID = id
        onSelectionChanged?()
    }

    /// 在指定时刻添加一段新的缩放运镜（默认跟随鼠标移动，2.4 秒）。
    @discardableResult
    public func addZoomSegment(
        at sourceTime: TimeInterval? = nil,
        focusMode: ZoomFocusMode = .followCursor,
        scale: Double = ZoomSegment.defaultScale,
        recordUndo: Bool = true
    ) -> ZoomSegment {
        let total = max(1.0, project.telemetry.duration)
        let center = sourceTime ?? currentSourceTime
        let halfSpan = min(1.2, total * 0.25)
        var start = max(project.trimStart, center - halfSpan * 0.4)
        let end = min(project.trimEnd, start + max(ZoomSegment.minimumDuration, halfSpan * 2.0))
        if end - start < ZoomSegment.minimumDuration {
            start = max(0, end - ZoomSegment.minimumDuration)
        }
        let seg = ZoomSegment(
            startTime: start,
            endTime: end,
            scale: scale,
            focusMode: focusMode,
            isAutoGenerated: false
        )
        mutateProject(recordUndo: recordUndo, invalidating: [.cameraEngine, .visualFrame]) { p in
            p.zoomSegments.append(seg)
            p.zoomSegments.sort { $0.startTime < $1.startTime }
        }
        selectedZoomID = seg.id
        onSelectionChanged?()
        return seg
    }

    /// 删除指定或当前选中的缩放片段。
    public func deleteZoom(id explicitID: UUID? = nil) {
        guard let targetID = explicitID ?? selectedZoomID else { return }
        guard project.zoomSegments.contains(where: { $0.id == targetID }) else { return }
        mutateProject(invalidating: [.cameraEngine, .visualFrame]) { p in
            p.zoomSegments.removeAll { $0.id == targetID }
        }
        if selectedZoomID == targetID {
            selectedZoomID = project.zoomSegments.first?.id
            onSelectionChanged?()
        }
    }

    /// 更新指定缩放片段的起止时间（时间轴拖拽，支持不频繁入撤销栈）。
    public func updateZoomTiming(
        id: UUID,
        startTime: TimeInterval,
        endTime: TimeInterval,
        recordUndo: Bool = false
    ) {
        let maxDur = max(ZoomSegment.minimumDuration, project.telemetry.duration)
        let clampedStart = min(maxDur - ZoomSegment.minimumDuration, max(0, startTime))
        let clampedEnd = min(maxDur, max(clampedStart + ZoomSegment.minimumDuration, endTime))
        mutateProject(recordUndo: recordUndo, invalidating: [.cameraEngine, .visualFrame]) { p in
            guard let idx = p.zoomSegments.firstIndex(where: { $0.id == id }) else { return }
            p.zoomSegments[idx].startTime = clampedStart
            p.zoomSegments[idx].endTime = clampedEnd
            p.zoomSegments[idx].isAutoGenerated = false
        }
    }

    /// 更新当前选中缩放片段的倍率、聚焦模式或缓动速度。
    public func updateSelectedZoom(
        scale: Double? = nil,
        focusMode: ZoomFocusMode? = nil,
        easeIn: TimeInterval? = nil,
        easeOut: TimeInterval? = nil,
        recordUndo: Bool = true
    ) {
        guard let id = selectedZoomID else { return }
        mutateProject(recordUndo: recordUndo, invalidating: [.cameraEngine, .visualFrame]) { p in
            guard let idx = p.zoomSegments.firstIndex(where: { $0.id == id }) else { return }
            if let scale {
                p.zoomSegments[idx].scale = min(
                    ZoomSegment.scaleRange.upperBound,
                    max(ZoomSegment.scaleRange.lowerBound, scale)
                )
            }
            if let focusMode {
                p.zoomSegments[idx].focusMode = focusMode
            }
            if let easeIn {
                p.zoomSegments[idx].easeInDuration = max(0.08, min(1.2, easeIn))
            }
            if let easeOut {
                p.zoomSegments[idx].easeOutDuration = max(0.08, min(1.2, easeOut))
            }
            p.zoomSegments[idx].isAutoGenerated = false
        }
    }

    /// 用户在预览画布上点击或拖拽指定焦点：自动切换为手动定点模式并锁定到该坐标。
    /// 连续拖拽时应先调用 `beginUndoTransaction()`，拖动期间传 `recordUndo: false`，松手调用 `endUndoTransaction()`。
    public func setManualFocusPointOnCanvas(_ sourcePoint: NormalizedPoint, recordUndo: Bool = true) {
        let clamped = sourcePoint.clamped
        // 优先作用于当前选中且覆盖播放头的段，其次是覆盖播放头的任意段，
        // 其次若用户正在「运镜」页编辑某个手动定点段则直接更新该段，否则在当前时刻新建一段手动定点缩放。
        if let id = selectedZoomID,
           let seg = project.zoomSegments.first(where: { $0.id == id }) {
            let currentlyCovers = currentSourceTime >= seg.startTime && currentSourceTime <= seg.endTime
            if currentlyCovers || (activeTab == .motionAndCursor && !seg.focusMode.isFollowCursor) {
                updateSelectedZoom(focusMode: .fixedPoint(clamped), recordUndo: recordUndo)
                return
            }
        }
        if let activeSeg = project.zoomSegments.first(where: {
            currentSourceTime >= $0.startTime && currentSourceTime <= $0.endTime
        }) {
            selectedZoomID = activeSeg.id
            onSelectionChanged?()
            updateSelectedZoom(focusMode: .fixedPoint(clamped), recordUndo: recordUndo)
            return
        }
        _ = addZoomSegment(at: currentSourceTime, focusMode: .fixedPoint(clamped), recordUndo: recordUndo)
    }

    /// 一键按遥测数据重新生成自动跟随缩放片段。
    public func regenerateAutoZooms() {
        let planned = AutoZoomPlanner.planSegments(from: project.telemetry)
        mutateProject(invalidating: [.cameraEngine, .visualFrame]) { p in
            p.zoomSegments = planned
        }
        selectedZoomID = planned.first?.id
        onSelectionChanged?()
    }

    // MARK: - 粗剪编辑（首尾 Trim + 中间 Cut）

    public func setTrimRange(start: TimeInterval, end: TimeInterval, recordUndo: Bool = false) {
        let total = max(StudioTimelineMap.minimumKeptDuration, project.telemetry.duration)
        let clampedStart = min(total - StudioTimelineMap.minimumKeptDuration, max(0, start))
        let clampedEnd = min(total, max(clampedStart + StudioTimelineMap.minimumKeptDuration, end))
        mutateProject(recordUndo: recordUndo, invalidating: [.timeline, .cameraEngine, .visualFrame]) { p in
            p.trimStart = clampedStart
            p.trimEnd = clampedEnd
        }
        if currentSourceTime < clampedStart {
            setCurrentSourceTime(clampedStart)
        } else if currentSourceTime > clampedEnd {
            setCurrentSourceTime(clampedEnd)
        }
    }

    /// 粗剪删除一段中间区间（例如删除当前播放头处的口误/停顿）。
    public func cutRange(start: TimeInterval, end: TimeInterval) {
        let candidate = StudioTimeRange(start: start, end: end)
        guard candidate.duration >= 0.1 else { return }
        mutateProject(invalidating: [.timeline, .visualFrame]) { p in
            p.cutRanges.append(candidate)
            let normalized = StudioTimelineMap(project: p)
            p.cutRanges = normalized.normalizedCuts
        }
        if let nextValid = timelineMap.nextKeptSourceTime(after: currentSourceTime) {
            if nextValid != currentSourceTime {
                setCurrentSourceTime(nextValid)
            }
        }
    }

    /// 在当前播放头位置快捷剪除一段（默认 1.2 秒，自动不超过保留区间）。
    public func cutAroundPlayhead(length: TimeInterval = 1.2) {
        let remaining = max(0, project.trimEnd - currentSourceTime)
        guard remaining > 0.35 else { return }
        let actualLen = min(length, max(0.25, remaining - 0.2))
        cutRange(start: currentSourceTime, end: currentSourceTime + actualLen)
    }

    /// 预览倍速（0.5× / 1× / 1.5× / 2×）。
    public private(set) var playbackRate: Float = 1.0
    public static let playbackRateOptions: [Float] = [0.5, 1.0, 1.5, 2.0]

    public func cyclePlaybackRate() -> Float {
        let idx = Self.playbackRateOptions.firstIndex(where: { abs($0 - playbackRate) < 0.01 }) ?? 1
        playbackRate = Self.playbackRateOptions[(idx + 1) % Self.playbackRateOptions.count]
        onPlaybackStateChanged?(isPlaying)
        return playbackRate
    }

    /// 自由调整某一段中间剪切区间的起止边界（用于时间轴拖拽删段手柄）。
    /// 返回规范化重排后的最新下标，供拖拽手势稳定追踪同一片段防止错改相邻段。
    @discardableResult
    public func updateCutRange(at index: Int, start: TimeInterval, end: TimeInterval, recordUndo: Bool = false) -> Int? {
        guard project.cutRanges.indices.contains(index) else { return nil }
        let safeStart = max(project.trimStart, min(project.trimEnd - 0.15, start))
        let safeEnd = max(safeStart + 0.15, min(project.trimEnd, end))
        let mid = (safeStart + safeEnd) * 0.5
        var resolvedIndex: Int?
        mutateProject(recordUndo: recordUndo, invalidating: [.timeline, .visualFrame]) { p in
            guard p.cutRanges.indices.contains(index) else { return }
            p.cutRanges[index] = StudioTimeRange(start: safeStart, end: safeEnd)
            let normalized = StudioTimelineMap(project: p)
            p.cutRanges = normalized.normalizedCuts
            resolvedIndex = p.cutRanges.firstIndex(where: { abs($0.start - safeStart) < 1e-4 && abs($0.end - safeEnd) < 1e-4 })
                ?? p.cutRanges.firstIndex(where: { $0.start <= mid + 1e-4 && $0.end >= mid - 1e-4 })
        }
        return resolvedIndex
    }

    /// 一键还原画布默认质感与留白设置。
    public func resetCanvasStyle() {
        mutateProject(invalidating: [.visualFrame]) { p in
            p.canvas = StudioCanvasStyle()
        }
    }

    /// 移除指定下标的中间剪切段（恢复被剪掉的画面）。
    public func removeCut(at index: Int) {
        guard project.cutRanges.indices.contains(index) else { return }
        mutateProject(invalidating: [.timeline, .visualFrame]) { p in
            p.cutRanges.remove(at: index)
        }
    }

    /// 重置全部首尾裁剪与中间剪切。
    public func resetTrimAndCuts() {
        mutateProject(invalidating: [.timeline, .cameraEngine, .visualFrame]) { p in
            p.trimStart = 0
            p.trimEnd = p.telemetry.duration
            p.cutRanges = []
        }
    }

    // MARK: - 样式与音频更新

    public func updateCanvas(_ transform: (inout StudioCanvasStyle) -> Void, recordUndo: Bool = true) {
        mutateProject(recordUndo: recordUndo, invalidating: [.visualFrame]) { p in
            transform(&p.canvas)
        }
    }

    public func updateCursor(_ transform: (inout StudioCursorStyle) -> Void, recordUndo: Bool = true) {
        mutateProject(recordUndo: recordUndo, invalidating: [.visualFrame]) { p in
            transform(&p.cursor)
        }
    }

    public func updateAudioMix(_ transform: (inout StudioAudioMix) -> Void, recordUndo: Bool = true) {
        mutateProject(recordUndo: recordUndo, invalidating: [.audioMix]) { p in
            transform(&p.audioMix)
        }
    }

    public func updateCameraOverlay(_ transform: (inout StudioCameraOverlayStyle) -> Void, recordUndo: Bool = true) {
        var probe = project.cameraOverlay
        transform(&probe)
        let needsEngineRebuild = probe.corner != project.cameraOverlay.corner
            || probe.shape != project.cameraOverlay.shape
            || probe.sizeRatio != project.cameraOverlay.sizeRatio
            || probe.shrinksDuringZoom != project.cameraOverlay.shrinksDuringZoom
            || probe.avoidsCursorProximity != project.cameraOverlay.avoidsCursorProximity
        let scope: InvalidationScope = needsEngineRebuild ? [.cameraEngine, .visualFrame] : [.visualFrame]
        mutateProject(recordUndo: recordUndo, invalidating: scope) { p in
            transform(&p.cameraOverlay)
        }
    }

    /// 在当前播放头处插入一段摄像头居中「主讲放大」片段（默认 3.0 秒，支持撤销）。
    public func addCameraSpotlightSegment(
        at sourceTime: TimeInterval? = nil,
        duration segmentDuration: TimeInterval = 3.0
    ) {
        let total = max(0.5, project.telemetry.duration)
        let start = min(max(project.trimStart, sourceTime ?? currentSourceTime), max(project.trimStart, project.trimEnd - 0.5))
        let end = min(project.trimEnd, min(total, start + max(0.8, segmentDuration)))
        guard end - start >= 0.4 else { return }
        let added = StudioTimeRange(start: start, end: end)
        mutateProject(invalidating: [.cameraEngine, .visualFrame]) { p in
            var merged = (p.cameraSpotlightRanges + [added]).sorted { $0.start < $1.start }
            var compact: [StudioTimeRange] = []
            for r in merged {
                if var last = compact.last, r.start <= last.end + 0.15 {
                    last.end = max(last.end, r.end)
                    compact[compact.count - 1] = last
                } else {
                    compact.append(r)
                }
            }
            merged = compact
            p.cameraSpotlightRanges = merged
        }
    }

    /// 清除全部摄像头居中「主讲放大」片段（恢复全程角落小气泡，支持撤销）。
    public func clearCameraSpotlightSegments() {
        guard !project.cameraSpotlightRanges.isEmpty else { return }
        mutateProject(invalidating: [.cameraEngine, .visualFrame]) { p in
            p.cameraSpotlightRanges = []
        }
    }

    /// 拖拽平移或左右伸缩时间轴上某一段摄像头居中「主讲放大」区间（支持惰性撤销事务）。
    /// 返回排序后的最新下标，供拖拽手势跨段移动时持续追踪同一片段。
    @discardableResult
    public func updateCameraSpotlightRange(
        at index: Int,
        start: TimeInterval,
        end: TimeInterval,
        recordUndo: Bool = false
    ) -> Int? {
        guard project.cameraSpotlightRanges.indices.contains(index) else { return nil }
        let safeStart = max(project.trimStart, min(project.trimEnd - 0.35, start))
        let safeEnd = max(safeStart + 0.35, min(project.trimEnd, end))
        var resolvedIndex: Int?
        mutateProject(recordUndo: recordUndo, invalidating: [.cameraEngine, .visualFrame]) { p in
            guard p.cameraSpotlightRanges.indices.contains(index) else { return }
            p.cameraSpotlightRanges[index] = StudioTimeRange(start: safeStart, end: safeEnd)
            p.cameraSpotlightRanges.sort { $0.start < $1.start }
            resolvedIndex = p.cameraSpotlightRanges.firstIndex(where: {
                abs($0.start - safeStart) < 1e-4 && abs($0.end - safeEnd) < 1e-4
            })
        }
        return resolvedIndex
    }

    /// 移除指定下标的摄像头主讲聚焦区间（支持撤销）。
    public func removeCameraSpotlightRange(at index: Int) {
        guard project.cameraSpotlightRanges.indices.contains(index) else { return }
        mutateProject(invalidating: [.cameraEngine, .visualFrame]) { p in
            p.cameraSpotlightRanges.remove(at: index)
        }
    }

    // MARK: - 局部变速快进片段编辑（2× / 4× / 8×）

    /// 在当前播放头位置添加一段局部快进变速片段（默认 2×、时长 2.4 秒，支持撤销）。
    @discardableResult
    public func addSpeedSegment(
        at sourceTime: TimeInterval? = nil,
        duration segmentDuration: TimeInterval = 2.4,
        rate: Double = 2.0
    ) -> StudioSpeedSegment? {
        let total = max(0.5, project.telemetry.duration)
        let center = sourceTime ?? currentSourceTime
        let start = min(max(project.trimStart, center), max(project.trimStart, project.trimEnd - StudioSpeedSegment.minimumDuration))
        let end = min(project.trimEnd, min(total, start + max(StudioSpeedSegment.minimumDuration, segmentDuration)))
        guard end - start >= StudioSpeedSegment.minimumDuration else { return nil }
        let seg = StudioSpeedSegment(startTime: start, endTime: end, rate: rate)
        mutateProject(invalidating: [.timeline, .visualFrame]) { p in
            p.speedSegments.append(seg)
            p.speedSegments.sort { $0.startTime < $1.startTime }
        }
        return seg
    }

    /// 自由调整局部变速片段起止时间或倍率（时间轴拖拽边界，支持惰性撤销事务）。
    public func updateSpeedSegment(
        id: UUID,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        rate: Double? = nil,
        recordUndo: Bool = false
    ) {
        guard project.speedSegments.contains(where: { $0.id == id }) else { return }
        let maxDur = max(StudioSpeedSegment.minimumDuration, project.telemetry.duration)
        mutateProject(recordUndo: recordUndo, invalidating: [.timeline, .visualFrame]) { p in
            guard let idx = p.speedSegments.firstIndex(where: { $0.id == id }) else { return }
            var seg = p.speedSegments[idx]
            if let s = startTime, let e = endTime {
                let cs = max(p.trimStart, min(maxDur - StudioSpeedSegment.minimumDuration, s))
                let ce = min(p.trimEnd, max(cs + StudioSpeedSegment.minimumDuration, e))
                seg.startTime = cs
                seg.endTime = ce
            }
            if let r = rate {
                seg.rate = min(StudioSpeedSegment.rateRange.upperBound, max(StudioSpeedSegment.rateRange.lowerBound, r))
            }
            p.speedSegments[idx] = seg
            p.speedSegments.sort { $0.startTime < $1.startTime }
        }
    }

    /// 双击变速片段循环切换常用快进倍率（1.5× → 2× → 4× → 8× → 1.5×，支持撤销）。
    public func cycleSpeedSegmentRate(id: UUID) {
        guard let current = project.speedSegments.first(where: { $0.id == id }) else { return }
        updateSpeedSegment(id: id, rate: current.nextPresetRate(), recordUndo: true)
    }

    /// 移除指定局部变速片段（恢复原速 1×，支持撤销）。
    public func removeSpeedSegment(id: UUID) {
        guard project.speedSegments.contains(where: { $0.id == id }) else { return }
        mutateProject(invalidating: [.timeline, .visualFrame]) { p in
            p.speedSegments.removeAll { $0.id == id }
        }
    }

    public func setCameraFollowSmoothing(_ value: Double, recordUndo: Bool = false) {
        let clamped = min(1.0, max(0.0, value))
        mutateProject(recordUndo: recordUndo, invalidating: [.cameraEngine, .visualFrame]) { p in
            p.cameraFollowSmoothing = clamped
        }
    }

    /// 开启一段连续手势撤销事务（惰性入栈：直到实际产生可编辑变更时才消费并压栈一次）。
    public func beginUndoTransaction() {
        pendingUndoSnapshot = project
    }

    /// 结束当前连续手势撤销事务（若全程未发生任何实质变更则静默丢弃，绝不产生空撤销步）。
    public func endUndoTransaction() {
        pendingUndoSnapshot = nil
    }

    /// 记录一次撤销事务起点（兼容旧调用方，转发至惰性事务 `beginUndoTransaction()`）。
    public func recordUndoCheckpoint() {
        beginUndoTransaction()
    }

    // MARK: - 撤销与重做

    public func undo() {
        pendingUndoSnapshot = nil
        var restored: RecordingStudioProject?
        while let candidate = undoStack.popLast() {
            if Self.hasEditableDifference(candidate, project) {
                restored = candidate
                break
            }
        }
        guard let previous = restored else {
            onProjectChanged?()
            return
        }
        if let top = redoStack.last, !Self.hasEditableDifference(top, project) {
            // 避免重做栈出现相邻重复快照
        } else {
            redoStack.append(project)
        }
        project = previous
        invalidateDerivedCaches(.all)
        reconcileSelectionAfterHistoryRestore()
        scheduleSidecarSave()
        onAudioMixChanged?()
        onProjectChanged?()
    }

    public func redo() {
        pendingUndoSnapshot = nil
        var restored: RecordingStudioProject?
        while let candidate = redoStack.popLast() {
            if Self.hasEditableDifference(candidate, project) {
                restored = candidate
                break
            }
        }
        guard let next = restored else {
            onProjectChanged?()
            return
        }
        if let top = undoStack.last, !Self.hasEditableDifference(top, project) {
            // 避免撤销栈出现相邻重复快照
        } else {
            undoStack.append(project)
        }
        project = next
        invalidateDerivedCaches(.all)
        reconcileSelectionAfterHistoryRestore()
        scheduleSidecarSave()
        onAudioMixChanged?()
        onProjectChanged?()
    }

    private func reconcileSelectionAfterHistoryRestore() {
        if let sel = selectedZoomID, !project.zoomSegments.contains(where: { $0.id == sel }) {
            selectedZoomID = project.zoomSegments.first?.id
            onSelectionChanged?()
        }
    }

    // MARK: - 释放与持久化

    public func flushSaveNow() {
        saveTask?.cancel()
        saveTask = nil
        if let sidecarURL {
            _ = try? project.saveSidecar(to: sidecarURL)
        }
    }

    public func discard() {
        flushSaveNow()
        cachedEngine = nil
        cachedTimeline = nil
        pendingUndoSnapshot = nil
        undoStack.removeAll()
        redoStack.removeAll()
        onProjectChanged = nil
        onAudioMixChanged = nil
        onSelectionChanged = nil
        onPlayheadChanged = nil
        onPlaybackStateChanged = nil
        onExportStateChanged = nil
    }

    // MARK: - 内部

    private static func hasEditableDifference(
        _ lhs: RecordingStudioProject,
        _ rhs: RecordingStudioProject
    ) -> Bool {
        lhs.canvas != rhs.canvas
            || lhs.cursor != rhs.cursor
            || lhs.audioMix != rhs.audioMix
            || lhs.cameraOverlay != rhs.cameraOverlay
            || lhs.cameraSpotlightRanges != rhs.cameraSpotlightRanges
            || lhs.speedSegments != rhs.speedSegments
            || lhs.zoomSegments != rhs.zoomSegments
            || lhs.trimStart != rhs.trimStart
            || lhs.trimEnd != rhs.trimEnd
            || lhs.cutRanges != rhs.cutRanges
            || lhs.cameraFollowSmoothing != rhs.cameraFollowSmoothing
    }

    private func mutateProject(
        recordUndo: Bool = true,
        invalidating scope: InvalidationScope = .all,
        _ mutate: (inout RecordingStudioProject) -> Void
    ) {
        let before = project
        var next = project
        mutate(&next)
        // 快速跳过全量相等（避免滑块拖拽时逐元素扫描数千个不可变遥测采样点）
        guard Self.hasEditableDifference(before, next) else {
            return
        }
        if recordUndo {
            // 离散操作：清除之前可能遗留的未消费空事务，精准压入本次变更前快照
            pendingUndoSnapshot = nil
            pushUndoSnapshot(before)
        } else if let pending = pendingUndoSnapshot {
            // 连续拖拽/滑块/调色事务的首次实质变更：消费起点快照入栈一次，后续数百帧拖拽零入栈
            if Self.hasEditableDifference(pending, next) {
                pushUndoSnapshot(pending)
                pendingUndoSnapshot = nil
            }
        }
        project = next
        invalidateDerivedCaches(scope)
        scheduleSidecarSave()
        if scope.contains(.audioMix) {
            onAudioMixChanged?()
        }
        onProjectChanged?()
    }

    private func pushUndoSnapshot(_ snapshot: RecordingStudioProject) {
        if let last = undoStack.last, !Self.hasEditableDifference(last, snapshot) {
            redoStack.removeAll()
            return
        }
        undoStack.append(snapshot)
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        redoStack.removeAll()
    }

    private func invalidateDerivedCaches(_ scope: InvalidationScope) {
        if scope.contains(.cameraEngine) {
            cachedEngine = nil
        }
        if scope.contains(.timeline) {
            cachedTimeline = nil
        }
    }

    private func scheduleSidecarSave() {
        saveTask?.cancel()
        guard let url = sidecarURL else { return }
        let snapshot = project
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, self != nil else { return }
            await Task.detached(priority: .utility) {
                _ = try? snapshot.saveSidecar(to: url)
            }.value
        }
    }
}
