//
//  LiveAnnotationCanvasView.swift
//  AnShotUI
//
//  P2 实时桌面标注画布（边录边标注 + 全屏演示白板）。
//
//  ── 两种运行形态 ──────────────────────────────────────────────
//
//  1. 透明叠加模式：画布完全透明，只画笔迹。窗口声明
//     `sharingType = .readOnly`，因此标注会被 ScreenCaptureKit 真正录进视频；
//     鼠标穿透只发生在窗口层（`ignoresMouseEvents`），笔迹始终保留在画面上。
//  2. 白板演示模式：同一套画布铺满屏幕，先画背景（4 种预设或导入的演示图），
//     再画笔迹，形成不依赖外部 App 的讲解舞台。
//
//  ── 激光笔的节能纪律 ──────────────────────────────────────────
//
//  渐隐激光笔需要高频重绘，但它只在「存在活跃轨迹」时启动 60fps Timer；
//  轨迹在 1.2 秒内平滑衰减到零后立刻 `invalidate()`。静止状态下没有
//  Timer、没有 `needsDisplay`，CPU 为 0%。这是 P0/P2 性能契约的硬要求。
//
//  ── 为什么计时使用画布内部时钟 ────────────────────────────────
//
//  激光采样点记录的是画布内部单调时钟（每次 Timer tick 推进 1/60 秒），
//  而不是 `Date`/`CACurrentMediaTime()`。这样单元测试可以显式推进时间，
//  确定性地验证「渐隐 + Timer 自动停止」，不受测试机器调度抖动影响。
//

import AppKit
import CoreGraphics

// MARK: - 工具与样式

/// 实时标注工具（6 种）。
public enum LiveAnnotationTool: String, CaseIterable, Sendable {
    case laser
    case pen
    case highlighter
    case rectangle
    case ellipse
    case arrow

    /// 控制胶囊的中文名称。
    public var displayName: String {
        switch self {
        case .laser: return "激光笔"
        case .pen: return "画笔"
        case .highlighter: return "荧光笔"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        }
    }

    /// 控制胶囊的悬浮提示。
    public var tooltip: String {
        switch self {
        case .laser: return "激光笔：划动留下 1.2 秒渐隐光轨"
        case .pen: return "画笔：平滑圆头笔迹"
        case .highlighter: return "荧光笔：半透明宽幅高亮"
        case .rectangle: return "矩形：圆角矩形框"
        case .ellipse: return "椭圆：空心椭圆框"
        case .arrow: return "箭头：现代燕尾箭头"
        }
    }

    /// 是否为会写入撤销历史的持久笔迹。激光轨迹只存在于渐隐层。
    public var isPersistent: Bool { self != .laser }
}

/// 7 色预设画板（默认高对比红、品牌绿、系统蓝、琥珀黄、亮白、炭黑、荧光粉）。
public enum LiveAnnotationColor: Int, CaseIterable, Sendable {
    case red
    case green
    case blue
    case amber
    case white
    case charcoal
    case pink

    /// 中文名称。
    public var displayName: String {
        switch self {
        case .red: return "高对比红"
        case .green: return "品牌绿"
        case .blue: return "系统蓝"
        case .amber: return "琥珀黄"
        case .white: return "亮白"
        case .charcoal: return "炭黑"
        case .pink: return "荧光粉"
        }
    }

    /// 实际绘制用色（固定 sRGB，避免随系统外观漂移）。
    public var nsColor: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 0.949, green: 0.235, blue: 0.196, alpha: 1)
        case .green: return NSColor(srgbRed: 0.196, green: 0.741, blue: 0.451, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1)
        case .amber: return NSColor(srgbRed: 1.0, green: 0.706, blue: 0.098, alpha: 1)
        case .white: return .white
        case .charcoal: return NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1)
        case .pink: return NSColor(srgbRed: 1.0, green: 0.337, blue: 0.616, alpha: 1)
        }
    }
}

/// 3 档线宽（细 / 中 / 粗）。
public enum LiveAnnotationLineWidth: Int, CaseIterable, Sendable {
    case thin
    case medium
    case thick

    /// 画笔与形状框的基础线宽（pt）。
    public var points: CGFloat {
        switch self {
        case .thin: return 2
        case .medium: return 4
        case .thick: return 7
        }
    }

    /// 中文名称。
    public var displayName: String {
        switch self {
        case .thin: return "细"
        case .medium: return "中"
        case .thick: return "粗"
        }
    }

    /// 循环到下一档（控制胶囊的线宽按钮使用）。
    public var next: LiveAnnotationLineWidth {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }
}

/// 演示白板背景预设。
public enum LiveAnnotationBoardBackground: Int, CaseIterable, Sendable {
    /// 透明桌面（只显示导入的背景图或纯叠加）。
    case transparent
    /// 护眼柔白 `#F7F7F8`。
    case whiteboard
    /// 教学黑板墨绿 `#1E352F`。
    case chalkboard
    /// 炭黑深幕 `#141415`。
    case darkStage

