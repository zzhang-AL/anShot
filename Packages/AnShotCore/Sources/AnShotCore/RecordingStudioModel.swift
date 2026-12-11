//
//  RecordingStudioModel.swift
//  AnShotCore
//
//  录屏演播室（Recording Studio）纯领域模型与非破坏性工程持久化契约。
//  契约定义见 docs/recording-studio/model.md。
//
//  本文件不依赖任何 AppKit / AVFoundation / CoreImage 框架，
//  所有类型均严格满足 `Codable`、`Equatable`、`Sendable`。
//

import CoreGraphics
import Foundation

// MARK: - 归一化坐标与遥测采样

/// 归一化二维坐标点。
///
/// 坐标契约：原点在**被录内容左上角**，`x ∈ [0, 1]` 向右，`y ∈ [0, 1]` 向下，
/// 与 CoreGraphics 显示坐标及 `SCStream` 像素行序保持同一方向，避免二次翻转歧义。
public struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public static let center = NormalizedPoint(x: 0.5, y: 0.5)

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// 夹取到 `[0, 1] × [0, 1]` 合法范围。
    public var clamped: NormalizedPoint {
        NormalizedPoint(
            x: min(1.0, max(0.0, x.isFinite ? x : 0.5)),
            y: min(1.0, max(0.0, y.isFinite ? y : 0.5))
        )
    }

    /// 两点间欧氏距离。
    public func distance(to other: NormalizedPoint) -> Double {
        hypot(x - other.x, y - other.y)
    }
}

/// 光标形态类型（用于在演播室后期以高清矢量重绘常见系统光标）。
public enum CursorIconKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case arrow
    case iBeam
    case pointingHand
    case crosshair
}

/// 录制期采集的单条光标位置采样点。
public struct RecordedCursorSample: Codable, Equatable, Sendable {
    /// 相对于影片文件时间轴原点（已扣除暂停时长）的时间戳（秒）。
    public var time: TimeInterval
    /// 归一化屏幕内容坐标（左上原点）。
    public var position: NormalizedPoint
    /// 采样瞬间是否有鼠标按键处于按下态。
    public var isPressed: Bool
    /// 当时的系统光标形态。
    public var kind: CursorIconKind

    public init(
        time: TimeInterval,
        position: NormalizedPoint,
        isPressed: Bool = false,
        kind: CursorIconKind = .arrow
    ) {
        self.time = time
        self.position = position
        self.isPressed = isPressed
        self.kind = kind
    }
}

/// 录制期采集的一次鼠标点击事件。
public struct RecordedClickEvent: Codable, Equatable, Sendable {
    /// 影片文件时间轴上的发生时刻（秒）。
    public var time: TimeInterval
    /// 点击在捕获区域内的归一化坐标（左上原点）。
    public var position: NormalizedPoint
    /// 按键编号：0 = 左键，1 = 右键，2 = 中键。
    public var buttonNumber: Int

    public init(time: TimeInterval, position: NormalizedPoint, buttonNumber: Int = 0) {
        self.time = time
        self.position = position
        self.buttonNumber = buttonNumber
    }
}

/// 一次按键记录事件（已通过安全输入态与敏感应用隐私守卫）。
public struct RecordedKeystrokeEvent: Codable, Equatable, Sendable {
    /// 影片文件时间轴上的发生时刻（秒）。
    public var time: TimeInterval
    /// 格式化好的键帽文本，例如 `⌘ ⇧ A`、`Esc`。
    public var displayText: String
    /// 是否包含 Command / Control / Option 快捷键修饰键。
    public var isShortcutCombo: Bool

    public init(time: TimeInterval, displayText: String, isShortcutCombo: Bool = false) {
        self.time = time
        self.displayText = displayText
        self.isShortcutCombo = isShortcutCombo
    }

    /// 采集期系统单调运行时间别名（与实时字幕采集模型共用同一数据结构）。
    public var uptime: TimeInterval { time }

    /// 按键采集端构造器（`uptime` 与 `time` 同源存储）。
    public init(displayText: String, uptime: TimeInterval, isShortcutCombo: Bool = false) {
        self.time = uptime
        self.displayText = displayText
        self.isShortcutCombo = isShortcutCombo
    }

    /// 是否属于面向演示观众的高语义快捷键/功能键（过滤普通打字单字母、数字、拼音敲击与退格刷屏）。
    public var isQualifiedShortcutDisplay: Bool {
        if isShortcutCombo { return true }
        let base = Self.stripRepeatSuffix(displayText)
        if base.isEmpty { return false }
        // 含快捷键修饰符号（⌘ / ⌃ / ⌥）的旧数据一律视为快捷键
        if base.contains("⌘") || base.contains("⌃") || base.contains("⌥") {
            return true
        }
        // Shift + 功能/导航键（如 ⇧ ⇥、⇧ ↵、⇧ ↑）；排除日常打字大写字母（如 ⇧ A）
        if base.hasPrefix("⇧ ") {
            let key = String(base.dropFirst(2))
            return Self.notableFunctionKeyTokens.contains(key)
        }
        // 无修饰键时仅保留 Esc 与 F1–F20，不把普通打字字母/空格/退格刷满屏
        return base == "Esc" || Self.isFunctionKeyToken(base)
    }

    private static let notableFunctionKeyTokens: Set<String> = [
        "↵", "⇥", "Space", "⌫", "⌦", "Esc", "⌤", "↖", "↘", "⇞", "⇟",
        "←", "→", "↑", "↓",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10",
        "F11", "F12", "F13", "F14", "F15", "F16", "F17", "F18", "F19", "F20"
    ]

    private static func isFunctionKeyToken(_ token: String) -> Bool {
        guard token.hasPrefix("F"), let num = Int(token.dropFirst()) else { return false }
        return (1...20).contains(num)
    }

    private static func stripRepeatSuffix(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " ×", options: .backwards) {
            return String(trimmed[..<range.lowerBound])
        }
        return trimmed
    }
}

/// 录制期采集的一次摄像头主讲聚焦切换事件（快捷键 / 双击气泡放大至居中主讲模式或缩回角落）。
public struct RecordedCameraSpotlightEvent: Codable, Equatable, Sendable {
    /// 影片文件时间轴上的发生时刻（秒，已扣除暂停时长）。
    public var time: TimeInterval
    /// `true` 表示放大飞移至中央主讲模式；`false` 表示缩回角落气泡。
    public var isSpotlight: Bool

    public init(time: TimeInterval, isSpotlight: Bool) {
        self.time = max(0, time)
        self.isSpotlight = isSpotlight
    }
}

