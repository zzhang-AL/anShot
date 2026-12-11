//
//  RecordingCameraEngine.swift
//  AnShotCore
//
//  录屏演播室纯数学内核：
//    1. `StudioTimelineMap`：非破坏性首尾裁剪 + 多段中间剪切的源/输出时间双向映射；
//    2. `AutoZoomPlanner`：基于点击聚类与光标活跃度自动生成平滑跟随缩放片段；
//    3. `RecordingCameraEngine`：零相位高斯光标去抖平滑 + 死区抑制云台跟随 +
//       严格边界钳制 + 逐帧精确坐标投影（预览与离线导出 100% 同源）；
//    4. `StudioCanvasLayout`：画幅比例、留白边距与偶数像素对齐几何计算。
//

import CoreGraphics
import Foundation

// MARK: - 粗剪时间轴映射

/// 非破坏性粗剪与局部变速时间轴映射（首尾 Trim + 多段中间 Cut + 多段局部快进 Speed）。
public struct StudioTimelineMap: Sendable, Equatable {
    /// 单个恒定播放倍速的保留时间切片（按源时间升序、互不重叠）。
    public struct KeptSlice: Sendable, Equatable {
        public let start: TimeInterval
        public let end: TimeInterval
        public let rate: Double

        public init(start: TimeInterval, end: TimeInterval, rate: Double = 1.0) {
            self.start = start
            self.end = max(start, end)
            self.rate = max(0.25, rate)
        }

        public var sourceDuration: TimeInterval { max(0, end - start) }
        public var outputDuration: TimeInterval { sourceDuration / rate }
    }

    /// 源视频总时长（秒）。
    public let sourceDuration: TimeInterval
    /// 规整后的有效保留片段（按时间升序、互不重叠）。
    public let keptSegments: [StudioTimeRange]
    /// 将保留片段按局部变速段细分后的有序倍速切片列表（预览倍速调度、视频抽帧与音频混音共用）。
    public let keptSlices: [KeptSlice]
    /// 规整后的中间剪切区间（已裁进 `[trimStart, trimEnd]` 并合并重叠）。
    public let normalizedCuts: [StudioTimeRange]
    /// 剪辑并应用局部变速后的成片总时长（秒）。
    public let outputDuration: TimeInterval

    /// 最小允许保留的成片时长（防误删光导致写入器空会话崩溃）。
    public static let minimumKeptDuration: TimeInterval = 0.2

    public init(
        sourceDuration: TimeInterval,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        cutRanges: [StudioTimeRange],
        speedSegments: [StudioSpeedSegment] = []
    ) {
        let safeTotal = max(0, sourceDuration.isFinite ? sourceDuration : 0)
        self.sourceDuration = safeTotal

        let clampedStart = min(safeTotal, max(0, trimStart.isFinite ? trimStart : 0))
        let rawEnd = trimEnd.isFinite ? trimEnd : safeTotal
        let clampedEnd = min(safeTotal, max(clampedStart, rawEnd))

        // 1. 裁剪并合并重叠的中间剪切段
        let clippedCuts = cutRanges
            .map { range in
                StudioTimeRange(
                    start: max(clampedStart, min(clampedEnd, range.start)),
                    end: max(clampedStart, min(clampedEnd, range.end))
                )
            }
            .filter { $0.duration > 0.02 }
            .sorted { $0.start < $1.start }

        var mergedCuts: [StudioTimeRange] = []
        for cut in clippedCuts {
            if var last = mergedCuts.last, cut.start <= last.end + 0.01 {
                last.end = max(last.end, cut.end)
                mergedCuts[mergedCuts.count - 1] = last
            } else {
                mergedCuts.append(cut)
            }
        }

        // 2. 用保留窗口减去所有剪切段得到 keptSegments
        var kept: [StudioTimeRange] = []
        var cursor = clampedStart
        for cut in mergedCuts {
            if cut.start > cursor + 0.005 {
                kept.append(StudioTimeRange(start: cursor, end: cut.start))
            }
            cursor = max(cursor, cut.end)
        }
        if clampedEnd > cursor + 0.005 {
            kept.append(StudioTimeRange(start: cursor, end: clampedEnd))
        }

        // 兜底：若用户把区间几乎剪空，则保留整个 trim 窗口防空输出
        if kept.reduce(0, { $0 + $1.duration }) < min(safeTotal, Self.minimumKeptDuration),
           clampedEnd > clampedStart {
            kept = [StudioTimeRange(start: clampedStart, end: clampedEnd)]
            mergedCuts = []
        }

        // 3. 将每个 keptSegment 按局部变速段切分为不重叠的恒定倍速切片 keptSlices
        let sortedSpeeds = speedSegments
            .filter { $0.duration > 0.05 && $0.rate > 1.01 }
            .sorted { $0.startTime < $1.startTime }

        var slices: [KeptSlice] = []
        for seg in kept {
            if sortedSpeeds.isEmpty {
                slices.append(KeptSlice(start: seg.start, end: seg.end, rate: 1.0))
                continue
            }
            // 收集所有落在该保留段内的边界点
            var knots: [TimeInterval] = [seg.start, seg.end]
            for sp in sortedSpeeds {
                if sp.startTime > seg.start + 0.002 && sp.startTime < seg.end - 0.002 {
                    knots.append(sp.startTime)
                }
                if sp.endTime > seg.start + 0.002 && sp.endTime < seg.end - 0.002 {
                    knots.append(sp.endTime)
                }
            }
            knots.sort()
            var deduped: [TimeInterval] = []
            for k in knots {
                if let last = deduped.last, abs(k - last) < 0.002 { continue }
                deduped.append(k)
            }
            for i in 0..<max(0, deduped.count - 1) {
                let s = deduped[i]
                let e = deduped[i + 1]
                guard e - s > 0.002 else { continue }
                let mid = (s + e) * 0.5
                // 重叠变速段取最高倍率
                var effectiveRate = 1.0
                for sp in sortedSpeeds where mid >= sp.startTime && mid <= sp.endTime {
                    effectiveRate = max(effectiveRate, sp.rate)
                }
                if var last = slices.last, abs(last.end - s) < 0.002, abs(last.rate - effectiveRate) < 0.01 {
                    last = KeptSlice(start: last.start, end: e, rate: last.rate)
                    slices[slices.count - 1] = last
                } else {
                    slices.append(KeptSlice(start: s, end: e, rate: effectiveRate))
                }
            }
        }

        self.normalizedCuts = mergedCuts
        self.keptSegments = kept
        self.keptSlices = slices
        self.outputDuration = slices.reduce(0) { $0 + $1.outputDuration }
    }

    public init(project: RecordingStudioProject) {
        self.init(
            sourceDuration: project.telemetry.duration,
            trimStart: project.trimStart,
            trimEnd: project.trimEnd,
            cutRanges: project.cutRanges,
            speedSegments: project.speedSegments
        )
    }

    /// 将成片输出时刻映射回原始视频时刻（精确考虑首尾裁剪、中间删段与局部快进倍率）。
    public func sourceTime(forOutputTime outputTime: TimeInterval) -> TimeInterval {
        guard !keptSlices.isEmpty else { return 0 }
        let clamped = min(outputDuration, max(0, outputTime.isFinite ? outputTime : 0))
        var accumulated: TimeInterval = 0
        for slice in keptSlices {
            let sliceOut = slice.outputDuration
            let next = accumulated + sliceOut
            if clamped <= next + 1e-6 {
                let deltaOut = max(0, clamped - accumulated)
                return min(slice.end, slice.start + deltaOut * slice.rate)
            }
            accumulated = next
        }
        return keptSlices.last?.end ?? 0
    }