    /// 中文名称。
    public var displayName: String {
        switch self {
        case .transparent: return "透明桌面"
        case .whiteboard: return "柔白"
        case .chalkboard: return "墨绿黑板"
        case .darkStage: return "炭黑深幕"
        }
    }

    /// 背景填充色；透明预设返回 nil。
    public var nsColor: NSColor? {
        switch self {
        case .transparent: return nil
        case .whiteboard: return NSColor(srgbRed: 0.969, green: 0.969, blue: 0.973, alpha: 1)
        case .chalkboard: return NSColor(srgbRed: 0.118, green: 0.208, blue: 0.184, alpha: 1)
        case .darkStage: return NSColor(srgbRed: 0.078, green: 0.078, blue: 0.082, alpha: 1)
        }
    }

    /// 是否不铺底色（直接看穿到桌面）。
    public var isTransparent: Bool { self == .transparent }

    /// 循环到下一个预设。
    public var next: LiveAnnotationBoardBackground {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }
}

/// 一条已经提交的标注笔迹。
public struct LiveAnnotationStroke: Equatable, Sendable {
    public let tool: LiveAnnotationTool
    public let color: LiveAnnotationColor
    public let lineWidth: CGFloat
    /// 采样点（视图坐标）。形状类工具取首尾两点定框。
    public private(set) var points: [CGPoint]

    /// 起点。
    public var startPoint: CGPoint? { points.first }
    /// 终点。
    public var endPoint: CGPoint? { points.last }

    init(tool: LiveAnnotationTool, color: LiveAnnotationColor, lineWidth: CGFloat, points: [CGPoint]) {
        self.tool = tool
        self.color = color
        self.lineWidth = lineWidth
        self.points = points
    }

    mutating func append(_ point: CGPoint) {
        points.append(point)
    }
}

// MARK: - 画布视图

/// 高性能实时标注画布：透明叠加与白板演示共用。
///
/// 视图本身不承载任何窗口生命周期；窗口的层级、共享类型与鼠标穿透
/// 由 `LiveAnnotationOverlayController` 统一管理。
@MainActor
public final class LiveAnnotationCanvasView: NSView {

    // MARK: 常量

    /// 激光轨迹从满亮衰减到完全消失所需的时间。
    public static let laserFadeDuration: TimeInterval = 1.2

    /// 背景不透明度的合法区间。
    public static let backgroundOpacityRange: ClosedRange<CGFloat> = 0.15...1.0

    /// 激光渐隐的刷新频率（只在轨迹存续期间运行）。
    static let laserRefreshInterval: TimeInterval = 1.0 / 60.0

    /// 荧光笔相对基础线宽的放大倍数。
    private static let highlighterWidthScale: CGFloat = 3.2

    /// 激光外晕半径（pt）——决定局部重绘的保守外扩。
    private static let laserGlowRadius: CGFloat = 26

    /// 三层光晕的描边宽度：宽幅极淡外晕 / 饱和主色柔晕 / 高亮柔白细芯。
    private static let laserOuterWidth: CGFloat = 32
    private static let laserMidWidth: CGFloat = 13
    private static let laserCoreWidth: CGFloat = 4.2

    /// 光带年龄分桶数：18 桶在 60fps 下过渡细腻，同时把每帧描边数收敛在 60 次以内。
    private static let laserFadeBucketCount = 18

    /// 激光采样点上限。极端快速划动时用上限保护内存与绘制耗时。
    private static let maxLaserSampleCount = 1600

    // MARK: 绘制样式（改动后通知控制条刷新激活态）

    /// 当前工具。
    public var tool: LiveAnnotationTool = .pen {
        didSet {
            guard oldValue != tool else { return }
            if tool != .laser {
                // 切离激光笔时立即收掉光轨，避免计时器停止后留下永久冻结的光点。
                clearLaserTrail()
            }
            window?.invalidateCursorRects(for: self)
            onStateChange?()
        }
    }

    /// 当前颜色。
    public var color: LiveAnnotationColor = .red {
        didSet {
            guard oldValue != color else { return }
            onStateChange?()
        }
    }

    /// 当前线宽档位。
    public var lineWidth: LiveAnnotationLineWidth = .medium {
        didSet {
            guard oldValue != lineWidth else { return }
            onStateChange?()
        }
    }

    // MARK: 白板背景

    /// 白板背景预设。
    public var boardBackground: LiveAnnotationBoardBackground = .transparent {
        didSet {
            guard oldValue != boardBackground else { return }
            needsDisplay = true
            onStateChange?()
        }
    }

    /// 背景不透明度（写入时自动夹取到 `0.15 ... 1.0`）。
    public var backgroundOpacity: CGFloat {
        get { storedBackgroundOpacity }
        set {
            let lower = Self.backgroundOpacityRange.lowerBound
            let upper = Self.backgroundOpacityRange.upperBound
            let clamped = min(max(newValue, lower), upper)
            guard clamped != storedBackgroundOpacity else { return }
            storedBackgroundOpacity = clamped
            needsDisplay = true
            onStateChange?()
        }
    }