/// 一次录屏会话的完整行为遥测数据。
///
/// 轻量化存储：60Hz 采样 10 分钟约 36,000 点，编码体积在 1–2 MB 量级，
/// 让后期可以 100% 无损调整缩放、光标大小、轨迹平滑与点击/按键特效。
public struct RecordingTelemetry: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// 原始录制有效时长（秒，不含暂停）。
    public var duration: TimeInterval
    /// 源视频像素宽度。
    public var frameWidth: Int
    /// 源视频像素高度。
    public var frameHeight: Int
    /// 源视频目标帧率。
    public var frameRate: Int
    /// 捕获目标所在显示器的物理缩放系数（Retina 通常为 2.0）。
    public var scaleFactor: Double
    /// 录制源视频时是否已隐藏系统原生光标（true 时后期默认启用高清矢量光标重绘）。
    public var cursorHiddenInSourceVideo: Bool
    /// 源视频是否包含有效系统声音轨。
    public var hasSystemAudio: Bool
    /// 源视频是否包含有效麦克风轨。
    public var hasMicrophone: Bool
    /// 按时间升序排列的光标轨迹采样点。
    public var cursorSamples: [RecordedCursorSample]
    /// 按时间升序排列的鼠标点击事件。
    public var clicks: [RecordedClickEvent]
    /// 按时间升序排列的按键字幕事件。
    public var keystrokes: [RecordedKeystrokeEvent]
    /// 按时间升序排列的摄像头主讲聚焦模式切换事件。
    public var cameraSpotlightEvents: [RecordedCameraSpotlightEvent]

    public init(
        schemaVersion: Int = RecordingTelemetry.currentSchemaVersion,
        duration: TimeInterval,
        frameWidth: Int,
        frameHeight: Int,
        frameRate: Int = 60,
        scaleFactor: Double = 2.0,
        cursorHiddenInSourceVideo: Bool = true,
        hasSystemAudio: Bool = false,
        hasMicrophone: Bool = false,
        cursorSamples: [RecordedCursorSample] = [],
        clicks: [RecordedClickEvent] = [],
        keystrokes: [RecordedKeystrokeEvent] = [],
        cameraSpotlightEvents: [RecordedCameraSpotlightEvent] = []
    ) {
        self.schemaVersion = schemaVersion
        self.duration = max(0, duration)
        self.frameWidth = max(2, frameWidth)
        self.frameHeight = max(2, frameHeight)
        self.frameRate = max(1, frameRate)
        self.scaleFactor = max(0.5, scaleFactor)
        self.cursorHiddenInSourceVideo = cursorHiddenInSourceVideo
        self.hasSystemAudio = hasSystemAudio
        self.hasMicrophone = hasMicrophone
        self.cursorSamples = cursorSamples
        self.clicks = clicks
        self.keystrokes = keystrokes
        self.cameraSpotlightEvents = cameraSpotlightEvents
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case duration
        case frameWidth
        case frameHeight
        case frameRate
        case scaleFactor
        case cursorHiddenInSourceVideo
        case hasSystemAudio
        case hasMicrophone
        case cursorSamples
        case clicks
        case keystrokes
        case cameraSpotlightEvents
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.duration = max(0, try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0)
        self.frameWidth = max(2, try c.decodeIfPresent(Int.self, forKey: .frameWidth) ?? 1920)
        self.frameHeight = max(2, try c.decodeIfPresent(Int.self, forKey: .frameHeight) ?? 1080)
        self.frameRate = max(1, try c.decodeIfPresent(Int.self, forKey: .frameRate) ?? 60)
        self.scaleFactor = max(0.5, try c.decodeIfPresent(Double.self, forKey: .scaleFactor) ?? 2.0)
        self.cursorHiddenInSourceVideo = try c.decodeIfPresent(Bool.self, forKey: .cursorHiddenInSourceVideo) ?? true
        self.hasSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .hasSystemAudio) ?? false
        self.hasMicrophone = try c.decodeIfPresent(Bool.self, forKey: .hasMicrophone) ?? false
        self.cursorSamples = try c.decodeIfPresent([RecordedCursorSample].self, forKey: .cursorSamples) ?? []
        self.clicks = try c.decodeIfPresent([RecordedClickEvent].self, forKey: .clicks) ?? []
        self.keystrokes = try c.decodeIfPresent([RecordedKeystrokeEvent].self, forKey: .keystrokes) ?? []
        self.cameraSpotlightEvents = try c.decodeIfPresent([RecordedCameraSpotlightEvent].self, forKey: .cameraSpotlightEvents) ?? []
    }

    /// 将录制期的主讲聚焦开关事件流规整为连续半开时间区间 `[start, end)`。
    public static func spotlightRanges(
        from events: [RecordedCameraSpotlightEvent],
        duration: TimeInterval
    ) -> [StudioTimeRange] {
        guard !events.isEmpty, duration > 0.05 else { return [] }
        let sorted = events.sorted { $0.time < $1.time }
        var ranges: [StudioTimeRange] = []
        var activeStart: TimeInterval?
        for event in sorted {
            let t = min(duration, max(0, event.time))
            if event.isSpotlight {
                if activeStart == nil {
                    activeStart = t
                }
            } else if let start = activeStart {
                if t - start >= 0.15 {
                    ranges.append(StudioTimeRange(start: start, end: t))
                }
                activeStart = nil
            }
        }
        if let start = activeStart, duration - start >= 0.15 {
            ranges.append(StudioTimeRange(start: start, end: duration))
        }
        return ranges
    }
}

// MARK: - 运镜缩放与粗剪区间

/// 缩放片段的镜头聚焦模式。
public enum ZoomFocusMode: Codable, Equatable, Hashable, Sendable {
    /// 自动模式：镜头如云台般平滑跟随鼠标移动，始终将操作焦点稳妥保持在画面中。
    case followCursor
    /// 手动模式：固定放大并锁定在用户于预览画面指定的局部操作区域。
    case fixedPoint(NormalizedPoint)

    /// 是否为自动跟随鼠标模式。
    public var isFollowCursor: Bool {
        if case .followCursor = self { return true }
        return false
    }

    /// 手动模式下返回指定定点；自动模式返回 nil。
    public var fixedFocusPoint: NormalizedPoint? {
        if case .fixedPoint(let point) = self { return point }
        return nil
    }
}

/// 时间轴上的一段局部缩放运镜片段。
public struct ZoomSegment: Identifiable, Codable, Equatable, Sendable {
    public static let scaleRange: ClosedRange<Double> = 1.15...3.5
    public static let minimumDuration: TimeInterval = 0.4
    public static let defaultScale: Double = 1.85
    public static let defaultEaseIn: TimeInterval = 0.58
    public static let defaultEaseOut: TimeInterval = 0.72