    /// 将原始视频时刻映射为成片输出时刻；若落在被剪切区间，吸附到该切点对应的输出时刻。
    public func outputTime(forSourceTime sourceTime: TimeInterval) -> TimeInterval {
        guard !keptSlices.isEmpty else { return 0 }
        let t = max(0, sourceTime.isFinite ? sourceTime : 0)
        var accumulated: TimeInterval = 0
        for slice in keptSlices {
            if t <= slice.start {
                return accumulated
            }
            if t < slice.end {
                return accumulated + (t - slice.start) / slice.rate
            }
            accumulated += slice.outputDuration
        }
        return outputDuration
    }

    /// 查询源视频某时刻对应的有效局部播放倍率（非变速区为 `1.0`）。
    public func playbackRate(atSourceTime sourceTime: TimeInterval) -> Double {
        for slice in keptSlices where sourceTime >= slice.start && sourceTime <= slice.end {
            return slice.rate
        }
        return 1.0
    }

    /// 判断某个源时间点是否位于保留区（未被裁剪或剪除）。
    public func isKept(sourceTime: TimeInterval) -> Bool {
        keptSegments.contains { sourceTime >= $0.start && sourceTime <= $0.end }
    }

    /// 若 `sourceTime` 落在被剪除区间，返回下一个最近的有效源时间起点；已到末尾则返回 `nil`。
    public func nextKeptSourceTime(after sourceTime: TimeInterval) -> TimeInterval? {
        for segment in keptSegments {
            if sourceTime <= segment.start {
                return segment.start
            }
            if sourceTime < segment.end {
                return sourceTime
            }
        }
        return nil
    }
}

// MARK: - 自动跟镜规划器

/// 自动缩放运镜规划器：分析鼠标点击聚类与光标活跃轨迹，一键生成电影级跟随缩放片段。
public enum AutoZoomPlanner {

    /// 自动规划参数。
    public struct Options: Sendable, Equatable {
        /// 自动缩放默认放大倍率。
        public var defaultScale: Double
        /// 同一缩放簇内相邻两次点击的最大时间间隔（秒）。
        public var clickClusterGap: TimeInterval
        /// 首次点击前提前推镜的预热缓冲（秒）。
        public var leadInPadding: TimeInterval
        /// 末次点击后保持放大的驻留时间（秒）。
        public var tailHoldPadding: TimeInterval
        /// 两段独立缩放之间小于此间隙时自动合并，避免频繁推拉导致眩晕（秒）。
        public var minimumGapBetweenSegments: TimeInterval
        /// 最短单段时长（秒）。
        public var minimumSegmentDuration: TimeInterval

        public init(
            defaultScale: Double = ZoomSegment.defaultScale,
            clickClusterGap: TimeInterval = 3.6,
            leadInPadding: TimeInterval = 0.42,
            tailHoldPadding: TimeInterval = 1.45,
            minimumGapBetweenSegments: TimeInterval = 1.15,
            minimumSegmentDuration: TimeInterval = 2.2
        ) {
            self.defaultScale = defaultScale
            self.clickClusterGap = clickClusterGap
            self.leadInPadding = leadInPadding
            self.tailHoldPadding = tailHoldPadding
            self.minimumGapBetweenSegments = minimumGapBetweenSegments
            self.minimumSegmentDuration = minimumSegmentDuration
        }
    }

    /// 根据录制遥测数据自动规划缩放片段（全部默认为 `.followCursor` 自动跟随鼠标移动）。
    public static func planSegments(
        from telemetry: RecordingTelemetry,
        options: Options = Options()
    ) -> [ZoomSegment] {
        let duration = telemetry.duration
        guard duration >= 0.8 else { return [] }

        let validClicks = telemetry.clicks
            .filter { $0.time.isFinite && $0.time >= 0 && $0.time <= duration }
            .sorted { $0.time < $1.time }

        if !validClicks.isEmpty {
            return planFromClicks(validClicks, duration: duration, options: options)
        }

        return planFromCursorMotion(telemetry.cursorSamples, duration: duration, options: options)
    }

    /// 基于点击事件聚类生成自动跟随缩放片段。
    private static func planFromClicks(
        _ clicks: [RecordedClickEvent],
        duration: TimeInterval,
        options: Options
    ) -> [ZoomSegment] {
        var rawRanges: [(start: TimeInterval, end: TimeInterval)] = []

        var clusterStart = clicks[0].time
        var clusterEnd = clicks[0].time

        for click in clicks.dropFirst() {
            if click.time - clusterEnd <= options.clickClusterGap {
                clusterEnd = click.time
            } else {
                rawRanges.append(expand(
                    clusterStart: clusterStart,
                    clusterEnd: clusterEnd,
                    duration: duration,
                    options: options
                ))
                clusterStart = click.time
                clusterEnd = click.time
            }
        }
        rawRanges.append(expand(
            clusterStart: clusterStart,
            clusterEnd: clusterEnd,
            duration: duration,
            options: options
        ))

        return mergeAndBuildSegments(rawRanges, duration: duration, options: options)
    }

    /// 当用户全程未点击、仅移动光标演示时，提取光标主要活跃操作区间生成柔和跟镜段。
    private static func planFromCursorMotion(
        _ samples: [RecordedCursorSample],
        duration: TimeInterval,
        options: Options
    ) -> [ZoomSegment] {
        guard samples.count >= 12 else { return [] }
        let sorted = samples.sorted { $0.time < $1.time }

        var activeWindows: [(start: TimeInterval, end: TimeInterval)] = []
        var windowStart: TimeInterval?
        var lastMoveTime: TimeInterval = 0

        for index in 1..<sorted.count {
            let prev = sorted[index - 1]
            let curr = sorted[index]
            let dt = max(0.001, curr.time - prev.time)
            let speed = curr.position.distance(to: prev.position) / dt
            // 中速精准移动视为用户正在操作界面（过滤极慢漂移与瞬间甩屏）
            let isEngaged = speed > 0.035 && speed < 3.0
            if isEngaged {
                if windowStart == nil {
                    windowStart = prev.time
                }
                lastMoveTime = curr.time
            } else if let start = windowStart, curr.time - lastMoveTime > 1.6 {
                if lastMoveTime - start >= 0.45 {
                    activeWindows.append((max(0, start - 0.25), min(duration, lastMoveTime + 0.9)))
                }
                windowStart = nil
            }
        }
        if let start = windowStart, lastMoveTime - start >= 0.45 {
            activeWindows.append((max(0, start - 0.25), min(duration, lastMoveTime + 0.9)))
        }

        guard !activeWindows.isEmpty else { return [] }
        return mergeAndBuildSegments(activeWindows, duration: duration, options: options)
    }

    private static func expand(
        clusterStart: TimeInterval,
        clusterEnd: TimeInterval,
        duration: TimeInterval,
        options: Options
    ) -> (start: TimeInterval, end: TimeInterval) {
        let start = max(0, clusterStart - options.leadInPadding)
        var end = min(duration, clusterEnd + options.tailHoldPadding)
        if end - start < options.minimumSegmentDuration {
            end = min(duration, start + options.minimumSegmentDuration)
        }
        return (start, end)
    }

    private static func mergeAndBuildSegments(
        _ rawRanges: [(start: TimeInterval, end: TimeInterval)],
        duration: TimeInterval,
        options: Options
    ) -> [ZoomSegment] {
        var merged: [(start: TimeInterval, end: TimeInterval)] = []
        for range in rawRanges.sorted(by: { $0.start < $1.start }) {
            let clampedStart = max(0, min(duration, range.start))
            let clampedEnd = max(clampedStart, min(duration, range.end))
            guard clampedEnd - clampedStart >= ZoomSegment.minimumDuration else { continue }
            if var last = merged.last, clampedStart <= last.end + options.minimumGapBetweenSegments {
                last.end = max(last.end, clampedEnd)
                merged[merged.count - 1] = last
            } else {
                merged.append((clampedStart, clampedEnd))
            }
        }

        return merged.map { pair in
            let segDuration = pair.end - pair.start
            let easeIn = min(ZoomSegment.defaultEaseIn, segDuration * 0.32)
            let easeOut = min(ZoomSegment.defaultEaseOut, segDuration * 0.36)
            return ZoomSegment(
                startTime: pair.start,
                endTime: pair.end,
                scale: options.defaultScale,
                focusMode: .followCursor,
                easeInDuration: easeIn,
                easeOutDuration: easeOut,
                isAutoGenerated: true
            )
        }
    }
}