    /// 翻页时是否一键清空笔迹（默认保留，符合「翻页继续讲解」的直觉）。
    public var clearsAnnotationsOnPageTurn = false

    /// 已导入的背景演示图（按导入顺序）。
    public private(set) var backgroundImages: [CGImage] = []

    /// 当前背景图索引；没有背景图时为 0。
    public private(set) var backgroundImageIndex = 0

    /// 当前展示的背景图；没有导入时返回 nil。
    public var currentBackgroundImage: CGImage? {
        guard backgroundImages.indices.contains(backgroundImageIndex) else { return nil }
        return backgroundImages[backgroundImageIndex]
    }

    /// 背景图张数。
    public var backgroundImageCount: Int { backgroundImages.count }

    // MARK: 外部回调

    /// 工具 / 颜色 / 线宽 / 背景 / 撤销可用性发生变化时回调（控制胶囊据此刷新）。
    public var onStateChange: (() -> Void)?

    /// 画布内按下反引号时请求切换鼠标穿透。
    public var onRequestClickThroughToggle: (() -> Void)?

    /// 画布内按下 Esc 时请求退出。
    public var onRequestClose: (() -> Void)?

    // MARK: 笔迹历史

    /// 当前已提交的笔迹（不含正在绘制的草稿与激光轨迹）。
    public var strokes: [LiveAnnotationStroke] { history[historyIndex] }

    /// 是否可以撤销。
    public var canUndo: Bool { historyIndex > 0 }

    /// 是否可以重做。
    public var canRedo: Bool { historyIndex < history.count - 1 }

    /// 历史快照栈。空画布也是一个快照，因此「清屏」本身可撤销。
    private var history: [[LiveAnnotationStroke]] = [[]]
    private var historyIndex = 0

    /// 正在绘制的持久笔迹草稿（不入历史，松手才提交）。
    private var activeStroke: LiveAnnotationStroke?

    // MARK: 激光轨迹

    /// 单个激光采样点及其出生时刻（画布内部时钟）。
    private struct LaserSample {
        let point: CGPoint
        let bornAt: TimeInterval
    }

    private var laserSamples: [LaserSample] = []
    private var laserClock: TimeInterval = 0
    private var isLaserPointerDown = false

    /// 激光 Timer。用 nonisolated(unsafe) 让 deinit 也能确保注销，绝不把空 Timer 留在 RunLoop 里。
    private nonisolated(unsafe) var laserTimer: Timer?

    // MARK: 背景图缓存

    private var storedBackgroundOpacity: CGFloat = 1.0
    private var backgroundImageCache: [NSImage] = []
    /// 当前幻灯片按视图物理像素尺寸预缩放的 1:1 光栅缓存，避免 60Hz 激光笔渐隐期间每帧对 4K 背景图做 CPU 高质量重采样。
    private var scaledSlideCache: (index: Int, pixelWidth: Int, pixelHeight: Int, image: CGImage)?

    // MARK: 初始化

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    deinit {
        // Timer 以 weak self 捕获本视图；若不注销，RunLoop 会留下一个永远空转的 Timer。
        laserTimer?.invalidate()
    }

    // MARK: - 笔迹输入（鼠标与程序化调用共用）

    /// 开始一条笔迹。
    ///
    /// - Parameters:
    ///   - point: 起点（视图坐标）。
    ///   - tool: 工具；nil 使用当前工具。
    ///   - color: 颜色；nil 使用当前颜色。
    ///   - lineWidth: 基础线宽；nil 使用当前线宽挡位。
    public func beginStroke(
        at point: CGPoint,
        tool: LiveAnnotationTool? = nil,
        color: LiveAnnotationColor? = nil,
        lineWidth: CGFloat? = nil
    ) {
        let resolvedTool = tool ?? self.tool
        if resolvedTool == .laser {
            finishActivePersistentStroke(commit: false)
            isLaserPointerDown = true
            appendLaserSample(point)
            return
        }

        finishActivePersistentStroke(commit: true)
        // 无论上一段是否遗漏 mouseUp，持久工具都必须关闭激光手势标志，
        // 否则后续采样会被错误地喂进渐隐层。
        isLaserPointerDown = false
        let resolvedWidth = lineWidth ?? self.lineWidth.points
        activeStroke = LiveAnnotationStroke(
            tool: resolvedTool,
            color: color ?? self.color,
            lineWidth: max(0.5, resolvedWidth),
            points: [point]
        )
        invalidatePoint(point, radius: max(8, resolvedWidth * 2))
    }

    /// 追加一个采样点。
    public func appendStrokePoint(_ point: CGPoint) {
        if isLaserPointerDown {
            appendLaserSample(point)
            return
        }
        guard var stroke = activeStroke else { return }
        guard let previous = stroke.points.last else {
            stroke.append(point)
            activeStroke = stroke
            return
        }
        // 过滤抖动产生的重复点，避免为 0 长度的线段做无效重绘。
        let dx = point.x - previous.x
        let dy = point.y - previous.y
        guard (dx * dx + dy * dy) > 0.16 else { return }
        stroke.append(point)
        activeStroke = stroke
        invalidateSegment(from: previous, to: point, width: stroke.lineWidth)
    }