    public var id: UUID
    /// 片段开始时刻（源视频时间轴，秒）。
    public var startTime: TimeInterval
    /// 片段结束时刻（源视频时间轴，秒）。
    public var endTime: TimeInterval
    /// 目标放大倍率（例如 2.0 表示 200%）。
    public var scale: Double
    /// 聚焦模式（自动跟随鼠标 / 手动定点锁定）。
    public var focusMode: ZoomFocusMode
    /// 推镜入场缓动时长（秒）。
    public var easeInDuration: TimeInterval
    /// 拉回退场缓动时长（秒）。
    public var easeOutDuration: TimeInterval
    /// 是否由自动运镜算法生成（供 UI 标识与「仅重置自动段」使用）。
    public var isAutoGenerated: Bool

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        scale: Double = ZoomSegment.defaultScale,
        focusMode: ZoomFocusMode = .followCursor,
        easeInDuration: TimeInterval = ZoomSegment.defaultEaseIn,
        easeOutDuration: TimeInterval = ZoomSegment.defaultEaseOut,
        isAutoGenerated: Bool = false
    ) {
        self.id = id
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + Self.minimumDuration, endTime)
        self.scale = min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, scale))
        self.focusMode = focusMode
        self.easeInDuration = max(0.05, easeInDuration)
        self.easeOutDuration = max(0.05, easeOutDuration)
        self.isAutoGenerated = isAutoGenerated
    }

    /// 片段总时长（秒）。
    public var duration: TimeInterval {
        max(0, endTime - startTime)
    }
}

/// 局部变速快进片段（例如把等待编译/加载的枯燥区间设为 2× / 4× / 8× 丝滑快进保留上下文）。
public struct StudioSpeedSegment: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let rateRange: ClosedRange<Double> = 1.25...8.0
    public static let presetRates: [Double] = [1.5, 2.0, 4.0, 8.0]
    public static let minimumDuration: TimeInterval = 0.4

    public var id: UUID
    /// 源视频起始时刻（秒）。
    public var startTime: TimeInterval
    /// 源视频结束时刻（秒）。
    public var endTime: TimeInterval
    /// 快进倍率（`1.25...8.0`，常用 2× / 4× / 8×）。
    public var rate: Double

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        rate: Double = 2.0
    ) {
        self.id = id
        self.startTime = max(0, startTime.isFinite ? startTime : 0)
        let safeEnd = endTime.isFinite ? endTime : self.startTime + Self.minimumDuration
        self.endTime = max(self.startTime + Self.minimumDuration, safeEnd)
        self.rate = min(Self.rateRange.upperBound, max(Self.rateRange.lowerBound, rate.isFinite ? rate : 2.0))
    }

    public var duration: TimeInterval { max(0, endTime - startTime) }

    /// 紧凑展示倍率文本（如 `2×`、`1.5×`）。
    public var shortRateLabel: String {
        rate == floor(rate) ? String(format: "%.0f×", rate) : String(format: "%.1f×", rate)
    }

    /// 切换到下一档常用快进倍率（1.5× → 2× → 4× → 8× → 1.5×）。
    public func nextPresetRate() -> Double {
        for preset in Self.presetRates where preset > rate + 0.05 {
            return preset
        }
        return Self.presetRates[0]
    }
}

/// 时间轴上的一个半开区间 `[start, end)`，用于表示被粗剪删除的片段或保留片段。
public struct StudioTimeRange: Codable, Equatable, Hashable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        let safeStart = max(0, start.isFinite ? start : 0)
        let safeEnd = max(safeStart, end.isFinite ? end : safeStart)
        self.start = safeStart
        self.end = safeEnd
    }

    public var duration: TimeInterval {
        max(0, end - start)
    }

    public var isEmpty: Bool {
        duration <= 0.0001
    }

    public func contains(_ time: TimeInterval) -> Bool {
        time >= start && time < end
    }
}

// MARK: - 画布、背景与画幅比例

/// 演播室成片输出画幅比例。
public enum StudioAspectRatio: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case original
    case ratio16x9
    case ratio9x16
    case ratio1x1
    case ratio4x3

    /// 面向用户的中文名称。
    public var displayName: String {
        switch self {
        case .original:  return "原始比例"
        case .ratio16x9: return "16:9 横屏"
        case .ratio9x16: return "9:16 竖屏"
        case .ratio1x1:  return "1:1 方形"
        case .ratio4x3:  return "4:3 标准"
        }
    }

    /// 简短徽章标签。
    public var shortLabel: String {
        switch self {
        case .original:  return "原始"
        case .ratio16x9: return "16:9"
        case .ratio9x16: return "9:16"
        case .ratio1x1:  return "1:1"
        case .ratio4x3:  return "4:3"
        }
    }

    /// 目标宽高比（宽 / 高）；`.original` 返回 nil。
    public var aspectValue: Double? {
        switch self {
        case .original:  return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio9x16: return 9.0 / 16.0
        case .ratio1x1:  return 1.0
        case .ratio4x3:  return 4.0 / 3.0
        }
    }
}