// MARK: - 逐帧运镜求值结果

/// 单帧渲染所需的点击波纹投影状态。
public struct EvaluatedClickRipple: Equatable, Sendable {
    /// 点击在当前缩放后视口内的归一化坐标（左上原点，允许轻微超出 `[0,1]` 以自然过渡）。
    public let positionInViewport: NormalizedPoint
    /// 扩散动画进度 `0...1`。
    public let progress: Double
    /// 鼠标按键编号（0 = 左键，1 = 右键）。
    public let buttonNumber: Int

    public init(positionInViewport: NormalizedPoint, progress: Double, buttonNumber: Int) {
        self.positionInViewport = positionInViewport
        self.progress = progress
        self.buttonNumber = buttonNumber
    }
}

/// 单帧渲染所需的按键字幕状态。
public struct EvaluatedKeystroke: Equatable, Sendable {
    public let displayText: String
    public let alpha: Double
    public let isShortcutCombo: Bool

    public init(displayText: String, alpha: Double, isShortcutCombo: Bool) {
        self.displayText = displayText
        self.alpha = alpha
        self.isShortcutCombo = isShortcutCombo
    }
}

/// 单帧渲染所需的摄像头气泡动态缩放、光标避让与居中主讲聚焦状态。
public struct EvaluatedCameraBubble: Equatable, Sendable {
    /// 角落态相对基准尺寸 `sizeRatio` 的实时缩放倍率（正常 `1.0`，推镜或光标靠近时平滑缩至约 `0.60`）。
    public let sizeScale: Double
    /// 主讲居中放大进度（`0.0` = 停驻角落，`1.0` = 居中大镜头主讲）。
    public let spotlightProgress: Double
    /// 气泡实时不透明度（常态 `1.0`，光标靠近角落气泡时平滑微淡至约 `0.68` 透出操作区）。
    public let opacity: Double

    /// 当前是否正处于主讲聚焦过渡或居中大镜头态。
    public var isSpotlightActive: Bool { spotlightProgress > 0.01 }

    public static let neutral = EvaluatedCameraBubble(sizeScale: 1.0, spotlightProgress: 0.0, opacity: 1.0)

    public init(sizeScale: Double = 1.0, spotlightProgress: Double = 0.0, opacity: Double = 1.0) {
        self.sizeScale = min(1.5, max(0.45, sizeScale))
        self.spotlightProgress = min(1.0, max(0.0, spotlightProgress))
        self.opacity = min(1.0, max(0.25, opacity))
    }
}

/// 单帧演播室画面合成所需的完整几何与特效快照。
///
/// 预览与离线导出共用此快照，确保每一帧的运镜、光标位置、点击波纹、字幕与动态摄像头气泡 100% 一致。
public struct EvaluatedStudioFrame: Equatable, Sendable {
    /// 源视频时刻（秒）。
    public let sourceTime: TimeInterval
    /// 当前生效的画面放大倍率（`>= 1.0`）。
    public let zoomScale: Double
    /// 归一化裁剪视口（左上原点，严格落于 `[0, 1] × [0, 1]` 内，绝不露黑边）。
    public let cropRectNormalized: CGRect
    /// 平滑后的矢量光标在当前视口内的归一化坐标；隐藏或移出视口外时为 nil。
    public let cursorPositionInViewport: NormalizedPoint?
    /// 当前光标在未裁剪源图上的归一化位置（用于调试及手动定点参考）。
    public let cursorPositionInSource: NormalizedPoint?
    /// 光标形态。
    public let cursorKind: CursorIconKind
    /// 光标不透明度 `0...1`（支持静止自动淡出）。
    public let cursorOpacity: Double
    /// 点击瞬间的光标微按压缩放系数（常态 1.0，按下瞬间 0.84 弹性回弹）。
    public let cursorPressScale: Double
    /// 处于动画周期内的点击波纹列表。
    public let activeClicks: [EvaluatedClickRipple]
    /// 处于展示周期内的按键字幕列表（按时间升序，最多 3 条）。
    public let activeKeystrokes: [EvaluatedKeystroke]
    /// 摄像头气泡动态缩放、光标避让与主讲居中聚焦快照。
    public let cameraBubble: EvaluatedCameraBubble
    /// 镜头视口中心的瞬时归一化平移速度（供 GPU 方向性运动模糊使用，单位：视口宽/秒）。
    public let cameraVelocityNormalized: CGVector
    /// 镜头对数变焦瞬时速率（`|d(ln zoom)/dt|`，供 GPU 径向推镜动态模糊使用）。
    public let zoomVelocity: Double

    public init(
        sourceTime: TimeInterval,
        zoomScale: Double,
        cropRectNormalized: CGRect,
        cursorPositionInViewport: NormalizedPoint?,
        cursorPositionInSource: NormalizedPoint?,
        cursorKind: CursorIconKind,
        cursorOpacity: Double,
        cursorPressScale: Double,
        activeClicks: [EvaluatedClickRipple],
        activeKeystrokes: [EvaluatedKeystroke],
        cameraBubble: EvaluatedCameraBubble = .neutral,
        cameraVelocityNormalized: CGVector = .zero,
        zoomVelocity: Double = 0
    ) {
        self.sourceTime = sourceTime
        self.zoomScale = zoomScale
        self.cropRectNormalized = cropRectNormalized
        self.cursorPositionInViewport = cursorPositionInViewport
        self.cursorPositionInSource = cursorPositionInSource
        self.cursorKind = cursorKind
        self.cursorOpacity = cursorOpacity
        self.cursorPressScale = cursorPressScale
        self.activeClicks = activeClicks
        self.activeKeystrokes = activeKeystrokes
        self.cameraBubble = cameraBubble
        self.cameraVelocityNormalized = cameraVelocityNormalized
        self.zoomVelocity = zoomVelocity
    }
}

// MARK: - 物理运镜与光标平滑引擎

/// 演播室物理运镜引擎。
///
/// 采用**零相位对称高斯滤波**（Zero-Phase Gaussian Kernel）分别对光标轨迹与云台相机中心进行预计算平滑：
/// 相比传统前向指数滤波，零相位核在后期已知完整轨迹的条件下能彻底消除跟镜滞后感（Zero Lag），
/// 配合死区抑制与严格视口钳制，实现丝滑克制且不晕车的自动跟随效果。
public final class RecordingCameraEngine: Sendable {

    /// 预计算均匀网格采样率（Hz）。
    public static let gridSampleRate: Double = 60.0
    /// 单次点击高亮波纹持续时长（秒）：配合 Out-Cubic 急起缓停双环流体涟漪，节奏从容优雅。
    public static let clickRippleDuration: TimeInterval = 0.56
    /// 按键字幕驻留时长（秒）。
    public static let keystrokeRetention: TimeInterval = 1.45
    /// 按键字幕末尾淡出时长（秒）。
    public static let keystrokeFadeDuration: TimeInterval = 0.35
    /// 摄像头主讲居中放大/缩回平滑过渡时长（秒）。
    public static let cameraSpotlightTransitionDuration: TimeInterval = 0.42

    private let duration: TimeInterval
    private let zoomSegments: [ZoomSegment]
    private let computesCameraVelocity: Bool
    private let cursorStyle: StudioCursorStyle
    private let cameraOverlayStyle: StudioCameraOverlayStyle
    private let cameraSpotlightRanges: [StudioTimeRange]
    private let clicks: [RecordedClickEvent]
    private let keystrokes: [RecordedKeystrokeEvent]
    private let rawSamples: [RecordedCursorSample]