    /// 结束当前笔迹。持久工具会提交到撤销历史；激光只保留渐隐轨迹。
    public func endStroke() {
        if isLaserPointerDown {
            isLaserPointerDown = false
            return
        }
        finishActivePersistentStroke(commit: true)
    }

    /// 丢弃当前草稿（切换穿透、退出时调用，避免半截笔迹残留）。
    public func cancelActiveStroke() {
        isLaserPointerDown = false
        guard activeStroke != nil else { return }
        activeStroke = nil
        needsDisplay = true
    }

    /// 结束当前草稿并按需提交（供控制层在状态切换时调用）。
    func endActiveStroke() {
        if isLaserPointerDown {
            isLaserPointerDown = false
            return
        }
        finishActivePersistentStroke(commit: true)
    }

    // MARK: - 撤销 / 重做 / 清屏

    /// 撤销一步。返回是否真的发生了变化。
    @discardableResult
    public func undo() -> Bool {
        if isLaserPointerDown {
            isLaserPointerDown = false
        }
        if activeStroke != nil {
            // 正在绘制时按撤销：先丢弃草稿，不污染历史。
            activeStroke = nil
            needsDisplay = true
            return true
        }
        guard canUndo else { return false }
        historyIndex -= 1
        needsDisplay = true
        onStateChange?()
        return true
    }

    /// 重做一步。返回是否真的发生了变化。
    @discardableResult
    public func redo() -> Bool {
        guard canRedo else { return false }
        historyIndex += 1
        needsDisplay = true
        onStateChange?()
        return true
    }

    /// 一键清屏（激光轨迹一并清空）。清屏本身可撤销。
    @discardableResult
    public func clear() -> Bool {
        activeStroke = nil
        isLaserPointerDown = false
        clearLaserTrail()
        defer { onStateChange?() }
        guard !strokes.isEmpty else {
            needsDisplay = true
            return false
        }
        pushHistory([])
        return true
    }

    /// 彻底复位（控制层关窗时调用）：清空历史、背景图、激光与计时器，释放大图内存。
    public func resetAllContent() {
        stopLaserFadeTimer()
        laserSamples.removeAll()
        laserClock = 0
        isLaserPointerDown = false
        activeStroke = nil
        history = [[]]
        historyIndex = 0
        backgroundImages = []
        backgroundImageCache = []
        scaledSlideCache = nil
        backgroundImageIndex = 0
        needsDisplay = true
        onStateChange?()
    }

    private func finishActivePersistentStroke(commit: Bool) {
        guard let stroke = activeStroke else { return }
        activeStroke = nil
        if commit, isStrokeCommittable(stroke) {
            var snapshot = strokes
            snapshot.append(stroke)
            pushHistory(snapshot)
        } else {
            needsDisplay = true
        }
    }

    /// 形状类工具必须真正拖出距离才提交，避免单击留下不可见的零面积框。
    private func isStrokeCommittable(_ stroke: LiveAnnotationStroke) -> Bool {
        guard let start = stroke.startPoint, let end = stroke.endPoint else { return false }
        switch stroke.tool {
        case .pen, .highlighter:
            return true
        case .rectangle, .ellipse, .arrow:
            return hypot(end.x - start.x, end.y - start.y) >= 2
        case .laser:
            return false
        }
    }

    private func pushHistory(_ newStrokes: [LiveAnnotationStroke]) {
        guard newStrokes != strokes else { return }
        if historyIndex < history.count - 1 {
            history.removeSubrange((historyIndex + 1)..<history.count)
        }
        history.append(newStrokes)
        historyIndex = history.count - 1
        needsDisplay = true
        onStateChange?()
    }

    // MARK: - 鼠标事件

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { false }
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        beginStroke(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseDragged(with event: NSEvent) {
        appendStrokePoint(convert(event.locationInWindow, from: nil))
    }

    public override func mouseUp(with event: NSEvent) {
        appendStrokePoint(convert(event.locationInWindow, from: nil))
        endStroke()
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    // MARK: - 键盘事件（画布独立可用；控制层另有局部监听兜底）

    public override func keyDown(with event: NSEvent) {
        guard handleKeyEvent(event) else {
            super.keyDown(with: event)
            return
        }
    }

    /// 处理画布快捷键。返回 true 表示已消费。
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            guard event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
            if flags.contains(.shift) {
                redo()
            } else {
                undo()
            }
            return true
        }
        if flags.contains(.control) || flags.contains(.option) {
            return false
        }
        switch event.keyCode {
        case 50:
            onRequestClickThroughToggle?()
            return true
        case 53:
            onRequestClose?()
            return true
        case 116, 121, 123, 124:
            return handlePageNavigationKey(event.keyCode)
        default:
            if event.charactersIgnoringModifiers?.lowercased() == "c" {
                clear()
                return true
            }
            if event.charactersIgnoringModifiers == "[" {
                lineWidth = previousLineWidth()
                return true
            }
            if event.charactersIgnoringModifiers == "]" {
                lineWidth = lineWidth.next
                return true
            }
            return false
        }
    }