/// 精选演播室高级背景渐变预设（2026 Apple 级低饱和莫兰迪与空气柔光美学）。
public enum StudioBackgroundPreset: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case liquidSilver
    case midnightOcean
    case obsidianDark
    case warmSand
    case skyBreeze
    case emeraldMist
    case sunsetPeach
    case auroraViolet

    public var displayName: String {
        switch self {
        case .liquidSilver:  return "云雾钛银"
        case .midnightOcean: return "深空靛蓝"
        case .obsidianDark:  return "黑曜石墨"
        case .warmSand:      return "北欧奶油"
        case .skyBreeze:     return "晴空冰雾"
        case .emeraldMist:   return "苔原青雾"
        case .sunsetPeach:   return "暮光香槟"
        case .auroraViolet:  return "莫兰迪雾紫"
        }
    }

    /// 渐变色标（起点、中点、终点）及默认角度（度）。
    public var palette: (start: RGBAColor, middle: RGBAColor, end: RGBAColor, angleDegrees: Double) {
        switch self {
        case .liquidSilver:
            return (
                RGBAColor(r: 0.76, g: 0.82, b: 0.90, a: 1.0),
                RGBAColor(r: 0.86, g: 0.90, b: 0.95, a: 1.0),
                RGBAColor(r: 0.69, g: 0.76, b: 0.86, a: 1.0),
                135
            )
        case .midnightOcean:
            return (
                RGBAColor(r: 0.06, g: 0.09, b: 0.16, a: 1.0),
                RGBAColor(r: 0.10, g: 0.16, b: 0.27, a: 1.0),
                RGBAColor(r: 0.16, g: 0.25, b: 0.39, a: 1.0),
                138
            )
        case .obsidianDark:
            return (
                RGBAColor(r: 0.07, g: 0.08, b: 0.10, a: 1.0),
                RGBAColor(r: 0.12, g: 0.13, b: 0.16, a: 1.0),
                RGBAColor(r: 0.18, g: 0.20, b: 0.24, a: 1.0),
                135
            )
        case .warmSand:
            return (
                RGBAColor(r: 0.95, g: 0.92, b: 0.88, a: 1.0),
                RGBAColor(r: 0.91, g: 0.87, b: 0.82, a: 1.0),
                RGBAColor(r: 0.85, g: 0.80, b: 0.74, a: 1.0),
                142
            )
        case .skyBreeze:
            return (
                RGBAColor(r: 0.73, g: 0.85, b: 0.96, a: 1.0),
                RGBAColor(r: 0.85, g: 0.92, b: 0.98, a: 1.0),
                RGBAColor(r: 0.66, g: 0.79, b: 0.93, a: 1.0),
                130
            )
        case .emeraldMist:
            return (
                RGBAColor(r: 0.09, g: 0.22, b: 0.23, a: 1.0),
                RGBAColor(r: 0.16, g: 0.34, b: 0.33, a: 1.0),
                RGBAColor(r: 0.28, g: 0.47, b: 0.44, a: 1.0),
                136
            )
        case .sunsetPeach:
            return (
                RGBAColor(r: 0.94, g: 0.80, b: 0.73, a: 1.0),
                RGBAColor(r: 0.92, g: 0.85, b: 0.79, a: 1.0),
                RGBAColor(r: 0.84, g: 0.68, b: 0.66, a: 1.0),
                132
            )
        case .auroraViolet:
            return (
                RGBAColor(r: 0.42, g: 0.44, b: 0.66, a: 1.0),
                RGBAColor(r: 0.56, g: 0.52, b: 0.72, a: 1.0),
                RGBAColor(r: 0.71, g: 0.61, b: 0.74, a: 1.0),
                135
            )
        }
    }

    /// 叠加空气纵深感的右上/左下双柔光点缀色（营造 macOS 原生壁纸级 Mesh 丝绸质感）。
    public var ambientGlows: (topRight: RGBAColor, bottomLeft: RGBAColor) {
        switch self {
        case .liquidSilver:
            return (
                RGBAColor(r: 1.00, g: 1.00, b: 1.00, a: 0.42),
                RGBAColor(r: 0.62, g: 0.74, b: 0.92, a: 0.20)
            )
        case .midnightOcean:
            return (
                RGBAColor(r: 0.36, g: 0.60, b: 0.96, a: 0.20),
                RGBAColor(r: 0.12, g: 0.44, b: 0.56, a: 0.18)
            )
        case .obsidianDark:
            return (
                RGBAColor(r: 0.76, g: 0.82, b: 0.94, a: 0.11),
                RGBAColor(r: 0.40, g: 0.46, b: 0.60, a: 0.10)
            )
        case .warmSand:
            return (
                RGBAColor(r: 1.00, g: 0.98, b: 0.94, a: 0.36),
                RGBAColor(r: 0.82, g: 0.72, b: 0.62, a: 0.18)
            )
        case .skyBreeze:
            return (
                RGBAColor(r: 1.00, g: 1.00, b: 1.00, a: 0.40),
                RGBAColor(r: 0.45, g: 0.68, b: 0.95, a: 0.20)
            )
        case .emeraldMist:
            return (
                RGBAColor(r: 0.56, g: 0.86, b: 0.78, a: 0.18),
                RGBAColor(r: 0.14, g: 0.40, b: 0.46, a: 0.18)
            )
        case .sunsetPeach:
            return (
                RGBAColor(r: 1.00, g: 0.94, b: 0.88, a: 0.34),
                RGBAColor(r: 0.82, g: 0.56, b: 0.60, a: 0.20)
            )
        case .auroraViolet:
            return (
                RGBAColor(r: 0.92, g: 0.86, b: 0.98, a: 0.22),
                RGBAColor(r: 0.34, g: 0.44, b: 0.78, a: 0.20)
            )
        }
    }
}

/// 画布背景填充方式。
public enum StudioBackgroundStyle: Codable, Equatable, Hashable, Sendable {
    /// 无背景：录屏内容铺满画布（无留白圆角投影时与普通录屏一致）。
    case none
    /// 单一纯色背景。
    case solid(RGBAColor)
    /// 精选渐变预设。
    case gradient(StudioBackgroundPreset)
    /// 自定义双色线性渐变。
    case customGradient(start: RGBAColor, end: RGBAColor, angleDegrees: Double)
    /// 本地图片或当前 macOS 桌面壁纸背景（支持柔和景深模糊 `blurRadius: 0...24`）。
    case image(path: String, blurRadius: Double = 4.0)
}

/// 演播室画布外观配置（画幅比例、背景、边距、Apple G2 连续曲率圆角、投影、动态运动模糊）。
public struct StudioCanvasStyle: Codable, Equatable, Sendable {
    public var aspectRatio: StudioAspectRatio
    public var background: StudioBackgroundStyle
    /// 四周留白比例（相对于画布短边，`0.0...0.24`）。
    public var paddingRatio: Double
    /// 录屏画面圆角半径（逻辑像素，`0...48`）。
    public var cornerRadius: Double
    /// 画面投影强度（`0.0...1.0`）。
    public var shadowIntensity: Double
    /// 快速推镜与高速移镜时的 GPU 动态运动模糊强度（`0.0...1.0`，`0` 关闭，默认 `0.35`）。
    public var motionBlurIntensity: Double

    public init(
        aspectRatio: StudioAspectRatio = .original,
        background: StudioBackgroundStyle = .gradient(.liquidSilver),
        paddingRatio: Double = 0.06,
        cornerRadius: Double = 18,
        shadowIntensity: Double = 0.65,
        motionBlurIntensity: Double = 0.35
    ) {
        self.aspectRatio = aspectRatio
        self.background = background
        self.paddingRatio = min(0.24, max(0.0, paddingRatio))
        self.cornerRadius = min(48, max(0, cornerRadius))
        self.shadowIntensity = min(1.0, max(0.0, shadowIntensity))
        self.motionBlurIntensity = min(1.0, max(0.0, motionBlurIntensity))
    }