    /// 均匀网格上的平滑光标位置（用于高清矢量光标绘制）。
    private let smoothedCursorGrid: [NormalizedPoint]
    /// 均匀网格上的云台跟随中心点（经更稳重的死区 + 高斯阻尼滤波，用于画面跟随平移）。
    private let smoothedCameraGrid: [NormalizedPoint]
    /// 均匀网格上的最近一次光标有效移动时间（用于静止自动隐藏淡出）。
    private let lastCursorMoveTimeGrid: [TimeInterval]
    /// 均匀网格上的摄像头光标避让强度（`0...1`，零相位高斯平滑防闪抖）。
    private let cameraProximityAvoidanceGrid: [Double]

    public init(project: RecordingStudioProject) {
        self.duration = max(0, project.telemetry.duration)
        self.zoomSegments = project.zoomSegments.sorted { $0.startTime < $1.startTime }
        self.computesCameraVelocity = project.canvas.motionBlurIntensity > 0.01
        self.cursorStyle = project.cursor
        self.cameraOverlayStyle = project.cameraOverlay
        self.cameraSpotlightRanges = project.cameraSpotlightRanges
            .filter { !$0.isEmpty }
            .sorted { $0.start < $1.start }
        self.clicks = project.telemetry.clicks.sorted { $0.time < $1.time }
        self.keystrokes = project.telemetry.keystrokes.sorted { $0.time < $1.time }
        let sortedSamples = project.telemetry.cursorSamples.sorted { $0.time < $1.time }
        self.rawSamples = sortedSamples

        let sampleCount = max(2, Int(ceil(self.duration * Self.gridSampleRate)) + 1)

        // 1. 线性重采样原始光标轨迹到 60Hz 均匀时间网格
        let uniformRaw: [NormalizedPoint]
        if sortedSamples.isEmpty {
            uniformRaw = Array(repeating: .center, count: sampleCount)
        } else {
            var resampled: [NormalizedPoint] = []
            resampled.reserveCapacity(sampleCount)
            var cursorIdx = 0
            for i in 0..<sampleCount {
                let t = Double(i) / Self.gridSampleRate
                while cursorIdx + 1 < sortedSamples.count && sortedSamples[cursorIdx + 1].time <= t {
                    cursorIdx += 1
                }
                let p0 = sortedSamples[cursorIdx]
                if cursorIdx + 1 < sortedSamples.count {
                    let p1 = sortedSamples[cursorIdx + 1]
                    let span = max(1e-6, p1.time - p0.time)
                    let u = min(1.0, max(0.0, (t - p0.time) / span))
                    resampled.append(NormalizedPoint(
                        x: p0.position.x + (p1.position.x - p0.position.x) * u,
                        y: p0.position.y + (p1.position.y - p0.position.y) * u
                    ).clamped)
                } else {
                    resampled.append(p0.position.clamped)
                }
            }
            uniformRaw = resampled
        }

        // 2. 计算静止检测时间网格（微抖 < 0.003 不视为有效移动）
        var moveTimes = Array(repeating: 0.0, count: sampleCount)
        if !uniformRaw.isEmpty {
            var lastMovedAt: TimeInterval = 0
            var anchor = uniformRaw[0]
            for i in 0..<sampleCount {
                let t = Double(i) / Self.gridSampleRate
                if uniformRaw[i].distance(to: anchor) > 0.0035 {
                    lastMovedAt = t
                    anchor = uniformRaw[i]
                }
                moveTimes[i] = lastMovedAt
            }
        }
        self.lastCursorMoveTimeGrid = moveTimes

        // 3. 光标轨迹零相位高斯去抖平滑（smoothing ∈ [0,1] → σ ∈ [0, 0.075s]）
        let cursorSigmaFrames = project.cursor.smoothing * 0.075 * Self.gridSampleRate
        let smoothedCursor = Self.gaussianSmooth(uniformRaw, sigmaFrames: cursorSigmaFrames)
        self.smoothedCursorGrid = smoothedCursor

        // 4. 云台相机跟随轨：
        //    a) 先施加点击磁吸锚点，让镜头在点击发生前后精准对准操作目标区；
        //    b) 经过自适应舒适安全区滤波（±7.5% 半径内微颤稳如磐石，移出安全区平滑跟进，绝不拉偏终点）；
        //    c) 用临界阻尼前瞻 + 零相位高斯核混合平滑（兼顾零滞后与丝绒般刹停），
        //       cameraFollowSmoothing ∈ [0, 1] → σ ∈ [0.06s, 0.34s]。
        let clickGuided = Self.applyClickMagnet(
            smoothedCursor,
            clicks: self.clicks,
            sampleRate: Self.gridSampleRate
        )
        let deadzoneRadius = 0.045 + project.cameraFollowSmoothing * 0.055
        let deadzoneFiltered = Self.applyComfortDeadzone(clickGuided, deadzoneRadius: deadzoneRadius)
        let cameraSigmaSeconds = 0.06 + project.cameraFollowSmoothing * 0.28
        self.smoothedCameraGrid = Self.gaussianSmooth(
            deadzoneFiltered,
            sigmaFrames: cameraSigmaSeconds * Self.gridSampleRate
        )

        // 5. 摄像头气泡光标靠近避让强度网格（零相位高斯平滑 σ=0.17s，避免光标擦边抖动闪烁）
        if project.cameraOverlay.avoidsCursorProximity && !sortedSamples.isEmpty {
            let aspect = Double(max(2, project.telemetry.frameWidth)) / Double(max(2, project.telemetry.frameHeight))
            let rawAvoid = Self.computeRawCursorProximityGrid(
                cursorGrid: smoothedCursor,
                style: project.cameraOverlay,
                frameAspect: aspect
            )
            self.cameraProximityAvoidanceGrid = Self.gaussianSmoothScalars(
                rawAvoid,
                sigmaFrames: 0.17 * Self.gridSampleRate
            )
        } else {
            self.cameraProximityAvoidanceGrid = []
        }
    }