    private func previousLineWidth() -> LiveAnnotationLineWidth {
        switch lineWidth {
        case .thin: return .thick
        case .medium: return .thin
        case .thick: return .medium
        }
    }

    /// 翻页按键：PgUp / ← 上一页，PgDn / → 下一页。
    @discardableResult
    func handlePageNavigationKey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 116, 123:
            return showPreviousBackgroundImage()
        case 121, 124:
            return showNextBackgroundImage()
        default:
            return false
        }
    }

    // MARK: - 背景演示图

    /// 导入一批背景图（按传入顺序展示，从第一张开始）。
    public func setBackgroundImages(_ images: [CGImage]) {
        backgroundImages = images
        backgroundImageCache = images.map { image in
            NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        scaledSlideCache = nil
        backgroundImageIndex = 0
        needsDisplay = true
        onStateChange?()
    }

    /// 清空所有背景演示图。
    public func clearBackgroundImages() {
        guard !backgroundImages.isEmpty else { return }
        backgroundImages = []
        backgroundImageCache = []
        scaledSlideCache = nil
        backgroundImageIndex = 0
        needsDisplay = true
        onStateChange?()
    }

    /// 展示下一张背景图。到达末页时返回 false。
    @discardableResult
    public func showNextBackgroundImage() -> Bool {
        pageBackgroundImage(by: 1)
    }

    /// 展示上一张背景图。到达首页时返回 false。
    @discardableResult
    public func showPreviousBackgroundImage() -> Bool {
        pageBackgroundImage(by: -1)
    }

    @discardableResult
    private func pageBackgroundImage(by delta: Int) -> Bool {
        guard !backgroundImages.isEmpty else { return false }
        let target = backgroundImageIndex + delta
        guard backgroundImages.indices.contains(target) else { return false }
        backgroundImageIndex = target
        scaledSlideCache = nil
        if clearsAnnotationsOnPageTurn {
            clearLaserTrail()
            activeStroke = nil
            if !strokes.isEmpty {
                pushHistory([])
            }
        }
        needsDisplay = true
        onStateChange?()
        return true
    }

    // MARK: - 激光渐隐

    #if DEBUG
    /// 当前激光轨迹采样点数（单测与诊断使用）。
    var laserSampleCountForTesting: Int { laserSamples.count }

    /// 渐隐驱动 Timer 是否在运行（单测据此验证静止后自动停止）。
    var isLaserFadeTimerActiveForTesting: Bool { laserTimer != nil }
    #endif

    /// 显式推进激光衰减时钟。Timer 每秒调用 60 次；单测可一次推进较长时间。
    func advanceLaserFade(by delta: TimeInterval) {
        guard delta > 0 else { return }
        laserClock += delta
        guard !laserSamples.isEmpty else {
            stopLaserFadeTimer()
            return
        }

        let oldBounds = laserDirtyBounds()
        let duration = Self.laserFadeDuration
        laserSamples.removeAll { laserClock - $0.bornAt >= duration }

        if laserSamples.isEmpty {
            stopLaserFadeTimer()
            needsDisplay = true
            return
        }

        // 剩余点也在持续变暗，因此整条轨迹范围都要重绘。
        setNeedsDisplay(oldBounds.union(laserDirtyBounds()))
    }

    private func appendLaserSample(_ point: CGPoint) {
        guard let last = laserSamples.last else {
            laserSamples.append(LaserSample(point: point, bornAt: laserClock))
            trimLaserSamplesIfNeeded()
            ensureLaserFadeTimer()
            invalidateLaserTrail()
            return
        }

        let dx = point.x - last.point.x
        let dy = point.y - last.point.y
        let distance = hypot(dx, dy)
        guard distance > 0.3 else { return }

        // 鼠标事件频率低于刷新率时插值补点，让光轨在高速划动下仍然连续。
        let step: CGFloat = 2.5
        let segments = min(Int(distance / step), 120)
        if segments > 1 {
            for index in 1..<segments {
                let t = CGFloat(index) / CGFloat(segments)
                let interpolated = CGPoint(x: last.point.x + dx * t, y: last.point.y + dy * t)
                laserSamples.append(LaserSample(point: interpolated, bornAt: laserClock))
            }
        }
        laserSamples.append(LaserSample(point: point, bornAt: laserClock))
        trimLaserSamplesIfNeeded()
        ensureLaserFadeTimer()
        invalidateLaserTrail()
    }

    private func trimLaserSamplesIfNeeded() {
        let overflow = laserSamples.count - Self.maxLaserSampleCount
        guard overflow > 0 else { return }
        laserSamples.removeFirst(overflow)
    }

    private func ensureLaserFadeTimer() {
        guard laserTimer == nil else { return }
        let timer = Timer(timeInterval: Self.laserRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceLaserFade(by: Self.laserRefreshInterval)
            }
        }
        // .common 模式保证拖动期间（事件跟踪模式）渐隐也不会卡住。
        RunLoop.main.add(timer, forMode: .common)
        laserTimer = timer
    }

    /// 注销激光 Timer（轨迹归零、切换工具、视图移除时调用）。
    func stopLaserFadeTimer() {
        laserTimer?.invalidate()
        laserTimer = nil
    }

    private func clearLaserTrail() {
        stopLaserFadeTimer()
        guard !laserSamples.isEmpty else { return }
        let bounds = laserDirtyBounds()
        laserSamples.removeAll()
        setNeedsDisplay(bounds)
    }

    private func invalidateLaserTrail() {
        setNeedsDisplay(laserDirtyBounds())
    }

    private func laserDirtyBounds() -> CGRect {
        guard let first = laserSamples.first else { return .zero }
        var minX = first.point.x
        var maxX = first.point.x
        var minY = first.point.y
        var maxY = first.point.y
        for sample in laserSamples {
            minX = min(minX, sample.point.x)
            maxX = max(maxX, sample.point.x)
            minY = min(minY, sample.point.y)
            maxY = max(maxY, sample.point.y)
        }
        let padding = Self.laserGlowRadius + 4
        return CGRect(
            x: minX - padding, y: minY - padding, width: maxX - minX + padding * 2, height: maxY - minY + padding * 2)
    }

    // MARK: - 局部重绘

    private func invalidatePoint(_ point: CGPoint, radius: CGFloat) {
        setNeedsDisplay(CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
    }

    private func invalidateSegment(from start: CGPoint, to end: CGPoint, width: CGFloat) {
        let padding = max(8, width * 2)
        let rect = CGRect(
            x: min(start.x, end.x) - padding,
            y: min(start.y, end.y) - padding,
            width: abs(end.x - start.x) + padding * 2,
            height: abs(end.y - start.y) + padding * 2
        )
        setNeedsDisplay(rect)
    }

    // MARK: - 视图生命周期

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopLaserFadeTimer()
        }
    }

    public override func layout() {
        super.layout()
        scaledSlideCache = nil
        needsDisplay = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        drawBoardBackground(in: context)
        drawBackgroundImage(in: context)
        drawCommittedStrokes(in: context)

        if let activeStroke {
            drawStroke(activeStroke, alpha: 1, in: context)
        }
        drawLaserTrail(in: context)
    }

    private func drawBoardBackground(in context: CGContext) {
        guard let fill = boardBackground.nsColor else { return }
        context.saveGState()
        context.setFillColor(fill.withAlphaComponent(backgroundOpacity).cgColor)
        context.fill(bounds)
        context.restoreGState()
    }

    /// 背景图按等比缩放、居中呈现；不裁切、不拉伸（预烘焙 1:1 屏幕像素缓存，60Hz 激光笔局部重绘零重采样）。
    private func drawBackgroundImage(in context: CGContext) {
        guard backgroundImages.indices.contains(backgroundImageIndex) else { return }
        let source = backgroundImages[backgroundImageIndex]
        let imageW = CGFloat(source.width)
        let imageH = CGFloat(source.height)
        guard imageW > 0, imageH > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / imageW, bounds.height / imageH)
        let drawSize = NSSize(width: imageW * scale, height: imageH * scale)
        let rect = NSRect(
            x: bounds.midX - drawSize.width / 2,
            y: bounds.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        let backingScale = max(1, window?.backingScaleFactor ?? 2)
        let targetPW = max(1, Int((drawSize.width * backingScale).rounded()))
        let targetPH = max(1, Int((drawSize.height * backingScale).rounded()))

        let imageToDraw: CGImage
        if let hit = scaledSlideCache,
           hit.index == backgroundImageIndex,
           hit.pixelWidth == targetPW,
           hit.pixelHeight == targetPH
        {
            imageToDraw = hit.image
        } else if targetPW == source.width && targetPH == source.height {
            scaledSlideCache = (backgroundImageIndex, targetPW, targetPH, source)
            imageToDraw = source
        } else if let baked = Self.makePrescaledSlide(source, width: targetPW, height: targetPH) {
            scaledSlideCache = (backgroundImageIndex, targetPW, targetPH, baked)
            imageToDraw = baked
        } else {
            imageToDraw = source
        }

        context.saveGState()
        context.setAlpha(backgroundOpacity)
        context.interpolationQuality = (imageToDraw.width == targetPW && imageToDraw.height == targetPH) ? .none : .high
        context.draw(imageToDraw, in: rect)
        context.restoreGState()
    }

    private static func makePrescaledSlide(_ source: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let colorSpace = source.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private func drawCommittedStrokes(in context: CGContext) {
        for stroke in strokes {
            drawStroke(stroke, alpha: 1, in: context)
        }
    }

    private func drawStroke(_ stroke: LiveAnnotationStroke, alpha: CGFloat, in context: CGContext) {
        guard let start = stroke.startPoint, let end = stroke.endPoint else { return }
        let ink = stroke.color.nsColor
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch stroke.tool {
        case .pen:
            drawFreehand(stroke, ink: ink, alpha: alpha, in: context)
        case .highlighter:
            drawHighlighter(stroke, ink: ink, alpha: alpha, in: context)
        case .rectangle:
            drawRectangle(start: start, end: end, lineWidth: stroke.lineWidth, ink: ink, alpha: alpha, in: context)
        case .ellipse:
            drawEllipse(start: start, end: end, lineWidth: stroke.lineWidth, ink: ink, alpha: alpha, in: context)
        case .arrow:
            drawArrow(start: start, end: end, lineWidth: stroke.lineWidth, ink: ink, alpha: alpha, in: context)
        case .laser:
            break
        }

        context.restoreGState()
    }

    private func drawFreehand(_ stroke: LiveAnnotationStroke, ink: NSColor, alpha: CGFloat, in context: CGContext) {
        let points = stroke.points
        context.setStrokeColor(ink.withAlphaComponent(alpha).cgColor)
        context.setLineWidth(stroke.lineWidth)
        if points.count == 1, let point = points.first {
            // 单击也留下一枚圆点，符合「戳一下」的直觉。
            let radius = stroke.lineWidth / 2
            context.setFillColor(ink.withAlphaComponent(alpha).cgColor)
            context.fillEllipse(
                in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            return
        }
        context.addPath(Self.smoothedPath(points))
        context.strokePath()
    }

    private func drawHighlighter(_ stroke: LiveAnnotationStroke, ink: NSColor, alpha: CGFloat, in context: CGContext) {
        let points = stroke.points
        let width = stroke.lineWidth * Self.highlighterWidthScale
        context.setStrokeColor(ink.withAlphaComponent(0.30 * alpha).cgColor)
        context.setLineWidth(width)
        if points.count == 1, let point = points.first {
            let radius = width / 2
            context.setFillColor(ink.withAlphaComponent(0.30 * alpha).cgColor)
            context.fillEllipse(
                in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            return
        }
        context.addPath(Self.smoothedPath(points))
        context.strokePath()
    }

    private func drawRectangle(
        start: CGPoint,
        end: CGPoint,
        lineWidth: CGFloat,
        ink: NSColor,
        alpha: CGFloat,
        in context: CGContext
    ) {
        let rect = Self.normalizedRect(from: start, to: end).insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        // 12pt 与 Wave 2 卡片圆角同源，保持全软件圆角语言一致。
        let radius = min(12, min(rect.width, rect.height) * 0.22)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setStrokeColor(ink.withAlphaComponent(alpha).cgColor)
        context.setLineWidth(lineWidth)
        context.addPath(path)
        context.strokePath()
    }

    private func drawEllipse(
        start: CGPoint,
        end: CGPoint,
        lineWidth: CGFloat,
        ink: NSColor,
        alpha: CGFloat,
        in context: CGContext
    ) {
        let rect = Self.normalizedRect(from: start, to: end).insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        context.setStrokeColor(ink.withAlphaComponent(alpha).cgColor)
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: rect)
    }

    /// 现代燕尾箭头：圆头箭杆 + 带凹口的饱满箭头，箭杆止于凹口不穿帮。
    private func drawArrow(
        start: CGPoint,
        end: CGPoint,
        lineWidth: CGFloat,
        ink: NSColor,
        alpha: CGFloat,
        in context: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 1 else { return }
        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(max(18, lineWidth * 4.6), length * 0.72)
        let halfWidth = max(8, headLength * 0.44)
        let notchDistance = headLength * 0.72
        let notch = CGPoint(x: end.x - ux * notchDistance, y: end.y - uy * notchDistance)
        let base = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let left = CGPoint(x: base.x + px * halfWidth, y: base.y + py * halfWidth)
        let right = CGPoint(x: base.x - px * halfWidth, y: base.y - py * halfWidth)

        let color = ink.withAlphaComponent(alpha)
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setLineWidth(max(1.5, lineWidth * 0.82))
        context.move(to: start)
        context.addLine(to: notch)
        context.strokePath()

        let head = CGMutablePath()
        head.move(to: end)
        head.addLine(to: left)
        head.addLine(to: notch)
        head.addLine(to: right)
        head.closeSubpath()
        context.addPath(head)
        context.fillPath()
        context.setLineWidth(max(0.8, lineWidth * 0.30))
        context.setLineJoin(.round)
        context.addPath(head)
        context.strokePath()
    }

    /// 激光轨迹：电影级三层光晕（宽幅极淡外晕 → 饱和主色柔晕 → 柔白细芯）。
    ///
    /// 相邻且年龄同桶的采样点连成一条光带，宽度与透明度随桶均值同步衰减：
    /// 既能画出一整条连续的激光，又不会像逐点圆斑那样在快速划动时发脏。
    private func drawLaserTrail(in context: CGContext) {
        guard !laserSamples.isEmpty else { return }
        let duration = Self.laserFadeDuration
        let base = color.nsColor
        let hotColor = base.blended(withFraction: 0.60, of: .white) ?? .white

        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // ① 先按年龄分桶，拼出连续的折线光带（采样点已按 2.5pt 插值，圆头折角不可见）。
        var ribbons: [(progress: CGFloat, path: CGMutablePath)] = []
        var currentBucket = -1
        var currentProgress: CGFloat = 0
        var currentPath = CGMutablePath()

        for (index, sample) in laserSamples.enumerated() {
            let age = min(max((laserClock - sample.bornAt) / duration, 0), 1)
            let bucket = min(
                Self.laserFadeBucketCount - 1,
                Int(age * CGFloat(Self.laserFadeBucketCount))
            )
            if bucket != currentBucket {
                if currentBucket >= 0, !currentPath.isEmpty {
                    ribbons.append((currentProgress, currentPath))
                }
                currentPath = CGMutablePath()
                // 新桶从上一采样点起笔，桶与桶之间严格首尾相接。
                // 首点必须显式 move：CGPath 对空路径直接 addLine 不会建立子路径，
                // 光带会整段丢失（只剩笔尖光核）。
                if index > 0 {
                    currentPath.move(to: laserSamples[index - 1].point)
                    currentPath.addLine(to: sample.point)
                } else {
                    currentPath.move(to: sample.point)
                    // 单点按下时补一个极小位移，保证路径可被描边。
                    currentPath.addLine(to: CGPoint(x: sample.point.x + 0.01, y: sample.point.y))
                }
                currentBucket = bucket
                currentProgress = (CGFloat(bucket) + 0.5) / CGFloat(Self.laserFadeBucketCount)
            } else {
                currentPath.addLine(to: sample.point)
            }
        }
        if currentBucket >= 0, !currentPath.isEmpty {
            ribbons.append((currentProgress, currentPath))
        }

        // ② 三层描边：越靠近笔尖越宽、越亮，越旧越细、越淡。
        for ribbon in ribbons {
            let fade = pow(1 - ribbon.progress, 1.45)
            guard fade > 0.012 else { continue }
            let widthFactor = 0.56 + 0.44 * fade

            context.setStrokeColor(base.withAlphaComponent(0.055 * fade).cgColor)
            context.setLineWidth(Self.laserOuterWidth * widthFactor)
            context.addPath(ribbon.path)
            context.strokePath()

            context.setStrokeColor(base.withAlphaComponent(0.16 * fade).cgColor)
            context.setLineWidth(Self.laserMidWidth * (0.72 + 0.28 * fade))
            context.addPath(ribbon.path)
            context.strokePath()

            context.setStrokeColor(hotColor.withAlphaComponent(0.78 * fade).cgColor)
            context.setLineWidth(Self.laserCoreWidth * (0.80 + 0.20 * fade))
            context.addPath(ribbon.path)
            context.strokePath()
        }

        // ③ 笔尖热核：让落点始终是一枚活的光斑，单点按下也清晰可见。
        if let tip = laserSamples.last {
            let age = min(max((laserClock - tip.bornAt) / duration, 0), 1)
            let fade = pow(1 - age, 1.2)
            if fade > 0.02 {
                let point = tip.point
                let glowRadius: CGFloat = 11 * (0.72 + 0.28 * fade)
                context.setFillColor(base.withAlphaComponent(0.09 * fade).cgColor)
                context.fillEllipse(
                    in: CGRect(
                        x: point.x - glowRadius,
                        y: point.y - glowRadius,
                        width: glowRadius * 2,
                        height: glowRadius * 2
                    ))

                let haloRadius: CGFloat = 5.4 * (0.80 + 0.20 * fade)
                context.setFillColor(base.withAlphaComponent(0.24 * fade).cgColor)
                context.fillEllipse(
                    in: CGRect(
                        x: point.x - haloRadius,
                        y: point.y - haloRadius,
                        width: haloRadius * 2,
                        height: haloRadius * 2
                    ))

                let coreRadius: CGFloat = 2.0 * (0.85 + 0.15 * fade)
                context.setFillColor(hotColor.withAlphaComponent(0.92 * fade).cgColor)
                context.fillEllipse(
                    in: CGRect(
                        x: point.x - coreRadius,
                        y: point.y - coreRadius,
                        width: coreRadius * 2,
                        height: coreRadius * 2
                    ))
            }
        }
        context.restoreGState()
    }

    // MARK: - 几何辅助

    /// 以中点二次贝塞尔平滑采样点，圆头画笔不出现折角。
    private static func smoothedPath(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else {
            path.addLine(to: CGPoint(x: first.x + 0.01, y: first.y))
            return path
        }
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for index in 1..<(points.count - 1) {
            let control = points[index]
            let next = points[index + 1]
            let midpoint = CGPoint(x: (control.x + next.x) / 2, y: (control.y + next.y) / 2)
            path.addQuadCurve(to: midpoint, control: control)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private static func normalizedRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }
}