    private enum CodingKeys: String, CodingKey {
        case aspectRatio
        case background
        case paddingRatio
        case cornerRadius
        case shadowIntensity
        case motionBlurIntensity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.aspectRatio = try c.decodeIfPresent(StudioAspectRatio.self, forKey: .aspectRatio) ?? .original
        self.background = try c.decodeIfPresent(StudioBackgroundStyle.self, forKey: .background) ?? .gradient(.liquidSilver)
        self.paddingRatio = min(0.24, max(0.0, try c.decodeIfPresent(Double.self, forKey: .paddingRatio) ?? 0.06))
        self.cornerRadius = min(48, max(0, try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 18))
        self.shadowIntensity = min(1.0, max(0.0, try c.decodeIfPresent(Double.self, forKey: .shadowIntensity) ?? 0.65))
        self.motionBlurIntensity = min(1.0, max(0.0, try c.decodeIfPresent(Double.self, forKey: .motionBlurIntensity) ?? 0.35))
    }
}

// MARK: - 光标、音轨与摄像头样式

/// 演播室矢量光标视觉样式。
public enum CursorVisualStyle: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// 经典 macOS 黑底白边高对比箭头。
    case macArrow
    /// 现代极简圆形实心光标。
    case modernDot
    /// 强调光环光标（带柔和聚光外圈）。
    case spotlightRing

    public var displayName: String {
        switch self {
        case .macArrow:      return "经典箭头"
        case .modernDot:     return "极简圆点"
        case .spotlightRing: return "光环聚焦"
        }
    }
}

/// 按键字幕过滤模式（默认仅展示快捷键，避免普通打字刷屏）。
public enum KeystrokeDisplayMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// 仅展示快捷键组合（⌘ / ⌃ / ⌥、⇧+功能键）与高语义功能键（Esc / F1–F20）。
    case shortcutsOnly
    /// 展示全部已采集的按键。
    case allKeys

    public var displayName: String {
        switch self {
        case .shortcutsOnly: return "仅快捷键"
        case .allKeys:       return "全部按键"
        }
    }
}

/// 演播室光标、点击高亮与按键字幕配置。
public struct StudioCursorStyle: Codable, Equatable, Sendable {
    /// 是否叠加高清矢量光标。
    public var showsCursor: Bool
    /// 光标外观样式。
    public var visualStyle: CursorVisualStyle
    /// 光标相对尺寸倍率（`0.6...2.2`，默认 `1.0` 为原生比例）。
    public var sizeScale: Double
    /// 光标轨迹去抖平滑强度（`0.0...1.0`）。
    public var smoothing: Double
    /// 光标静止超过阈值后是否平滑自动淡出隐藏。
    public var autoHideWhenIdle: Bool
    /// 静止淡出触发延迟（秒）。
    public var idleHideDelay: TimeInterval
    /// 是否绘制点击脉冲波纹。
    public var highlightsClicks: Bool
    /// 是否显示按键字幕胶囊。
    public var showsKeystrokes: Bool
    /// 按键字幕展示范围（默认仅快捷键，自动过滤日常打字拼音单字母噪声）。
    public var keystrokeDisplayMode: KeystrokeDisplayMode

    public init(
        showsCursor: Bool = true,
        visualStyle: CursorVisualStyle = .macArrow,
        sizeScale: Double = 1.0,
        smoothing: Double = 0.65,
        autoHideWhenIdle: Bool = false,
        idleHideDelay: TimeInterval = 2.0,
        highlightsClicks: Bool = true,
        showsKeystrokes: Bool = true,
        keystrokeDisplayMode: KeystrokeDisplayMode = .shortcutsOnly
    ) {
        self.showsCursor = showsCursor
        self.visualStyle = visualStyle
        self.sizeScale = min(2.2, max(0.6, sizeScale))
        self.smoothing = min(1.0, max(0.0, smoothing))
        self.autoHideWhenIdle = autoHideWhenIdle
        self.idleHideDelay = max(0.5, idleHideDelay)
        self.highlightsClicks = highlightsClicks
        self.showsKeystrokes = showsKeystrokes
        self.keystrokeDisplayMode = keystrokeDisplayMode
    }

    private enum CodingKeys: String, CodingKey {
        case showsCursor
        case visualStyle
        case sizeScale
        case smoothing
        case autoHideWhenIdle
        case idleHideDelay
        case highlightsClicks
        case showsKeystrokes
        case keystrokeDisplayMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.showsCursor = try c.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? true
        self.visualStyle = try c.decodeIfPresent(CursorVisualStyle.self, forKey: .visualStyle) ?? .macArrow
        let decodedSize = try c.decodeIfPresent(Double.self, forKey: .sizeScale) ?? 1.0
        self.sizeScale = min(2.2, max(0.6, decodedSize))
        let decodedSmooth = try c.decodeIfPresent(Double.self, forKey: .smoothing) ?? 0.65
        self.smoothing = min(1.0, max(0.0, decodedSmooth))
        self.autoHideWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .autoHideWhenIdle) ?? false
        self.idleHideDelay = max(0.5, try c.decodeIfPresent(TimeInterval.self, forKey: .idleHideDelay) ?? 2.0)
        self.highlightsClicks = try c.decodeIfPresent(Bool.self, forKey: .highlightsClicks) ?? true
        self.showsKeystrokes = try c.decodeIfPresent(Bool.self, forKey: .showsKeystrokes) ?? true
        self.keystrokeDisplayMode = try c.decodeIfPresent(KeystrokeDisplayMode.self, forKey: .keystrokeDisplayMode) ?? .shortcutsOnly
    }
}

/// 演播室双音轨独立音量混合与人声增强配置。
public struct StudioAudioMix: Codable, Equatable, Sendable {
    /// 系统声音音量倍率（`0.0...2.0`，1.0 = 100%）。
    public var systemVolume: Double
    public var systemMuted: Bool
    /// 麦克风音量倍率（`0.0...2.0`，1.0 = 100%）。
    public var microphoneVolume: Double
    public var microphoneMuted: Bool
    /// 人声一键降噪（高通去低频轰鸣 + 自适应底噪门限抑制风扇与键盘声）。
    public var voiceNoiseReduction: Bool
    /// 广播响度均衡归一化（动态压缩 + 真峰值防爆音软限幅，对齐 `-14 LUFS` 清晰播客听感）。
    public var voiceLoudnessNormalize: Bool

    public init(
        systemVolume: Double = 1.0,
        systemMuted: Bool = false,
        microphoneVolume: Double = 1.0,
        microphoneMuted: Bool = false,
        voiceNoiseReduction: Bool = false,
        voiceLoudnessNormalize: Bool = false
    ) {
        self.systemVolume = min(2.0, max(0.0, systemVolume))
        self.systemMuted = systemMuted
        self.microphoneVolume = min(2.0, max(0.0, microphoneVolume))
        self.microphoneMuted = microphoneMuted
        self.voiceNoiseReduction = voiceNoiseReduction
        self.voiceLoudnessNormalize = voiceLoudnessNormalize
    }