    /// 求值指定源视频时刻的完整运镜与叠加状态。
    public func evaluate(atSourceTime rawTime: TimeInterval) -> EvaluatedStudioFrame {
        let t = min(duration, max(0, rawTime.isFinite ? rawTime : 0))

        let cursorPos = sampleGrid(smoothedCursorGrid, at: t)
        let (zoomScale, cropRect) = evaluateCameraViewport(at: t, cursorPos: cursorPos)

        // 1b. 计算镜头瞬时平移速度与变焦速率（用于 GPU 电影级动态运动模糊，静止帧自动为 0）
        let dt = 1.0 / Self.gridSampleRate
        let prevT = max(0, t - dt)
        let nextT = min(duration, t + dt)
        let span = nextT - prevT
        var camVel = CGVector.zero
        var zoomVel = 0.0
        if computesCameraVelocity && span > 0.002 && (!zoomSegments.isEmpty) {
            let (zPrev, rectPrev) = evaluateCameraViewport(at: prevT, cursorPos: sampleGrid(smoothedCursorGrid, at: prevT))
            let (zNext, rectNext) = evaluateCameraViewport(at: nextT, cursorPos: sampleGrid(smoothedCursorGrid, at: nextT))
            // 视口相对平移速度（换算到当前视口尺度，高倍放大下同样移动速度在画面上更快）
            let vx = Double(rectNext.midX - rectPrev.midX) / max(0.05, Double(cropRect.width)) / span
            let vy = Double(rectNext.midY - rectPrev.midY) / max(0.05, Double(cropRect.height)) / span
            camVel = CGVector(dx: vx, dy: vy)
            zoomVel = abs(log(max(1.0, zNext)) - log(max(1.0, zPrev))) / span
        }

        // 3. 光标形态、静止淡出与按压回弹
        let cursorMeta = cursorMetadata(at: t)
        let hasCursorData = !rawSamples.isEmpty
        var cursorOpacity: Double = (cursorStyle.showsCursor && hasCursorData) ? 1.0 : 0.0
        if cursorOpacity > 0 && cursorStyle.autoHideWhenIdle {
            let lastMove = sampleTimeGrid(lastCursorMoveTimeGrid, at: t)
            let idleTime = max(0, t - lastMove)
            if idleTime > cursorStyle.idleHideDelay {
                let fade = min(1.0, (idleTime - cursorStyle.idleHideDelay) / 0.35)
                cursorOpacity *= (1.0 - Self.smootherstep(fade))
            }
        }

        let pressScale = evaluateCursorPressScale(at: t, isPressed: cursorMeta.isPressed)
        let projectedCursor: NormalizedPoint?
        if cursorOpacity > 0.01 {
            let mapped = project(cursorPos, into: cropRect)
            if mapped.x >= -0.08 && mapped.x <= 1.08 && mapped.y >= -0.08 && mapped.y <= 1.08 {
                projectedCursor = mapped
            } else {
                projectedCursor = nil
            }
        } else {
            projectedCursor = nil
        }

        // 4. 点击波纹投影
        let activeClicks: [EvaluatedClickRipple]
        if cursorStyle.highlightsClicks && !clicks.isEmpty {
            activeClicks = clicks.compactMap { click in
                let elapsed = t - click.time
                guard elapsed >= 0, elapsed <= Self.clickRippleDuration else { return nil }
                let mapped = project(click.position.clamped, into: cropRect)
                guard mapped.x >= -0.15, mapped.x <= 1.15,
                      mapped.y >= -0.15, mapped.y <= 1.15 else {
                    return nil
                }
                return EvaluatedClickRipple(
                    positionInViewport: mapped,
                    progress: min(1.0, max(0.0, elapsed / Self.clickRippleDuration)),
                    buttonNumber: click.buttonNumber
                )
            }
        } else {
            activeClicks = []
        }

        // 5. 按键字幕求值（默认仅展示高语义快捷键，过滤普通打字单字母，最多保留最新 3 条，尾部平滑淡出）
        let activeKeystrokes: [EvaluatedKeystroke]
        if cursorStyle.showsKeystrokes && !keystrokes.isEmpty {
            let shortcutsOnly = (cursorStyle.keystrokeDisplayMode == .shortcutsOnly)
            let candidates = keystrokes.compactMap { event -> EvaluatedKeystroke? in
                if shortcutsOnly && !event.isQualifiedShortcutDisplay {
                    return nil
                }
                let elapsed = t - event.time
                guard elapsed >= 0, elapsed <= Self.keystrokeRetention else { return nil }
                let fadeStart = max(0, Self.keystrokeRetention - Self.keystrokeFadeDuration)
                let alpha: Double
                if elapsed <= fadeStart {
                    alpha = 1.0
                } else {
                    let p = min(1.0, max(0.0, (elapsed - fadeStart) / Self.keystrokeFadeDuration))
                    alpha = 1.0 - Self.smootherstep(p)
                }
                guard alpha > 0.01 else { return nil }
                return EvaluatedKeystroke(
                    displayText: event.displayText,
                    alpha: alpha,
                    isShortcutCombo: event.isShortcutCombo
                )
            }
            activeKeystrokes = Array(candidates.suffix(3))
        } else {
            activeKeystrokes = []
        }

        // 6. 摄像头气泡动态缩放、光标避让与主讲居中聚焦
        let cameraBubble = evaluateCameraBubble(
            at: t,
            zoomScale: zoomScale,
            projectedCursor: projectedCursor
        )

        return EvaluatedStudioFrame(
            sourceTime: t,
            zoomScale: zoomScale,
            cropRectNormalized: cropRect,
            cursorPositionInViewport: projectedCursor,
            cursorPositionInSource: hasCursorData ? cursorPos : nil,
            cursorKind: cursorMeta.kind,
            cursorOpacity: cursorOpacity,
            cursorPressScale: pressScale,
            activeClicks: activeClicks,
            activeKeystrokes: activeKeystrokes,
            cameraBubble: cameraBubble,
            cameraVelocityNormalized: camVel,
            zoomVelocity: zoomVel
        )
    }

    /// 纯函数求值某时刻的镜头缩放倍率与严格钳制后的归一化裁剪视口（供主体帧与运动模糊差分共用）。
    private func evaluateCameraViewport(
        at t: TimeInterval,
        cursorPos: NormalizedPoint
    ) -> (zoomScale: Double, cropRect: CGRect) {
        let cameraFollowPos = sampleGrid(smoothedCameraGrid, at: t)

        // 1. 光学对数变焦（Logarithmic Zoom）+ 非对称电影级入出镜曲线
        var totalLogScale: Double = 0
        var maxSegmentWeight: Double = 0
        var weightedFocusX: Double = 0
        var weightedFocusY: Double = 0
        var totalFocusWeight: Double = 0

        for segment in zoomSegments {
            let weight = Self.segmentWeight(segment, at: t)
            guard weight > 0.0001 else { continue }
            let logGain = log(max(1.0, segment.scale)) * weight
            totalLogScale += logGain
            maxSegmentWeight = max(maxSegmentWeight, weight)

            let focus: NormalizedPoint
            switch segment.focusMode {
            case .followCursor:
                focus = cameraFollowPos
            case .fixedPoint(let fixed):
                focus = fixed.clamped
            }
            weightedFocusX += focus.x * logGain
            weightedFocusY += focus.y * logGain
            totalFocusWeight += logGain
        }

        let zoomScale = min(ZoomSegment.scaleRange.upperBound, max(1.0, exp(totalLogScale)))
        var focusCenter: NormalizedPoint
        if totalFocusWeight > 1e-5 {
            let rawFocus = NormalizedPoint(
                x: weightedFocusX / totalFocusWeight,
                y: weightedFocusY / totalFocusWeight
            ).clamped
            let blend = Self.easeOutExpoBlend(maxSegmentWeight)
            focusCenter = NormalizedPoint(
                x: 0.5 + (rawFocus.x - 0.5) * blend,
                y: 0.5 + (rawFocus.y - 0.5) * blend
            ).clamped
        } else {
            focusCenter = .center
        }

        let cropWidth = 1.0 / zoomScale
        let cropHeight = 1.0 / zoomScale

        let isAnyFollowActive = zoomSegments.contains { seg in
            seg.focusMode.isFollowCursor && Self.segmentWeight(seg, at: t) > 0.25
        }
        if isAnyFollowActive && zoomScale > 1.08 && !rawSamples.isEmpty {
            let safeHalfW = cropWidth * 0.36
            let safeHalfH = cropHeight * 0.36
            let dx = cursorPos.x - focusCenter.x
            let dy = cursorPos.y - focusCenter.y
            var adjustedX = focusCenter.x
            var adjustedY = focusCenter.y
            if abs(dx) > safeHalfW {
                adjustedX += (dx > 0 ? dx - safeHalfW : dx + safeHalfW)
            }
            if abs(dy) > safeHalfH {
                adjustedY += (dy > 0 ? dy - safeHalfH : dy + safeHalfH)
            }
            focusCenter = NormalizedPoint(x: adjustedX, y: adjustedY).clamped
        }

        let originX = min(1.0 - cropWidth, max(0.0, focusCenter.x - cropWidth * 0.5))
        let originY = min(1.0 - cropHeight, max(0.0, focusCenter.y - cropHeight * 0.5))
        return (zoomScale, CGRect(x: originX, y: originY, width: cropWidth, height: cropHeight))
    }