    private enum CodingKeys: String, CodingKey {
        case systemVolume
        case systemMuted
        case microphoneVolume
        case microphoneMuted
        case voiceNoiseReduction
        case voiceLoudnessNormalize
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.systemVolume = min(2.0, max(0.0, try c.decodeIfPresent(Double.self, forKey: .systemVolume) ?? 1.0))
        self.systemMuted = try c.decodeIfPresent(Bool.self, forKey: .systemMuted) ?? false
        self.microphoneVolume = min(2.0, max(0.0, try c.decodeIfPresent(Double.self, forKey: .microphoneVolume) ?? 1.0))
        self.microphoneMuted = try c.decodeIfPresent(Bool.self, forKey: .microphoneMuted) ?? false
        self.voiceNoiseReduction = try c.decodeIfPresent(Bool.self, forKey: .voiceNoiseReduction) ?? false
        self.voiceLoudnessNormalize = try c.decodeIfPresent(Bool.self, forKey: .voiceLoudnessNormalize) ?? false
    }

    /// 实际生效的系统声音增益。
    public var effectiveSystemGain: Float {
        systemMuted ? 0 : Float(min(2.0, max(0.0, systemVolume)))
    }

    /// 实际生效的麦克风增益。
    public var effectiveMicrophoneGain: Float {
        microphoneMuted ? 0 : Float(min(2.0, max(0.0, microphoneVolume)))
    }
}

/// 摄像头画中画气泡角落位置。
public enum CameraBubbleCorner: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight

    public var displayName: String {
        switch self {
        case .bottomLeft:  return "左下"
        case .bottomRight: return "右下"
        case .topLeft:     return "左上"
        case .topRight:    return "右上"
        }
    }
}

/// 摄像头画中画气泡形状。
public enum CameraBubbleShape: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case circle
    case roundedRect

    public var displayName: String {
        switch self {
        case .circle:      return "圆形气泡"
        case .roundedRect: return "圆角矩形"
        }
    }
}

/// 摄像头画中画气泡外观与智能动态缩放配置。
public struct StudioCameraOverlayStyle: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var corner: CameraBubbleCorner
    public var shape: CameraBubbleShape
    /// 气泡宽度占最终画布短边的比例（`0.12...0.34`）。
    public var sizeRatio: Double
    /// 是否水平镜像（前置镜头默认镜像更符合直觉）。
    public var isMirrored: Bool
    /// 画面推镜放大聚焦细节时是否自动平滑缩小气泡（避免特写遮挡画面）。
    public var shrinksDuringZoom: Bool
    /// 鼠标光标靠近气泡所在角落时是否自动平滑缩小并微淡避让（不遮挡按钮操作）。
    public var avoidsCursorProximity: Bool
    /// 居中主讲聚焦期间是否对背后录屏画面叠加柔和景深虚化与压暗（突出人像主体）。
    public var dimsBackdropOnSpotlight: Bool

    public init(
        isEnabled: Bool = true,
        corner: CameraBubbleCorner = .bottomRight,
        shape: CameraBubbleShape = .circle,
        sizeRatio: Double = 0.22,
        isMirrored: Bool = true,
        shrinksDuringZoom: Bool = true,
        avoidsCursorProximity: Bool = true,
        dimsBackdropOnSpotlight: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.corner = corner
        self.shape = shape
        self.sizeRatio = min(0.34, max(0.12, sizeRatio))
        self.isMirrored = isMirrored
        self.shrinksDuringZoom = shrinksDuringZoom
        self.avoidsCursorProximity = avoidsCursorProximity
        self.dimsBackdropOnSpotlight = dimsBackdropOnSpotlight
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case corner
        case shape
        case sizeRatio
        case isMirrored
        case shrinksDuringZoom
        case avoidsCursorProximity
        case dimsBackdropOnSpotlight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.corner = try c.decodeIfPresent(CameraBubbleCorner.self, forKey: .corner) ?? .bottomRight
        self.shape = try c.decodeIfPresent(CameraBubbleShape.self, forKey: .shape) ?? .circle
        let decodedRatio = try c.decodeIfPresent(Double.self, forKey: .sizeRatio) ?? 0.22
        self.sizeRatio = min(0.34, max(0.12, decodedRatio))
        self.isMirrored = try c.decodeIfPresent(Bool.self, forKey: .isMirrored) ?? true
        self.shrinksDuringZoom = try c.decodeIfPresent(Bool.self, forKey: .shrinksDuringZoom) ?? true
        self.avoidsCursorProximity = try c.decodeIfPresent(Bool.self, forKey: .avoidsCursorProximity) ?? true
        self.dimsBackdropOnSpotlight = try c.decodeIfPresent(Bool.self, forKey: .dimsBackdropOnSpotlight) ?? true
    }
}

// MARK: - 演播室完整工程模型

/// 录屏演播室的非破坏性编辑工程（可序列化为 `.anshotstudio.json` sidecar）。
public struct RecordingStudioProject: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let sidecarSuffix = ".anshotstudio.json"

    public var schemaVersion: Int
    /// 原始录屏 MP4 路径。
    public var sourceVideoPath: String
    /// 可选旁路摄像头 MP4 路径。
    public var cameraVideoPath: String?
    /// 录制期采集的光标、点击、按键与画幅元数据。
    public var telemetry: RecordingTelemetry
    /// 首部裁剪起点（源时间，秒）。
    public var trimStart: TimeInterval
    /// 尾部裁剪终点（源时间，秒）。
    public var trimEnd: TimeInterval
    /// 中间粗剪删除区间列表。
    public var cutRanges: [StudioTimeRange]
    /// 局部缩放运镜片段列表。
    public var zoomSegments: [ZoomSegment]
    /// 镜头跟随鼠标平移的云台阻尼平滑强度（`0.0...1.0`）。
    public var cameraFollowSmoothing: Double
    /// 画布美化配置。
    public var canvas: StudioCanvasStyle
    /// 光标与按键字幕配置。
    public var cursor: StudioCursorStyle
    /// 音轨混合配置。
    public var audioMix: StudioAudioMix
    /// 摄像头画中画配置。
    public var cameraOverlay: StudioCameraOverlayStyle
    /// 摄像头居中放大「主讲聚焦」时间区间列表（可由录制期遥测事件自动导入，亦可在演播室增删）。
    public var cameraSpotlightRanges: [StudioTimeRange]
    /// 局部快进变速片段列表（例如 2× / 4× / 8× 快进等待过程）。
    public var speedSegments: [StudioSpeedSegment]

    public init(
        schemaVersion: Int = RecordingStudioProject.currentSchemaVersion,
        sourceVideoPath: String,
        cameraVideoPath: String? = nil,
        telemetry: RecordingTelemetry,
        trimStart: TimeInterval = 0,
        trimEnd: TimeInterval? = nil,
        cutRanges: [StudioTimeRange] = [],
        zoomSegments: [ZoomSegment] = [],
        cameraFollowSmoothing: Double = 0.68,
        canvas: StudioCanvasStyle = StudioCanvasStyle(),
        cursor: StudioCursorStyle? = nil,
        audioMix: StudioAudioMix = StudioAudioMix(),
        cameraOverlay: StudioCameraOverlayStyle = StudioCameraOverlayStyle(),
        cameraSpotlightRanges: [StudioTimeRange]? = nil,
        speedSegments: [StudioSpeedSegment] = []
    ) {
        self.schemaVersion = schemaVersion
        self.sourceVideoPath = sourceVideoPath
        self.cameraVideoPath = cameraVideoPath
        self.telemetry = telemetry
        let maxDuration = max(0, telemetry.duration)
        self.trimStart = min(maxDuration, max(0, trimStart))
        self.trimEnd = min(maxDuration, max(self.trimStart, trimEnd ?? maxDuration))
        self.cutRanges = cutRanges
        self.zoomSegments = zoomSegments
        self.cameraFollowSmoothing = min(1.0, max(0.0, cameraFollowSmoothing))
        self.canvas = canvas
        // 若源视频已隐藏系统光标，默认开启矢量光标重绘；否则默认关闭避免出现双光标叠影。
        self.cursor = cursor ?? StudioCursorStyle(
            showsCursor: telemetry.cursorHiddenInSourceVideo,
            highlightsClicks: true,
            showsKeystrokes: !telemetry.keystrokes.isEmpty
        )
        self.audioMix = audioMix
        self.cameraOverlay = cameraOverlay
        self.cameraSpotlightRanges = cameraSpotlightRanges
            ?? RecordingTelemetry.spotlightRanges(from: telemetry.cameraSpotlightEvents, duration: maxDuration)
        self.speedSegments = speedSegments
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case sourceVideoPath
        case cameraVideoPath
        case telemetry
        case trimStart
        case trimEnd
        case cutRanges
        case zoomSegments
        case cameraFollowSmoothing
        case canvas
        case cursor
        case audioMix
        case cameraOverlay
        case cameraSpotlightRanges
        case speedSegments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.sourceVideoPath = try c.decode(String.self, forKey: .sourceVideoPath)
        self.cameraVideoPath = try c.decodeIfPresent(String.self, forKey: .cameraVideoPath)
        let decodedTelemetry = try c.decode(RecordingTelemetry.self, forKey: .telemetry)
        self.telemetry = decodedTelemetry
        let maxDuration = max(0, decodedTelemetry.duration)
        let decodedTrimStart = try c.decodeIfPresent(TimeInterval.self, forKey: .trimStart) ?? 0
        self.trimStart = min(maxDuration, max(0, decodedTrimStart))
        let decodedTrimEnd = try c.decodeIfPresent(TimeInterval.self, forKey: .trimEnd) ?? maxDuration
        self.trimEnd = min(maxDuration, max(self.trimStart, decodedTrimEnd))
        self.cutRanges = try c.decodeIfPresent([StudioTimeRange].self, forKey: .cutRanges) ?? []
        self.zoomSegments = try c.decodeIfPresent([ZoomSegment].self, forKey: .zoomSegments) ?? []
        let smooth = try c.decodeIfPresent(Double.self, forKey: .cameraFollowSmoothing) ?? 0.68
        self.cameraFollowSmoothing = min(1.0, max(0.0, smooth))
        self.canvas = try c.decodeIfPresent(StudioCanvasStyle.self, forKey: .canvas) ?? StudioCanvasStyle()
        self.cursor = try c.decodeIfPresent(StudioCursorStyle.self, forKey: .cursor) ?? StudioCursorStyle(
            showsCursor: decodedTelemetry.cursorHiddenInSourceVideo,
            highlightsClicks: true,
            showsKeystrokes: !decodedTelemetry.keystrokes.isEmpty
        )
        self.audioMix = try c.decodeIfPresent(StudioAudioMix.self, forKey: .audioMix) ?? StudioAudioMix()
        self.cameraOverlay = try c.decodeIfPresent(StudioCameraOverlayStyle.self, forKey: .cameraOverlay) ?? StudioCameraOverlayStyle()
        self.cameraSpotlightRanges = try c.decodeIfPresent([StudioTimeRange].self, forKey: .cameraSpotlightRanges)
            ?? RecordingTelemetry.spotlightRanges(from: decodedTelemetry.cameraSpotlightEvents, duration: maxDuration)
        self.speedSegments = try c.decodeIfPresent([StudioSpeedSegment].self, forKey: .speedSegments) ?? []
    }

    public var sourceVideoURL: URL {
        URL(fileURLWithPath: sourceVideoPath)
    }

    public var cameraVideoURL: URL? {
        cameraVideoPath.map { URL(fileURLWithPath: $0) }
    }

    /// 推导与源视频同目录对应的演播室工程 sidecar 文件路径。
    public static func sidecarURL(forVideoURL videoURL: URL) -> URL {
        let baseName = videoURL.deletingPathExtension().lastPathComponent
        return videoURL
            .deletingLastPathComponent()
            .appendingPathComponent(baseName + sidecarSuffix)
    }

    /// 将工程持久化为 JSON sidecar 文件。
    @discardableResult
    public func saveSidecar(to explicitURL: URL? = nil) throws -> URL {
        let targetURL = explicitURL ?? Self.sidecarURL(forVideoURL: sourceVideoURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: targetURL, options: .atomic)
        return targetURL
    }

    /// 从磁盘 JSON 文件加载演播室工程。
    public static func load(from url: URL) throws -> RecordingStudioProject {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(RecordingStudioProject.self, from: data)
    }

    /// 尝试按视频路径加载同目录演播室 sidecar；不存在时返回 nil。
    public static func loadSidecarIfPresent(forVideoURL videoURL: URL) -> RecordingStudioProject? {
        let url = sidecarURL(forVideoURL: videoURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? load(from: url)
    }
}

// MARK: - 演播室集中化工程资产库（零桌面散装垃圾文件 + 误关一键找回 + 空间管理）

/// 演播室工程库目录摘要项。
public struct StudioProjectLibraryEntry: Equatable, Sendable {
    public let id: String
    public let folderURL: URL
    public let projectFileURL: URL
    public let sourceVideoURL: URL
    public let displayName: String
    public let modifiedAt: Date
    public let duration: TimeInterval
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let hasCamera: Bool
    public let totalBytes: Int64