    private func evaluateCameraBubble(
        at time: TimeInterval,
        zoomScale: Double,
        projectedCursor: NormalizedPoint?
    ) -> EvaluatedCameraBubble {
        // a) 主讲聚焦进度（任意重叠主讲段取最大权重，入出镜采用 0.42s 五次 smootherstep）
        var spotlightProgress = 0.0
        for range in cameraSpotlightRanges {
            let w = Self.spotlightWeight(range, at: time)
            if w > spotlightProgress {
                spotlightProgress = w
            }
        }

        // b) 推镜缩放联动自动缩小：画面放大时气泡优雅收缩至 ~60%，回到 1.0× 全景自动恢复原尺寸
        var zoomScaleFactor = 1.0
        if cameraOverlayStyle.shrinksDuringZoom && zoomScale > 1.005 {
            let zoomProgress = min(1.0, max(0.0, (zoomScale - 1.0) / 0.85))
            zoomScaleFactor = 1.0 - 0.38 * Self.smootherstep(zoomProgress)
        }

        // c) 光标靠近气泡角落自动缩小 + 微淡避让
        var proximityAvoid = 0.0
        if cameraOverlayStyle.avoidsCursorProximity {
            if !cameraProximityAvoidanceGrid.isEmpty {
                proximityAvoid = sampleScalarGrid(cameraProximityAvoidanceGrid, at: time)
            }
            // 若当前处于缩放视口中，也检查投影后视口坐标是否压近该角落，确保推镜下点到屏幕角落同样避让
            if let vp = projectedCursor {
                let vpAvoid = Self.instantProximityAvoidance(
                    pointTopLeft: vp,
                    style: cameraOverlayStyle,
                    frameAspect: 16.0 / 9.0
                )
                proximityAvoid = max(proximityAvoid, vpAvoid * 0.85)
            }
        }
        let proximityScaleFactor = 1.0 - 0.36 * proximityAvoid
        let proximityOpacity = 1.0 - 0.32 * proximityAvoid

        // 推镜与光标避让取较紧凑值（避免双重叠缩过小），进入主讲居中态时自动归位 100% 清晰展现
        let cornerScale = min(zoomScaleFactor, proximityScaleFactor)
        let finalScale = cornerScale * (1.0 - spotlightProgress) + 1.0 * spotlightProgress
        let finalOpacity = proximityOpacity * (1.0 - spotlightProgress) + 1.0 * spotlightProgress
        return EvaluatedCameraBubble(
            sizeScale: finalScale,
            spotlightProgress: spotlightProgress,
            opacity: finalOpacity
        )
    }

    private static func spotlightWeight(_ range: StudioTimeRange, at time: TimeInterval) -> Double {
        let dur = range.duration
        guard dur > 0.05, time > range.start, time < range.end else { return 0 }
        let trans = min(cameraSpotlightTransitionDuration, dur * 0.42)
        guard trans > 0.001 else { return 1.0 }
        let fromStart = time - range.start
        if fromStart < trans {
            return smootherstep(fromStart / trans)
        }
        let toEnd = range.end - time
        if toEnd < trans {
            return smootherstep(toEnd / trans)
        }
        return 1.0
    }

    private static func computeRawCursorProximityGrid(
        cursorGrid: [NormalizedPoint],
        style: StudioCameraOverlayStyle,
        frameAspect: Double
    ) -> [Double] {
        cursorGrid.map { pt in
            instantProximityAvoidance(pointTopLeft: pt, style: style, frameAspect: frameAspect)
        }
    }

    private static func instantProximityAvoidance(
        pointTopLeft: NormalizedPoint,
        style: StudioCameraOverlayStyle,
        frameAspect: Double
    ) -> Double {
        let safeAspect = max(0.5, min(2.5, frameAspect))
        // 在画面归一化空间（左上原点）估算摄像头气泡覆盖椭圆中心与半轴
        let hNorm = style.sizeRatio * (safeAspect >= 1.0 ? 1.0 : safeAspect)
        let wNorm = ((style.shape == .circle) ? hNorm : hNorm * (4.0 / 3.0)) / safeAspect
        let marginY = max(0.032, 0.018)
        let marginX = marginY / safeAspect

        let centerX: Double
        let centerY: Double
        switch style.corner {
        case .topLeft:
            centerX = marginX + wNorm * 0.5
            centerY = marginY + hNorm * 0.5
        case .topRight:
            centerX = 1.0 - marginX - wNorm * 0.5
            centerY = marginY + hNorm * 0.5
        case .bottomLeft:
            centerX = marginX + wNorm * 0.5
            centerY = 1.0 - marginY - hNorm * 0.5
        case .bottomRight:
            centerX = 1.0 - marginX - wNorm * 0.5
            centerY = 1.0 - marginY - hNorm * 0.5
        }

        let rx = max(0.04, wNorm * 0.5)
        let ry = max(0.04, hNorm * 0.5)
        let normDist = hypot((pointTopLeft.x - centerX) / rx, (pointTopLeft.y - centerY) / ry)
        // 椭圆距离 <= 1.08 触发完全避让，1.08 ~ 1.85 线性平滑淡入过渡，之外为 0
        if normDist <= 1.08 { return 1.0 }
        if normDist >= 1.85 { return 0.0 }
        return 1.0 - (normDist - 1.08) / (1.85 - 1.08)
    }

    private static func gaussianSmoothScalars(_ values: [Double], sigmaFrames: Double) -> [Double] {
        guard values.count > 2, sigmaFrames >= 0.35 else { return values }
        let radius = min(values.count - 1, max(1, Int(ceil(sigmaFrames * 2.6))))
        var kernel: [Double] = []
        kernel.reserveCapacity(radius * 2 + 1)
        let twoSigmaSq = 2.0 * sigmaFrames * sigmaFrames
        var weightSum = 0.0
        for offset in -radius...radius {
            let w = exp(-(Double(offset * offset)) / twoSigmaSq)
            kernel.append(w)
            weightSum += w
        }
        let invSum = 1.0 / max(1e-9, weightSum)
        let count = values.count
        var output: [Double] = []
        output.reserveCapacity(count)
        for i in 0..<count {
            var acc = 0.0
            for k in -radius...radius {
                let idx = min(count - 1, max(0, i + k))
                acc += values[idx] * kernel[k + radius]
            }
            output.append(min(1.0, max(0.0, acc * invSum)))
        }
        return output
    }

    private func sampleScalarGrid(_ grid: [Double], at time: TimeInterval) -> Double {
        guard !grid.isEmpty else { return 0 }
        let position = time * Self.gridSampleRate
        let low = min(grid.count - 1, max(0, Int(floor(position))))
        let high = min(grid.count - 1, low + 1)
        let frac = min(1.0, max(0.0, position - Double(low)))
        return grid[low] + (grid[high] - grid[low]) * frac
    }

    /// 将源图归一化坐标投影到缩放裁剪后的视口归一化坐标。
    public func project(_ sourcePoint: NormalizedPoint, into cropRect: CGRect) -> NormalizedPoint {
        let w = max(1e-6, Double(cropRect.width))
        let h = max(1e-6, Double(cropRect.height))
        return NormalizedPoint(
            x: (sourcePoint.x - Double(cropRect.minX)) / w,
            y: (sourcePoint.y - Double(cropRect.minY)) / h
        )
    }

    /// 反向投影：将用户在缩放后视口上点击的归一化坐标反算回源图归一化坐标（用于手动定点聚焦）。
    public static func unproject(
        viewportPoint: NormalizedPoint,
        from cropRect: CGRect
    ) -> NormalizedPoint {
        NormalizedPoint(
            x: Double(cropRect.minX) + viewportPoint.x * Double(cropRect.width),
            y: Double(cropRect.minY) + viewportPoint.y * Double(cropRect.height)
        ).clamped
    }

    // MARK: - 缓动与平滑算法

    /// 五次平滑曲线（C2 连续：起止一阶与二阶导数均为 0，推镜起步与落停毫无机械顿挫）。
    public static func smootherstep(_ x: Double) -> Double {
        let t = min(1.0, max(0.0, x))
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
    }