    public init(
        id: String,
        folderURL: URL,
        projectFileURL: URL,
        sourceVideoURL: URL,
        displayName: String,
        modifiedAt: Date,
        duration: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        hasCamera: Bool,
        totalBytes: Int64
    ) {
        self.id = id
        self.folderURL = folderURL
        self.projectFileURL = projectFileURL
        self.sourceVideoURL = sourceVideoURL
        self.displayName = displayName
        self.modifiedAt = modifiedAt
        self.duration = duration
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.hasCamera = hasCamera
        self.totalBytes = totalBytes
    }
}

/// 演播室工程集中化存储管理器。
///
/// 演播室模式的原始录屏轨（`source.mp4`）、摄像头旁路轨（`source.camera.mp4`）与
/// 无损工程文件（`source.anshotstudio.json`）统一收纳在
/// `~/Library/Application Support/anShot/StudioProjects/<工程目录>/` 下，
/// 彻底避免在用户桌面或下载目录生成一堆散装中间文件；只有最终导出的成片才进入用户保存目录。
/// 即使误关演播室窗口或重启应用，也可随时从菜单栏一键恢复或二次导出。
public enum StudioProjectLibrary {

    /// 默认集中化演播室工程库根目录。
    public static var defaultRootDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("anShot", isDirectory: true)
            .appendingPathComponent("StudioProjects", isDirectory: true)
    }

    /// 为一次新的演播室录制创建专属工程目录，并返回源视频落盘路径（`<工程目录>/source.mp4`）。
    public static func makeNewProjectSourceURL(
        in rootDirectory: URL? = nil,
        date: Date = Date()
    ) -> URL {
        let root = rootDirectory ?? defaultRootDirectoryURL
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let baseName = "anShot-演播室-\(formatter.string(from: date))"
        var folderURL = root.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: folderURL.path) {
            folderURL = root.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return folderURL.appendingPathComponent("source.mp4")
    }

    /// 判断某个路径是否位于集中化演播室工程库内。
    public static func isManagedProjectPath(_ url: URL, in rootDirectory: URL? = nil) -> Bool {
        let root = (rootDirectory ?? defaultRootDirectoryURL).standardizedFileURL.path
        let target = url.standardizedFileURL.path
        return target.hasPrefix(root + "/")
    }

    /// 推导某个位于工程库内的源视频/工程文件所属的工程文件夹。
    public static func managedProjectFolder(for url: URL, in rootDirectory: URL? = nil) -> URL? {
        guard isManagedProjectPath(url, in: rootDirectory) else { return nil }
        let root = (rootDirectory ?? defaultRootDirectoryURL).standardizedFileURL
        let folder = url.deletingLastPathComponent().standardizedFileURL
        guard folder.deletingLastPathComponent().path == root.path else { return nil }
        return folder
    }

    /// 取消或失败录制后，若新建的工程目录为空则自动清理，不留空壳目录。
    public static func removeEmptyProjectFolderIfNeeded(
        forSourceURL sourceURL: URL,
        in rootDirectory: URL? = nil
    ) {
        guard let folder = managedProjectFolder(for: sourceURL, in: rootDirectory) else { return }
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: folder.path), items.isEmpty {
            try? fm.removeItem(at: folder)
        }
    }

    /// 按修改时间倒序列出工程库中所有有效演播室工程（要求源视频与工程 JSON 同时存在）。
    public static func listProjects(
        in rootDirectory: URL? = nil,
        limit: Int = 12
    ) -> [StudioProjectLibraryEntry] {
        let root = rootDirectory ?? defaultRootDirectoryURL
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [StudioProjectLibraryEntry] = []
        for folder in folders {
            let isDir = (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let projectFile = folder.appendingPathComponent("source" + RecordingStudioProject.sidecarSuffix)
            guard fm.fileExists(atPath: projectFile.path),
                  let project = try? RecordingStudioProject.load(from: projectFile),
                  fm.fileExists(atPath: project.sourceVideoPath) else {
                continue
            }

            let modDate = (try? projectFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date.distantPast
            let hasCam = project.cameraVideoPath.map { fm.fileExists(atPath: $0) } ?? false
            let bytes = directoryTotalBytes(at: folder)

            entries.append(StudioProjectLibraryEntry(
                id: folder.lastPathComponent,
                folderURL: folder,
                projectFileURL: projectFile,
                sourceVideoURL: project.sourceVideoURL,
                displayName: folder.lastPathComponent,
                modifiedAt: modDate,
                duration: project.telemetry.duration,
                pixelWidth: project.telemetry.frameWidth,
                pixelHeight: project.telemetry.frameHeight,
                hasCamera: hasCam,
                totalBytes: bytes
            ))
        }

        entries.sort { $0.modifiedAt > $1.modifiedAt }
        if limit > 0 && entries.count > limit {
            return Array(entries.prefix(limit))
        }
        return entries
    }

    /// 返回最近一次保存的演播室工程（供误关一键恢复）。
    public static func latestProject(in rootDirectory: URL? = nil) -> StudioProjectLibraryEntry? {
        listProjects(in: rootDirectory, limit: 1).first
    }

    /// 删除指定工程目录（连同源视频、摄像头轨与工程 JSON 一起彻底清理）。
    @discardableResult
    public static func deleteProject(folderURL: URL, in rootDirectory: URL? = nil) -> Bool {
        guard isManagedProjectPath(folderURL, in: rootDirectory) else { return false }
        do {
            try FileManager.default.removeItem(at: folderURL)
            return true
        } catch {
            return false
        }
    }

    /// 清理较旧工程，仅保留最近 `keepingLatest` 个工程并返回释放字节数与清理数量。
    @discardableResult
    public static func pruneOldProjects(
        keepingLatest keepCount: Int,
        in rootDirectory: URL? = nil
    ) -> (removedCount: Int, freedBytes: Int64) {
        let all = listProjects(in: rootDirectory, limit: 0)
        guard all.count > max(0, keepCount) else { return (0, 0) }
        var removed = 0
        var freed: Int64 = 0
        for entry in all.dropFirst(max(0, keepCount)) {
            if deleteProject(folderURL: entry.folderURL, in: rootDirectory) {
                removed += 1
                freed += entry.totalBytes
            }
        }
        return (removed, freed)
    }

    /// 计算工程库总占用字节数。
    public static func totalStorageBytes(in rootDirectory: URL? = nil) -> Int64 {
        listProjects(in: rootDirectory, limit: 0).reduce(0) { $0 + $1.totalBytes }
    }

    private static func directoryTotalBytes(at folder: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