    /// 非对称电影级入镜缓动曲线（快启敏捷、长尾阻尼柔和落稳）。
    public static func cinematicEaseIn(_ x: Double) -> Double {
        let t = min(1.0, max(0.0, x))
        // 前半段略提前加速，后半段长尾指数阻尼落停，起止导数平滑无抖动
        let warped = pow(t, 0.78)
        return smootherstep(warped)
    }

    /// 柔顺出镜曲线（起步极轻、从容拉回全景视野）。
    public static func cinematicEaseOut(_ x: Double) -> Double {
        let t = min(1.0, max(0.0, x))
        let warped = pow(t, 0.90)
        return smootherstep(warped)
    }

    /// 焦点过渡融合曲线：推镜初期就自然靠拢目标点，消除边角突然撞墙。
    private static func easeOutExpoBlend(_ weight: Double) -> Double {
        let w = min(1.0, max(0.0, weight))
        return 1.0 - pow(1.0 - w, 2.2)
    }

    /// 计算单个缩放片段在时刻 `t` 的归一化缓动权重 `0...1`。
    public static func segmentWeight(_ segment: ZoomSegment, at time: TimeInterval) -> Double {
        guard time > segment.startTime, time < segment.endTime else { return 0 }
        let total = segment.duration
        guard total > 0.001 else { return 0 }

        // 若片段本身很短，按比例压缩入场/退场时长，确保峰值至少到达平滑过渡顶点
        let combinedEase = segment.easeInDuration + segment.easeOutDuration
        let scale = combinedEase > total ? (total / combinedEase) : 1.0
        let easeIn = max(0.001, segment.easeInDuration * scale)
        let easeOut = max(0.001, segment.easeOutDuration * scale)

        let fromStart = time - segment.startTime
        if fromStart < easeIn {
            return cinematicEaseIn(fromStart / easeIn)
        }
        let toEnd = segment.endTime - time
        if toEnd < easeOut {
            return cinematicEaseOut(toEnd / easeOut)
        }
        return 1.0
    }

    /// 零相位对称高斯核平滑（边界反射延拓，避免首尾拉向原点）。
    private static func gaussianSmooth(
        _ points: [NormalizedPoint],
        sigmaFrames: Double
    ) -> [NormalizedPoint] {
        guard points.count > 2, sigmaFrames >= 0.35 else { return points }
        let radius = min(points.count - 1, max(1, Int(ceil(sigmaFrames * 2.6))))
        var kernel: [Double] = []
        kernel.reserveCapacity(radius * 2 + 1)
        let twoSigmaSq = 2.0 * sigmaFrames * sigmaFrames
        var weightSum = 0.0
        for offset in -radius...radius {
            let w = exp(-(Double(offset * offset)) / twoSigmaSq)
            kernel.append(w)
            weightSum += w
        }
        let invSum = 1.0 / max(1e-9, weightSum)

        let count = points.count
        var output: [NormalizedPoint] = []
        output.reserveCapacity(count)
        for i in 0..<count {
            var sx = 0.0
            var sy = 0.0
            for k in -radius...radius {
                let idx = min(count - 1, max(0, i + k))
                let w = kernel[k + radius]
                sx += points[idx].x * w
                sy += points[idx].y * w
            }
            output.append(NormalizedPoint(x: sx * invSum, y: sy * invSum).clamped)
        }
        return output
    }

    /// 点击磁吸引导：在鼠标点击发生前 0.25s 至点击后 0.45s 区间内，
    /// 对云台目标点施加柔和的高斯引力，确保镜头稳稳对准用户实际点击的控件而非停在移动半途。
    private static func applyClickMagnet(
        _ points: [NormalizedPoint],
        clicks: [RecordedClickEvent],
        sampleRate: Double
    ) -> [NormalizedPoint] {
        guard !points.isEmpty, !clicks.isEmpty else { return points }
        var output = points
        let count = points.count
        for click in clicks {
            let clickCenter = click.position.clamped
            let preFrames = Int(0.28 * sampleRate)
            let postFrames = Int(0.55 * sampleRate)
            let centerIdx = Int((click.time * sampleRate).rounded())
            let startIdx = max(0, centerIdx - preFrames)
            let endIdx = min(count - 1, centerIdx + postFrames)
            guard startIdx <= endIdx else { continue }
            for idx in startIdx...endIdx {
                let dt = (Double(idx) / sampleRate) - click.time
                let sigma = dt < 0 ? 0.14 : 0.28
                let influence = 0.58 * exp(-(dt * dt) / (2.0 * sigma * sigma))
                let cur = output[idx]
                output[idx] = NormalizedPoint(
                    x: cur.x + (clickCenter.x - cur.x) * influence,
                    y: cur.y + (clickCenter.y - cur.y) * influence
                ).clamped
            }
        }
        return output
    }

    /// 自适应舒适安全区死区滤波：
    /// 鼠标在当前画面中心舒适区内做细微移动或小幅选词时云台稳如磐石（彻底治好跟镜晕车）；
    /// 当鼠标明确移出舒适区后，以软指数比例平滑跟进并采用零相位前反向融合，既不滞后又不拉偏静止目标。
    private static func applyComfortDeadzone(
        _ points: [NormalizedPoint],
        deadzoneRadius: Double
    ) -> [NormalizedPoint] {
        guard points.count > 2, deadzoneRadius > 0 else { return points }

        func pass(_ seq: [NormalizedPoint]) -> [NormalizedPoint] {
            var result: [NormalizedPoint] = []
            result.reserveCapacity(seq.count)
            var current = seq[0]
            result.append(current)
            for p in seq.dropFirst() {
                let dx = p.x - current.x
                let dy = p.y - current.y
                let dist = hypot(dx, dy)
                if dist > deadzoneRadius {
                    let excess = dist - deadzoneRadius
                    // 越远离安全区拉动力越果断，临近边界极柔顺，避免死区门槛处出现速度突变
                    let pull = excess * min(1.0, 0.35 + excess * 4.5)
                    let ratio = min(1.0, pull / dist)
                    current = NormalizedPoint(
                        x: current.x + dx * ratio,
                        y: current.y + dy * ratio
                    ).clamped
                }
                result.append(current)
            }
            return result
        }

        let forward = pass(points)
        let backward = Array(pass(Array(points.reversed())).reversed())
        return zip(forward, backward).map { a, b in
            NormalizedPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5).clamped
        }
    }

    private func sampleGrid(_ grid: [NormalizedPoint], at time: TimeInterval) -> NormalizedPoint {
        guard !grid.isEmpty else { return .center }
        let position = time * Self.gridSampleRate
        let low = min(grid.count - 1, max(0, Int(floor(position))))
        let high = min(grid.count - 1, low + 1)
        let frac = min(1.0, max(0.0, position - Double(low)))
        let p0 = grid[low]
        let p1 = grid[high]
        return NormalizedPoint(
            x: p0.x + (p1.x - p0.x) * frac,
            y: p0.y + (p1.y - p0.y) * frac
        ).clamped
    }

    private func sampleTimeGrid(_ grid: [TimeInterval], at time: TimeInterval) -> TimeInterval {
        guard !grid.isEmpty else { return 0 }
        let idx = min(grid.count - 1, max(0, Int((time * Self.gridSampleRate).rounded())))
        return grid[idx]
    }

    private func cursorMetadata(at time: TimeInterval) -> (kind: CursorIconKind, isPressed: Bool) {
        guard !rawSamples.isEmpty else { return (.arrow, false) }
        // 二分查找不晚于 time 的最近采样点
        var lo = 0
        var hi = rawSamples.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if rawSamples[mid].time <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let sample = rawSamples[lo]
        return (sample.kind, sample.isPressed)
    }

    private func evaluateCursorPressScale(at time: TimeInterval, isPressed: Bool) -> Double {
        // 检查最近一次点击后的 0.18s 按压弹回动画
        for click in clicks.reversed() {
            let elapsed = time - click.time
            if elapsed < 0 { continue }
            if elapsed > 0.18 { break }
            let phase = elapsed / 0.18
            // 前 35% 快速下压到 0.84，后 65% 平滑回弹到 1.0
            if phase < 0.35 {
                let down = Self.smootherstep(phase / 0.35)
                return 1.0 - 0.16 * down
            } else {
                let up = Self.smootherstep((phase - 0.35) / 0.65)
                return 0.84 + 0.16 * up
            }
        }
        return isPressed ? 0.90 : 1.0
    }
}

// MARK: - 画布几何布局（预览与导出同源）

/// 演播室画布布局结果（所有尺寸均以像素表达，画布宽高保证偶数对齐）。
public struct StudioCanvasLayout: Equatable, Sendable {
    /// 最终画布像素尺寸（宽高均为 >= 2 的偶数）。
    public let canvasSize: CGSize
    /// 录屏视频内容在画布中的摆放矩形（CoreGraphics 左下原点像素坐标）。
    public let contentRectCG: CGRect
    /// 录屏视频内容在画布中的摆放矩形（左上原点像素坐标，便于鼠标点击命中换算）。
    public let contentRectTopLeft: CGRect
    /// 最终应用到内容的连续曲率圆角半径（像素）。
    public let cornerRadiusPixels: CGFloat
    /// 相对于 1080p 基准的视觉比例因子，用于让投影/光标/字幕在不同分辨率下观感一致。
    public let visualScale: CGFloat

    /// 计算演播室画布与内容摆放几何。
    ///
    /// - Parameters:
    ///   - sourcePixelSize: 源录屏视频像素尺寸。
    ///   - style: 画布样式（画幅比例、背景、留白比例、圆角）。
    ///   - maxLongSide: 输出最长边上限（像素；预览可传 1280，导出可传 2560 / 3840 / nil 表示按源尺寸）。
    public static func compute(
        sourcePixelSize: CGSize,
        style: StudioCanvasStyle,
        maxLongSide: Int? = nil
    ) -> StudioCanvasLayout {
        let srcW = max(2.0, Double(sourcePixelSize.width.isFinite ? sourcePixelSize.width : 1920))
        let srcH = max(2.0, Double(sourcePixelSize.height.isFinite ? sourcePixelSize.height : 1080))
        let srcAspect = srcW / srcH

        let effectivePadding: Double = (style.background == .none) ? 0.0 : style.paddingRatio

        // 1. 决定目标画布比例与基准尺寸
        var canvasW: Double
        var canvasH: Double
        if let targetAspect = style.aspectRatio.aspectValue {
            // 维持合理像素面积，避免切换 9:16 竖屏时画面被过度压扁或放大失真
            let baseShort = max(srcW, srcH) * 0.72
            if targetAspect >= 1.0 {
                canvasW = max(srcW, baseShort * targetAspect)
                canvasH = canvasW / targetAspect
            } else {
                canvasH = max(srcH, baseShort / targetAspect)
                canvasW = canvasH * targetAspect
            }
            // 上限保护：防止单边超 4K 导致 H.264 4096 限制或显存暴涨
            let cap = Double(maxLongSide ?? 3840)
            let longest = max(canvasW, canvasH)
            if longest > cap {
                let scale = cap / longest
                canvasW *= scale
                canvasH *= scale
            }
        } else {
            canvasW = srcW
            canvasH = srcH
            if let maxLongSide {
                let cap = Double(max(64, maxLongSide))
                let longest = max(canvasW, canvasH)
                if longest > cap {
                    let scale = cap / longest
                    canvasW *= scale
                    canvasH *= scale
                }
            }
        }

        // 严格偶数对齐（H.264 / HEVC 硬编硬性约束）
        let evenW = max(2, Int(canvasW.rounded()) & ~1)
        let evenH = max(2, Int(canvasH.rounded()) & ~1)
        let finalCanvas = CGSize(width: evenW, height: evenH)

        // 2. 在画布内扣除四周留白后按源视频宽高比居中适配（Aspect Fit）
        let shortSide = Double(min(evenW, evenH))
        let padPx = shortSide * effectivePadding
        let availW = max(2.0, Double(evenW) - padPx * 2.0)
        let availH = max(2.0, Double(evenH) - padPx * 2.0)

        let fitW: Double
        let fitH: Double
        if availW / availH >= srcAspect {
            fitH = availH
            fitW = fitH * srcAspect
        } else {
            fitW = availW
            fitH = fitW / srcAspect
        }

        let originX = (Double(evenW) - fitW) * 0.5
        let originY = (Double(evenH) - fitH) * 0.5
        let contentRect = CGRect(x: originX, y: originY, width: fitW, height: fitH)

        // 视觉比例因子（以 1080px 短边为 1.0 基准）
        let visualScale = CGFloat(max(0.45, shortSide / 1080.0))
        let effectiveCornerPx: CGFloat = (style.background == .none && style.aspectRatio == .original)
            ? 0
            : CGFloat(style.cornerRadius) * visualScale

        return StudioCanvasLayout(
            canvasSize: finalCanvas,
            contentRectCG: contentRect,
            contentRectTopLeft: contentRect, // 上下严格居中对称，TopLeft 与 CG 的 rect 数值一致
            cornerRadiusPixels: effectiveCornerPx,
            visualScale: visualScale
        )
    }

    /// 计算摄像头画中画气泡在 CoreGraphics（左下原点）坐标系下的像素矩形（支持动态缩放与居中主讲插值）。
    public func cameraBubbleRectCG(
        style: StudioCameraOverlayStyle,
        evaluated: EvaluatedCameraBubble = .neutral
    ) -> CGRect {
        let shortSide = min(canvasSize.width, canvasSize.height)
        let scale = CGFloat(evaluated.sizeScale)
        let cornerHeight = shortSide * CGFloat(style.sizeRatio) * scale
        let cornerWidth = (style.shape == .circle) ? cornerHeight : (cornerHeight * (4.0 / 3.0))
        // 缩小时稍微贴近角落边距，视觉更加紧凑精致
        let margin = max(14 * visualScale, shortSide * 0.032) * (0.82 + 0.18 * scale)

        let cornerX: CGFloat
        let cornerY: CGFloat
        switch style.corner {
        case .bottomLeft:
            cornerX = margin
            cornerY = margin
        case .bottomRight:
            cornerX = canvasSize.width - margin - cornerWidth
            cornerY = margin
        case .topLeft:
            cornerX = margin
            cornerY = canvasSize.height - margin - cornerHeight
        case .topRight:
            cornerX = canvasSize.width - margin - cornerWidth
            cornerY = canvasSize.height - margin - cornerHeight
        }
        let cornerRect = CGRect(x: cornerX, y: cornerY, width: cornerWidth, height: cornerHeight)

        let p = CGFloat(evaluated.spotlightProgress)
        guard p > 0.0005 else { return cornerRect }

        // 主讲聚焦大镜头：居中展示（圆形约短边 54%，圆角矩形保持 4:3 且不超宽 74%）
        var spotH = shortSide * (style.shape == .circle ? 0.54 : 0.52)
        var spotW = (style.shape == .circle) ? spotH : (spotH * (4.0 / 3.0))
        let maxSpotW = canvasSize.width * 0.74
        if spotW > maxSpotW {
            let k = maxSpotW / spotW
            spotW *= k
            spotH *= k
        }
        let spotRect = CGRect(
            x: (canvasSize.width - spotW) * 0.5,
            y: (canvasSize.height - spotH) * 0.5,
            width: spotW,
            height: spotH
        )

        return CGRect(
            x: cornerRect.origin.x + (spotRect.origin.x - cornerRect.origin.x) * p,
            y: cornerRect.origin.y + (spotRect.origin.y - cornerRect.origin.y) * p,
            width: cornerRect.width + (spotRect.width - cornerRect.width) * p,
            height: cornerRect.height + (spotRect.height - cornerRect.height) * p
        )
    }
}
