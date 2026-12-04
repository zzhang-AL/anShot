//
//  TopDockShelfController.swift
//  AnShotUI
//
//  macOS 原生顶边「灵动暂存坞」：贴屏幕顶边悬停拉下的横向卡片架。
//
//  ── 设计目标（macOS 原生顶边暂存交互）──────────────────────────
//
//  1. **顶边即入口**：屏幕顶部一条 6pt 高的极薄透明触发条，鼠标停留
//     180ms 才展开（滑过菜单栏不会误触），移出面板 350ms 自动收起。
//     关掉总开关时窗口与定时器数量必须严格为 0。
//  2. **三套性格**：
//     * `liquidGlass`：真 `NSVisualEffectView` 毛玻璃 + 12pt 连续曲率圆角；
//     * `clothesline`：暖意晾衣绳——微垂细绳、银灰衣夹、卡片 ±1.5° 自然
//       微偏转、便签右下卷角、右侧收纳角标；
//     * `obsidian`：炭黑 `#141415` 面板 + 1px 高光描边。
//  3. **直接动作**：单击卡片复制回剪贴板并 Toast；图片 / 文件 / 文本可
//     直接拖出到 Finder、聊天或设计等任意目标应用；右键支持钉屏、置顶、标签、删除。
//  4. **极致内存纪律**：面板收起后 15s 防抖清空缩略图缓存并调度
//     `IdleMemoryReclaimer`；`discard()` 立即销毁全部窗口 / Timer 并释放。
//
//  ── 为什么触发条只存在于「顶边悬停」开启时 ──────────────────────
//
//  6pt 触发条在系统层面也占鼠标事件。快捷键直接 `toggleShelf()` 的用户
//  不需要它；总开关关闭时更不该在屏幕顶部留一块看不见的点击区。
//  因此触发条与 `autoHoverExpand` 严格同生共死。
//
//  ── 为什么收起后还要等 15 秒才清缓存 ────────────────────────
//
//  收起往往是「复制完就切走」的瞬间，用户 2 秒后又拉下来是高频路径。
//  立刻清空会让重新展开时不必要地重新解码整排缩略图；15 秒既能覆盖
//  短暂回看，又保证真正的空闲期把 NSImage 全部还给系统。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

// MARK: - 并发取消与渲染对象复用缓存

/// 跨线程轻量取消标记（供受控缩略图解码队列与卡片卸载共享，零 Swift 6 并发告警）。
final class ShelfAtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// 暂存坞轻量绘制缓存：复用 DeviceRGB 色彩空间与高频 SF Symbol 配置实例，避免每帧重复解析 CoreSVG。
@MainActor
enum ShelfRenderCache {
    static let deviceRGBColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()

    private static let symbolCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 96
        return cache
    }()

    static func symbolImage(name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int((srgb.redComponent * 255).rounded())
        let g = Int((srgb.greenComponent * 255).rounded())
        let b = Int((srgb.blueComponent * 255).rounded())
        let a = Int((srgb.alphaComponent * 255).rounded())
        let pt = Int((pointSize * 10).rounded())
        let key = "\(name)|\(pt)|\(r),\(g),\(b),\(a)" as NSString
        if let cached = symbolCache.object(forKey: key) {
            return cached
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else {
            return nil
        }
        symbolCache.setObject(image, forKey: key)
        return image
    }

    static func clearAll() {
        symbolCache.removeAllObjects()
    }
}

// MARK: - 动效辅助

/// 暂存坞私有的极简动效工具：Apple 三次贝塞尔求解 + 减弱动态判定。
///
/// 刻意不跨文件引用尚未合入的公共动效组件，保持每个浮层文件的物理隔离；
/// 这里只实现暂存坞真正用到的最小集合。
private enum ShelfMotion {

    /// 系统「减弱动态效果」（统一收口至 `AnShotMotion.prefersReducedMotion`，支持单测隔离注入）。
    @MainActor
    static var reducesMotion: Bool {
        AnShotMotion.prefersReducedMotion
    }

    /// 展开与悬停：Apple snappy 缓出 `(0.22, 1.0, 0.36, 1.0)`。
    static let snappy = ShelfCubicBezier(0.22, 1.0, 0.36, 1.0)

    /// 收起：利落上收 `(0.4, 0.0, 1.0, 1.0)`。
    static let crispCollapse = ShelfCubicBezier(0.4, 0.0, 1.0, 1.0)

    /// 把私有贝塞尔曲线转成 Core Animation 的定时函数。
    static func timingFunction(_ curve: ShelfCubicBezier) -> CAMediaTimingFunction {
        CAMediaTimingFunction(
            controlPoints: Float(curve.x1),
            Float(curve.y1),
            Float(curve.x2),
            Float(curve.y2)
        )
    }
}

/// 单位三次贝塞尔曲线求值（x → y）：Newton 迭代为主、二分兜底，
/// 与 `CAMediaTimingFunction(controlPoints:)` 的缓动曲线严格同源。
private struct ShelfCubicBezier {
    let x1: CGFloat
    let y1: CGFloat
    let x2: CGFloat
    let y2: CGFloat

    private let ax: CGFloat
    private let bx: CGFloat
    private let cx: CGFloat
    private let ay: CGFloat
    private let by: CGFloat
    private let cy: CGFloat

    init(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        cx = 3 * x1
        bx = 3 * (x2 - x1) - cx
        ax = 1 - cx - bx
        cy = 3 * y1
        by = 3 * (y2 - y1) - cy
        ay = 1 - cy - by
    }

    private func sampleX(_ t: CGFloat) -> CGFloat { ((ax * t + bx) * t + cx) * t }

    private func sampleY(_ t: CGFloat) -> CGFloat { ((ay * t + by) * t + cy) * t }

    private func sampleDerivativeX(_ t: CGFloat) -> CGFloat { (3 * ax * t + 2 * bx) * t + cx }

    /// 给定时间进度 x（0...1），返回缓动后的进度 y。
    func value(atX x: CGFloat) -> CGFloat {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }

        var t = x
        for _ in 0..<8 {
            let error = sampleX(t) - x
            if abs(error) < 0.0001 { return sampleY(t) }
            let slope = sampleDerivativeX(t)
            if abs(slope) < 0.0001 { break }
            t -= error / slope
        }

        var low: CGFloat = 0
        var high: CGFloat = 1
        t = x
        for _ in 0..<20 {
            let value = sampleX(t)
            if abs(value - x) < 0.0001 { break }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return sampleY(t)
    }
}

/// 0.16s 级微动效的轻量驱动器：只在一次过渡的十来帧里运行，
/// 到位后立即注销 Timer，静止态保持 0 Timer。
@MainActor
private final class ShelfTransitionDriver {

    private let duration: TimeInterval
    private let curve: ShelfCubicBezier
    private let step: (CGFloat) -> Void
    private let finish: (() -> Void)?

    /// `nonisolated(unsafe)` 让 deinit 也能注销 Timer，绝不把空转的 Timer 留在 RunLoop。
    private nonisolated(unsafe) var timer: Timer?

    init(
        duration: TimeInterval,
        curve: ShelfCubicBezier,
        step: @escaping (CGFloat) -> Void,
        finish: (() -> Void)? = nil
    ) {
        self.duration = duration
        self.curve = curve
        self.step = step
        self.finish = finish
    }

    deinit {
        timer?.invalidate()
    }

    func animate(from start: CGFloat, to target: CGFloat) {
        timer?.invalidate()
        timer = nil
        guard !ShelfMotion.reducesMotion, duration > 0, abs(target - start) > 0.0001 else {
            step(target)
            finish?()
            return
        }

        let begin = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let elapsed = CACurrentMediaTime() - begin
                let progress = min(max(elapsed / self.duration, 0), 1)
                let eased = self.curve.value(atX: CGFloat(progress))
                self.step(start + (target - start) * eased)
                if progress >= 1 {
                    self.timer?.invalidate()
                    self.timer = nil
                    self.finish?()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - 主题

/// 暂存坞的三套视觉主题。
public enum TopDockShelfTheme: String, Codable, CaseIterable, Sendable {
    /// 默认：macOS 原生真毛玻璃 + 12pt 连续曲率圆角。
    case liquidGlass
    /// 暖意晾衣绳微拟物：细绳、衣夹、微偏转卡片与卷角便签。
    case clothesline
    /// 深邃黑曜石：炭黑面板 + 极细高光描边。
    case obsidian

    @MainActor
    public var displayName: String {
        switch self {
        case .liquidGlass: return L("shelf.theme.glass", fallback: "液态玻璃")
        case .clothesline: return L("shelf.theme.clothesline", fallback: "暖意晾衣绳")
        case .obsidian: return L("shelf.theme.obsidian", fallback: "黑曜石")
        }
    }

    /// 顶栏主题快捷切换按钮的 SF Symbol。
    public var symbolName: String {
        switch self {
        case .liquidGlass: return "drop"
        case .clothesline: return "wind"
        case .obsidian: return "moon.stars"
        }
    }
}

/// 防误触模式下配合刘海悬停展开所需的修饰键。
public enum TopDockShelfModifierKey: String, Codable, CaseIterable, Sendable {
    case option
    case command
    case control
    case shift

    /// 对应的 AppKit 事件修饰标志。
    public var eventFlag: NSEvent.ModifierFlags {
        switch self {
        case .option: return .option
        case .command: return .command
        case .control: return .control
        case .shift: return .shift
        }
    }

    /// 简洁符号（用于状态提示与徽标）。
    public var symbol: String {
        switch self {
        case .option: return "⌥"
        case .command: return "⌘"
        case .control: return "⌃"
        case .shift: return "⇧"
        }
    }

    /// 设置页下拉菜单的展示文案。
    public var displayName: String {
        switch self {
        case .option: return "⌥ Option"
        case .command: return "⌘ Command"
        case .control: return "⌃ Control"
        case .shift: return "⇧ Shift"
        }
    }
}

// MARK: - Mac 刘海几何探测

/// 当前屏幕顶部的物理刘海与灵动岛生长锚点几何。
///
/// 全部基于 macOS 12+ 公开 `NSScreen` API（`safeAreaInsets` / `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`），
/// 在有刘海 MacBook 上精准对齐物理黑刘海；在无刘海显示器上优雅退化为屏幕顶缘中央隐形胶囊锚点。
struct TopDockNotchGeometry: Equatable, Sendable {
    /// 所在屏幕完整 frame（全局屏幕坐标，原点左下）。
    let screenFrame: CGRect
    /// 是否存在物理刘海。
    let hasNotch: Bool
    /// 物理刘海（或无刘海时的隐形起点胶囊）的屏幕坐标矩形。
    let notchRect: CGRect

    /// 物理刘海高度（无刘海屏为 0，供面板决定是否预留顶部刘海安全眉区）。
    var notchSafeTopInset: CGFloat {
        hasNotch ? notchRect.height : 0
    }

    /// 探测指定屏幕的刘海几何。
    @MainActor
    static func resolve(for screen: NSScreen?) -> TopDockNotchGeometry {
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        guard let screen else {
            return fallback(in: frame)
        }
        let safeTop = screen.safeAreaInsets.top
        if safeTop > 0,
            let leftArea = screen.auxiliaryTopLeftArea,
            let rightArea = screen.auxiliaryTopRightArea
        {
            let notchMinX = leftArea.maxX
            let notchMaxX = rightArea.minX
            let width = notchMaxX - notchMinX
            if width >= 80 && width < frame.width * 0.6 {
                let rect = CGRect(
                    x: notchMinX,
                    y: frame.maxY - safeTop,
                    width: width,
                    height: safeTop
                )
                return TopDockNotchGeometry(screenFrame: frame, hasNotch: true, notchRect: rect)
            }
        }
        if safeTop > 0 {
            let defaultNotchW: CGFloat = 196
            let rect = CGRect(
                x: frame.midX - defaultNotchW / 2,
                y: frame.maxY - safeTop,
                width: defaultNotchW,
                height: safeTop
            )
            return TopDockNotchGeometry(screenFrame: frame, hasNotch: true, notchRect: rect)
        }
        return fallback(in: frame)
    }

    /// 无物理刘海屏幕的顶边中央灵动起点几何。
    static func fallback(in screenFrame: CGRect) -> TopDockNotchGeometry {
        let width: CGFloat = 188
        let height: CGFloat = 24
        let rect = CGRect(
            x: screenFrame.midX - width / 2,
            y: screenFrame.maxY - height,
            width: width,
            height: height
        )
        return TopDockNotchGeometry(screenFrame: screenFrame, hasNotch: false, notchRect: rect)
    }

    /// 构造与 MacBook 刘海/屏幕顶缘一体融合的「外翻凹弧耳翼 + 底部 G2 连续曲率大圆角」路径。
    ///
    /// 坐标约定：视图翻转坐标系（`isFlipped == true`，`y = 0` 为屏幕最顶边物理沿）。
    static func dockSilhouettePath(
        in rect: CGRect,
        earRadius: CGFloat = 12,
        bottomRadius: CGFloat = 20
    ) -> CGPath {
        let ear = min(earRadius, rect.width * 0.12, rect.height * 0.25)
        let bodyMinX = rect.minX + ear
        let bodyMaxX = rect.maxX - ear
        let bodyWidth = max(1, bodyMaxX - bodyMinX)
        let r = min(bottomRadius, bodyWidth * 0.45, max(1, rect.height - ear) * 0.48)
        let smoothing = ContinuousCornerClip.smoothingFactor(
            radius: Double(r),
            in: CGSize(width: bodyWidth, height: rect.height)
        )
        let spread = r * CGFloat(1 + smoothing)

        let path = CGMutablePath()
        // 顶边贴齐屏幕最顶部沿
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))

        // 右肩外翻凹弧耳翼：从屏幕顶沿丝滑流淌过渡到右侧直边
        path.addCurve(
            to: CGPoint(x: bodyMaxX, y: rect.minY + ear),
            control1: CGPoint(x: rect.maxX - ear * 0.52, y: rect.minY),
            control2: CGPoint(x: bodyMaxX, y: rect.minY + ear * 0.48)
        )

        // 右侧竖边 → 右下角 Apple G2 连续曲率圆角
        path.addLine(to: CGPoint(x: bodyMaxX, y: rect.maxY - spread))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: bodyMaxX, y: rect.maxY),
            incomingDirection: CGVector(dx: 0, dy: -1),
            outgoingDirection: CGVector(dx: -1, dy: 0),
            radius: r,
            smoothing: smoothing
        )

        // 底边 → 左下角 Apple G2 连续曲率圆角
        path.addLine(to: CGPoint(x: bodyMinX + spread, y: rect.maxY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: bodyMinX, y: rect.maxY),
            incomingDirection: CGVector(dx: 1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: -1),
            radius: r,
            smoothing: smoothing
        )

        // 左侧竖边 → 左肩外翻凹弧耳翼汇回屏幕顶沿
        path.addLine(to: CGPoint(x: bodyMinX, y: rect.minY + ear))
        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.minY),
            control1: CGPoint(x: bodyMinX, y: rect.minY + ear * 0.48),
            control2: CGPoint(x: rect.minX + ear * 0.52, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }

    /// 根据横向/纵向展开进度（0 = 严丝合缝贴合 MacBook 物理刘海，1 = 完整展开）计算当帧真实几何轮廓。
    ///
    /// - 永远以 `stageSize.width / 2` 为绝对对称轴、顶缘永远焊死在 `y = 0`（屏幕最顶沿）；
    /// - 随展开平滑过渡耳翼凹弧半径（6 → earRadius）与底部 G2 连续曲率圆角（10 → bottomRadius），
    ///   彻底告别 `CATransform3DScale` 暴力拉伸带来的位置左偏、半空漂浮与文字卡片压扁畸变。
    static func morphedSilhouette(
        stageSize: CGSize,
        notchSize: CGSize,
        widthProgress: CGFloat,
        heightProgress: CGFloat,
        expandedEarRadius: CGFloat = 12,
        expandedBottomRadius: CGFloat = 20
    ) -> (rect: CGRect, earRadius: CGFloat, bottomRadius: CGFloat, path: CGPath) {
        let wp = max(0, min(1, widthProgress))
        let hp = max(0, min(1, heightProgress))

        let collapsedEar: CGFloat = 6
        let ear = collapsedEar + (expandedEarRadius - collapsedEar) * wp
        let collapsedBottomR: CGFloat = min(10, notchSize.height * 0.34)
        let bottomR = collapsedBottomR + (expandedBottomRadius - collapsedBottomR) * hp

        // 起点宽度 = 物理刘海主体宽 + 左右耳翼，使主体双边在 t=0 时与物理黑刘海 1:1 逐像素重合。
        let minW = min(stageSize.width, max(64, notchSize.width + collapsedEar * 2))
        let minH = min(stageSize.height, max(20, notchSize.height))
        let w = minW + (stageSize.width - minW) * wp
        let h = minH + (stageSize.height - minH) * hp

        let rect = CGRect(
            x: (stageSize.width - w) * 0.5,
            y: 0,
            width: w,
            height: h
        )
        let path = dockSilhouettePath(in: rect, earRadius: ear, bottomRadius: bottomR)
        return (rect, ear, bottomR, path)
    }

    /// 计算将展开态壳体以「顶缘中点」为支点精准缩回物理刘海所需的 `CATransform3D`（保留供几何验证与兼容）。
    static func collapsedTransform(
        stageSize: CGSize,
        notchSize: CGSize,
        isGeometryFlipped: Bool
    ) -> CATransform3D {
        guard stageSize.width > 1, stageSize.height > 1 else {
            return CATransform3DIdentity
        }
        let sx = min(0.95, max(0.08, notchSize.width / stageSize.width))
        let sy = min(0.95, max(0.05, notchSize.height / stageSize.height))
        let sign: CGFloat = isGeometryFlipped ? -1 : 1
        let ty = sign * (stageSize.height * 0.5) * (1 - sy)
        var t = CATransform3DMakeTranslation(0, ty, 0)
        t = CATransform3DScale(t, sx, sy, 1)
        return t
    }
}

/// 一维阻尼谐振子弹簧物理积分器（半隐式欧拉 + 子步细分，120Hz ProMotion 下绝对数值稳定）。
private struct ShelfSpring1D {
    var value: CGFloat
    var velocity: CGFloat = 0

    mutating func step(target: CGFloat, stiffness: CGFloat, damping: CGFloat, dt: CGFloat) {
        let clampedDT = min(max(dt, 0.001), 1.0 / 30.0)
        // 拆成 2 个子步保证高刚度弹簧在 60Hz/120Hz 屏幕上均零振荡发散。
        let subSteps = 2
        let h = clampedDT / CGFloat(subSteps)
        for _ in 0..<subSteps {
            let force = -stiffness * (value - target) - damping * velocity
            velocity += force * h
            value += velocity * h
        }
    }

    func isSettled(near target: CGFloat, tolerance: CGFloat = 0.004) -> Bool {
        abs(value - target) < tolerance && abs(velocity) < 0.04
    }
}

// MARK: - 偏好

/// 顶边暂存坞的持久化偏好。
///
/// 独立 key 前缀 `topDock.*`，与 `AppSettings` 的字段增长互不牵连：
/// 一次写坏也不会波及截图目录 / 快捷键 / 导出格式。
@MainActor
public final class TopDockShelfPreferences {

    private enum Key {
        static let isEnabled = "topDock.isEnabled"
        static let autoHoverExpand = "topDock.autoHoverExpand"
        static let antiAccidentalTouch = "topDock.antiAccidentalTouch"
        static let antiAccidentalModifier = "topDock.antiAccidentalModifier"
        static let theme = "topDock.theme"
        static let autoAddScreenshots = "topDock.autoAddScreenshots"
        static let blacklistKeywords = "topDock.blacklistKeywords"
        static let autoPasteOnClick = "topDock.autoPasteOnClick"
        static let monitorClipboard = "topDock.monitorClipboard"
        static let retentionDays = "topDock.retentionDays"
        static let maximumEntries = "topDock.maximumEntries"
        static let maximumStorageMB = "topDock.maximumStorageMB"
        static let maximumImageSizeMB = "topDock.maximumImageSizeMB"
        static let protectPinnedAndFavorites = "topDock.protectPinnedAndFavorites"
        static let usesCustomStorageDirectory = "topDock.usesCustomStorageDirectory"
        static let customStoragePath = "topDock.customStoragePath"
    }

    /// 保留时长预设选项（天；0 = 永久保留）。
    public static let retentionDayOptions: [(days: Int, title: String)] = [
        (1, "1 天"),
        (3, "3 天"),
        (7, "7 天"),
        (14, "14 天"),
        (30, "30 天"),
        (90, "90 天"),
        (0, "永久保留"),
    ]

    /// 最大存储条目数预设选项（0 = 不限制）。
    public static let maximumEntryOptions: [(count: Int, title: String)] = [
        (50, "50 条"),
        (100, "100 条"),
        (200, "200 条"),
        (500, "500 条"),
        (1000, "1000 条"),
        (0, "不限制"),
    ]

    /// 最大占用空间预设选项（MB；0 = 不限制）。
    public static let maximumStorageMBOptions: [(mb: Int, title: String)] = [
        (50, "50 MB"),
        (100, "100 MB"),
        (200, "200 MB"),
        (500, "500 MB"),
        (1024, "1 GB"),
        (2048, "2 GB"),
        (0, "不限制"),
    ]

    /// 单张图片缓存大小上限预设选项（MB；0 = 不限制）。
    public static let maximumImageSizeMBOptions: [(mb: Int, title: String)] = [
        (5, "5 MB"),
        (10, "10 MB"),
        (20, "20 MB"),
        (50, "50 MB"),
        (0, "不限制"),
    ]

    private let defaults: UserDefaults

    /// - Parameter userDefaults: 测试注入独立 suite，避免污染真实偏好。
    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults
    }

    /// 总开关。默认 `false`：这个功能改变屏幕顶部行为，必须由用户显式开启。
    public var isEnabled: Bool {
        get { defaults.bool(forKey: Key.isEnabled) }
        set { defaults.set(newValue, forKey: Key.isEnabled) }
    }

    /// 鼠标停留顶边/刘海自动展开（默认开启）。
    public var autoHoverExpand: Bool {
        get {
            guard defaults.object(forKey: Key.autoHoverExpand) != nil else { return true }
            return defaults.bool(forKey: Key.autoHoverExpand)
        }
        set { defaults.set(newValue, forKey: Key.autoHoverExpand) }
    }

    /// 防误触模式（默认关闭）：开启后，仅鼠标悬停刘海不会展开，需同时配合按下指定修饰键才展开。
    public var antiAccidentalTouch: Bool {
        get { defaults.bool(forKey: Key.antiAccidentalTouch) }
        set { defaults.set(newValue, forKey: Key.antiAccidentalTouch) }
    }

    /// 防误触模式下配合刘海悬停展开所需的修饰键（默认 `⌥ Option`）。
    public var antiAccidentalModifier: TopDockShelfModifierKey {
        get {
            guard let raw = defaults.string(forKey: Key.antiAccidentalModifier),
                let key = TopDockShelfModifierKey(rawValue: raw)
            else { return .option }
            return key
        }
        set { defaults.set(newValue.rawValue, forKey: Key.antiAccidentalModifier) }
    }

    /// 视觉主题（默认液态玻璃）。
    public var theme: TopDockShelfTheme {
        get {
            guard let raw = defaults.string(forKey: Key.theme),
                let theme = TopDockShelfTheme(rawValue: raw)
            else { return .liquidGlass }
            return theme
        }
        set { defaults.set(newValue.rawValue, forKey: Key.theme) }
    }

    /// 截图完成后自动加入暂存坞（默认开启）。
    public var autoAddScreenshots: Bool {
        get {
            guard defaults.object(forKey: Key.autoAddScreenshots) != nil else { return true }
            return defaults.bool(forKey: Key.autoAddScreenshots)
        }
        set { defaults.set(newValue, forKey: Key.autoAddScreenshots) }
    }

    /// 用户自定义隐私黑名单关键词（与内置列表叠加匹配）。
    public var blacklistKeywords: [String] {
        get { defaults.stringArray(forKey: Key.blacklistKeywords) ?? [] }
        set { defaults.set(newValue, forKey: Key.blacklistKeywords) }
    }

    /// 点击卡片后是否自动粘贴到用户当前的焦点输入框（默认开启；按住 ⌥ 单击可临时仅复制）。
    public var autoPasteOnClick: Bool {
        get {
            guard defaults.object(forKey: Key.autoPasteOnClick) != nil else { return true }
            return defaults.bool(forKey: Key.autoPasteOnClick)
        }
        set { defaults.set(newValue, forKey: Key.autoPasteOnClick) }
    }

    /// 启用暂存坞时是否自动监听系统剪贴板变化（默认开启）。
    public var monitorClipboard: Bool {
        get {
            guard defaults.object(forKey: Key.monitorClipboard) != nil else { return true }
            return defaults.bool(forKey: Key.monitorClipboard)
        }
        set { defaults.set(newValue, forKey: Key.monitorClipboard) }
    }

    /// 历史保留时长（天；0 表示永久保留，默认 30 天）。
    public var retentionDays: Int {
        get {
            guard defaults.object(forKey: Key.retentionDays) != nil else {
                return ShelfRetentionPolicy.defaultRetentionDays
            }
            return max(0, defaults.integer(forKey: Key.retentionDays))
        }
        set { defaults.set(max(0, newValue), forKey: Key.retentionDays) }
    }

    /// 最大存储条目数量（0 表示不限，默认 100 条）。
    public var maximumEntries: Int {
        get {
            guard defaults.object(forKey: Key.maximumEntries) != nil else {
                return ClipboardHistoryStore.defaultMaximumEntries
            }
            return max(0, defaults.integer(forKey: Key.maximumEntries))
        }
        set { defaults.set(max(0, newValue), forKey: Key.maximumEntries) }
    }

    /// 最大磁盘占用空间（MB；0 表示不限，默认 500 MB）。
    public var maximumStorageMB: Int {
        get {
            guard defaults.object(forKey: Key.maximumStorageMB) != nil else {
                return ShelfRetentionPolicy.defaultMaximumStorageMB
            }
            return max(0, defaults.integer(forKey: Key.maximumStorageMB))
        }
        set { defaults.set(max(0, newValue), forKey: Key.maximumStorageMB) }
    }

    /// 单张剪贴板图片大小上限（MB；0 表示不限，默认 20 MB）。
    public var maximumImageSizeMB: Int {
        get {
            guard defaults.object(forKey: Key.maximumImageSizeMB) != nil else {
                return ShelfRetentionPolicy.defaultMaximumImageSizeMB
            }
            return max(0, defaults.integer(forKey: Key.maximumImageSizeMB))
        }
        set { defaults.set(max(0, newValue), forKey: Key.maximumImageSizeMB) }
    }

    /// 自动过期/容量清理时保护置顶、收藏、已分组条目及便签（默认开启）。
    public var protectPinnedAndFavorites: Bool {
        get {
            guard defaults.object(forKey: Key.protectPinnedAndFavorites) != nil else { return true }
            return defaults.bool(forKey: Key.protectPinnedAndFavorites)
        }
        set { defaults.set(newValue, forKey: Key.protectPinnedAndFavorites) }
    }

    /// 是否使用自定义存储位置（默认关闭，存于 Application Support/anShot/clipboard-history）。
    public var usesCustomStorageDirectory: Bool {
        get { defaults.bool(forKey: Key.usesCustomStorageDirectory) }
        set { defaults.set(newValue, forKey: Key.usesCustomStorageDirectory) }
    }

    /// 自定义存储目录路径。
    public var customStoragePath: String? {
        get {
            guard let raw = defaults.string(forKey: Key.customStoragePath)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty
            else { return nil }
            return raw
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                defaults.set(trimmed, forKey: Key.customStoragePath)
            } else {
                defaults.removeObject(forKey: Key.customStoragePath)
            }
        }
    }

    /// 当前实际生效的暂存坞存储目录。
    public var resolvedStorageDirectory: URL {
        if usesCustomStorageDirectory, let path = customStoragePath {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return ClipboardHistoryStore.defaultDirectory()
    }

    /// 当前偏好组装出的保留与空间治理策略。
    public var retentionPolicy: ShelfRetentionPolicy {
        ShelfRetentionPolicy(
            retentionDays: retentionDays,
            maximumEntries: maximumEntries,
            maximumStorageBytes: Int64(maximumStorageMB) * 1024 * 1024,
            maximumImageBytes: Int64(maximumImageSizeMB) * 1024 * 1024,
            protectPinnedAndFavorites: protectPinnedAndFavorites
        )
    }
}

/// 暂存坞的收藏 / 置顶 / 自定义分组筛选范围。
public enum ShelfScopeFilter: Equatable, Sendable {
    case all
    case favorites
    case pinned
    case collection(UUID)
}

/// 单击暂存坞卡片的执行结果。
public enum ShelfCardActivationOutcome: Equatable, Sendable {
    case failed
    case copiedOnly
    case pastedDirectly
    case copiedNeedsAccessibility
}

// MARK: - 调色板

/// 暂存坞三套主题的解析后调色板。
///
/// 所有颜色都在绘制时按 `effectiveAppearance` 重新解析，绝不在 `init`
/// 冻结 `NSColor`——深浅外观切换必须实时生效。
struct ShelfPalette {
    let panelTop: NSColor
    let panelBottom: NSColor
    let panelBorder: NSColor
    let panelHighlight: NSColor
    let panelRadius: CGFloat
    let cardFill: NSColor
    let cardBorder: NSColor
    let cardShadow: NSColor
    let primaryInk: NSColor
    let secondaryInk: NSColor
    let tertiaryInk: NSColor
    let accent: NSColor
    let linkAccent: NSColor
    let fileAccent: NSColor
    let noteFill: NSColor
    let noteLine: NSColor
    let noteCurl: NSColor
    let rope: NSColor
    let clampLight: NSColor
    let clampDark: NSColor
    let badgeFill: NSColor
    let badgeInk: NSColor

    private struct PaletteCacheKey: Hashable {
        let theme: TopDockShelfTheme
        let isDark: Bool
        let accentRGBA: UInt32
    }

    @MainActor
    private static var paletteCache: [PaletteCacheKey: ShelfPalette] = [:]

    @MainActor
    static func resolve(theme: TopDockShelfTheme, isDark: Bool) -> ShelfPalette {
        let accent = NSColor.controlAccentColor
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        let rgba: UInt32 =
            (UInt32(max(0, min(255, Int((srgb.redComponent * 255).rounded())))) << 24)
            | (UInt32(max(0, min(255, Int((srgb.greenComponent * 255).rounded())))) << 16)
            | (UInt32(max(0, min(255, Int((srgb.blueComponent * 255).rounded())))) << 8)
            | UInt32(max(0, min(255, Int((srgb.alphaComponent * 255).rounded()))))
        let cacheKey = PaletteCacheKey(theme: theme, isDark: isDark, accentRGBA: rgba)
        if let cached = paletteCache[cacheKey] {
            return cached
        }
        let built = buildPalette(theme: theme, isDark: isDark, accent: accent)
        if paletteCache.count > 12 {
            paletteCache.removeAll(keepingCapacity: true)
        }
        paletteCache[cacheKey] = built
        return built
    }

    private static func buildPalette(theme: TopDockShelfTheme, isDark: Bool, accent: NSColor) -> ShelfPalette {

        switch theme {
        case .liquidGlass:
            // 原生清透液态玻璃：与主工具栏 AnShotTheme.GlassPalette 同源，
            // 叠加于真实 NSVisualEffectView 之上，彻底杜绝浅色浑浊发灰与深色沉闷。
            if isDark {
                return ShelfPalette(
                    panelTop: NSColor(srgbRed: 0.145, green: 0.153, blue: 0.175, alpha: 0.84),
                    panelBottom: NSColor(srgbRed: 0.105, green: 0.112, blue: 0.130, alpha: 0.80),
                    panelBorder: NSColor(white: 1, alpha: 0.14),
                    panelHighlight: NSColor(white: 1, alpha: 0.24),
                    panelRadius: 16,
                    cardFill: NSColor(srgbRed: 0.195, green: 0.203, blue: 0.228, alpha: 0.90),
                    cardBorder: NSColor(white: 1, alpha: 0.10),
                    cardShadow: NSColor.black.withAlphaComponent(0.42),
                    primaryInk: NSColor(white: 0.96, alpha: 1),
                    secondaryInk: NSColor(white: 0.70, alpha: 1),
                    tertiaryInk: NSColor(white: 0.50, alpha: 1),
                    accent: accent,
                    linkAccent: NSColor(srgbRed: 0.36, green: 0.65, blue: 1.0, alpha: 1),
                    fileAccent: NSColor(srgbRed: 0.98, green: 0.68, blue: 0.32, alpha: 1),
                    noteFill: NSColor(srgbRed: 0.225, green: 0.205, blue: 0.155, alpha: 0.94),
                    noteLine: NSColor(srgbRed: 0.96, green: 0.76, blue: 0.32, alpha: 0.65),
                    noteCurl: NSColor(srgbRed: 0.18, green: 0.16, blue: 0.12, alpha: 1),
                    rope: NSColor(srgbRed: 0.58, green: 0.53, blue: 0.45, alpha: 1),
                    clampLight: NSColor(srgbRed: 0.84, green: 0.85, blue: 0.88, alpha: 1),
                    clampDark: NSColor(srgbRed: 0.42, green: 0.44, blue: 0.48, alpha: 1),
                    badgeFill: NSColor(white: 1, alpha: 0.10),
                    badgeInk: NSColor(white: 0.84, alpha: 1)
                )
            }
            return ShelfPalette(
                panelTop: NSColor(srgbRed: 0.988, green: 0.992, blue: 1.0, alpha: 0.86),
                panelBottom: NSColor(srgbRed: 0.952, green: 0.962, blue: 0.980, alpha: 0.80),
                panelBorder: NSColor.black.withAlphaComponent(0.09),
                panelHighlight: NSColor(white: 1, alpha: 0.95),
                panelRadius: 16,
                cardFill: NSColor(white: 1, alpha: 0.96),
                cardBorder: NSColor.black.withAlphaComponent(0.065),
                cardShadow: NSColor.black.withAlphaComponent(0.10),
                primaryInk: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1),
                secondaryInk: NSColor(srgbRed: 0.38, green: 0.40, blue: 0.44, alpha: 1),
                tertiaryInk: NSColor(srgbRed: 0.56, green: 0.58, blue: 0.62, alpha: 1),
                accent: accent,
                linkAccent: NSColor(srgbRed: 0.14, green: 0.46, blue: 0.96, alpha: 1),
                fileAccent: NSColor(srgbRed: 0.90, green: 0.52, blue: 0.14, alpha: 1),
                noteFill: NSColor(srgbRed: 1.0, green: 0.986, blue: 0.942, alpha: 0.98),
                noteLine: NSColor(srgbRed: 0.95, green: 0.72, blue: 0.24, alpha: 0.78),
                noteCurl: NSColor(srgbRed: 0.92, green: 0.86, blue: 0.72, alpha: 1),
                rope: NSColor(srgbRed: 0.72, green: 0.67, blue: 0.58, alpha: 1),
                clampLight: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
                clampDark: NSColor(srgbRed: 0.60, green: 0.61, blue: 0.64, alpha: 1),
                badgeFill: NSColor.black.withAlphaComponent(0.06),
                badgeInk: NSColor(srgbRed: 0.30, green: 0.31, blue: 0.34, alpha: 1)
            )

        case .clothesline:
            // 北欧现代亚麻晾衣绳：轻盈奶油白 / 雅致暖胡桃炭，彻底告别发黄陈旧与厚重土棕。
            if isDark {
                return ShelfPalette(
                    panelTop: NSColor(srgbRed: 0.148, green: 0.140, blue: 0.130, alpha: 0.95),
                    panelBottom: NSColor(srgbRed: 0.114, green: 0.108, blue: 0.100, alpha: 0.95),
                    panelBorder: NSColor(srgbRed: 1.0, green: 0.95, blue: 0.88, alpha: 0.12),
                    panelHighlight: NSColor(srgbRed: 1.0, green: 0.97, blue: 0.92, alpha: 0.16),
                    panelRadius: 16,
                    cardFill: NSColor(srgbRed: 0.192, green: 0.182, blue: 0.170, alpha: 0.98),
                    cardBorder: NSColor(srgbRed: 1.0, green: 0.96, blue: 0.90, alpha: 0.09),
                    cardShadow: NSColor.black.withAlphaComponent(0.45),
                    primaryInk: NSColor(srgbRed: 0.96, green: 0.94, blue: 0.91, alpha: 1),
                    secondaryInk: NSColor(srgbRed: 0.74, green: 0.70, blue: 0.65, alpha: 1),
                    tertiaryInk: NSColor(srgbRed: 0.55, green: 0.52, blue: 0.47, alpha: 1),
                    accent: accent,
                    linkAccent: NSColor(srgbRed: 0.42, green: 0.68, blue: 0.98, alpha: 1),
                    fileAccent: NSColor(srgbRed: 0.95, green: 0.66, blue: 0.33, alpha: 1),
                    noteFill: NSColor(srgbRed: 0.232, green: 0.208, blue: 0.165, alpha: 1),
                    noteLine: NSColor(srgbRed: 0.92, green: 0.74, blue: 0.36, alpha: 0.70),
                    noteCurl: NSColor(srgbRed: 0.17, green: 0.15, blue: 0.12, alpha: 1),
                    rope: NSColor(srgbRed: 0.64, green: 0.57, blue: 0.47, alpha: 0.90),
                    clampLight: NSColor(srgbRed: 0.88, green: 0.86, blue: 0.83, alpha: 1),
                    clampDark: NSColor(srgbRed: 0.48, green: 0.45, blue: 0.42, alpha: 1),
                    badgeFill: NSColor(srgbRed: 1.0, green: 0.96, blue: 0.90, alpha: 0.10),
                    badgeInk: NSColor(srgbRed: 0.86, green: 0.82, blue: 0.76, alpha: 1)
                )
            }
            return ShelfPalette(
                panelTop: NSColor(srgbRed: 0.986, green: 0.978, blue: 0.962, alpha: 0.96),
                panelBottom: NSColor(srgbRed: 0.958, green: 0.944, blue: 0.918, alpha: 0.96),
                panelBorder: NSColor(srgbRed: 0.82, green: 0.78, blue: 0.71, alpha: 0.75),
                panelHighlight: NSColor(white: 1, alpha: 0.92),
                panelRadius: 16,
                cardFill: NSColor(white: 1.0, alpha: 0.98),
                cardBorder: NSColor(srgbRed: 0.85, green: 0.81, blue: 0.75, alpha: 0.65),
                cardShadow: NSColor(srgbRed: 0.22, green: 0.18, blue: 0.12, alpha: 0.13),
                primaryInk: NSColor(srgbRed: 0.16, green: 0.14, blue: 0.11, alpha: 1),
                secondaryInk: NSColor(srgbRed: 0.44, green: 0.40, blue: 0.34, alpha: 1),
                tertiaryInk: NSColor(srgbRed: 0.60, green: 0.56, blue: 0.50, alpha: 1),
                accent: accent,
                linkAccent: NSColor(srgbRed: 0.16, green: 0.48, blue: 0.92, alpha: 1),
                fileAccent: NSColor(srgbRed: 0.88, green: 0.53, blue: 0.15, alpha: 1),
                noteFill: NSColor(srgbRed: 1.0, green: 0.984, blue: 0.935, alpha: 1),
                noteLine: NSColor(srgbRed: 0.94, green: 0.72, blue: 0.25, alpha: 0.75),
                noteCurl: NSColor(srgbRed: 0.90, green: 0.84, blue: 0.70, alpha: 1),
                rope: NSColor(srgbRed: 0.72, green: 0.66, blue: 0.56, alpha: 0.92),
                clampLight: NSColor(srgbRed: 0.96, green: 0.95, blue: 0.94, alpha: 1),
                clampDark: NSColor(srgbRed: 0.62, green: 0.60, blue: 0.57, alpha: 1),
                badgeFill: NSColor(srgbRed: 0.18, green: 0.15, blue: 0.11, alpha: 0.08),
                badgeInk: NSColor(srgbRed: 0.34, green: 0.30, blue: 0.24, alpha: 1)
            )

        case .obsidian:
            // 深邃丝缎暗室：#131417 舞台承托 #1D1F24 精致卡片，10% 冷银细边收口。
            return ShelfPalette(
                panelTop: NSColor(srgbRed: 0.082, green: 0.086, blue: 0.098, alpha: 0.96),
                panelBottom: NSColor(srgbRed: 0.058, green: 0.062, blue: 0.072, alpha: 0.97),
                panelBorder: NSColor(white: 1, alpha: 0.10),
                panelHighlight: NSColor(white: 1, alpha: 0.18),
                panelRadius: 16,
                cardFill: NSColor(srgbRed: 0.125, green: 0.132, blue: 0.150, alpha: 1),
                cardBorder: NSColor(white: 1, alpha: 0.085),
                cardShadow: NSColor.black.withAlphaComponent(0.55),
                primaryInk: NSColor(white: 0.95, alpha: 1),
                secondaryInk: NSColor(white: 0.64, alpha: 1),
                tertiaryInk: NSColor(white: 0.45, alpha: 1),
                accent: accent,
                linkAccent: NSColor(srgbRed: 0.38, green: 0.66, blue: 1.0, alpha: 1),
                fileAccent: NSColor(srgbRed: 0.96, green: 0.66, blue: 0.32, alpha: 1),
                noteFill: NSColor(srgbRed: 0.165, green: 0.148, blue: 0.112, alpha: 1),
                noteLine: NSColor(srgbRed: 0.94, green: 0.74, blue: 0.32, alpha: 0.68),
                noteCurl: NSColor(srgbRed: 0.12, green: 0.10, blue: 0.08, alpha: 1),
                rope: NSColor(white: 0.55, alpha: 1),
                clampLight: NSColor(white: 0.80, alpha: 1),
                clampDark: NSColor(white: 0.38, alpha: 1),
                badgeFill: NSColor(white: 1, alpha: 0.09),
                badgeInk: NSColor(white: 0.80, alpha: 1)
            )
        }
    }
}

// MARK: - 时间文案

/// 卡片 footer 的轻量相对时间。
@MainActor
enum ShelfTimeLabel {
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()

    static func string(for date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        if seconds < 86_400 * 7 { return "\(Int(seconds / 86_400)) 天前" }
        return dayFormatter.string(from: date)
    }
}

// MARK: - 菜单动作

/// 带闭包处理器的菜单项（`NSMenuItem` 默认的 target/action 需要 objc 方法）。
final class ShelfMenuAction: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbolName: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
        if let symbolName {
            self.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    @objc private func invoke() {
        handler()
    }
}

// MARK: - 顶栏胶囊按钮

/// 顶栏的极性反色胶囊 / 图标按钮。
final class ShelfPillButton: NSView {

    enum Style {
        case pill
        case icon
        case plain
        /// 分段胶囊里的单段：选中底由外部分段条的滑动层绘制，这里只负责文字反色。
        case segment
    }

    var onPress: (() -> Void)?

    var isSelectedStyle = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }

    /// 分段条选中态：文字反色为极性前景，悬停底色让位给滑动胶囊。
    var isActiveSegment = false {
        didSet {
            guard oldValue != isActiveSegment else { return }
            needsDisplay = true
            refreshTint()
        }
    }

    /// 选中时使用系统强调色实心填充（用于便签保存等主动作）。
    var isEmphasized = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }

    private(set) var title: String
    private(set) var symbolName: String?
    let style: Style

    private let label: NSTextField
    private let iconView = NSImageView()
    private var isHovered = false {
        didSet {
            needsDisplay = true
            refreshTint()
        }
    }
    private var isPressed = false {
        didSet { needsDisplay = true }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(title: String, symbolName: String? = nil, style: Style = .pill) {
        self.title = title
        self.symbolName = symbolName
        self.style = style
        self.label = NSTextField(labelWithString: title)
        super.init(frame: .zero)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.isEditable = false
        label.isBezeled = false
        label.drawsBackground = false
        addSubview(label)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        updateSymbolImage()

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        switch style {
        case .pill:
            var width = label.intrinsicContentSize.width + 20
            if symbolName != nil { width += 16 }
            return NSSize(width: ceil(width), height: 24)
        case .icon:
            return NSSize(width: 26, height: 26)
        case .plain:
            return NSSize(width: ceil(label.intrinsicContentSize.width + 10), height: 22)
        case .segment:
            // `NSTextField` 的 cell 会为自己预留几 pt 水平内边距：
            // 只按 `intrinsicContentSize` 算宽会让两字标签被截成「…」。
            let measured = max(
                label.intrinsicContentSize.width,
                label.cell?.cellSize.width ?? 0
            )
            return NSSize(width: ceil(measured + 18), height: 22)
        }
    }

    func update(title: String, symbolName: String?) {
        self.title = title
        self.symbolName = symbolName
        label.stringValue = title
        updateSymbolImage()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private func updateSymbolImage() {
        guard let symbolName else {
            iconView.image = nil
            return
        }
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    override func layout() {
        super.layout()
        switch style {
        case .pill:
            if symbolName != nil {
                iconView.frame = NSRect(x: 9, y: (bounds.height - 12) / 2, width: 12, height: 12)
                label.frame = NSRect(
                    x: 24,
                    y: (bounds.height - label.intrinsicContentSize.height) / 2,
                    width: max(0, bounds.width - 30),
                    height: label.intrinsicContentSize.height
                )
            } else {
                label.frame = NSRect(
                    x: 8,
                    y: (bounds.height - label.intrinsicContentSize.height) / 2,
                    width: max(0, bounds.width - 16),
                    height: label.intrinsicContentSize.height
                )
            }
        case .icon:
            iconView.frame = NSRect(
                x: (bounds.width - 14) / 2,
                y: (bounds.height - 14) / 2,
                width: 14,
                height: 14
            )
            label.frame = .zero
        case .plain:
            iconView.frame = .zero
            label.frame = NSRect(
                x: 5,
                y: (bounds.height - label.intrinsicContentSize.height) / 2,
                width: max(0, bounds.width - 10),
                height: label.intrinsicContentSize.height
            )
        case .segment:
            iconView.frame = .zero
            label.frame = NSRect(
                x: 9,
                y: (bounds.height - label.intrinsicContentSize.height) / 2,
                width: max(0, bounds.width - 18),
                height: label.intrinsicContentSize.height
            )
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onPress?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        switch style {
        case .pill:
            let radius = bounds.height / 2
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            if isSelectedStyle {
                let fill = isEmphasized ? AnShotTheme.accent : AnShotTheme.polarSelectedBackground
                fill.setFill()
                path.fill()
            } else if isPressed || isHovered {
                let fill =
                    isPressed
                    ? AnShotTheme.hoverSurface.withAlphaComponent(dark ? 0.18 : 0.12)
                    : AnShotTheme.hoverSurface
                fill.setFill()
                path.fill()
            }
        case .icon:
            let radius: CGFloat = 7
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            if isSelectedStyle {
                AnShotTheme.accentSoft.setFill()
                path.fill()
                AnShotTheme.accent.withAlphaComponent(0.35).setStroke()
                path.lineWidth = 0.8
                path.stroke()
            } else if isHovered || isPressed {
                AnShotTheme.hoverSurface.setFill()
                path.fill()
            }
        case .plain:
            if isHovered {
                let path = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: 6,
                    yRadius: 6
                )
                AnShotTheme.hoverSurface.setFill()
                path.fill()
            }
        case .segment:
            // 选中胶囊由 `ShelfFilterBarView` 的 CALayer 滑行绘制：
            // 这里只在未选中段上补一层克制的悬停底，避免和滑行胶囊打架。
            guard !isActiveSegment, isHovered || isPressed else { break }
            let radius = bounds.height / 2 - 0.5
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                xRadius: radius,
                yRadius: radius
            )
            let fill =
                isPressed
                ? AnShotTheme.hoverSurface.withAlphaComponent(dark ? 0.18 : 0.12)
                : AnShotTheme.hoverSurface
            fill.setFill()
            path.fill()
        }
    }

    private func refreshTint() {
        switch style {
        case .pill:
            if isSelectedStyle {
                let ink = isEmphasized ? NSColor.white : AnShotTheme.polarSelectedForeground
                label.textColor = ink
                iconView.contentTintColor = ink
            } else {
                label.textColor = AnShotTheme.polarIdleForeground
                iconView.contentTintColor = AnShotTheme.polarIdleForeground
            }
        case .icon:
            let ink = isSelectedStyle ? AnShotTheme.accent : AnShotTheme.secondaryIcon
            iconView.contentTintColor = ink
        case .plain:
            label.textColor = isHovered ? AnShotTheme.accent : AnShotTheme.polarIdleForeground
        case .segment:
            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            label.font = .systemFont(ofSize: 11, weight: isActiveSegment ? .semibold : .medium)
            if isActiveSegment {
                label.textColor = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else {
                label.textColor = dark
                    ? NSColor(white: 0.72, alpha: 1)
                    : NSColor(white: 0.36, alpha: 1)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTint()
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

// MARK: - 极性反色弹性滑动分段胶囊

/// 顶栏筛选条：「全部 / 图片 / 文本 / 链接 / 色值 / 文件 / 便签」。
///
/// 选中胶囊是一条独立的 `CALayer`，在分类之间做弹簧滑行；
/// 文案由各段按钮自绘，切换时只重染文字色，不重建视图树。
final class ShelfFilterBarView: NSView {

    /// 用户点击某一分类（nil = 全部）。
    var onSelect: ((ClipboardItemKind?) -> Void)?

    static let controlHeight: CGFloat = 26

    private struct Segment {
        let kind: ClipboardItemKind?
        let button: ShelfPillButton
    }

    private static let definitions: [(ClipboardItemKind?, String)] = [
        (nil, "全部"),
        (.image, "图片"),
        (.text, "文本"),
        (.link, "链接"),
        (.color, "色值"),
        (.file, "文件"),
        (.note, "便签"),
    ]

    private static let spacing: CGFloat = 2

    private var segments: [Segment] = []
    private let selectionLayer = CALayer()
    private(set) var selectedKind: ClipboardItemKind?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        selectionLayer.cornerCurve = .continuous
        selectionLayer.masksToBounds = false
        selectionLayer.shadowColor = NSColor.black.cgColor
        selectionLayer.shadowOpacity = 0.12
        selectionLayer.shadowRadius = 2.5
        selectionLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        selectionLayer.isHidden = true
        layer?.insertSublayer(selectionLayer, at: 0)

        for (kind, title) in Self.definitions {
            let button = ShelfPillButton(title: title, style: .segment)
            button.onPress = { [weak self] in
                self?.onSelect?(kind)
            }
            addSubview(button)
            segments.append(Segment(kind: kind, button: button))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        let widths = segments.map { ceil($0.button.intrinsicContentSize.width) }
        let total = widths.reduce(0, +) + CGFloat(max(0, segments.count - 1)) * Self.spacing
        return NSSize(width: max(1, total + 6), height: Self.controlHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // 原生 macOS 柔和磨砂分段轨道：低对比度轻托起白色/玻璃浮块，告别厚重死黑边框。
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard rect.width > 2, rect.height > 2 else { return }
        let radius = rect.height / 2
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let trackFill = isDark
            ? NSColor(white: 1, alpha: 0.075)
            : NSColor.black.withAlphaComponent(0.055)
        let trackStroke = isDark
            ? NSColor(white: 1, alpha: 0.08)
            : NSColor.black.withAlphaComponent(0.06)
        AnShotTheme.fillRoundedRect(rect, radius: radius, color: trackFill, in: context)
        AnShotTheme.strokeRoundedRect(rect, radius: radius, color: trackStroke, lineWidth: 0.65, in: context)
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 3
        let height = min(Self.controlHeight - 4, bounds.height)
        for segment in segments {
            let width = segment.button.intrinsicContentSize.width
            segment.button.frame = NSRect(
                x: x,
                y: (bounds.height - height) / 2,
                width: width,
                height: height
            )
            x += width + Self.spacing
        }
        updateSelectionLayer(animated: false)
    }

    /// 同步选中分类；`animated` 时选中胶囊以弹簧曲线滑行。
    func apply(selectedKind: ClipboardItemKind?, animated: Bool) {
        self.selectedKind = selectedKind
        for segment in segments {
            segment.button.isActiveSegment = segment.kind == selectedKind
        }
        updateSelectionLayer(animated: animated)
    }

    private func selectedFrame() -> CGRect? {
        segments.first { $0.kind == selectedKind }?.button.frame
    }

    private func updateSelectionLayer(animated: Bool) {
        guard let target = selectedFrame(), target.width > 0 else {
            selectionLayer.isHidden = true
            return
        }

        let wasHidden = selectionLayer.isHidden
        selectionLayer.isHidden = false
        selectionLayer.cornerRadius = target.height / 2
        selectionLayer.backgroundColor = resolvedSelectionColor()
        selectionLayer.shadowColor = resolvedShadowColor()

        let targetBounds = CGRect(origin: .zero, size: target.size)
        let targetPosition = CGPoint(x: target.midX, y: target.midY)

        let canAnimate =
            animated
            && !ShelfMotion.reducesMotion
            && !wasHidden
            && selectionLayer.bounds.width > 1

        if canAnimate {
            if abs(selectionLayer.position.x - targetPosition.x) > 0.25 {
                let slide = CASpringAnimation(keyPath: "position.x")
                slide.fromValue = selectionLayer.position.x
                slide.toValue = targetPosition.x
                slide.stiffness = 430
                slide.damping = 32
                slide.mass = 0.8
                slide.duration = slide.settlingDuration
                slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                selectionLayer.add(slide, forKey: "shelf-filter-slide")
            }
            if abs(selectionLayer.bounds.width - targetBounds.width) > 0.5 {
                let resize = CASpringAnimation(keyPath: "bounds")
                resize.fromValue = NSValue(rect: selectionLayer.bounds)
                resize.toValue = NSValue(rect: targetBounds)
                resize.stiffness = 430
                resize.damping = 32
                resize.mass = 0.8
                resize.duration = resize.settlingDuration
                selectionLayer.add(resize, forKey: "shelf-filter-resize")
            }
        }

        selectionLayer.bounds = targetBounds
        selectionLayer.position = targetPosition
    }

    private func resolvedSelectionColor() -> CGColor {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        // 原生 macOS 浮起分段胶囊：浅色晶白微浮 + 深色柔和亮灰玻璃，彻底告别刺眼黑白块。
        if isDark {
            selectionLayer.borderWidth = 0.6
            selectionLayer.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
            return NSColor(white: 1, alpha: 0.18).cgColor
        } else {
            selectionLayer.borderWidth = 0.5
            selectionLayer.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
            return NSColor(white: 1, alpha: 0.96).cgColor
        }
    }

    private func resolvedShadowColor() -> CGColor {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        return NSColor.black.withAlphaComponent(isDark ? 0.32 : 0.14).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionLayer(animated: false)
        needsDisplay = true
        for segment in segments {
            segment.button.needsDisplay = true
        }
    }
}

// MARK: - 分组收藏胶囊条 & 轻量内联编辑气泡

/// 生成实心彩色圆点小图标（用于菜单与色点按钮，替代汉字色名）。
@MainActor
private func makeShelfColorDotImage(hex: String, diameter: CGFloat = 10, selected: Bool = false) -> NSImage {
    let size = NSSize(width: diameter + 4, height: diameter + 4)
    let image = NSImage(size: size, flipped: false) { rect in
        let color = ClipboardColorParser.color(fromHex: hex).map {
            NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
        } ?? NSColor.controlAccentColor
        let inset: CGFloat = selected ? 3.0 : 2.0
        let dotRect = rect.insetBy(dx: inset, dy: inset)
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        if selected {
            color.withAlphaComponent(0.7).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.0, dy: 1.0))
            ring.lineWidth = 1.4
            ring.stroke()
        } else {
            NSColor.black.withAlphaComponent(0.10).setStroke()
            let border = NSBezierPath(ovalIn: dotRect)
            border.lineWidth = 0.5
            border.stroke()
        }
        return true
    }
    image.isTemplate = false
    return image
}

/// 分组色点选择按钮（纯视觉色点图标，零汉字标签）。
@MainActor
private final class ShelfColorSwatchButton: NSView {
    let colorHex: String
    var isSelected: Bool {
        didSet { if oldValue != isSelected { needsDisplay = true } }
    }
    var onSelect: ((String) -> Void)?

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(colorHex: String, isSelected: Bool) {
        self.colorHex = colorHex
        self.isSelected = isSelected
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        onSelect?(colorHex)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = ClipboardColorParser.color(fromHex: colorHex).map {
            NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
        } ?? NSColor.controlAccentColor

        if isSelected {
            let outer = bounds.insetBy(dx: 1.5, dy: 1.5)
            color.withAlphaComponent(0.75).setStroke()
            let ring = NSBezierPath(ovalIn: outer)
            ring.lineWidth = 1.6
            ring.stroke()
        } else if isHovered {
            let outer = bounds.insetBy(dx: 2.0, dy: 2.0)
            color.withAlphaComponent(0.32).setStroke()
            let ring = NSBezierPath(ovalIn: outer)
            ring.lineWidth = 1.2
            ring.stroke()
        }

        let inset: CGFloat = isSelected ? 4.5 : (isHovered ? 3.5 : 4.2)
        let dotRect = bounds.insetBy(dx: inset, dy: inset)
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        if isSelected {
            // 选中色点中心轻绘极细白勾，不依赖任何汉字即可一眼识别。
            let check = NSBezierPath()
            check.move(to: NSPoint(x: bounds.midX - 3.0, y: bounds.midY + 0.2))
            check.line(to: NSPoint(x: bounds.midX - 0.8, y: bounds.midY + 2.4))
            check.line(to: NSPoint(x: bounds.midX + 3.2, y: bounds.midY - 2.0))
            check.lineWidth = 1.6
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.white.setStroke()
            check.stroke()
        }
    }
}

/// 分组名称与色点图标轻量内联编辑气泡（建好即编辑，无需填写模态框）。
@MainActor
private final class ShelfCollectionEditorViewController: NSViewController, NSTextFieldDelegate {

    private var collection: ShelfCollection
    private let onRename: (String) -> Void
    private let onColorChange: (String) -> Void
    private let onDelete: () -> Void
    private let onClose: () -> Void

    private let nameField = NSTextField()
    private var swatches: [ShelfColorSwatchButton] = []

    init(
        collection: ShelfCollection,
        onRename: @escaping (String) -> Void,
        onColorChange: @escaping (String) -> Void,
        onDelete: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.collection = collection
        self.onRename = onRename
        self.onColorChange = onColorChange
        self.onDelete = onDelete
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 224, height: 108))

        nameField.frame = NSRect(x: 12, y: 72, width: 200, height: 24)
        nameField.stringValue = collection.name
        nameField.placeholderString = "输入分组名称"
        nameField.font = .systemFont(ofSize: 12.5, weight: .medium)
        nameField.bezelStyle = .roundedBezel
        nameField.delegate = self
        nameField.target = self
        nameField.action = #selector(commitAndClose)
        root.addSubview(nameField)

        // 一排 8 枚真实彩色圆点图标（零汉字颜色名）
        let swatchStack = NSStackView()
        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.spacing = 4
        swatchStack.frame = NSRect(x: 12, y: 40, width: 200, height: 24)
        for preset in ShelfCollection.presetColors {
            let isSelected = collection.colorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
            let swatch = ShelfColorSwatchButton(colorHex: preset.hex, isSelected: isSelected)
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 22).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 22).isActive = true
            swatch.onSelect = { [weak self] hex in
                self?.selectColor(hex)
            }
            swatches.append(swatch)
            swatchStack.addArrangedSubview(swatch)
        }
        root.addSubview(swatchStack)

        let hint = NSTextField(labelWithString: "回车完成")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hint.frame = NSRect(x: 14, y: 12, width: 90, height: 16)
        root.addSubview(hint)

        let deleteBtn = NSButton(title: "删除分组", target: self, action: #selector(deleteTapped))
        deleteBtn.isBordered = false
        deleteBtn.font = .systemFont(ofSize: 11, weight: .medium)
        deleteBtn.contentTintColor = .systemRed
        deleteBtn.frame = NSRect(x: 148, y: 10, width: 64, height: 20)
        root.addSubview(deleteBtn)

        self.view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
        nameField.currentEditor()?.selectAll(nil)
    }

    private func selectColor(_ hex: String) {
        collection.colorHex = hex
        for swatch in swatches {
            swatch.isSelected = swatch.colorHex.caseInsensitiveCompare(hex) == .orderedSame
        }
        onColorChange(hex)
    }

    private func commitNameIfChanged() {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != collection.name else { return }
        collection.name = trimmed
        onRename(trimmed)
    }

    @objc private func commitAndClose() {
        commitNameIfChanged()
        onClose()
    }

    @objc private func deleteTapped() {
        onDelete()
        onClose()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitNameIfChanged()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose()
            return true
        }
        return false
    }
}

/// 暂存坞「收藏 / 置顶 / 自定义分组」快捷切换条：支持一键直建分组、双击/右键内联改名与纯色点换色。
final class ShelfCollectionBarView: NSView {

    var onSelectScope: ((ShelfScopeFilter) -> Void)?
    var onCreateCollection: (() -> Void)?
    var onEditCollection: ((ShelfCollection, NSView) -> Void)?
    var onDeleteCollection: ((ShelfCollection) -> Void)?
    var onContextMenuLock: ((Bool) -> Void)?

    private final class ScopeChipView: NSView {
        let scope: ShelfScopeFilter?
        let title: String
        let symbolName: String?
        let dotColor: NSColor?
        let countText: String?
        let collection: ShelfCollection?
        var isSelected: Bool {
            didSet { if oldValue != isSelected { needsDisplay = true } }
        }
        var onPress: (() -> Void)?
        var onDoubleClick: ((NSView) -> Void)?
        var onMenu: ((NSEvent, NSView) -> NSMenu?)?
        var onContextMenuLock: ((Bool) -> Void)?

        private var isHovered = false {
            didSet { if oldValue != isHovered { needsDisplay = true } }
        }
        private var tracking: NSTrackingArea?

        override var isFlipped: Bool { true }

        init(
            scope: ShelfScopeFilter?,
            title: String,
            symbolName: String? = nil,
            dotColor: NSColor? = nil,
            countText: String? = nil,
            collection: ShelfCollection? = nil,
            isSelected: Bool = false
        ) {
            self.scope = scope
            self.title = title
            self.symbolName = symbolName
            self.dotColor = dotColor
            self.countText = countText
            self.collection = collection
            self.isSelected = isSelected
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("不支持从 nib 构造")
        }

        private var displayString: String {
            if let countText, !countText.isEmpty {
                return "\(title) \(countText)"
            }
            return title
        }

        override var intrinsicContentSize: NSSize {
            let font = NSFont.systemFont(ofSize: 10.5, weight: isSelected ? .semibold : .medium)
            let textW = ceil((displayString as NSString).size(withAttributes: [.font: font]).width)
            let leadingIconW: CGFloat = (symbolName != nil || dotColor != nil) ? 14 : 0
            return NSSize(width: max(36, textW + leadingIconW + 16), height: 21)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { isHovered = true }
        override func mouseExited(with event: NSEvent) { isHovered = false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseUp(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            if event.clickCount >= 2, let onDoubleClick {
                onDoubleClick(self)
                return
            }
            onPress?()
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let menu = onMenu?(event, self) else {
                super.rightMouseDown(with: event)
                return
            }
            onContextMenuLock?(true)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            onContextMenuLock?(false)
        }

        override func draw(_ dirtyRect: NSRect) {
            let isDark = AnShotTheme.isDark(for: effectiveAppearance)
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let radius = rect.height / 2
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

            let accent = dotColor ?? NSColor.controlAccentColor
            let fill: NSColor
            let stroke: NSColor
            let ink: NSColor
            if isSelected {
                fill = accent.withAlphaComponent(isDark ? 0.28 : 0.16)
                stroke = accent.withAlphaComponent(isDark ? 0.55 : 0.42)
                ink = isDark ? NSColor.white.withAlphaComponent(0.96) : accent
            } else if isHovered {
                fill = isDark ? NSColor(white: 1, alpha: 0.11) : NSColor.black.withAlphaComponent(0.06)
                stroke = isDark ? NSColor(white: 1, alpha: 0.12) : NSColor.black.withAlphaComponent(0.08)
                ink = isDark ? NSColor.white.withAlphaComponent(0.90) : NSColor.black.withAlphaComponent(0.84)
            } else {
                fill = isDark ? NSColor(white: 1, alpha: 0.045) : NSColor.black.withAlphaComponent(0.03)
                stroke = isDark ? NSColor(white: 1, alpha: 0.08) : NSColor.black.withAlphaComponent(0.055)
                ink = isDark ? NSColor.white.withAlphaComponent(0.72) : NSColor.black.withAlphaComponent(0.68)
            }
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 0.7
            path.stroke()

            var cursorX: CGFloat = 8
            if let dotColor {
                let dot = NSRect(x: cursorX, y: (bounds.height - 7.0) / 2, width: 7.0, height: 7.0)
                dotColor.setFill()
                NSBezierPath(ovalIn: dot).fill()
                cursorX += 11.5
            } else if let symbolName {
                let iconColor: NSColor
                if symbolName.contains("star") {
                    iconColor = isSelected ? NSColor.systemOrange : NSColor.systemOrange.withAlphaComponent(0.85)
                } else if symbolName.contains("pin") {
                    iconColor = isSelected ? NSColor.controlAccentColor : ink
                } else {
                    iconColor = ink
                }
                let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [iconColor]))
                if let icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
                {
                    let sz = icon.size
                    icon.draw(
                        in: NSRect(
                            x: cursorX,
                            y: (bounds.height - sz.height) / 2,
                            width: sz.width,
                            height: sz.height
                        ),
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1,
                        respectFlipped: true,
                        hints: nil
                    )
                    cursorX += max(11, sz.width + 3)
                }
            }

            let font = NSFont.systemFont(ofSize: 10.5, weight: isSelected ? .semibold : .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let textSize = (displayString as NSString).size(withAttributes: attrs)
            (displayString as NSString).draw(
                at: NSPoint(x: cursorX, y: (bounds.height - textSize.height) / 2),
                withAttributes: attrs
            )
        }
    }

    private let scrollView = ShelfHorizontalScrollView()
    private let stackView = NSStackView()
    private var chipViews: [ScopeChipView] = []

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.wantsLayer = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.borderType = .noBorder

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 5
        scrollView.documentView = stackView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let fitting = stackView.fittingSize
        stackView.frame = NSRect(
            x: 0,
            y: 0,
            width: max(bounds.width, fitting.width),
            height: bounds.height
        )
    }

    /// 查找指定分组 ID 对应的芯片视图（供新建后自动弹出内联编辑气泡锚定）。
    func chipView(forCollectionID id: UUID) -> NSView? {
        chipViews.first { $0.collection?.id == id }
    }

    func update(
        selectedScope: ShelfScopeFilter,
        favoritesCount: Int,
        pinnedCount: Int,
        collections: [(collection: ShelfCollection, count: Int)]
    ) {
        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        chipViews.removeAll()

        func appendChip(_ chip: ScopeChipView) {
            chip.translatesAutoresizingMaskIntoConstraints = false
            let size = chip.intrinsicContentSize
            chip.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            chip.heightAnchor.constraint(equalToConstant: size.height).isActive = true
            stackView.addArrangedSubview(chip)
            chipViews.append(chip)
        }

        let allChip = ScopeChipView(
            scope: .all,
            title: "不限空间",
            isSelected: selectedScope == .all
        )
        allChip.onPress = { [weak self] in self?.onSelectScope?(.all) }
        appendChip(allChip)

        let favChip = ScopeChipView(
            scope: .favorites,
            title: "收藏",
            symbolName: "star.fill",
            countText: favoritesCount > 0 ? "\(favoritesCount)" : nil,
            isSelected: selectedScope == .favorites
        )
        favChip.onPress = { [weak self] in self?.onSelectScope?(.favorites) }
        appendChip(favChip)

        let pinChip = ScopeChipView(
            scope: .pinned,
            title: "置顶",
            symbolName: "pin.fill",
            countText: pinnedCount > 0 ? "\(pinnedCount)" : nil,
            isSelected: selectedScope == .pinned
        )
        pinChip.onPress = { [weak self] in self?.onSelectScope?(.pinned) }
        appendChip(pinChip)

        for entry in collections {
            let collection = entry.collection
            let dot = collection.rgbaColor.map {
                NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
            } ?? NSColor.controlAccentColor
            let chip = ScopeChipView(
                scope: .collection(collection.id),
                title: collection.name,
                dotColor: dot,
                countText: entry.count > 0 ? "\(entry.count)" : nil,
                collection: collection,
                isSelected: selectedScope == .collection(collection.id)
            )
            chip.toolTip = "单击筛选，双击或右键可改名与更换颜色"
            chip.onPress = { [weak self] in self?.onSelectScope?(.collection(collection.id)) }
            chip.onDoubleClick = { [weak self] anchor in
                self?.onEditCollection?(collection, anchor)
            }
            chip.onContextMenuLock = { [weak self] locked in self?.onContextMenuLock?(locked) }
            chip.onMenu = { [weak self] _, anchor in
                guard let self else { return nil }
                let menu = NSMenu()
                menu.addItem(ShelfMenuAction(title: "编辑名称与颜色…", symbolName: "slider.horizontal.3") { [weak self] in
                    self?.onEditCollection?(collection, anchor)
                })
                menu.addItem(.separator())
                menu.addItem(ShelfMenuAction(title: "删除分组", symbolName: "trash") { [weak self] in
                    self?.onDeleteCollection?(collection)
                })
                return menu
            }
            appendChip(chip)
        }

        let addChip = ScopeChipView(
            scope: nil,
            title: "新建分组",
            symbolName: "plus",
            isSelected: false
        )
        addChip.toolTip = "一键新建分组，建好后可直接改名与选择颜色"
        addChip.onPress = { [weak self] in self?.onCreateCollection?() }
        appendChip(addChip)

        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        chipViews.forEach { $0.needsDisplay = true }
    }
}

// MARK: - 便签输入条

/// 面板内嵌的轻量便签输入条（回车保存、Esc 取消）。
final class ShelfNoteComposerView: NSView, NSTextFieldDelegate {

    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let field = NSTextField()
    private let saveButton = ShelfPillButton(title: "保存", style: .pill)
    private let cancelButton = ShelfPillButton(title: "取消", style: .plain)

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        field.placeholderString = "写一条便签，回车保存"
        field.font = .systemFont(ofSize: 12)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.target = self
        field.action = #selector(commitTapped)
        addSubview(field)

        saveButton.isSelectedStyle = true
        saveButton.isEmphasized = true
        saveButton.onPress = { [weak self] in self?.commit() }
        addSubview(saveButton)

        cancelButton.onPress = { [weak self] in self?.cancel() }
        addSubview(cancelButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    var text: String { field.stringValue }

    func reset() {
        field.stringValue = ""
    }

    func focus(in window: NSWindow?) {
        window?.makeFirstResponder(field)
    }

    override func layout() {
        super.layout()
        let buttonHeight: CGFloat = 22
        let saveWidth: CGFloat = 46
        let cancelWidth: CGFloat = 42
        let y = (bounds.height - buttonHeight) / 2
        cancelButton.frame = NSRect(x: bounds.width - cancelWidth - 8, y: y, width: cancelWidth, height: buttonHeight)
        saveButton.frame = NSRect(
            x: cancelButton.frame.minX - saveWidth - 6,
            y: y,
            width: saveWidth,
            height: buttonHeight
        )
        field.frame = NSRect(
            x: 10,
            y: (bounds.height - 22) / 2,
            width: max(0, saveButton.frame.minX - 18),
            height: 22
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: 9,
            yRadius: 9
        )
        let fill =
            dark
            ? NSColor(white: 1, alpha: 0.06)
            : NSColor(white: 0, alpha: 0.04)
        fill.setFill()
        path.fill()
        AnShotTheme.cardBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func commit() {
        onCommit?(field.stringValue)
    }

    private func cancel() {
        onCancel?()
    }

    @objc private func commitTapped() {
        commit()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel()
            return true
        }
        return false
    }
}

// MARK: - 收纳统计角标

/// 晾衣绳主题右侧的「收纳 N 件」角标。
final class ShelfStatsBadgeView: NSView {

    var theme: TopDockShelfTheme = .clothesline {
        didSet { needsDisplay = true }
    }

    var count = 0 {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    var pinnedCount = 0 {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    override var isFlipped: Bool { true }

    private var text: String {
        pinnedCount > 0 ? "收纳 \(count) 件 · 置顶 \(pinnedCount)" : "收纳 \(count) 件"
    }

    private var font: NSFont { .systemFont(ofSize: 10, weight: .medium) }

    func preferredSize() -> NSSize {
        let width = (text as NSString).size(withAttributes: [.font: font]).width + 22
        return NSSize(width: ceil(width), height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)
        let radius = bounds.height / 2
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: radius,
            yRadius: radius
        )
        palette.badgeFill.setFill()
        path.fill()
        palette.panelBorder.withAlphaComponent(0.5).setStroke()
        path.lineWidth = 0.8
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: palette.badgeInk,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }
}

// MARK: - 顶边触发条

/// 屏幕顶部 / 物理刘海区域的透明悬停触发条。默认完全不可见，悬停时仅在底缘浮现极克制柔光指示。
final class ShelfTriggerView: NSView {

    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?

    /// 防误触开启且等待按键时，降低指示条透明度为极微弱待命光（不打扰视觉）。
    var isWaitingForModifier = false {
        didSet {
            guard oldValue != isWaitingForModifier else { return }
            needsDisplay = true
        }
    }

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            needsDisplay = true
        }
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        onEnter?()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        onExit?()
    }

    override func draw(_ dirtyRect: NSRect) {
        // 铺设肉眼不可见的 0.2% alpha 命中底，确保 macOS WindowServer 对非激活透明触发条 100% 即时派发悬停事件。
        NSColor(white: 0, alpha: 0.002).setFill()
        dirtyRect.fill()

        guard isHovered, bounds.width > 24, bounds.height > 0 else { return }
        let barHeight: CGFloat = 2.5
        let barWidth = min(bounds.width * 0.48, 86)
        let barRect = NSRect(
            x: (bounds.width - barWidth) / 2,
            y: max(0, bounds.height - barHeight - 1),
            width: barWidth,
            height: barHeight
        )
        let path = NSBezierPath(
            roundedRect: barRect,
            xRadius: barHeight / 2,
            yRadius: barHeight / 2
        )
        let color = isWaitingForModifier
            ? NSColor.white.withAlphaComponent(0.28)
            : NSColor.controlAccentColor.withAlphaComponent(0.55)
        color.setFill()
        path.fill()
    }
}

// MARK: - 面板填充与装饰

/// 面板纵向渐变染色层（形状裁剪与轮廓描边由外层 `ShelfRootView` 的刘海耳翼 `CAShapeLayer` 统一负责）。
final class ShelfFillView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet {
            needsDisplay = true
            updateGradientVisibility()
        }
    }

    private let gradientLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(gradientLayer)
        updateGradientVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)
        layer?.cornerRadius = 0
        layer?.borderWidth = 0
        layer?.backgroundColor =
            theme == .obsidian
            ? palette.panelTop.cgColor
            : palette.panelBottom.cgColor
        gradientLayer.colors = [palette.panelTop.cgColor, palette.panelBottom.cgColor]
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updateGradientVisibility() {
        // 液态玻璃、亚麻晾衣绳与黑曜石均使用柔和纵向渐变，保证真实磨砂之上始终拥有高级材质光影。
        gradientLayer.isHidden = false
    }
}

/// 自绘原生玻璃胶囊搜索框容器：内嵌无边框 `NSSearchField`，彻底消除系统白底硬边框的割裂感。
final class ShelfSearchCapsuleView: NSView {

    let searchField: NSSearchField
    private let iconView = NSImageView()
    private var isHovered = false {
        didSet { needsDisplay = true }
    }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(searchField: NSSearchField) {
        self.searchField = searchField
        super.init(frame: .zero)
        wantsLayer = true

        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "搜索")?
            .withSymbolConfiguration(config)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        if let cell = searchField.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
            cell.usesSingleLineMode = true
            cell.isScrollable = true
        }
        addSubview(searchField)
        refreshColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 126, height: 24)
    }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 8, y: (bounds.height - 12) / 2, width: 12, height: 12)
        let fieldH: CGFloat = 16
        searchField.frame = NSRect(
            x: 24,
            y: (bounds.height - fieldH) / 2,
            width: max(0, bounds.width - 32),
            height: fieldH
        )
    }

    func refreshColors() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        iconView.contentTintColor = dark
            ? NSColor(white: 0.62, alpha: 1)
            : NSColor(white: 0.45, alpha: 1)
        searchField.textColor = dark
            ? NSColor(white: 0.94, alpha: 1)
            : NSColor(white: 0.12, alpha: 1)
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor(white: 0.52, alpha: 1),
            ]
        )
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let fill: NSColor
        if dark {
            fill = NSColor(white: 1, alpha: isHovered ? 0.11 : 0.075)
        } else {
            fill = NSColor.black.withAlphaComponent(isHovered ? 0.075 : 0.05)
        }
        fill.setFill()
        path.fill()
        let border = dark
            ? NSColor(white: 1, alpha: isHovered ? 0.16 : 0.09)
            : NSColor.black.withAlphaComponent(isHovered ? 0.12 : 0.065)
        border.setStroke()
        path.lineWidth = 0.65
        path.stroke()
    }
}

/// 空态呼吸感引导视图：居中微玻璃圆环图标 + 主副两行克制说明。
final class ShelfEmptyStateView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)

        let centerX = bounds.midX
        let centerY = bounds.midY - 6

        let ringSize: CGFloat = 38
        let ringRect = NSRect(x: centerX - ringSize / 2, y: centerY - 30, width: ringSize, height: ringSize)
        let ringPath = NSBezierPath(ovalIn: ringRect)
        (dark ? NSColor(white: 1, alpha: 0.07) : NSColor.black.withAlphaComponent(0.045)).setFill()
        ringPath.fill()
        palette.cardBorder.setStroke()
        ringPath.lineWidth = 0.8
        ringPath.stroke()

        let symConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [palette.secondaryInk]))
        if let img = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        {
            let s = img.size
            img.draw(
                in: NSRect(x: ringRect.midX - s.width / 2, y: ringRect.midY - s.height / 2, width: s.width, height: s.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 0.9,
                respectFlipped: true,
                hints: nil
            )
        }

        let title = "暂存坞暂无内容"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: palette.primaryInk.withAlphaComponent(0.85),
        ]
        let titleSize = (title as NSString).size(withAttributes: titleAttrs)
        (title as NSString).draw(
            at: NSPoint(x: centerX - titleSize.width / 2, y: ringRect.maxY + 10),
            withAttributes: titleAttrs
        )

        let subtitle = "复制文字、色值、链接或截图后会自动收纳于此，拖出即可使用"
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: palette.tertiaryInk,
        ]
        let subSize = (subtitle as NSString).size(withAttributes: subAttrs)
        (subtitle as NSString).draw(
            at: NSPoint(x: centerX - subSize.width / 2, y: ringRect.maxY + 30),
            withAttributes: subAttrs
        )
    }
}

/// 面板装饰层：顶边内反光 + 晾衣绳（含微垂弧线与两端绳结）。
final class ShelfDecorationView: NSView {

    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    /// 晾衣绳在视图坐标系里的高度（由根视图按滚动区位置注入）。
    var ropeY: CGFloat = 58 {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 40 else { return }
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)

        // 顶边内反光：一条水平渐隐的 1pt 折光，两端收淡，中段最亮，
        // 像玻璃上缘把环境光轻轻折进来，而不是一条生硬白线。
        drawTopRefraction(palette: palette)

        guard theme == .clothesline else { return }
        drawRope(palette: palette)
    }

    /// 顶部折光：用横向渐变填充一条 1pt 细带，两端透明、中心最亮。
    private func drawTopRefraction(palette: ShelfPalette) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let inset: CGFloat = 18
        let band = NSRect(x: inset, y: 1, width: max(0, bounds.width - inset * 2), height: 1.1)
        guard band.width > 8 else { return }

        var highlight = palette.panelHighlight.cgColor
        var transparent = palette.panelHighlight.withAlphaComponent(0).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlight = palette.panelHighlight.cgColor
            transparent = palette.panelHighlight.withAlphaComponent(0).cgColor
        }

        context.saveGState()
        context.clip(to: band)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [transparent, highlight, highlight, transparent] as CFArray,
            locations: [0, 0.18, 0.82, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: band.minX, y: band.midY),
                end: CGPoint(x: band.maxX, y: band.midY),
                options: []
            )
        }
        // 中央再叠一道极细的柔光，让顶边看起来有 1px 的玻璃厚度。
        context.setFillColor(palette.panelHighlight.withAlphaComponent(0.35).cgColor)
        context.fill(
            CGRect(
                x: inset + band.width * 0.18,
                y: 2.1,
                width: band.width * 0.64,
                height: 0.6
            ))
        context.restoreGState()
    }

    private func drawRope(palette: ShelfPalette) {
        let y = ropeY
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 20, y: y))
        path.curve(
            to: NSPoint(x: bounds.width - 20, y: y),
            controlPoint1: NSPoint(x: bounds.width * 0.33, y: y + 3.2),
            controlPoint2: NSPoint(x: bounds.width * 0.67, y: y + 3.2)
        )

        // 极淡环境投影：绳下方一圈几乎看不见的暖灰，让它「悬」在面板上。
        let ambient = path.copy() as? NSBezierPath
        ambient?.lineWidth = 3.4
        palette.rope.withAlphaComponent(0.10).setStroke()
        ambient?.stroke()

        // 深一档的绳影层。
        let shadowPath = path.copy() as? NSBezierPath
        shadowPath?.lineWidth = 2.0
        palette.rope.withAlphaComponent(0.26).setStroke()
        shadowPath?.stroke()

        // 纤细温润的绳身。
        path.lineWidth = 1.05
        palette.rope.setStroke()
        path.stroke()

        // 上缘一道更亮的丝光，形成「双层细绳」的立体感。
        let sheen = path.copy() as? NSBezierPath
        sheen?.lineWidth = 0.45
        let sheenColor = palette.rope.blended(withFraction: 0.55, of: .white) ?? palette.rope
        sheenColor.withAlphaComponent(0.55).setStroke()
        sheen?.stroke()

        // 两端小绳结：细腻的同心圆结，不抢卡片。
        for x in [CGFloat(24), bounds.width - 24] {
            let knot = NSRect(x: x - 1.7, y: y - 1.7, width: 3.4, height: 3.4)
            palette.rope.withAlphaComponent(0.92).setFill()
            NSBezierPath(ovalIn: knot).fill()
            let glint = NSRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2)
            NSColor.white.withAlphaComponent(0.35).setFill()
            NSBezierPath(ovalIn: glint).fill()
        }
    }
}

// MARK: - 横向滚动区

/// 弱引用桥接 `CADisplayLink`，用于 `ShelfHorizontalScrollView` 的 120Hz 物理惯性驱动。
@MainActor
private final class ShelfScrollDisplayLinkProxy: NSObject {
    weak var owner: ShelfHorizontalScrollView?

    init(owner: ShelfHorizontalScrollView) {
        self.owner = owner
    }

    @available(macOS 14.0, *)
    @objc func onDisplayLink(_ link: CADisplayLink) {
        owner?.handleScrollDisplayLink(link)
    }
}

/// 横向卡片/胶囊滚动视图：统一接管触控板双指滑动、120Hz 物理惯性滑行与鼠标滚轮平滑阻尼滚动。
///
/// 设计要点：
/// 1. 不将横向事件回退给 `super.scrollWheel`，避免非激活 `NSPanel` 与纵向滚轮混用时撕裂 AppKit 手势状态机；
/// 2. 采用横向优先智能主轴解析：已锁横轴防斜滑抽搐，且绝不因起手微小斜偏锁死纵轴吞掉横滑，无 phase 平滑鼠标永不锁轴；
/// 3. 触控板离手后支持双保险惯性接力：系统原生 `momentumPhase` 正常时无缝透传，若缺失、提前 `.cancelled` 或高速断流，
///    自动由 120Hz 指数惯性物理引擎无缝接棒滑完剩余距离；
/// 4. 外接离散/高精度鼠标统一驱动 120Hz 柔顺追赶与动量滑行，空闲时彻底释放 `CADisplayLink` 与全部 Timer，保证 0 唤醒 0 CPU。
final class ShelfHorizontalScrollView: NSScrollView {

    private enum GestureAxis {
        case horizontal
        case vertical
    }

    private enum PhysicsMode {
        case idle
        /// 外接鼠标滚轮平滑目标追赶（丝滑插值 + 动量连滚）。
        case smoothTarget(targetX: CGFloat)
        /// 120Hz 指数阻尼惯性滑行（`pt/s`）。
        case momentum(velocityX: CGFloat)
    }

    /// 普通外接鼠标离散滚轮（非精确像素事件）的单行像素步长。
    static let discreteLineStep: CGFloat = 32

    /// 指数惯性阻尼系数（略低于原生高摩擦，带来丝绸般悠长自然的滑行手感）。
    private static let momentumDecayRate: CGFloat = 2.45
    /// 外接鼠标目标追赶刚度（兼顾首帧跟手与柔润收尾，无生硬急停感）。
    private static let smoothTargetStiffness: CGFloat = 9.2
    /// 惯性最大初速度上限（`pt/s`），避免猛甩飞过头。
    private static let maxMomentumVelocity: CGFloat = 5600
    /// 判定系统原生惯性在高速中被异常掐断/断流的速度阈值（`pt/s`）。
    private static let interruptedMomentumHandoffSpeed: CGFloat = 140
    /// 高速离手后过早收到 `.ended` 的时间窗（小于 140ms 绝不可能是自然减速停稳，必为系统过早截断）。
    private static let prematureMomentumEndWindow: CFTimeInterval = 0.14

    /// 成功滚动偏移变化后的轻量回调。
    var onDidScroll: (() -> Void)?
    /// 滚动/惯性活跃状态变化回调（true = 正在滑动或惯性滑行，应冻结卡片 hover 避免抢镜与重绘）。
    var onScrollActivityChanged: ((Bool) -> Void)?

    /// 当前是否正在由代码内部推进滚动偏移（供外部跳过重复的 boundsDidChange 回调）。
    private(set) var isApplyingInternalScroll = false

    /// 当前是否处于活跃滚动或惯性滑行期（含停稳前短暂冷静期）。
    private(set) var isActivelyScrolling = false {
        didSet {
            if oldValue != isActivelyScrolling {
                onScrollActivityChanged?(isActivelyScrolling)
            }
        }
    }

    /// 测试开关：允许在 `window == nil` 的无头单测中强制启用物理惯性引擎进行逐帧断言。
    var forcePhysicsInHeadlessForTesting = false

    /// 测试观测：当前 120Hz 物理滚动驱动是否处于活跃态。
    var isPhysicsAnimatingForTesting: Bool {
        if case .idle = physicsMode { return false }
        return true
    }

    private var lockedGestureAxis: GestureAxis?
    private var gestureAccumulatedX: CGFloat = 0
    private var gestureAccumulatedY: CGFloat = 0
    private var lastScrollerFlashTimestamp: CFTimeInterval = 0

    // 触控板离手速度追踪与系统惯性断流接力
    private var velocitySamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []
    private var systemMomentumSamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []
    private var pendingReleaseVelocity: CGFloat = 0
    private var lastReleaseTimestamp: CFTimeInterval = 0
    private var lastMomentumDirection: CGFloat = 0
    private var lastMomentumEndTimestamp: CFTimeInterval = 0
    private var fallbackMomentumTimer: Timer?
    private var momentumWatchdogTimer: Timer?
    private var preciseWheelCoastTimer: Timer?
    private var hoverResumeCooldownTimer: Timer?
    private var receivingSystemMomentum = false

    // 外接鼠标连滚加速与高精度无 phase 滚轮速度追踪
    private var lastWheelTimestamp: CFTimeInterval = 0
    private var lastWheelSign: CGFloat = 0
    private var consecutiveWheelCount: Int = 0
    private var preciseWheelSamples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)] = []

    // 120Hz 物理驱动状态
    private var physicsMode: PhysicsMode = .idle
    private var physicsDisplayLinkObj: AnyObject?
    private var physicsFallbackTimer: Timer?
    private var lastPhysicsTimestamp: CFTimeInterval = 0

    private var shouldRunAsyncPhysics: Bool {
        window != nil || forcePhysicsInHeadlessForTesting
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAllMomentumAndPhysics()
        }
    }

    isolated deinit {
        fallbackMomentumTimer?.invalidate()
        momentumWatchdogTimer?.invalidate()
        preciseWheelCoastTimer?.invalidate()
        hoverResumeCooldownTimer?.invalidate()
        physicsFallbackTimer?.invalidate()
        if #available(macOS 14.0, *), let link = physicsDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
    }

    /// 停止全部进行中的惯性与 120Hz 定时器（面板收起或重置内容时调用）。
    func stopAllMomentumAndPhysics() {
        fallbackMomentumTimer?.invalidate()
        fallbackMomentumTimer = nil
        momentumWatchdogTimer?.invalidate()
        momentumWatchdogTimer = nil
        preciseWheelCoastTimer?.invalidate()
        preciseWheelCoastTimer = nil
        hoverResumeCooldownTimer?.invalidate()
        hoverResumeCooldownTimer = nil
        receivingSystemMomentum = false
        pendingReleaseVelocity = 0
        lastReleaseTimestamp = 0
        velocitySamples.removeAll(keepingCapacity: true)
        systemMomentumSamples.removeAll(keepingCapacity: true)
        preciseWheelSamples.removeAll(keepingCapacity: true)
        lockedGestureAxis = nil
        gestureAccumulatedX = 0
        gestureAccumulatedY = 0
        stopPhysicsDriver()
        isActivelyScrolling = false
    }

    private func markScrollActivityPulse() {
        isActivelyScrolling = true
        hoverResumeCooldownTimer?.invalidate()
        let timer = Timer(timeInterval: 0.14, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverResumeCooldownTimer = nil
                // 仅当系统原生惯性、看门狗、兜底定时器和自研 120Hz 物理引擎全部静止时，才恢复卡片 hover。
                if !self.receivingSystemMomentum
                    && self.fallbackMomentumTimer == nil
                    && self.momentumWatchdogTimer == nil
                    && self.preciseWheelCoastTimer == nil
                    && !self.isPhysicsAnimatingForTesting
                {
                    self.isActivelyScrolling = false
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverResumeCooldownTimer = timer
    }

    override func scrollWheel(with event: NSEvent) {
        guard let documentView else { return }
        let maxX = max(0, documentView.frame.width - contentView.bounds.width)
        guard maxX > 0 else { return }

        let phase = event.phase
        let momentum = event.momentumPhase
        let isTrackpadGesture = !phase.isEmpty || !momentum.isEmpty

        // 1. 外接鼠标滚轮（含普通离散滚轮，以及不带 phase/momentumPhase 的高刷/罗技平滑鼠标）：
        //    统一进入 120Hz 平滑追赶 + 高精流惯性滑行，彻底消除生硬跳动与一滑就停感。
        if !isTrackpadGesture {
            let delta = resolvedHorizontalDelta(for: event)
            guard abs(delta) > 0.001 else { return }
            markScrollActivityPulse()
            handleMouseWheelOffset(-delta, precise: event.hasPreciseScrollingDeltas, maxX: maxX)
            return
        }

        // 2. 系统原生触控板惯性帧（momentumPhase）：
        //    收到有效惯性位移时实时透传并追踪速度；若在非激活面板/卡片区被系统提前 .cancelled 或突然断流，
        //    立即由 120Hz 物理惯性引擎无缝接棒滑完剩余惯性，彻底告别「一滑动就停止」！
        if !momentum.isEmpty {
            let delta = resolvedHorizontalDelta(for: event)
            let now = CACurrentMediaTime()
            if abs(delta) >= 0.4 {
                fallbackMomentumTimer?.invalidate()
                fallbackMomentumTimer = nil
                receivingSystemMomentum = true
                stopPhysicsDriver()
                markScrollActivityPulse()

                let offsetDelta = -delta
                recordSample(offsetDelta: offsetDelta, now: now, into: &systemMomentumSamples)
                let moved = applyScrollOffsetDelta(offsetDelta, revealScroller: true)
                if moved && shouldRunAsyncPhysics && !momentum.contains(.ended) && !momentum.contains(.cancelled) {
                    scheduleSystemMomentumWatchdog()
                }
            }

            if momentum.contains(.ended) || momentum.contains(.cancelled) {
                momentumWatchdogTimer?.invalidate()
                momentumWatchdogTimer = nil
                let wasCancelled = momentum.contains(.cancelled)
                let wasReceiving = receivingSystemMomentum
                receivingSystemMomentum = false

                let handoffVelocity = resolveInterruptedMomentumVelocity(
                    now: now,
                    wasCancelled: wasCancelled,
                    wasReceivingSystemFrames: wasReceiving,
                    maxX: maxX
                )
                velocitySamples.removeAll(keepingCapacity: true)
                systemMomentumSamples.removeAll(keepingCapacity: true)
                pendingReleaseVelocity = 0

                if shouldRunAsyncPhysics, let handoffVelocity {
                    fallbackMomentumTimer?.invalidate()
                    fallbackMomentumTimer = nil
                    markScrollActivityPulse()
                    startMomentumPhysics(initialVelocity: handoffVelocity)
                } else {
                    markScrollActivityPulse()
                }
            }
            return
        }

        // 3. 触控板手指直接接触阶段（phase）：
        //    注意：绝不在 .mayBegin（手指虚搭触控板边缘）时刹停上一段惯性；仅真正开始新一轮滚动 (.began) 或产生真实位移时才打断。
        if phase.contains(.began) {
            fallbackMomentumTimer?.invalidate()
            fallbackMomentumTimer = nil
            momentumWatchdogTimer?.invalidate()
            momentumWatchdogTimer = nil
            preciseWheelCoastTimer?.invalidate()
            preciseWheelCoastTimer = nil
            receivingSystemMomentum = false
            pendingReleaseVelocity = 0
            velocitySamples.removeAll(keepingCapacity: true)
            systemMomentumSamples.removeAll(keepingCapacity: true)
            stopPhysicsDriver()
        }

        let delta = resolvedHorizontalDelta(for: event)
        let now = CACurrentMediaTime()

        if abs(delta) > 0.001 {
            if isPhysicsAnimatingForTesting || fallbackMomentumTimer != nil || momentumWatchdogTimer != nil {
                fallbackMomentumTimer?.invalidate()
                fallbackMomentumTimer = nil
                momentumWatchdogTimer?.invalidate()
                momentumWatchdogTimer = nil
                stopPhysicsDriver()
            }
            markScrollActivityPulse()
            let offsetDelta = -delta
            recordSample(offsetDelta: offsetDelta, now: now, into: &velocitySamples)
            _ = applyScrollOffsetDelta(offsetDelta, revealScroller: true)
        }

        if phase.contains(.cancelled) {
            velocitySamples.removeAll(keepingCapacity: true)
            pendingReleaseVelocity = 0
            return
        }

        if phase.contains(.ended) {
            var releaseVelocity = computeVelocity(from: velocitySamples, now: now, maxIdleGap: 0.115)
            velocitySamples.removeAll(keepingCapacity: true)
            guard abs(releaseVelocity) >= 24 else {
                pendingReleaseVelocity = 0
                return
            }

            // 连续快速同向扫动平滑增益（轻松翻越几十张卡片），单次轻滑保持 1:1 精准手感。
            let direction: CGFloat = releaseVelocity >= 0 ? 1 : -1
            if direction == lastMomentumDirection, now - lastMomentumEndTimestamp < 0.35 {
                releaseVelocity = min(
                    max(releaseVelocity * 1.28, -Self.maxMomentumVelocity),
                    Self.maxMomentumVelocity
                )
            }
            lastMomentumDirection = direction
            lastMomentumEndTimestamp = now
            lastReleaseTimestamp = now
            pendingReleaseVelocity = releaseVelocity

            markScrollActivityPulse()
            // 若 16ms 内系统下发真实有效位移的 momentumPhase，则先由系统透传并配断流看门狗；
            // 若系统未下发则自动启动 120Hz 苹果同款指数惯性滑行！
            if window == nil && forcePhysicsInHeadlessForTesting {
                startMomentumPhysics(initialVelocity: releaseVelocity)
            } else if shouldRunAsyncPhysics {
                scheduleFallbackMomentum(velocity: releaseVelocity)
            }
        }
    }

    /// 供键盘翻页或测试直接驱动横向偏移（`offsetDelta > 0` 向右查看后续内容）。
    @discardableResult
    func scrollHorizontally(by offsetDelta: CGFloat, revealScroller: Bool = false) -> Bool {
        stopAllMomentumAndPhysics()
        return applyScrollOffsetDelta(offsetDelta, revealScroller: revealScroller)
    }

    /// 供单元测试确定性推进 120Hz 物理步长。
    func stepScrollPhysicsForTesting(dt: CGFloat) {
        advancePhysics(dt: dt)
    }

    /// 将触控板连续像素事件与外接鼠标离散滚轮事件统一解析为横向滚动增量（正值向左回滚，负值向右前进）。
    func resolvedHorizontalDelta(for event: NSEvent) -> CGFloat {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        // 1. 离散外接鼠标滚轮（hasPreciseScrollingDeltas == false）：单位为「行」，需乘以步长避免每格只动 1~3px。
        guard event.hasPreciseScrollingDeltas else {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            let primary = abs(dx) >= abs(dy) ? dx : dy
            return primary * Self.discreteLineStep
        }

        let phase = event.phase
        let momentum = event.momentumPhase

        // 2. 无 phase/momentumPhase 的高精度鼠标或第三方平滑驱动（如罗技 MX 横滚轮 / Mos）：
        //    绝不持久化锁轴（否则历史纵滑会永久锁死后续横滑！），每帧横向优先取主分量。
        if phase.isEmpty && momentum.isEmpty {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
            if abs(dx) >= abs(dy) * 0.45 && abs(dx) > 0.001 {
                return dx
            }
            return dy
        }

        // 3. 触控板 / Magic Mouse 精确手势流：横向优先锁轴，斜滑不抽搐，且绝不因起手微小斜偏锁死纵轴吞掉横向滑动！
        if phase.contains(.mayBegin) || phase.contains(.began) {
            lockedGestureAxis = nil
            gestureAccumulatedX = 0
            gestureAccumulatedY = 0
        }

        defer {
            if phase.contains(.cancelled)
                || momentum.contains(.ended)
                || momentum.contains(.cancelled)
            {
                lockedGestureAxis = nil
                gestureAccumulatedX = 0
                gestureAccumulatedY = 0
            }
        }

        if lockedGestureAxis == nil {
            gestureAccumulatedX += abs(dx)
            gestureAccumulatedY += abs(dy)
            if max(gestureAccumulatedX, gestureAccumulatedY) >= 4.0 {
                // 横向优先倾斜保护：只要横向分量达到纵向的 75% 即判定为横向滚动，避免斜滑起手误锁纵轴。
                lockedGestureAxis = (gestureAccumulatedX >= gestureAccumulatedY * 0.75) ? .horizontal : .vertical
            }
        } else if lockedGestureAxis == .vertical && abs(dx) > max(3.5, abs(dy) * 1.5) {
            // 若起手误锁了纵轴，但用户随后明确转向左右横滑，立刻切回横轴消费 dx，杜绝「滑不动/一滑就停」。
            lockedGestureAxis = .horizontal
        }

        switch lockedGestureAxis {
        case .horizontal:
            return dx
        case .vertical:
            return dy
        case nil:
            return (abs(dx) >= abs(dy) * 0.65 && abs(dx) > 0.001) ? dx : dy
        }
    }

    // MARK: - 120Hz 物理惯性与平滑滚动引擎

    private func handleMouseWheelOffset(_ rawOffsetDelta: CGFloat, precise: Bool, maxX: CGFloat) {
        // 无窗口单元测试（未开启物理测试模式）保持同步立即到位，保证确定性断言。
        if !shouldRunAsyncPhysics {
            _ = applyScrollOffsetDelta(rawOffsetDelta, revealScroller: true)
            return
        }

        let now = CACurrentMediaTime()
        let sign: CGFloat = rawOffsetDelta >= 0 ? 1 : -1
        if now - lastWheelTimestamp < 0.24, sign == lastWheelSign {
            consecutiveWheelCount = min(consecutiveWheelCount + 1, 8)
        } else {
            consecutiveWheelCount = 0
            preciseWheelSamples.removeAll(keepingCapacity: true)
        }
        lastWheelTimestamp = now
        lastWheelSign = sign

        // 连续快速同向滚轮平滑增益（最高 2.6x），轻松横跨几十张卡片；单格滚动保持精准步幅。
        let accel: CGFloat = precise ? 1.45 : (1.0 + CGFloat(consecutiveWheelCount) * 0.20)
        let scaledDelta = rawOffsetDelta * accel

        let baseX: CGFloat
        if case .smoothTarget(let existingTarget) = physicsMode {
            // 若反向滚动，以当前实际位置为基准立刻掉头，手感干脆不拖尾。
            let currentX = contentView.bounds.origin.x
            let existingDir = existingTarget - currentX
            if existingDir * scaledDelta < 0 {
                baseX = currentX
            } else {
                baseX = existingTarget
            }
        } else {
            baseX = contentView.bounds.origin.x
        }

        let nextTarget = min(max(0, baseX + scaledDelta), maxX)
        if abs(nextTarget - contentView.bounds.origin.x) < 0.25 {
            preciseWheelCoastTimer?.invalidate()
            preciseWheelCoastTimer = nil
            stopPhysicsDriver()
            return
        }

        physicsMode = .smoothTarget(targetX: nextTarget)
        if hasHorizontalScroller {
            flashOverlayScrollerIfIdle()
        }
        startPhysicsDriver()

        // 高精度无 phase 鼠标（如罗技横滚轮 / 平滑滚轮驱动）：追踪速度，停拨后丝滑续出自然惯性尾韵。
        if precise {
            recordSample(offsetDelta: scaledDelta, now: now, into: &preciseWheelSamples)
            schedulePreciseWheelCoastHandoff()
        }
    }

    private func schedulePreciseWheelCoastHandoff() {
        preciseWheelCoastTimer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: 0.036, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.preciseWheelCoastTimer = nil
                let now = CACurrentMediaTime()
                let velocity = self.computeVelocity(from: self.preciseWheelSamples, now: now, maxIdleGap: 0.09)
                self.preciseWheelSamples.removeAll(keepingCapacity: true)
                guard abs(velocity) >= 180 else { return }
                self.markScrollActivityPulse()
                self.startMomentumPhysics(initialVelocity: velocity * 0.85)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        preciseWheelCoastTimer = timer
    }

    private func recordSample(
        offsetDelta: CGFloat,
        now: CFTimeInterval,
        into buffer: inout [(timestamp: CFTimeInterval, offsetDelta: CGFloat)]
    ) {
        buffer.append((timestamp: now, offsetDelta: offsetDelta))
        let cutoff = now - 0.12
        if buffer.count > 18 {
            buffer.removeAll { $0.timestamp < cutoff }
        }
    }

    private func computeVelocity(
        from samples: [(timestamp: CFTimeInterval, offsetDelta: CGFloat)],
        now: CFTimeInterval,
        maxIdleGap: CFTimeInterval
    ) -> CGFloat {
        let cutoff = now - 0.12
        let recent = samples.filter { $0.timestamp >= cutoff }
        guard !recent.isEmpty else { return 0 }
        // 若离手前最后一次有效移动已停顿超过阈值，视为用户刻意刹停，不再触发惯性。
        if let last = recent.last, now - last.timestamp > maxIdleGap {
            return 0
        }
        let totalDelta = recent.reduce(CGFloat(0)) { $0 + $1.offsetDelta }
        let span: CFTimeInterval
        if recent.count >= 2, let first = recent.first, let last = recent.last {
            span = max(0.012, last.timestamp - first.timestamp)
        } else {
            span = 0.016
        }
        let avgVelocity = totalDelta / CGFloat(span)
        // 兼容离手最后一帧手指轻微减速导致的瞬时衰减：取窗口均速与近三帧尾速中更具代表性的方向速度。
        let tail = recent.suffix(3)
        let tailDelta = tail.reduce(CGFloat(0)) { $0 + $1.offsetDelta }
        let tailSpan: CFTimeInterval =
            tail.count >= 2
            ? max(0.010, (tail.last!.timestamp - tail.first!.timestamp))
            : 0.016
        let tailVelocity = tailDelta / CGFloat(tailSpan)
        let chosen: CGFloat = (avgVelocity * tailVelocity > 0 && abs(tailVelocity) > abs(avgVelocity))
            ? (avgVelocity * 0.45 + tailVelocity * 0.55)
            : avgVelocity
        return min(max(chosen, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
    }

    /// 判定系统 `momentumPhase` 是否在高速滑行中被异常取消或过早截断，并返回接力初速度。
    private func resolveInterruptedMomentumVelocity(
        now: CFTimeInterval,
        wasCancelled: Bool,
        wasReceivingSystemFrames: Bool,
        maxX: CGFloat
    ) -> CGFloat? {
        let currentX = contentView.bounds.origin.x
        let measuredSystemVel = computeVelocity(from: systemMomentumSamples, now: now, maxIdleGap: 0.09)
        let isPrematureEnd = lastReleaseTimestamp > 0 && (now - lastReleaseTimestamp) < Self.prematureMomentumEndWindow

        let candidate: CGFloat
        if abs(measuredSystemVel) >= Self.interruptedMomentumHandoffSpeed {
            candidate = measuredSystemVel
        } else if (wasCancelled || isPrematureEnd),
                  abs(pendingReleaseVelocity) >= Self.interruptedMomentumHandoffSpeed
        {
            // 系统只发了 0~1 帧便提前结束/取消：沿用离手速度接力（微幅衰减模拟已走过的首帧）。
            candidate = pendingReleaseVelocity * (wasReceivingSystemFrames ? 0.85 : 1.0)
        } else {
            return nil
        }

        // 已抵左右边界时自然停泊，不再多余续滑。
        if (currentX <= 0.5 && candidate < 0) || (currentX >= maxX - 0.5 && candidate > 0) {
            return nil
        }
        return candidate
    }

    /// 系统原生 `momentumPhase` 断流看门狗：若 32ms 内未再收到后续惯性帧而瞬时速度仍高，由 120Hz 引擎无缝接棒。
    private func scheduleSystemMomentumWatchdog() {
        momentumWatchdogTimer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: 0.032, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.momentumWatchdogTimer = nil
                guard self.receivingSystemMomentum, let documentView = self.documentView else { return }
                let maxX = max(0, documentView.frame.width - self.contentView.bounds.width)
                let now = CACurrentMediaTime()
                let handoff = self.resolveInterruptedMomentumVelocity(
                    now: now,
                    wasCancelled: true,
                    wasReceivingSystemFrames: true,
                    maxX: maxX
                )
                self.receivingSystemMomentum = false
                self.systemMomentumSamples.removeAll(keepingCapacity: true)
                self.pendingReleaseVelocity = 0
                if let handoff {
                    self.markScrollActivityPulse()
                    self.startMomentumPhysics(initialVelocity: handoff)
                } else {
                    self.markScrollActivityPulse()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        momentumWatchdogTimer = timer
    }

    private func scheduleFallbackMomentum(velocity: CGFloat) {
        fallbackMomentumTimer?.invalidate()
        let clamped = min(max(velocity, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
        let timer = Timer(timeInterval: 0.016, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fallbackMomentumTimer = nil
                guard !self.receivingSystemMomentum else { return }
                self.pendingReleaseVelocity = 0
                self.startMomentumPhysics(initialVelocity: clamped)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackMomentumTimer = timer
    }

    private func startMomentumPhysics(initialVelocity: CGFloat) {
        let clamped = min(max(initialVelocity, -Self.maxMomentumVelocity), Self.maxMomentumVelocity)
        guard abs(clamped) >= 24 else {
            stopPhysicsDriver()
            return
        }
        physicsMode = .momentum(velocityX: clamped)
        startPhysicsDriver()
    }

    private func startPhysicsDriver() {
        lastPhysicsTimestamp = CACurrentMediaTime()
        if window == nil {
            // 无窗口单测由 `stepScrollPhysicsForTesting(dt:)` 同步推进，不创建常驻定时器。
            return
        }

        if #available(macOS 14.0, *) {
            if physicsDisplayLinkObj == nil {
                let proxy = ShelfScrollDisplayLinkProxy(owner: self)
                let link = displayLink(
                    target: proxy,
                    selector: #selector(ShelfScrollDisplayLinkProxy.onDisplayLink(_:))
                )
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                physicsDisplayLinkObj = link
            }
            return
        }

        if physicsFallbackTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepPhysicsFrame(timestamp: CACurrentMediaTime())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            physicsFallbackTimer = timer
        }
    }

    private func stopPhysicsDriver() {
        physicsMode = .idle
        if #available(macOS 14.0, *), let link = physicsDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
        physicsDisplayLinkObj = nil
        physicsFallbackTimer?.invalidate()
        physicsFallbackTimer = nil
        if isActivelyScrolling
            && !receivingSystemMomentum
            && fallbackMomentumTimer == nil
            && momentumWatchdogTimer == nil
            && preciseWheelCoastTimer == nil
        {
            markScrollActivityPulse()
        }
    }

    @available(macOS 14.0, *)
    fileprivate func handleScrollDisplayLink(_ link: CADisplayLink) {
        stepPhysicsFrame(timestamp: link.timestamp)
    }

    private func stepPhysicsFrame(timestamp: CFTimeInterval) {
        if case .idle = physicsMode {
            stopPhysicsDriver()
            return
        }
        let rawDt: CGFloat
        if lastPhysicsTimestamp > 0, timestamp > lastPhysicsTimestamp {
            rawDt = CGFloat(timestamp - lastPhysicsTimestamp)
        } else {
            rawDt = 1.0 / 120.0
        }
        lastPhysicsTimestamp = timestamp
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 30.0)
        advancePhysics(dt: dt)
    }

    private func advancePhysics(dt: CGFloat) {
        guard let documentView else {
            stopPhysicsDriver()
            return
        }
        let maxX = max(0, documentView.frame.width - contentView.bounds.width)
        guard maxX > 0 else {
            stopPhysicsDriver()
            return
        }

        switch physicsMode {
        case .idle:
            stopPhysicsDriver()

        case .smoothTarget(let targetX):
            let clampedTarget = min(max(0, targetX), maxX)
            let currentX = contentView.bounds.origin.x
            let remaining = clampedTarget - currentX
            if abs(remaining) <= 0.35 {
                _ = applyScrollToAbsoluteX(clampedTarget, maxX: maxX, revealScroller: false)
                stopPhysicsDriver()
                return
            }
            let factor = 1 - exp(-Self.smoothTargetStiffness * dt)
            let nextX = currentX + remaining * factor
            _ = applyScrollToAbsoluteX(nextX, maxX: maxX, revealScroller: false)

        case .momentum(let velocityX):
            let decay = exp(-Self.momentumDecayRate * dt)
            // 指数衰减速度的精确积分位移，比离散欧拉法在任意帧率（60/120Hz）下都保持恒定滑行距离。
            let deltaX = velocityX * (1 - decay) / Self.momentumDecayRate
            let nextVelocity = velocityX * decay

            let currentX = contentView.bounds.origin.x
            let unclampedNextX = currentX + deltaX
            let clampedNextX = min(max(0, unclampedNextX), maxX)
            let hitBoundary = (clampedNextX <= 0.001 && velocityX < 0)
                || (clampedNextX >= maxX - 0.001 && velocityX > 0)

            _ = applyScrollToAbsoluteX(clampedNextX, maxX: maxX, revealScroller: false)

            if hitBoundary || abs(nextVelocity) < 14 {
                stopPhysicsDriver()
            } else {
                physicsMode = .momentum(velocityX: nextVelocity)
            }
        }
    }

    @discardableResult
    private func applyScrollOffsetDelta(_ offsetDelta: CGFloat, revealScroller: Bool) -> Bool {
        guard let documentView else { return false }
        let maxX = max(0, documentView.frame.width - contentView.bounds.width)
        guard maxX > 0 else { return false }
        let targetX = min(max(0, contentView.bounds.origin.x + offsetDelta), maxX)
        return applyScrollToAbsoluteX(targetX, maxX: maxX, revealScroller: revealScroller)
    }

    @discardableResult
    private func applyScrollToAbsoluteX(_ targetX: CGFloat, maxX: CGFloat, revealScroller: Bool) -> Bool {
        let clip = contentView
        let clamped = min(max(0, targetX), maxX)
        guard abs(clamped - clip.bounds.origin.x) > 0.001 else { return false }

        isApplyingInternalScroll = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.setBoundsOrigin(NSPoint(x: clamped, y: 0))
        reflectScrolledClipView(clip)
        CATransaction.commit()
        isApplyingInternalScroll = false

        if revealScroller && hasHorizontalScroller {
            flashOverlayScrollerIfIdle()
        }
        onDidScroll?()
        return true
    }

    /// 仅在静止超过 1.2 秒后的新一次滚动起手时轻闪一次 overlay 滚动条，避免 120Hz 滚动帧内反复重排抢帧。
    private func flashOverlayScrollerIfIdle() {
        let now = CACurrentMediaTime()
        guard now - lastScrollerFlashTimestamp >= 1.2 else { return }
        lastScrollerFlashTimestamp = now
        flashScrollers()
    }
}

// MARK: - 卡片容器

/// 横向虚拟化卡片容器：支持按需懒建卡片视图，仅在内存与视图树中保留可见视口及左右缓冲区的少量卡片（<= 10 张），
/// 彻底消除百卡滚动全量重绘与数百张离屏 NSView/CALayer 内存驻留。
final class ShelfCardsContainerView: NSView {

    /// 预建卡片列表（仅测试直接注入 `setCards(_:)` 时使用；生产数据驱动路径保持为空以实现 O(可见数) 内存）。
    private(set) var cardViews: [ShelfCardView] = []
    private(set) var mountedIndexRange: Range<Int> = 0..<0

    // 生产数据驱动虚拟化数据源与按需挂载表
    private var virtualItems: [ShelfClipboardItem] = []
    private var virtualTheme: TopDockShelfTheme = .liquidGlass
    private weak var virtualController: TopDockShelfController?
    private var virtualRotationProvider: ((Int) -> CGFloat)?
    private var mountedVirtualCards: [Int: ShelfCardView] = [:]

    /// 当前数据总数（兼容预建模式与按需虚拟化模式）。
    var totalCardCount: Int {
        cardViews.isEmpty ? virtualItems.count : cardViews.count
    }

    /// 测试/诊断观测：当前内存与视图树中实际存活的卡片视图数量。
    var liveCardViewCountForTesting: Int {
        cardViews.isEmpty ? mountedVirtualCards.count : cardViews.count
    }

    var topInset: CGFloat = 6 {
        didSet {
            guard oldValue != topInset else { return }
            for index in mountedIndexRange {
                mountedCard(at: index)?.frame = frameForCard(at: index)
            }
        }
    }
    var sideInset: CGFloat = 14
    var spacing: CGFloat = 10

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 生产入口：仅保存轻量数据数组，按需在 `syncVisibleCards` 中懒建可见缓冲区卡片，滑出即销毁释放。
    func setItems(
        _ items: [ShelfClipboardItem],
        theme: TopDockShelfTheme,
        controller: TopDockShelfController?,
        rotationProvider: @escaping (Int) -> CGFloat
    ) {
        unmountAllMountedCards()
        cardViews.removeAll(keepingCapacity: false)
        virtualItems = items
        virtualTheme = theme
        virtualController = controller
        virtualRotationProvider = rotationProvider
        mountedIndexRange = 0..<0
        needsLayout = true
    }

    /// 测试兼容入口：直接注入预建卡片数组并沿用相同视口虚拟化挂载逻辑。
    func setCards(_ cards: [ShelfCardView]) {
        unmountAllMountedCards()
        virtualItems.removeAll(keepingCapacity: false)
        virtualRotationProvider = nil
        virtualController = nil
        mountedIndexRange = 0..<0
        cardViews = cards
        needsLayout = true
    }

    /// 彻底卸载全部已挂载卡片并释放离屏纹理与视图引用。
    func releaseAllMountedCards() {
        unmountAllMountedCards()
        mountedIndexRange = 0..<0
    }

    private func unmountAllMountedCards() {
        activeHoveredCard = nil
        if !mountedVirtualCards.isEmpty {
            for card in mountedVirtualCards.values {
                card.layer?.transform = CATransform3DIdentity
                card.layer?.opacity = 1
                card.removeFromSuperview()
                card.releaseCachedSurface()
            }
            mountedVirtualCards.removeAll(keepingCapacity: false)
        }
        for index in mountedIndexRange where index < cardViews.count {
            let card = cardViews[index]
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
            card.removeFromSuperview()
            card.releaseCachedSurface()
        }
    }

    private func mountedCard(at index: Int) -> ShelfCardView? {
        if !cardViews.isEmpty {
            return index < cardViews.count ? cardViews[index] : nil
        }
        return mountedVirtualCards[index]
    }

    private func ensureCard(at index: Int) -> ShelfCardView? {
        if !cardViews.isEmpty {
            return index < cardViews.count ? cardViews[index] : nil
        }
        if let existing = mountedVirtualCards[index] {
            return existing
        }
        guard index >= 0 && index < virtualItems.count else { return nil }
        let card = ShelfCardView(
            item: virtualItems[index],
            theme: virtualTheme,
            rotationDegrees: virtualRotationProvider?(index) ?? 0,
            controller: virtualController
        )
        mountedVirtualCards[index] = card
        return card
    }

    private weak var activeHoveredCard: ShelfCardView?

    /// 滚动或惯性滑行期间冻结卡片悬停高亮，防止指针下方呼啸而过的卡片反复触发 hover 动画抢帧与刹停错觉。
    var isHoverSuspendedForScrolling = false {
        didSet {
            if isHoverSuspendedForScrolling {
                clearActiveHoverIfNeeded()
            }
        }
    }

    /// 互斥悬停协调：仅在已挂载的可见卡片中重置旧悬停态，保证 O(1) 级别开销。
    func setActiveHoveredCard(_ active: ShelfCardView?) {
        guard !isHoverSuspendedForScrolling else {
            clearActiveHoverIfNeeded()
            return
        }
        if let previous = activeHoveredCard, previous !== active {
            previous.resetHoverState()
        }
        activeHoveredCard = active
        for index in mountedIndexRange {
            guard let card = mountedCard(at: index), card !== active else { continue }
            card.resetHoverState()
        }
    }

    /// 滚动过程中 O(1) 瞬时清除当前悬停高亮（跳过 60Hz 过渡光栅化，避免滚动起手期与 120Hz 动画抢帧）。
    func clearActiveHoverIfNeeded() {
        guard let active = activeHoveredCard else { return }
        activeHoveredCard = nil
        active.resetHoverState(animated: false)
    }

    /// 清空全部已挂载卡片悬停态（鼠标离开面板或面板收起时调用）。
    func clearAllHoverStates() {
        activeHoveredCard = nil
        for index in mountedIndexRange {
            mountedCard(at: index)?.resetHoverState()
        }
    }

    /// 刷新已挂载卡片外观缓存（深浅色切换时调用）。
    func invalidateAllCardVisuals() {
        if !cardViews.isEmpty {
            for card in cardViews {
                card.invalidateCardVisual()
            }
        } else {
            for card in mountedVirtualCards.values {
                card.invalidateCardVisual()
            }
        }
    }

    /// 展开/收起期间对当前可见卡片施加纯 GPU 中心向外微涟漪编排（零 CPU 重绘，落定后自动复原）。
    func applyRevealChoreography(progress: CGFloat, isExpanding: Bool, viewportCenterX: CGFloat) {
        let clampedProgress = max(0, min(1, progress))
        let stride = ShelfCardView.viewSize.width + spacing

        for index in mountedIndexRange {
            guard let card = mountedCard(at: index), let cardLayer = card.layer else { continue }

            // 按与物理刘海中轴的距离做对称微错峰（中心卡先行，向外每格仅错开 0.042 进度，总延迟 < 70ms）。
            let distanceInCards = abs(card.frame.midX - viewportCenterX) / max(1, stride)
            let stagger = min(0.18, distanceInCards * 0.042)

            let localT: CGFloat
            if isExpanding {
                let span = max(0.18, 1.0 - stagger)
                localT = max(0, min(1, (clampedProgress - stagger) / span))
            } else {
                // 收起时外侧卡片略微先向内收束，再由中心归入刘海，形成自然的回吸聚合感。
                let reverseDelay = min(0.10, max(0, 0.10 - distanceInCards * 0.025))
                let span = max(0.20, 1.0 - reverseDelay)
                localT = max(0, min(1, (clampedProgress - reverseDelay) / span))
            }

            // 苹果原生级三次缓出曲线：起手柔和、落定丝绸般停泊，绝无生硬跳变。
            let inv = 1 - localT
            let eased = 1 - inv * inv * inv
            let scale: CGFloat = isExpanding
                ? (0.955 + 0.045 * eased)
                : (0.968 + 0.032 * eased)
            let translateY: CGFloat = isExpanding
                ? (-12.0 * (1 - eased))
                : (-9.0 * (1 - eased))

            // 围绕卡片自身几何中心缩放（保留 AppKit 默认 anchorPoint=(0,0) 不影响 frame 命中与布局）。
            let cx = card.bounds.midX
            let cy = card.bounds.midY
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, cx * (1 - scale), cy * (1 - scale) + translateY, 0)
            transform = CATransform3DScale(transform, scale, scale, 1)

            cardLayer.transform = transform
            cardLayer.opacity = Float(eased)
        }
    }

    /// 动画落定或中断复位时彻底清零全部卡片的 GPU 临时变换，确保滚动、悬停与拖拽零残留。
    func resetRevealChoreography() {
        for index in mountedIndexRange {
            guard let card = mountedCard(at: index) else { continue }
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
        }
    }

    func requiredWidth() -> CGFloat {
        let total = totalCardCount
        guard total > 0 else { return 0 }
        let count = CGFloat(total)
        return sideInset * 2 + count * ShelfCardView.viewSize.width + (count - 1) * spacing
    }

    func frameForCard(at index: Int) -> NSRect {
        let stride = ShelfCardView.viewSize.width + spacing
        return NSRect(
            x: sideInset + CGFloat(index) * stride,
            y: topInset,
            width: ShelfCardView.viewSize.width,
            height: ShelfCardView.viewSize.height
        )
    }

    /// 按当前可见区域做 O(可见数) 虚拟化挂载与卸载，并对缓冲卡片预热受控后台缩略图解码（左右各 1 张缓冲严控常驻位图数）。
    func syncVisibleCards(for visibleRect: NSRect, bufferCount: Int = 1) {
        let total = totalCardCount
        guard total > 0 else {
            unmountAllMountedCards()
            mountedIndexRange = 0..<0
            return
        }

        let targetRange: Range<Int>
        if visibleRect.width <= 1 {
            targetRange = 0..<min(total, 8)
        } else {
            let stride = ShelfCardView.viewSize.width + spacing
            let minX = max(0, visibleRect.minX - sideInset)
            let maxX = max(0, visibleRect.maxX - sideInset)
            let rawStart = Int(floor(minX / stride)) - bufferCount
            let rawEnd = Int(ceil(maxX / stride)) + bufferCount
            let lower = max(0, min(total, rawStart))
            let upper = max(lower, min(total, rawEnd))
            targetRange = lower..<upper
        }

        if targetRange == mountedIndexRange && (!cardViews.isEmpty || mountedVirtualCards.count == targetRange.count) {
            return
        }

        // 卸载滑出视口缓冲区的卡片并回收离屏纹理（数据驱动模式下直接释放整张卡片视图），保持内存恒定在 ~9 张卡片。
        for index in mountedIndexRange where !targetRange.contains(index) && index < total {
            guard let card = mountedCard(at: index) else { continue }
            if activeHoveredCard === card {
                activeHoveredCard = nil
            }
            card.layer?.transform = CATransform3DIdentity
            card.layer?.opacity = 1
            card.removeFromSuperview()
            card.releaseCachedSurface()
            if cardViews.isEmpty {
                mountedVirtualCards.removeValue(forKey: index)
            }
        }

        // 挂载新进入视口缓冲区的卡片（数据驱动模式下按需懒建），并提前派发后台缩略图解码。
        for index in targetRange {
            guard let card = ensureCard(at: index) else { continue }
            let expectedFrame = frameForCard(at: index)
            if card.frame != expectedFrame {
                card.frame = expectedFrame
            }
            if card.superview !== self {
                addSubview(card)
            }
            card.preloadThumbnailIfNeeded()
        }

        mountedIndexRange = targetRange
    }

    override func layout() {
        super.layout()
        let vis = visibleRect.width > 1 ? visibleRect : NSRect(x: 0, y: 0, width: 820, height: bounds.height)
        syncVisibleCards(for: vis)
        for index in mountedIndexRange {
            guard let card = mountedCard(at: index) else { continue }
            let expectedFrame = frameForCard(at: index)
            if card.frame != expectedFrame {
                card.frame = expectedFrame
            }
        }
    }
}

// MARK: - 复制成功胶囊

/// 操作成功瞬间浮在卡片中央的「✓ 已输入 / ✓ 已复制」半透明胶囊。
final class ShelfCopiedBadgeView: NSView {

    private let text: String
    private static let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

    init(frame frameRect: NSRect, text: String = "已复制") {
        self.text = text
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }

    func preferredSize() -> NSSize {
        let textWidth = (text as NSString).size(withAttributes: [.font: Self.font]).width
        return NSSize(width: ceil(textWidth) + 34, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        let fill =
            dark
            ? NSColor(white: 1, alpha: 0.16)
            : NSColor(white: 0.06, alpha: 0.74)
        fill.setFill()
        path.fill()
        (dark ? NSColor(white: 1, alpha: 0.22) : NSColor(white: 1, alpha: 0.16)).setStroke()
        path.lineWidth = 0.8
        path.stroke()

        let ink = NSColor.white
        let iconSize: CGFloat = 10
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.font,
            .foregroundColor: ink,
        ]
        let textSize = (text as NSString).size(withAttributes: textAttributes)
        let contentWidth = iconSize + 4 + textSize.width
        let originX = (bounds.width - contentWidth) / 2

        // 手绘 ✓：翻转坐标系下比 SF Symbol 更可控，线条比例也更精致。
        let iconY = (bounds.height - iconSize) / 2
        let check = NSBezierPath()
        check.move(to: NSPoint(x: originX + 0.8, y: iconY + 5.4))
        check.line(to: NSPoint(x: originX + 3.7, y: iconY + 8.2))
        check.line(to: NSPoint(x: originX + 9.2, y: iconY + 2.6))
        check.lineWidth = 1.7
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        ink.setStroke()
        check.stroke()

        (text as NSString).draw(
            at: NSPoint(
                x: originX + iconSize + 4,
                y: (bounds.height - textSize.height) / 2
            ),
            withAttributes: textAttributes
        )
    }
}

// MARK: - 卡片

/// 暂存坞里的一张资产卡片：自绘 + 单击复制 + 拖出 + 右键菜单。
final class ShelfCardView: NSView, NSDraggingSource {

    /// 卡片视图外框（精炼黄金比例，单屏舒展展示 5 张完整卡片，并保留旋转/衣夹/投影余量）。
    static let viewSize = NSSize(width: 158, height: 170)

    /// 卡片底色矩形（视图坐标系，翻转后从顶部算）。
    static let cardRect = NSRect(x: 5, y: 12, width: 148, height: 148)

    let item: ShelfClipboardItem
    let theme: TopDockShelfTheme
    let rotationDegrees: CGFloat
    private weak var controller: TopDockShelfController?

    private var tracking: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false

    private enum QuickActionHover {
        case favorite
        case pin
    }
    private var hoveredQuickAction: QuickActionHover? {
        didSet {
            if oldValue != hoveredQuickAction {
                invalidateQuickActionOverlay()
            }
        }
    }

    /// 悬停进度 0...1：纯 GPU 驱动「回正 + 抬升 + 高光圈 + 快捷胶囊淡入」，0 次整卡 CPU 重光栅。
    private var hoverProgress: CGFloat = 0 {
        didSet {
            guard oldValue != hoverProgress else { return }
            applyHoverAndPressGPUTransform()
        }
    }

    /// 按压脉冲 0...1：纯 GPU 微缩放反馈，0 次整卡 CPU 重光栅。
    private var pressProgress: CGFloat = 0 {
        didSet {
            guard oldValue != pressProgress else { return }
            applyHoverAndPressGPUTransform()
        }
    }

    /// 独立静态卡片底图图层（与外层 `card.layer` 的展开涟漪变换彻底隔离）。
    private let visualContentLayer = CALayer()
    /// 悬停高光连续圆角描边图层（GPU 直接调节透明度，零 CPU 重绘）。
    private let hoverRingLayer = CAShapeLayer()
    /// 右上角收藏/置顶磨砂微胶囊独立轻量图层（仅 64×38pt，悬停期间零整卡重绘）。
    private let quickActionOverlayLayer = CALayer()

    /// 图层纹理脏标记：滚动平移与悬停动画时均保持 false，直接复用 GPU 缓存位图，0 次 CPU 重绘。
    private var needsCardRender = true
    private var needsQuickActionRender = true
    private var lastRenderedScale: CGFloat = 0
    private var lastRenderedAppearanceName: NSAppearance.Name?
    private var didRequestAsyncThumbnail = false
    /// 单元测试与诊断观测：静态卡片 CPU 光栅化累计次数。
    private(set) var cardRasterizeCountForTesting = 0

    private lazy var hoverDriver = ShelfTransitionDriver(
        duration: 0.16,
        curve: ShelfMotion.snappy
    ) { [weak self] progress in
        self?.hoverProgress = progress
    }

    private lazy var pressDriver = ShelfTransitionDriver(
        duration: 0.09,
        curve: ShelfMotion.snappy
    ) { [weak self] progress in
        self?.pressProgress = progress
    }

    private var copiedBadge: ShelfCopiedBadgeView?
    private nonisolated(unsafe) var badgeDismissTimer: Timer?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    deinit {
        badgeDismissTimer?.invalidate()
    }

    init(
        item: ShelfClipboardItem,
        theme: TopDockShelfTheme,
        rotationDegrees: CGFloat,
        controller: TopDockShelfController?
    ) {
        self.item = item
        self.theme = theme
        self.rotationDegrees = rotationDegrees
        self.controller = controller
        super.init(frame: NSRect(origin: .zero, size: Self.viewSize))

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        configureLayeredRenderingHierarchy()

        toolTip = item.displayTitle
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.displayTitle)
        setAccessibilityHelp("单击直接输入到当前输入框（按住 ⌥ 单击仅复制），拖动可拖出到其他应用")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 标记卡片静态底图失效，下个显示周期重建单张 GPU 位图。
    func invalidateCardVisual() {
        needsCardRender = true
        needsQuickActionRender = true
        needsDisplay = true
    }

    /// 仅标记右上角快捷胶囊微图层失效（避免悬停在收藏/置顶小按钮上时重画整张卡片）。
    private func invalidateQuickActionOverlay() {
        needsQuickActionRender = true
        if hoverProgress > 0.06 {
            updateQuickActionOverlayIfNeeded()
        }
    }

    /// 卡片滑出视口缓冲区时释放离屏纹理内存并取消在途缩略图解码，下次滑入自动按需重建。
    func releaseCachedSurface() {
        visualContentLayer.contents = nil
        quickActionOverlayLayer.contents = nil
        layer?.contents = nil
        needsCardRender = true
        needsQuickActionRender = true
        if didRequestAsyncThumbnail {
            didRequestAsyncThumbnail = false
            controller?.cancelThumbnailRequest(for: item.id)
        }
    }

    /// 组装静态底图 + GPU 悬停高光环 + 右上角微胶囊三层轻量结构。
    private func configureLayeredRenderingHierarchy() {
        guard let hostLayer = layer else { return }
        hostLayer.masksToBounds = false

        visualContentLayer.frame = bounds
        visualContentLayer.isGeometryFlipped = true
        visualContentLayer.masksToBounds = false
        hostLayer.addSublayer(visualContentLayer)

        let insetRect = Self.cardRect.insetBy(dx: 0.6, dy: 0.6)
        hoverRingLayer.frame = bounds
        hoverRingLayer.isGeometryFlipped = true
        hoverRingLayer.fillColor = nil
        hoverRingLayer.path = CaptureFrameStyle.continuousRoundedRect(insetRect, radius: 11.4)
        hoverRingLayer.lineWidth = theme == .clothesline ? 1.0 : 1.25
        hoverRingLayer.opacity = 0
        visualContentLayer.addSublayer(hoverRingLayer)

        quickActionOverlayLayer.frame = Self.quickActionOverlayFrame
        quickActionOverlayLayer.isGeometryFlipped = true
        quickActionOverlayLayer.opacity = 0
        visualContentLayer.addSublayer(quickActionOverlayLayer)

        applyHoverAndPressGPUTransform()
    }

    /// 右上角快捷胶囊独立图层区域（含微投影安全外边距，仅 64×38pt）。
    private static var quickActionOverlayFrame: NSRect {
        actionPillRect.insetBy(dx: -9, dy: -8)
    }

    /// 纯 GPU 更新悬停抬升、晾衣绳回正、按压微缩、高光描边与快捷胶囊透明度（0 次整卡 CPU 光栅化）。
    private func applyHoverAndPressGPUTransform() {
        let rect = Self.cardRect
        let lift = (theme == .clothesline ? 3.0 : 2.0) * hoverProgress
        let rotation = rotationDegrees * (1 - hoverProgress)
        let scale = 1 - 0.028 * pressProgress

        let cx = rect.midX
        let cy = rect.midY
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, cx, cy - lift, 0)
        if abs(rotation) > 0.0001 {
            transform = CATransform3DRotate(transform, rotation * .pi / 180, 0, 0, 1)
        }
        if scale < 0.9999 {
            transform = CATransform3DScale(transform, scale, scale, 1)
        }
        transform = CATransform3DTranslate(transform, -cx, -cy, 0)

        let ringOpacity: Float
        if hoverProgress > 0.02 {
            let ringAlpha = theme == .clothesline
                ? (0.08 + 0.16 * hoverProgress)
                : (0.12 + 0.36 * hoverProgress)
            ringOpacity = Float(ringAlpha)
        } else {
            ringOpacity = 0
        }

        let quickAlpha: Float = hoverProgress > 0.06 ? Float(min(1, hoverProgress)) : 0
        if quickAlpha > 0 && (needsQuickActionRender || quickActionOverlayLayer.contents == nil) {
            updateQuickActionOverlayIfNeeded()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visualContentLayer.transform = transform
        hoverRingLayer.opacity = ringOpacity
        quickActionOverlayLayer.opacity = quickAlpha
        CATransaction.commit()
    }

    /// 仅绘制右上角 64×38pt 磨砂微胶囊（替代原先悬停每帧重画 430KB 整卡位图）。
    private func updateQuickActionOverlayIfNeeded() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let overlayRect = Self.quickActionOverlayFrame
        let width = max(1, Int(ceil(overlayRect.width * scale)))
        let height = max(1, Int(ceil(overlayRect.height * scale)))
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ShelfRenderCache.deviceRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -overlayRect.minX, y: -overlayRect.minY)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            drawHoverQuickActionPill(palette: currentPalette())
            NSGraphicsContext.restoreGraphicsState()
        }
        if let cgImage = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            quickActionOverlayLayer.contentsScale = scale
            quickActionOverlayLayer.contents = cgImage
            CATransaction.commit()
            needsQuickActionRender = false
        }
    }

    /// 预加载图片缩略图（仅在受控后台队列解码，不阻塞滚动帧率；失败时复位状态允许下次重试）。
    func preloadThumbnailIfNeeded() {
        guard item.kind == .image,
              let controller,
              controller.cachedThumbnail(for: item) == nil,
              !didRequestAsyncThumbnail
        else { return }
        didRequestAsyncThumbnail = true
        controller.requestThumbnailAsync(for: item) { [weak self] loaded in
            guard let self else { return }
            if loaded {
                self.invalidateCardVisual()
            } else {
                self.didRequestAsyncThumbnail = false
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateCardVisual()
    }

    // MARK: 绘制（CALayer 纹理缓存）

    override func updateLayer() {
        guard layer != nil else { return }
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let appearanceName = effectiveAppearance.name
        if !needsCardRender,
           visualContentLayer.contents != nil,
           abs(lastRenderedScale - scale) < 0.01,
           lastRenderedAppearanceName == appearanceName
        {
            return
        }
        guard let image = rasterizeCardImage(scale: scale) else { return }
        needsCardRender = false
        lastRenderedScale = scale
        lastRenderedAppearanceName = appearanceName
        cardRasterizeCountForTesting += 1

        let palette = currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visualContentLayer.frame = bounds
        visualContentLayer.contentsScale = scale
        visualContentLayer.contents = image
        hoverRingLayer.frame = bounds
        hoverRingLayer.strokeColor = palette.accent.cgColor
        hoverRingLayer.lineWidth = theme == .clothesline ? 1.0 : 1.25
        quickActionOverlayLayer.frame = Self.quickActionOverlayFrame
        CATransaction.commit()

        if hoverProgress > 0.06 {
            updateQuickActionOverlayIfNeeded()
        }
        applyHoverAndPressGPUTransform()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        renderStaticCard(in: context)
    }

    private func rasterizeCardImage(scale: CGFloat) -> CGImage? {
        let width = max(1, Int(ceil(bounds.width * scale)))
        let height = max(1, Int(ceil(bounds.height * scale)))
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ShelfRenderCache.deviceRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // 翻转坐标系使 CoreGraphics 与 AppKit 现有自绘逻辑完全一致。
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            renderStaticCard(in: ctx)
            NSGraphicsContext.restoreGraphicsState()
        }
        return ctx.makeImage()
    }

    /// 仅渲染静态卡片主体（抬升、旋转、按压缩放与悬停高光环均交由 GPU CALayer 实时合成）。
    private func renderStaticCard(in context: CGContext) {
        drawCard(in: Self.cardRect)
    }

    private func currentPalette() -> ShelfPalette {
        ShelfPalette.resolve(
            theme: theme,
            isDark: AnShotTheme.isDark(for: effectiveAppearance)
        )
    }

    private func drawCard(in rect: NSRect) {
        let palette = currentPalette()
        let cornerRadius: CGFloat = 12
        let cgPath = CaptureFrameStyle.continuousRoundedRect(rect, radius: cornerRadius)

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 静态底影与主体底色（只随内容/外观变化绘制一次，不再于悬停 60Hz 动画期反复模糊重绘）
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2.0),
            blur: 8.0,
            color: palette.cardShadow.cgColor
        )
        ctx.setFillColor(cardFillColor(palette).cgColor)
        ctx.addPath(cgPath)
        ctx.fillPath()
        ctx.restoreGState()

        // 裁剪内容到 G2 连续曲率圆角内
        ctx.saveGState()
        ctx.addPath(cgPath)
        ctx.clip()
        drawContent(in: rect, palette: palette)
        ctx.restoreGState()

        // 纤细连续曲率描边
        ctx.saveGState()
        ctx.setStrokeColor(palette.cardBorder.cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(cgPath)
        ctx.strokePath()
        ctx.restoreGState()

        drawStaticQuickActionBadges(in: rect, palette: palette)

        if theme == .clothesline {
            drawClothespin(in: rect, palette: palette)
        }
    }

    private func cardFillColor(_ palette: ShelfPalette) -> NSColor {
        item.kind == .note ? palette.noteFill : palette.cardFill
    }

    private func drawContent(in rect: NSRect, palette: ShelfPalette) {
        switch item.kind {
        case .image:
            drawImageContent(in: rect, palette: palette)
        case .link:
            drawLinkContent(in: rect, palette: palette)
        case .color:
            drawColorContent(in: rect, palette: palette)
        case .file:
            drawFileContent(in: rect, palette: palette)
        case .text:
            drawTextContent(in: rect, palette: palette)
        case .note:
            drawNoteContent(in: rect, palette: palette)
        }
        drawFooter(in: rect, palette: palette)
    }

    // MARK: 各类型内容

    private func drawImageContent(in rect: NSRect, palette: ShelfPalette) {
        // 满幅精致画框：仅 6pt 呼吸边距，去掉旧版臃肿粗白边，让截图内容成为绝对主角。
        let imageRect = NSRect(
            x: rect.minX + 6,
            y: rect.minY + 6,
            width: rect.width - 12,
            height: rect.height - 46
        )
        let clipPath = NSBezierPath(roundedRect: imageRect, xRadius: 8, yRadius: 8)
        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()
        // 真窗口实时滚动时绝不在主线程同步解码磁盘 PNG：命中缓存立刻绘制，未命中则先画占位并后台异步解码后平滑刷新。
        let thumbnailImage: NSImage?
        if window != nil {
            if let cached = controller?.cachedThumbnail(for: item) {
                thumbnailImage = cached
            } else {
                thumbnailImage = nil
                preloadThumbnailIfNeeded()
            }
        } else {
            thumbnailImage = controller?.thumbnail(for: item)
        }

        if let image = thumbnailImage {
            drawAspectFill(image, in: imageRect)
        } else {
            palette.tertiaryInk.withAlphaComponent(0.14).setFill()
            imageRect.fill()
            drawSymbol(kind: .image, in: imageRect, pointSize: 20, color: palette.tertiaryInk)
        }
        NSGraphicsContext.restoreGraphicsState()

        palette.cardBorder.withAlphaComponent(0.7).setStroke()
        clipPath.lineWidth = 0.6
        clipPath.stroke()

        drawText(
            item.displayTitle,
            in: NSRect(x: rect.minX + 9, y: imageRect.maxY + 5, width: rect.width - 18, height: 14),
            font: .systemFont(ofSize: 11, weight: .medium),
            color: palette.primaryInk
        )
    }

    private func drawLinkContent(in rect: NSRect, palette: ShelfPalette) {
        // 移除直边顶饰条避免在连续圆角上裁出尖角，统一由柔和圆角链接徽章建立语义识别。
        let badge = NSRect(x: rect.minX + 10, y: rect.minY + 11, width: 22, height: 22)
        palette.linkAccent.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
        drawSymbol(kind: .link, in: badge, pointSize: 10.5, color: palette.linkAccent)

        let domain = item.linkDomain ?? item.displayTitle
        drawText(
            domain,
            in: NSRect(x: badge.maxX + 7, y: rect.minY + 15, width: rect.maxX - badge.maxX - 17, height: 15),
            font: .systemFont(ofSize: 11.5, weight: .semibold),
            color: palette.primaryInk
        )

        // 提炼 URL 路径（去掉冗余协议与重复域名），多行自然折行饱满呈现
        let rawURL = item.textContent ?? ""
        let readablePath: String = {
            if let url = URL(string: rawURL) {
                var summary = url.path
                if let query = url.query, !query.isEmpty { summary += "?\(query)" }
                let trimmed = summary.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return trimmed.isEmpty ? rawURL : "/" + trimmed
            }
            return rawURL
        }()

        drawText(
            readablePath,
            in: NSRect(x: rect.minX + 10, y: rect.minY + 42, width: rect.width - 20, height: rect.height - 68),
            font: .monospacedSystemFont(ofSize: 10, weight: .regular),
            color: palette.secondaryInk,
            lineBreak: .byCharWrapping,
            maxLines: 4
        )
    }

    private func drawColorContent(in rect: NSRect, palette: ShelfPalette) {
        // 纯净大圆角色卡：去掉生硬 58/42 竖切和冗余提示，上方 60% 完整展示纯粹色块。
        let blockRect = NSRect(
            x: rect.minX + 6,
            y: rect.minY + 6,
            width: rect.width - 12,
            height: rect.height - 56
        )
        let color = item.colorValue
        let actual =
            color.map {
                NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
            } ?? palette.secondaryInk

        let swatchPath = NSBezierPath(roundedRect: blockRect, xRadius: 8, yRadius: 8)
        actual.setFill()
        swatchPath.fill()

        palette.cardBorder.withAlphaComponent(0.65).setStroke()
        swatchPath.lineWidth = 0.6
        swatchPath.stroke()

        // 色块右下角极简 RGB 角标（按亮度自动反色）
        if let c = color {
            let luma = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
            let pillInk = luma > 0.62 ? NSColor.black.withAlphaComponent(0.72) : NSColor.white.withAlphaComponent(0.88)
            let pillBg = luma > 0.62 ? NSColor.black.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.22)
            let rgbText = "\(Int((c.r * 255).rounded())), \(Int((c.g * 255).rounded())), \(Int((c.b * 255).rounded()))"
            let rgbFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
            let w = min(blockRect.width - 12, ceil((rgbText as NSString).size(withAttributes: [.font: rgbFont]).width) + 10)
            let pill = NSRect(x: blockRect.maxX - w - 6, y: blockRect.maxY - 20, width: w, height: 14)
            pillBg.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7).fill()
            drawText(
                rgbText,
                in: NSRect(x: pill.minX + 5, y: pill.minY + 2, width: pill.width - 10, height: 11),
                font: rgbFont,
                color: pillInk,
                alignment: .center
            )
        }

        let hex = item.colorHex ?? "—"
        drawText(
            hex,
            in: NSRect(x: rect.minX + 10, y: blockRect.maxY + 7, width: rect.width - 20, height: 18),
            font: .monospacedSystemFont(ofSize: 13.5, weight: .semibold),
            color: palette.primaryInk,
            alignment: .left
        )
    }

    private func drawFileContent(in rect: NSRect, palette: ShelfPalette) {
        let headerY = rect.minY + 11
        let iconBox = NSRect(x: rect.minX + 10, y: headerY, width: 26, height: 26)
        palette.fileAccent.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: iconBox, xRadius: 7, yRadius: 7).fill()
        drawSymbol(kind: .file, in: iconBox, pointSize: 12, color: palette.fileAccent)

        if let ext = item.fileNames.first.map({ ($0 as NSString).pathExtension.uppercased() }), !ext.isEmpty {
            let extFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
            let w = min(46, ceil((ext as NSString).size(withAttributes: [.font: extFont]).width) + 10)
            let chip = NSRect(x: rect.maxX - w - 10, y: headerY + 5, width: w, height: 16)
            palette.fileAccent.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 5, yRadius: 5).fill()
            drawText(
                ext,
                in: NSRect(x: chip.minX + 3, y: chip.minY + 2.5, width: chip.width - 6, height: 11),
                font: extFont,
                color: palette.fileAccent,
                alignment: .center
            )
        }

        drawText(
            item.displayTitle,
            in: NSRect(x: rect.minX + 10, y: iconBox.maxY + 8, width: rect.width - 20, height: 32),
            font: .systemFont(ofSize: 11.5, weight: .semibold),
            color: palette.primaryInk,
            lineBreak: .byWordWrapping,
            maxLines: 2
        )

        let path = item.fileURLs.first ?? ""
        drawText(
            path,
            in: NSRect(x: rect.minX + 10, y: iconBox.maxY + 46, width: rect.width - 20, height: 28),
            font: .systemFont(ofSize: 9.5),
            color: palette.tertiaryInk,
            lineBreak: .byCharWrapping,
            maxLines: 2
        )
    }

    private func drawTextContent(in rect: NSRect, palette: ShelfPalette) {
        let raw = (item.textContent ?? item.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeCode =
            raw.contains("func ") || raw.contains("->") || raw.contains("{") || raw.contains("const ")
            || raw.contains("import ") || raw.contains("class ") || raw.contains("let ")
        let dark = AnShotTheme.isDark(for: effectiveAppearance)

        let badgeY = rect.minY + 10
        drawSymbol(
            name: looksLikeCode ? "chevron.left.forwardslash.chevron.right" : "text.alignleft",
            in: NSRect(x: rect.minX + 10, y: badgeY, width: 12, height: 12),
            pointSize: 9.5,
            color: looksLikeCode ? palette.accent : palette.tertiaryInk
        )
        drawText(
            looksLikeCode ? "代码片段" : "文本",
            in: NSRect(x: rect.minX + 25, y: badgeY, width: 70, height: 12),
            font: .systemFont(ofSize: 9.5, weight: .medium),
            color: palette.tertiaryInk
        )

        if looksLikeCode {
            let codeBox = NSRect(
                x: rect.minX + 8,
                y: rect.minY + 28,
                width: rect.width - 16,
                height: rect.height - 54
            )
            let codeBg = dark ? NSColor.black.withAlphaComponent(0.24) : NSColor.black.withAlphaComponent(0.035)
            codeBg.setFill()
            NSBezierPath(roundedRect: codeBox, xRadius: 7, yRadius: 7).fill()
            drawText(
                raw,
                in: codeBox.insetBy(dx: 7, dy: 6),
                font: .monospacedSystemFont(ofSize: 10, weight: .regular),
                color: palette.primaryInk.withAlphaComponent(0.92),
                lineBreak: .byCharWrapping,
                maxLines: 5
            )
        } else {
            drawText(
                raw,
                in: NSRect(x: rect.minX + 10, y: rect.minY + 28, width: rect.width - 20, height: rect.height - 54),
                font: .systemFont(ofSize: 11.5, weight: .regular),
                color: palette.primaryInk,
                lineBreak: .byWordWrapping,
                maxLines: 5
            )
        }
    }

    private func drawNoteContent(in rect: NSRect, palette: ShelfPalette) {
        // 现代高级便签：顶部 2.5pt 温柔琥珀金微饰条 + 清爽大留白多行正文，彻底告别满屏粗横线和笨重折角。
        palette.noteLine.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 2.5).fill()

        drawSymbol(
            kind: .note,
            in: NSRect(x: rect.minX + 10, y: rect.minY + 10, width: 12, height: 12),
            pointSize: 9.5,
            color: palette.noteLine
        )
        drawText(
            "便签",
            in: NSRect(x: rect.minX + 25, y: rect.minY + 10, width: 50, height: 12),
            font: .systemFont(ofSize: 9.5, weight: .semibold),
            color: palette.secondaryInk
        )

        drawText(
            item.textContent ?? item.title,
            in: NSRect(x: rect.minX + 10, y: rect.minY + 27, width: rect.width - 20, height: rect.height - 54),
            font: .systemFont(ofSize: 11.2, weight: .regular),
            color: palette.primaryInk,
            lineBreak: .byWordWrapping,
            maxLines: 5
        )
    }

    // MARK: 公共装饰

    private func drawFooter(in rect: NSRect, palette: ShelfPalette) {
        let footerRect = NSRect(
            x: rect.minX + 10,
            y: rect.maxY - 19,
            width: rect.width - 20,
            height: 12
        )
        var metaRect = footerRect
        var hasLeadingChip = false

        if let firstCollectionID = item.collectionIDs.first,
           let collection = controller?.store.collection(for: firstCollectionID)
        {
            hasLeadingChip = true
            let font = NSFont.systemFont(ofSize: 8.5, weight: .medium)
            let dotColor = collection.rgbaColor.map {
                NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1)
            } ?? palette.accent
            let textWidth = (collection.name as NSString).size(withAttributes: [.font: font]).width
            let width = min(footerRect.width * 0.52, textWidth + 17)
            let chip = NSRect(x: footerRect.minX, y: footerRect.minY - 1, width: width, height: 13.5)
            dotColor.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 6.75, yRadius: 6.75).fill()
            let dot = NSRect(x: chip.minX + 4.5, y: chip.midY - 2.5, width: 5, height: 5)
            dotColor.setFill()
            NSBezierPath(ovalIn: dot).fill()
            drawText(
                collection.name,
                in: NSRect(x: dot.maxX + 3, y: chip.minY + 2, width: max(0, chip.width - 13), height: 10),
                font: font,
                color: dotColor
            )
            metaRect = NSRect(
                x: chip.maxX + 4,
                y: footerRect.minY,
                width: max(0, footerRect.maxX - chip.maxX - 4),
                height: footerRect.height
            )
        } else if let tag = item.tags.first {
            hasLeadingChip = true
            let font = NSFont.systemFont(ofSize: 8.5, weight: .medium)
            let text = "#" + tag
            let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
            let width = min(footerRect.width * 0.48, textWidth + 10)
            let chip = NSRect(x: footerRect.minX, y: footerRect.minY - 1, width: width, height: 13.5)
            palette.accent.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 6.75, yRadius: 6.75).fill()
            drawText(
                text,
                in: NSRect(x: chip.minX + 4, y: chip.minY + 2, width: max(0, chip.width - 8), height: 10),
                font: font,
                color: palette.accent
            )
            metaRect = NSRect(
                x: chip.maxX + 4,
                y: footerRect.minY,
                width: max(0, footerRect.maxX - chip.maxX - 4),
                height: footerRect.height
            )
        }
        drawText(
            metaText,
            in: metaRect,
            font: .systemFont(ofSize: 9, weight: .regular),
            color: palette.tertiaryInk,
            alignment: hasLeadingChip ? .right : .left
        )
    }

    /// 卡片右上角一体化磨砂胶囊整体区域（高 22pt、宽 46pt，紧贴图片画框右上内缩，绝不生硬压边）。
    private static var actionPillRect: NSRect {
        NSRect(x: cardRect.maxX - 54, y: cardRect.minY + 9, width: 46, height: 22)
    }

    /// 卡片右上角收藏快捷按钮热区（胶囊左半圆）。
    private static var favoriteButtonRect: NSRect {
        NSRect(x: actionPillRect.minX + 2, y: actionPillRect.minY + 1, width: 20, height: 20)
    }

    /// 卡片右上角置顶快捷按钮热区（胶囊右半圆）。
    private static var pinButtonRect: NSRect {
        NSRect(x: actionPillRect.minX + 24, y: actionPillRect.minY + 1, width: 20, height: 20)
    }

    /// 独立轻量图层绘制悬停态「收藏 + 置顶」一体化磨砂胶囊（透明度由 GPU 直接驱动，零整卡重绘）。
    private func drawHoverQuickActionPill(palette: ShelfPalette) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let starGold = NSColor(srgbRed: 0.96, green: 0.62, blue: 0.06, alpha: 1)
        let pillRect = Self.actionPillRect
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height / 2, yRadius: pillRect.height / 2)

        // 柔和微浮阴影 + 清透磨砂底色（零黑线框）
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.36 : 0.14)
        shadow.shadowBlurRadius = 7
        shadow.shadowOffset = NSSize(width: 0, height: -1.5)
        shadow.set()
        let pillFill = dark
            ? NSColor(white: 0.15, alpha: 0.88)
            : NSColor(white: 1.0, alpha: 0.94)
        pillFill.setFill()
        pillPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 极细腻玻璃高光内描边
        let rimColor = dark
            ? NSColor(white: 1.0, alpha: 0.14)
            : NSColor.black.withAlphaComponent(0.055)
        rimColor.setStroke()
        pillPath.lineWidth = 0.5
        pillPath.stroke()

        // 胶囊中间极淡 10pt 分隔微线
        let sepX = pillRect.midX
        let sep = NSBezierPath()
        sep.move(to: NSPoint(x: sepX, y: pillRect.minY + 6))
        sep.line(to: NSPoint(x: sepX, y: pillRect.maxY - 6))
        sep.lineWidth = 0.5
        (dark ? NSColor(white: 1, alpha: 0.12) : NSColor.black.withAlphaComponent(0.07)).setStroke()
        sep.stroke()

        // 左：收藏按钮
        let favRect = Self.favoriteButtonRect
        if item.isFavorite || hoveredQuickAction == .favorite {
            let tint = starGold.withAlphaComponent(item.isFavorite ? 0.18 : 0.12)
            tint.setFill()
            NSBezierPath(ovalIn: favRect.insetBy(dx: 1, dy: 1)).fill()
        }
        let favColor: NSColor
        if item.isFavorite {
            favColor = starGold
        } else if hoveredQuickAction == .favorite {
            favColor = starGold.withAlphaComponent(0.92)
        } else {
            favColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.56)
        }
        drawSymbol(
            name: item.isFavorite ? "star.fill" : "star",
            in: favRect.insetBy(dx: 4.0, dy: 4.0),
            pointSize: 9.5,
            color: favColor
        )

        // 右：置顶按钮
        let pinRect = Self.pinButtonRect
        if item.isPinned || hoveredQuickAction == .pin {
            let tint = palette.accent.withAlphaComponent(item.isPinned ? 0.18 : 0.12)
            tint.setFill()
            NSBezierPath(ovalIn: pinRect.insetBy(dx: 1, dy: 1)).fill()
        }
        let pinColor: NSColor
        if item.isPinned {
            pinColor = palette.accent
        } else if hoveredQuickAction == .pin {
            pinColor = palette.accent.withAlphaComponent(0.92)
        } else {
            pinColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.56)
        }
        drawSymbol(
            name: item.isPinned ? "pin.fill" : "pin",
            in: pinRect.insetBy(dx: 4.0, dy: 4.0),
            pointSize: 9.5,
            color: pinColor
        )
    }

    /// 静态底图绘制已激活的置顶/收藏轻角标（未激活完全隐身；悬停时由上方磨砂胶囊无痕覆盖）。
    private func drawStaticQuickActionBadges(in rect: NSRect, palette: ShelfPalette) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let starGold = NSColor(srgbRed: 0.96, green: 0.62, blue: 0.06, alpha: 1)

        // 非悬停态：仅已激活的置顶/收藏以极轻巧 16×16pt 彩色圆徽标点缀，完全无生硬黑框。
        var trailingX = rect.maxX - 9
        if item.isPinned {
            let badgeRect = NSRect(x: trailingX - 16, y: rect.minY + 9, width: 16, height: 16)
            trailingX -= 20
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.30 : 0.12)
            shadow.shadowBlurRadius = 4
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            let bg = dark ? NSColor(white: 0.16, alpha: 0.88) : NSColor(white: 1.0, alpha: 0.94)
            bg.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            NSGraphicsContext.restoreGraphicsState()
            drawSymbol(
                name: "pin.fill",
                in: badgeRect.insetBy(dx: 3.5, dy: 3.5),
                pointSize: 8.5,
                color: palette.accent
            )
        }
        if item.isFavorite {
            let badgeRect = NSRect(x: trailingX - 16, y: rect.minY + 9, width: 16, height: 16)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.30 : 0.12)
            shadow.shadowBlurRadius = 4
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            let bg = dark ? NSColor(white: 0.16, alpha: 0.88) : NSColor(white: 1.0, alpha: 0.94)
            bg.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            NSGraphicsContext.restoreGraphicsState()
            drawSymbol(
                name: "star.fill",
                in: badgeRect.insetBy(dx: 3.2, dy: 3.2),
                pointSize: 8.5,
                color: starGold
            )
        }
    }

    /// 现代极简纤巧拉丝金属微夹：轻盈精致，仅咬住卡片顶缘 4pt，绝不遮挡正文内容。
    private func drawClothespin(in rect: NSRect, palette: ShelfPalette) {
        let centerX = rect.midX
        let top = rect.minY - 10.5

        NSGraphicsContext.saveGraphicsState()
        let pinShadow = NSShadow()
        pinShadow.shadowColor = palette.cardShadow.withAlphaComponent(0.28)
        pinShadow.shadowBlurRadius = 3
        pinShadow.shadowOffset = NSSize(width: 0, height: -1)
        pinShadow.set()
        let body = NSRect(x: centerX - 4.5, y: top, width: 9, height: 14.5)
        let bodyPath = NSBezierPath(roundedRect: body, xRadius: 2.5, yRadius: 2.5)
        if let gradient = NSGradient(
            starting: palette.clampLight,
            ending: palette.clampDark.withAlphaComponent(0.88)
        ) {
            gradient.draw(in: bodyPath, angle: -90)
        } else {
            palette.clampLight.setFill()
            bodyPath.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        palette.clampDark.withAlphaComponent(0.38).setStroke()
        bodyPath.lineWidth = 0.6
        bodyPath.stroke()

        let seam = NSBezierPath()
        seam.move(to: NSPoint(x: centerX, y: body.minY + 1.5))
        seam.line(to: NSPoint(x: centerX, y: body.maxY - 2.0))
        seam.lineWidth = 0.65
        palette.clampDark.withAlphaComponent(0.42).setStroke()
        seam.stroke()

        let clasp = NSRect(x: centerX - 5.5, y: top + 3.2, width: 11, height: 2.2)
        let claspPath = NSBezierPath(roundedRect: clasp, xRadius: 1.1, yRadius: 1.1)
        palette.clampDark.withAlphaComponent(0.82).setFill()
        claspPath.fill()
    }

    private var metaText: String {
        var parts: [String] = []
        if let app = item.sourceAppName, !app.isEmpty {
            parts.append(app)
        } else {
            parts.append(item.kind.displayName)
        }
        parts.append(ShelfTimeLabel.string(for: item.lastActivityAt))
        return parts.joined(separator: " · ")
    }

    // MARK: 绘制工具

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        lineBreak: NSLineBreakMode = .byTruncatingTail,
        maxLines: Int = 1
    ) {
        guard !text.isEmpty, rect.width > 2, rect.height > 2 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        // 关键修复：多行绘制时必须使用 wrapping 模式，再由 .truncatesLastVisibleLine 在末行优雅打省略号；
        // 传 .byTruncatingTail 会导致 AppKit 强行单行截断，令文本/链接卡片下方 75% 空白！
        style.lineBreakMode = maxLines > 1
            ? (lineBreak == .byCharWrapping ? .byCharWrapping : .byWordWrapping)
            : lineBreak
        style.lineSpacing = maxLines > 1 ? 2.2 : 0
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        let options: NSString.DrawingOptions =
            maxLines > 1
            ? [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            : [.usesLineFragmentOrigin]
        (text as NSString).draw(
            with: rect,
            options: options,
            attributes: attributes
        )
    }

    private func drawSymbol(
        kind: ClipboardItemKind,
        in rect: NSRect,
        pointSize: CGFloat,
        color: NSColor
    ) {
        drawSymbol(name: kind.symbolName, in: rect, pointSize: pointSize, color: color)
    }

    private func drawSymbol(
        name: String,
        in rect: NSRect,
        pointSize: CGFloat,
        color: NSColor
    ) {
        guard let image = ShelfRenderCache.symbolImage(name: name, pointSize: pointSize, color: color) else {
            return
        }
        let size = image.size
        image.draw(
            in: NSRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ),
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            // 翻转视图里必须显式尊重朝向，否则图标会上下镜像。
            respectFlipped: true,
            hints: nil
        )
    }

    private func drawAspectFill(_ image: NSImage, in rect: NSRect) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let drawSize = NSSize(width: size.width * scale, height: size.height * scale)
        let destination = NSRect(
            x: rect.midX - drawSize.width / 2,
            y: rect.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        image.draw(
            in: destination,
            from: NSRect(origin: .zero, size: size),
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )
    }

    // MARK: 悬停与点击

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    /// 供容器互斥调用：立刻取消刚启动的进入动画并退回 0，保证全屏至多 1 张卡片处于悬停态。
    func resetHoverState(animated: Bool = true) {
        hoveredQuickAction = nil
        if animated && hoverProgress > 0.001 {
            hoverDriver.animate(from: hoverProgress, to: 0)
        } else {
            hoverDriver.cancel()
            hoverProgress = 0
        }
        if animated && pressProgress > 0.001 {
            pressDriver.animate(from: pressProgress, to: 0)
        } else {
            pressDriver.cancel()
            pressProgress = 0
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if let container = superview as? ShelfCardsContainerView {
            guard !container.isHoverSuspendedForScrolling else { return }
            container.setActiveHoveredCard(self)
        }
        hoverDriver.animate(from: hoverProgress, to: 1)
        updateQuickActionHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if let container = superview as? ShelfCardsContainerView {
            guard !container.isHoverSuspendedForScrolling else { return }
            container.setActiveHoveredCard(self)
        }
        if hoverProgress < 0.99 {
            hoverDriver.animate(from: hoverProgress, to: 1)
        }
        updateQuickActionHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard hoverProgress > 0.001 || pressProgress > 0.001 || hoveredQuickAction != nil else {
            return
        }
        hoveredQuickAction = nil
        hoverDriver.animate(from: hoverProgress, to: 0)
        pressDriver.animate(from: pressProgress, to: 0)
    }

    private func updateQuickActionHover(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if Self.favoriteButtonRect.insetBy(dx: -1.5, dy: -1.5).contains(point) {
            hoveredQuickAction = .favorite
        } else if Self.pinButtonRect.insetBy(dx: -1.5, dy: -1.5).contains(point) {
            hoveredQuickAction = .pin
        } else {
            hoveredQuickAction = nil
        }
    }

    /// 测试辅助：直接推进悬停/按压进度，验证 GPU 拆层下不会触发整卡 CPU 重光栅。
    func simulateHoverAndPressForTesting(hover: CGFloat, press: CGFloat) {
        hoverProgress = hover
        pressProgress = press
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // 若正处于惯性滑行途中用户主动按下卡片，立刻稳住列表避免抬手点偏。
        if let horizontalScroll = enclosingScrollView as? ShelfHorizontalScrollView,
           horizontalScroll.isPhysicsAnimatingForTesting
        {
            horizontalScroll.stopAllMomentumAndPhysics()
        }
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        didStartDrag = false
        if !Self.pinButtonRect.insetBy(dx: -2, dy: -2).contains(point),
           !Self.favoriteButtonRect.insetBy(dx: -2, dy: -2).contains(point)
        {
            pressDriver.animate(from: pressProgress, to: 1)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !didStartDrag else { return }
        if Self.pinButtonRect.insetBy(dx: -2, dy: -2).contains(start)
            || Self.favoriteButtonRect.insetBy(dx: -2, dy: -2).contains(start)
        {
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let distance = hypot(point.x - start.x, point.y - start.y)
        guard distance > 4 else { return }
        didStartDrag = true
        // 开始拖出时立刻收回按压脉冲，拖拽快照保持卡片本来姿态。
        pressDriver.animate(from: pressProgress, to: 0)
        beginDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let downPoint = mouseDownPoint
        defer { mouseDownPoint = nil }
        let point = convert(event.locationInWindow, from: nil)
        pressDriver.animate(from: pressProgress, to: 0)
        guard !didStartDrag else {
            didStartDrag = false
            return
        }
        guard bounds.contains(point) else { return }

        // 优先处理右上角「置顶 / 收藏」快捷圆钮点击，绝不误触卡片粘贴。
        let pinHit = Self.pinButtonRect.insetBy(dx: -2, dy: -2)
        if pinHit.contains(point), downPoint.map({ pinHit.contains($0) }) != false {
            controller?.togglePin(item)
            return
        }
        let favHit = Self.favoriteButtonRect.insetBy(dx: -2, dy: -2)
        if favHit.contains(point), downPoint.map({ favHit.contains($0) }) != false {
            controller?.toggleFavorite(item)
            return
        }

        let forceCopyOnly = event.modifierFlags.contains(.option)
        if let outcome = controller?.activateCardWithOutcome(item, forceCopyOnly: forceCopyOnly),
           outcome != .failed
        {
            showCopiedBadge(text: outcome == .pastedDirectly ? "已输入" : "已复制")
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        hoverDriver.cancel()
        pressDriver.cancel()
        badgeDismissTimer?.invalidate()
        badgeDismissTimer = nil
        copiedBadge?.removeFromSuperview()
        copiedBadge = nil
    }

    // MARK: 复制反馈

    /// 单击成功：卡片中央短暂浮现「✓ 已输入 / ✓ 已复制」胶囊，0.75s 后平滑淡出。
    private func showCopiedBadge(text: String = "已复制") {
        badgeDismissTimer?.invalidate()
        badgeDismissTimer = nil
        copiedBadge?.removeFromSuperview()

        let badge = ShelfCopiedBadgeView(frame: .zero, text: text)
        let size = badge.preferredSize()
        let card = Self.cardRect
        // 卡片悬停抬升时，胶囊跟着抬同样的高度，视觉上始终贴在卡面中央。
        let lift = (theme == .clothesline ? 3.0 : 2.0) * hoverProgress
        let target = NSRect(
            x: card.midX - size.width / 2,
            y: card.midY - size.height / 2 - 4 - lift,
            width: size.width,
            height: size.height
        )

        if ShelfMotion.reducesMotion {
            badge.frame = target
            badge.alphaValue = 1
        } else {
            badge.frame = target.offsetBy(dx: 0, dy: 3)
            badge.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = ShelfMotion.timingFunction(ShelfMotion.snappy)
                badge.animator().alphaValue = 1
                badge.animator().frame = target
            }
        }
        addSubview(badge)
        copiedBadge = badge

        let timer = Timer(timeInterval: 0.75, repeats: false) { [weak self, weak badge] _ in
            MainActor.assumeIsolated {
                guard let self, let badge else { return }
                self.badgeDismissTimer = nil
                if self.copiedBadge === badge {
                    self.copiedBadge = nil
                }
                guard !ShelfMotion.reducesMotion else {
                    badge.removeFromSuperview()
                    return
                }
                NSAnimationContext.runAnimationGroup(
                    { context in
                        context.duration = 0.22
                        context.timingFunction = ShelfMotion.timingFunction(ShelfMotion.crispCollapse)
                        badge.animator().alphaValue = 0
                    },
                    completionHandler: {
                        Task { @MainActor in
                            badge.removeFromSuperview()
                        }
                    })
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        badgeDismissTimer = timer
    }

    // MARK: 拖出

    private func beginDrag(with event: NSEvent) {
        guard let controller else { return }
        let pasteboardItems = controller.dragPasteboardItems(for: item)
        guard !pasteboardItems.isEmpty else { return }

        let snapshot = dragSnapshot()
        let draggingItems = pasteboardItems.enumerated().map { index, pasteboardItem -> NSDraggingItem in
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            let offset = CGFloat(index) * 4
            draggingItem.setDraggingFrame(
                bounds.offsetBy(dx: offset, dy: -offset),
                contents: snapshot
            )
            return draggingItem
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    private func dragSnapshot() -> NSImage? {
        if let raw = visualContentLayer.contents,
           CFGetTypeID(raw as CFTypeRef) == CGImage.typeID
        {
            let cg = raw as! CGImage
            return NSImage(cgImage: cg, size: bounds.size)
        }
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        if let cg = rasterizeCardImage(scale: scale) {
            return NSImage(cgImage: cg, size: bounds.size)
        }
        return nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        if operation != [] {
            controller?.markUsed(item)
        }
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    // MARK: 右键菜单

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else {
            super.rightMouseDown(with: event)
            return
        }
        // `popUpContextMenu` 是同步阻塞直到菜单关闭的：在这里成对加锁 / 解锁，
        // 比 NSMenuDelegate 更可靠——菜单动作可能触发列表刷新把卡片移出视图树，
        // 弱引用的 delegate 会在 `menuDidClose` 前被释放，锁就永远解不开了。
        controller?.pushInteractionLock()
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        controller?.popInteractionLock()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(
            ShelfMenuAction(title: "直接输入到当前位置", symbolName: "arrow.up.doc.on.clipboard") { [weak self] in
                guard let self else { return }
                _ = self.controller?.activateCardWithOutcome(self.item, forceCopyOnly: false)
            })

        menu.addItem(
            ShelfMenuAction(title: "仅复制到剪贴板", symbolName: "doc.on.doc") { [weak self] in
                guard let self else { return }
                _ = self.controller?.activateCardWithOutcome(self.item, forceCopyOnly: true)
            })

        if item.kind == .image, item.imagePath != nil {
            menu.addItem(
                ShelfMenuAction(title: "钉在屏幕上", symbolName: "pin") { [weak self] in
                    guard let self else { return }
                    self.controller?.pinImageOnScreen(self.item)
                })
        }

        if (item.kind == .file && !item.fileURLs.isEmpty) || (item.kind == .image && item.imagePath != nil) {
            if controller?.onShareToLANTransfer != nil {
                menu.addItem(
                    ShelfMenuAction(title: "局域网直传给手机", symbolName: "iphone.and.arrow.forward") { [weak self] in
                        guard let self else { return }
                        self.controller?.onShareToLANTransfer?(self.item)
                    })
            }
        }

        if controller?.onSendViaLocalSend != nil {
            menu.addItem(
                ShelfMenuAction(title: "发送到附近 LocalSend 设备…", symbolName: "dot.radiowaves.left.and.right") { [weak self] in
                    guard let self else { return }
                    self.controller?.onSendViaLocalSend?(self.item)
                })
        }

        menu.addItem(.separator())

        menu.addItem(
            ShelfMenuAction(
                title: item.isPinned ? "取消置顶" : "置顶",
                symbolName: item.isPinned ? "pin.slash" : "arrow.up.to.line"
            ) { [weak self] in
                guard let self else { return }
                self.controller?.togglePin(self.item)
            })

        menu.addItem(
            ShelfMenuAction(
                title: item.isFavorite ? "取消收藏" : "收藏",
                symbolName: item.isFavorite ? "star.slash" : "star.fill"
            ) { [weak self] in
                guard let self else { return }
                self.controller?.toggleFavorite(self.item)
            })

        let collectionMenu = NSMenu()
        let existingCollections = controller?.store.collections ?? []
        for collection in existingCollections {
            let included = self.item.collectionIDs.contains(collection.id)
            let action = ShelfMenuAction(title: collection.name) { [weak self] in
                guard let self else { return }
                self.controller?.toggleItem(self.item, inCollection: collection.id)
            }
            action.image = makeShelfColorDotImage(hex: collection.colorHex)
            action.state = included ? .on : .off
            collectionMenu.addItem(action)
        }
        if !existingCollections.isEmpty {
            collectionMenu.addItem(.separator())
        }
        collectionMenu.addItem(
            ShelfMenuAction(title: "新建分组并加入", symbolName: "folder.badge.plus") { [weak self] in
                guard let self else { return }
                self.controller?.createCollectionImmediately(addingItem: self.item)
            })
        let collectionItem = NSMenuItem(title: "收藏分组", action: nil, keyEquivalent: "")
        collectionItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        collectionItem.submenu = collectionMenu
        menu.addItem(collectionItem)

        let tagMenu = NSMenu()
        let existingTags = controller?.store.allTags ?? []
        for tag in existingTags {
            let added = self.item.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
            let action = ShelfMenuAction(title: tag) { [weak self] in
                guard let self else { return }
                if added {
                    self.controller?.store.removeTag(tag, from: self.item.id)
                } else {
                    self.controller?.addTag(tag, to: self.item)
                }
            }
            action.title = tag
            action.state = added ? .on : .off
            tagMenu.addItem(action)
        }
        if !existingTags.isEmpty {
            tagMenu.addItem(.separator())
        }
        tagMenu.addItem(
            ShelfMenuAction(title: "新建标签…", symbolName: "tag") { [weak self] in
                guard let self else { return }
                self.controller?.promptNewTag(for: self.item)
            })

        let tagItem = NSMenuItem(title: "标签", action: nil, keyEquivalent: "")
        tagItem.image = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)
        tagItem.submenu = tagMenu
        menu.addItem(tagItem)

        menu.addItem(.separator())
        menu.addItem(
            ShelfMenuAction(title: "移入回收站", symbolName: "trash") { [weak self] in
                guard let self else { return }
                self.controller?.trash(self.item)
            })

        return menu
    }
}

// MARK: - 面板根视图

/// 轻量 `CADisplayLink` 弱引用桥接器：避免 `CADisplayLink` 强持有 `ShelfRootView` 形成保留环。
@MainActor
private final class ShelfDisplayLinkProxy: NSObject {
    weak var owner: ShelfRootView?

    init(owner: ShelfRootView) {
        self.owner = owner
    }

    @available(macOS 14.0, *)
    @objc func onDisplayLink(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.handleMorphDisplayLink(link)
    }
}

/// 轻量翻转坐标系容器，保证壳体遮罩、刘海耳翼、顶栏与卡片全程严格使用左上原点（`y = 0` 紧贴屏幕最顶缘）。
private final class ShelfFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 暂存坞面板内容：透明阴影宿主 + 刘海一体灵动岛壳体（GPU 120Hz 弹簧生长/收回）+ 内容层。
final class ShelfRootView: NSView, NSSearchFieldDelegate {

    // MARK: 回调

    /// 鼠标进入 / 离开面板（控制器据此调度 350ms 自动收起）。
    var onHoverChanged: ((Bool) -> Void)?

    // MARK: 几何常量

    /// 为 GPU 形状投影预留的透明留白（顶边为 0，使壳体严丝合缝贴齐屏幕顶部/物理刘海）。
    static let horizontalShadowPad: CGFloat = 18
    static let bottomShadowPad: CGFloat = 22
    /// 刘海耳翼外翻凹弧半径。
    static let earRadius: CGFloat = 12

    // MARK: 状态

    private(set) var theme: TopDockShelfTheme
    private weak var controller: TopDockShelfController?

    /// 当前顶部物理刘海预留高度（刘海屏 ≈ 32~38pt，无刘海屏 = 0）。
    private(set) var notchTopInset: CGFloat = 0

    /// 负责承载 GPU 120Hz 变形与实时形状投影的灵动岛壳体宿主（与 `stageClipView` 同步缩放）。
    private let stageShadowView = ShelfFlippedView()
    /// 裁剪成刘海耳翼轮廓的壳体内容容器（毛玻璃 + 染色膜 + 装饰 + 前景控件）。
    private let stageClipView = ShelfFlippedView()
    private let stageMaskLayer = CAShapeLayer()
    private let stageBorderLayer = CAShapeLayer()
    /// 顶栏与卡片等前景内容容器：独立做错峰淡入/先淡出，缩放进出刘海时绝不被压扁变形。
    private let contentOverlayView = ShelfFlippedView()

    // MARK: 120Hz 实时几何形变弹簧引擎状态

    private var morphWidthSpring = ShelfSpring1D(value: 1)
    private var morphHeightSpring = ShelfSpring1D(value: 1)
    private var morphTarget: CGFloat = 1
    private var morphNotchSize = CGSize(width: 196, height: 34)
    private var isMorphAnimating = false
    private var isFadeCollapsing = false
    private var fadeCollapseGeneration: Int = 0
    private var morphLastTimestamp: CFTimeInterval = 0
    private var morphCompletion: (@MainActor () -> Void)?
    private var morphDisplayLinkObj: AnyObject?
    private var morphFallbackTimer: Timer?
    /// 当前外观下的阴影基准参数（动画中随形变平滑呼吸缩放）。
    private var baseShadowOpacity: Float = 0.18
    private var baseShadowRadius: CGFloat = 14
    private var baseShadowOffsetY: CGFloat = -5

    private let effectView = NSVisualEffectView()
    private let fillView = ShelfFillView()
    private let decorationView = ShelfDecorationView()
    /// 刘海屏双行顶栏模式：刘海左右眉区（左标题+防误触微标 / 中留空给物理刘海 / 右主题+操作）+ 下方筛选搜索栏。
    private let notchLeadingRow = NSStackView()
    private let notchTrailingRow = NSStackView()
    private let notchFilterRow = NSStackView()
    private let antiTouchBadgeLabel = NSTextField(labelWithString: "")
    private var isUsingNotchHeaderLayout = false
    private let topBar = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "暂存坞")
    private let searchField = NSSearchField()
    private lazy var searchCapsule = ShelfSearchCapsuleView(searchField: searchField)
    private let divider = ShelfDividerView()
    private let actionDivider = ShelfDividerView()
    private let themeStack = NSStackView()
    private let actionStack = NSStackView()
    private let filterBar = ShelfFilterBarView()
    private let collectionBar = ShelfCollectionBarView()
    private let composer = ShelfNoteComposerView()
    private let scrollView = ShelfHorizontalScrollView()
    private let cardsContainer = ShelfCardsContainerView()
    private let emptyStateView = ShelfEmptyStateView()
    private let statsBadge = ShelfStatsBadgeView()

    private var themeMenuButton: ShelfPillButton?
    private var pinButton: ShelfPillButton?
    private var clearButton: ShelfPillButton?
    private var noteButton: ShelfPillButton?
    private var settingsButton: ShelfPillButton?
    private var tracking: NSTrackingArea?
    private var lastTrackedStageFrame: NSRect = .zero
    private var lastRenderedSnapshotKey: String?
    private nonisolated(unsafe) var clipBoundsObserver: NSObjectProtocol?

    /// 可见刘海壳体在本视图坐标系下的真实矩形（不含外圈透明阴影边距）。
    var visibleStageFrame: NSRect {
        stageShadowView.bounds.width > 1 ? stageShadowView.frame : bounds
    }

    override var isFlipped: Bool { true }

    // MARK: 初始化

    init(theme: TopDockShelfTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        stageShadowView.wantsLayer = true
        stageShadowView.layer?.masksToBounds = false
        addSubview(stageShadowView)

        stageClipView.wantsLayer = true
        stageClipView.layer?.mask = stageMaskLayer
        stageShadowView.addSubview(stageClipView)

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        stageClipView.addSubview(effectView)

        stageClipView.addSubview(fillView)
        decorationView.wantsLayer = true
        stageClipView.addSubview(decorationView)

        contentOverlayView.wantsLayer = true
        stageClipView.addSubview(contentOverlayView)

        configureTopBar()
        contentOverlayView.addSubview(topBar)
        contentOverlayView.addSubview(notchLeadingRow)
        contentOverlayView.addSubview(notchTrailingRow)
        contentOverlayView.addSubview(notchFilterRow)

        collectionBar.onSelectScope = { [weak self] scope in
            self?.controller?.selectScope(scope)
        }
        collectionBar.onCreateCollection = { [weak self] in
            self?.controller?.createCollectionImmediately(addingItem: nil)
        }
        collectionBar.onEditCollection = { [weak self] collection, anchor in
            self?.controller?.presentCollectionEditor(for: collection, anchorView: anchor)
        }
        collectionBar.onDeleteCollection = { [weak self] collection in
            self?.controller?.deleteCollection(collection)
        }
        collectionBar.onContextMenuLock = { [weak self] locked in
            if locked {
                self?.controller?.pushInteractionLock()
            } else {
                self?.controller?.popInteractionLock()
            }
        }
        contentOverlayView.addSubview(collectionBar)

        composer.isHidden = true
        composer.onCommit = { [weak self] text in
            self?.controller?.commitNote(text)
        }
        composer.onCancel = { [weak self] in
            self?.controller?.cancelNoteComposition()
        }
        contentOverlayView.addSubview(composer)

        scrollView.wantsLayer = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = cardsContainer
        scrollView.onDidScroll = { [weak self] in
            guard let self else { return }
            self.cardsContainer.clearActiveHoverIfNeeded()
            self.cardsContainer.syncVisibleCards(for: self.scrollView.contentView.bounds)
        }
        scrollView.onScrollActivityChanged = { [weak self] scrolling in
            self?.cardsContainer.isHoverSuspendedForScrolling = scrolling
        }
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.scrollView.isApplyingInternalScroll else { return }
                self.cardsContainer.syncVisibleCards(for: self.scrollView.contentView.bounds)
            }
        }
        contentOverlayView.addSubview(scrollView)

        emptyStateView.theme = theme
        contentOverlayView.addSubview(emptyStateView)

        // 统计计数已自然融入顶栏左侧标题（如「暂存坞 · 6」），避免右下角悬浮贴纸遮挡卡片。
        statsBadge.theme = theme
        statsBadge.isHidden = true
        contentOverlayView.addSubview(statsBadge)

        stageBorderLayer.fillColor = nil
        stageBorderLayer.lineWidth = 0.85
        stageClipView.layer?.addSublayer(stageBorderLayer)

        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    deinit {
        if let observer = clipBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 同步顶部刘海预留高度，确保顶栏与卡片永远避开 MacBook 物理摄像头刘海。
    func updateNotchTopInset(_ inset: CGFloat) {
        let clamped = max(0, inset)
        guard abs(notchTopInset - clamped) > 0.5 else { return }
        notchTopInset = clamped
        needsLayout = true
    }

    // MARK: GPU 120Hz 刘海实时几何形变（Shape Morph）动画

    /// 停止所有进行中的 120Hz DisplayLink / Timer（窗口移除或销毁时务必调用，保证空闲 0 功耗）。
    func stopMorphDriver() {
        if #available(macOS 14.0, *), let link = morphDisplayLinkObj as? CADisplayLink {
            link.invalidate()
        }
        morphDisplayLinkObj = nil
        morphFallbackTimer?.invalidate()
        morphFallbackTimer = nil
        isMorphAnimating = false
        isFadeCollapsing = false
        fadeCollapseGeneration &+= 1
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopMorphDriver()
            morphCompletion = nil
        }
    }

    /// 取消任何进行中的几何形变并瞬时复位到完整展开终态（用于测试、静态渲染或无动画模式）。
    func resetToExpandedRestingState() {
        stopMorphDriver()
        morphCompletion = nil
        morphWidthSpring = ShelfSpring1D(value: 1, velocity: 0)
        morphHeightSpring = ShelfSpring1D(value: 1, velocity: 0)
        morphTarget = 1
        applyCurrentMorphGeometry(isExpanding: true)
    }

    /// 以 120Hz ProMotion 实时几何形变从物理刘海（严丝合缝 1:1 居中顶缘）丝滑生长展开。
    func playNotchExpandAnimation(
        notchSize: CGSize,
        reducesMotion: Bool
    ) {
        layoutSubtreeIfNeeded()
        morphNotchSize = notchSize
        morphCompletion = nil

        if reducesMotion {
            stopMorphDriver()
            morphWidthSpring = ShelfSpring1D(value: 1, velocity: 0)
            morphHeightSpring = ShelfSpring1D(value: 1, velocity: 0)
            morphTarget = 1
            applyCurrentMorphGeometry(isExpanding: true)
            if let stageLayer = stageShadowView.layer {
                stageLayer.removeAllAnimations()
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.12
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                stageLayer.opacity = 1
                stageLayer.add(fade, forKey: "notch-expand-fade")
            }
            return
        }

        // 若此前未处于运动状态（全新展开），从与物理黑刘海 100% 重合的 (0, 0) 精确起步；
        // 若正在收回中途被打断，保留当前瞬时位置与物理速度无缝反转生长！
        if !isMorphAnimating {
            // 柔和而笃定的初动（宽翼先行、高度略滞），呈现液态舒展的优雅呼吸感，绝不生硬猛撞。
            morphWidthSpring = ShelfSpring1D(value: 0, velocity: 0.9)
            morphHeightSpring = ShelfSpring1D(value: 0, velocity: 0.25)
        }
        morphTarget = 1
        applyCurrentMorphGeometry(isExpanding: true)
        startMorphDriver()
    }

    /// 以 120Hz ProMotion 实时几何形变严格居中、贴齐顶缘丝滑吸回物理刘海。
    func playNotchCollapseAnimation(
        notchSize: CGSize,
        reducesMotion: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        layoutSubtreeIfNeeded()
        scrollView.stopAllMomentumAndPhysics()
        morphNotchSize = notchSize

        if reducesMotion {
            stopMorphDriver()
            morphCompletion = nil
            guard let stageLayer = stageShadowView.layer else {
                completion()
                return
            }
            fadeCollapseGeneration &+= 1
            let expectedFadeGen = fadeCollapseGeneration
            isFadeCollapsing = true
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.fadeCollapseGeneration == expectedFadeGen else { return }
                    self.isFadeCollapsing = false
                    completion()
                }
            }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = stageLayer.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
            stageLayer.opacity = 0
            stageLayer.add(fade, forKey: "notch-collapse-fade")
            CATransaction.commit()
            return
        }

        if !isMorphAnimating {
            // 下巴先温柔提收，双翼紧随优雅归位；收起比展开快约 28%，干脆却毫不仓促。
            morphWidthSpring = ShelfSpring1D(value: 1, velocity: -0.35)
            morphHeightSpring = ShelfSpring1D(value: 1, velocity: -0.85)
        }
        morphTarget = 0
        morphCompletion = completion
        applyCurrentMorphGeometry(isExpanding: false)
        startMorphDriver()
    }

    private func startMorphDriver() {
        isMorphAnimating = true
        morphLastTimestamp = CACurrentMediaTime()

        if #available(macOS 14.0, *) {
            if morphDisplayLinkObj == nil {
                let proxy = ShelfDisplayLinkProxy(owner: self)
                let link = displayLink(
                    target: proxy,
                    selector: #selector(ShelfDisplayLinkProxy.onDisplayLink(_:))
                )
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                morphDisplayLinkObj = link
            }
            return
        }

        if morphFallbackTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepMorphFrame(timestamp: CACurrentMediaTime())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            morphFallbackTimer = timer
        }
    }

    @available(macOS 14.0, *)
    fileprivate func handleMorphDisplayLink(_ link: CADisplayLink) {
        stepMorphFrame(timestamp: link.timestamp)
    }

    /// 测试观测：当前 120Hz 实时几何形变驱动器或减弱动态效果淡出收起动画是否活跃。
    var isMorphAnimatingForTesting: Bool { isMorphAnimating || isFadeCollapsing }

    /// 供动画单测与抽帧探针直接推进物理步长（与真实 120Hz DisplayLink 100% 同一条执行路径）。
    func stepMorphForTesting(dt: CGFloat) {
        guard isMorphAnimating else { return }
        advanceMorphPhysics(dt: dt)
    }

    private func stepMorphFrame(timestamp: CFTimeInterval) {
        guard isMorphAnimating else {
            stopMorphDriver()
            return
        }
        let dt: CGFloat
        if morphLastTimestamp > 0, timestamp > morphLastTimestamp {
            dt = CGFloat(timestamp - morphLastTimestamp)
        } else {
            dt = 1.0 / 120.0
        }
        morphLastTimestamp = timestamp
        advanceMorphPhysics(dt: dt)
    }

    private func advanceMorphPhysics(dt: CGFloat) {
        let isExpanding = morphTarget > 0.5
        if isExpanding {
            // 优雅灵动的临界阻尼偏柔张力（ζ≈0.94，零廉价回弹）：双翼先舒展、下巴液态跟进，~290ms 丝滑停泊。
            morphWidthSpring.step(target: 1, stiffness: 380, damping: 37.0, dt: dt)
            morphHeightSpring.step(target: 1, stiffness: 305, damping: 33.5, dt: dt)
        } else {
            // 退出比进入更快 ~28%（Impeccable 动效铁律）：下巴率先优雅收束，双翼顺势融回物理刘海，~200ms 干净隐身。
            morphHeightSpring.step(target: 0, stiffness: 560, damping: 45.5, dt: dt)
            morphWidthSpring.step(target: 0, stiffness: 450, damping: 40.5, dt: dt)
        }

        applyCurrentMorphGeometry(isExpanding: isExpanding)

        if morphWidthSpring.isSettled(near: morphTarget)
            && morphHeightSpring.isSettled(near: morphTarget)
        {
            morphWidthSpring = ShelfSpring1D(value: morphTarget, velocity: 0)
            morphHeightSpring = ShelfSpring1D(value: morphTarget, velocity: 0)
            applyCurrentMorphGeometry(isExpanding: isExpanding)
            let done = morphCompletion
            morphCompletion = nil
            stopMorphDriver()
            done?()
        }
    }

    /// 四层同频 GPU 编排：壳体轮廓 + 动态投影光晕 + 顶栏与装饰 + 可见卡片中心向外微涟漪（零 Layout 触发、零卡片重绘）。
    private func applyCurrentMorphGeometry(isExpanding: Bool) {
        let stageBounds = stageShadowView.bounds
        guard stageBounds.width > 1, stageBounds.height > 1 else { return }

        let wp = max(0, min(1, morphWidthSpring.value))
        let hp = max(0, min(1, morphHeightSpring.value))
        let morphed = TopDockNotchGeometry.morphedSilhouette(
            stageSize: stageBounds.size,
            notchSize: morphNotchSize,
            widthProgress: wp,
            heightProgress: hp,
            expandedEarRadius: Self.earRadius,
            expandedBottomRadius: 20
        )

        func smoothstep(_ x: CGFloat) -> CGFloat {
            let t = max(0, min(1, x))
            return t * t * (3 - 2 * t)
        }

        func easeOutCubic(_ x: CGFloat) -> CGFloat {
            let t = max(0, min(1, x))
            let inv = 1 - t
            return 1 - inv * inv * inv
        }

        // Layer 1：壳体透明度与动态环境阴影（随浮出高度自然呼吸铺开，收起时先收薄归零再无痕融回刘海）。
        let maxAxis = max(wp, hp)
        let minAxis = min(wp, hp)
        let shellOpacity: Float = isExpanding
            ? Float(smoothstep(maxAxis / 0.16))
            : Float(smoothstep(maxAxis / 0.22))
        let depthEase = easeOutCubic(minAxis)
        let dynamicShadowOpacity = baseShadowOpacity * Float(depthEase)
        let borderOpacity = Float(smoothstep((maxAxis - 0.08) / 0.35))

        // Layer 2：顶部折射光带与晾衣绳装饰随高度舒展柔润浮现。
        let decorationOpacity: Float = isExpanding
            ? Float(smoothstep((hp - 0.22) / 0.48))
            : Float(smoothstep((hp - 0.42) / 0.50))

        // Layer 3：前景顶栏与导航层先于卡片优雅就位，关闭时顺势微提收束（不生硬熄灯）。
        let chromeProgress: CGFloat = isExpanding
            ? easeOutCubic((minAxis - 0.14) / 0.50)
            : smoothstep((hp - 0.46) / 0.54)
        let contentScale: CGFloat = isExpanding
            ? (0.986 + 0.014 * chromeProgress)
            : (0.982 + 0.018 * chromeProgress)
        let contentOffsetY: CGFloat = isExpanding
            ? (-7.0 * (1 - chromeProgress))
            : (-6.0 * (1 - chromeProgress))
        // 以顶缘中点 `(midX, 0)` 为锚点做极克制的微缩，使前景永远严格对齐物理刘海中轴。
        let anchorX = stageBounds.midX
        var contentTransform = CATransform3DIdentity
        contentTransform = CATransform3DTranslate(
            contentTransform,
            anchorX * (1 - contentScale),
            contentOffsetY,
            0
        )
        contentTransform = CATransform3DScale(contentTransform, contentScale, contentScale, 1)

        // Layer 4：可见卡片中心向外对称微涟漪揭幕 / 反向柔润聚合。
        let cardsRevealProgress: CGFloat = isExpanding
            ? max(0, min(1, (hp - 0.24) / 0.68))
            : max(0, min(1, (hp - 0.52) / 0.48))
        let isRestingExpanded = wp >= 0.999 && hp >= 0.999

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageMaskLayer.frame = stageBounds
        stageMaskLayer.path = morphed.path
        stageBorderLayer.frame = stageBounds
        stageBorderLayer.path = morphed.path
        stageBorderLayer.opacity = borderOpacity
        stageShadowView.layer?.shadowPath = morphed.path
        stageShadowView.layer?.shadowOpacity = dynamicShadowOpacity
        // 形变期固定 shadowRadius 与 shadowOffset，仅驱动透明度：避免 120Hz 每帧重算 920×300 高斯阴影离屏面。
        if stageShadowView.layer?.shadowRadius != baseShadowRadius {
            stageShadowView.layer?.shadowRadius = baseShadowRadius
        }
        let targetShadowOffset = CGSize(width: 0, height: baseShadowOffsetY)
        if stageShadowView.layer?.shadowOffset != targetShadowOffset {
            stageShadowView.layer?.shadowOffset = targetShadowOffset
        }
        stageShadowView.layer?.transform = CATransform3DIdentity
        stageShadowView.layer?.opacity = shellOpacity
        decorationView.layer?.opacity = decorationOpacity
        contentOverlayView.layer?.opacity = Float(chromeProgress)
        contentOverlayView.layer?.transform = isRestingExpanded ? CATransform3DIdentity : contentTransform

        if isRestingExpanded {
            cardsContainer.resetRevealChoreography()
        } else {
            let viewportCenterX = scrollView.contentView.bounds.midX
            cardsContainer.applyRevealChoreography(
                progress: cardsRevealProgress,
                isExpanding: isExpanding,
                viewportCenterX: viewportCenterX
            )
        }
        CATransaction.commit()
    }

    // MARK: 绑定与主题

    func bind(controller: TopDockShelfController) {
        self.controller = controller
        reloadContent(preserveScroll: false)
    }

    func applyTheme(_ newTheme: TopDockShelfTheme) {
        let shouldAnimate =
            newTheme != theme
            && window != nil
            && !ShelfMotion.reducesMotion
        if shouldAnimate, let layer {
            // 三套主题之间用 0.18s 柔和淡变过渡，绝不生硬跳变。
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.18
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(transition, forKey: "shelf-theme-fade")
        }

        theme = newTheme
        lastRenderedSnapshotKey = nil
        appearance = newTheme == .obsidian ? NSAppearance(named: .darkAqua) : nil
        effectView.isHidden = newTheme != .liquidGlass
        // 液态玻璃主题保留真实 NSVisualEffectView 作为实时模糊底，
        // 上层 fillView 叠一层清透液态玻璃染色膜（同源 AnShotTheme.GlassPalette），彻底消除浑浊发灰。
        fillView.isHidden = false
        fillView.theme = newTheme
        decorationView.theme = newTheme
        emptyStateView.theme = newTheme
        statsBadge.theme = newTheme
        statsBadge.isHidden = true
        updateChromeInk()
        reloadContent(preserveScroll: false)
        needsLayout = true
        needsDisplay = true
    }

    private func updateChromeInk() {
        let palette = currentPalette()
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        titleLabel.textColor = palette.secondaryInk
        antiTouchBadgeLabel.textColor = palette.tertiaryInk
        divider.theme = theme
        actionDivider.theme = theme
        stageBorderLayer.strokeColor = palette.panelBorder.cgColor
        baseShadowOpacity = dark ? 0.48 : 0.18
        baseShadowRadius = dark ? 18 : 15
        baseShadowOffsetY = -6
        stageShadowView.layer?.shadowColor = NSColor.black.cgColor
        stageShadowView.layer?.shadowOpacity = baseShadowOpacity
        stageShadowView.layer?.shadowRadius = baseShadowRadius
        stageShadowView.layer?.shadowOffset = CGSize(width: 0, height: baseShadowOffsetY)
        searchCapsule.appearance = theme == .obsidian ? NSAppearance(named: .darkAqua) : nil
        searchCapsule.refreshColors()
        emptyStateView.needsDisplay = true
        themeMenuButton?.needsDisplay = true
        themeMenuButton?.needsLayout = true
        filterBar.needsDisplay = true
        needsDisplay = true
    }

    private func currentPalette() -> ShelfPalette {
        ShelfPalette.resolve(
            theme: theme,
            isDark: AnShotTheme.isDark(for: effectiveAppearance)
        )
    }

    // MARK: 顶栏

    private func configureTopBar() {
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8

        notchLeadingRow.orientation = .horizontal
        notchLeadingRow.alignment = .centerY
        notchLeadingRow.spacing = 8
        notchLeadingRow.isHidden = true

        notchTrailingRow.orientation = .horizontal
        notchTrailingRow.alignment = .centerY
        notchTrailingRow.spacing = 6
        notchTrailingRow.isHidden = true

        notchFilterRow.orientation = .horizontal
        notchFilterRow.alignment = .centerY
        notchFilterRow.spacing = 8
        notchFilterRow.isHidden = true

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        antiTouchBadgeLabel.font = .systemFont(ofSize: 10, weight: .medium)
        antiTouchBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        antiTouchBadgeLabel.isHidden = true

        filterBar.onSelect = { [weak self] kind in
            self?.controller?.selectKind(kind)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        searchField.placeholderString = "搜索"
        searchField.font = .systemFont(ofSize: 11)
        searchField.controlSize = .small
        // 只走 delegate 的 controlTextDidChange：再叠一层 action 会让每个
        // 字符重建两遍卡片列表。
        searchField.delegate = self
        searchCapsule.translatesAutoresizingMaskIntoConstraints = false
        searchCapsule.widthAnchor.constraint(equalToConstant: 126).isActive = true
        searchCapsule.heightAnchor.constraint(equalToConstant: 24).isActive = true

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        actionDivider.translatesAutoresizingMaskIntoConstraints = false
        actionDivider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        actionDivider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        // 将原 3 个含义隐晦的纯图标主题钮收敛为 1 个带中文菜单与勾选态的外观切换入口。
        themeStack.orientation = .horizontal
        themeStack.alignment = .centerY
        themeStack.spacing = 2
        let themePicker = ShelfPillButton(title: "", symbolName: theme.symbolName, style: .icon)
        themePicker.toolTip = "切换外观主题（当前：\(theme.displayName)）"
        themePicker.onPress = { [weak self, weak themePicker] in
            guard let self, let anchor = themePicker else { return }
            self.presentThemePickerMenu(from: anchor)
        }
        themeMenuButton = themePicker
        themeStack.addArrangedSubview(themePicker)

        actionStack.orientation = .horizontal
        actionStack.alignment = .centerY
        actionStack.spacing = 2

        let note = ShelfPillButton(title: "", symbolName: "plus", style: .icon)
        note.toolTip = "新建便签"
        note.onPress = { [weak self] in
            self?.controller?.beginNoteComposition()
        }
        noteButton = note
        actionStack.addArrangedSubview(note)

        let pin = ShelfPillButton(title: "", symbolName: "pin", style: .icon)
        pin.toolTip = "锁住常开"
        pin.onPress = { [weak self] in
            self?.controller?.togglePinnedOpen()
        }
        pinButton = pin
        actionStack.addArrangedSubview(pin)

        let clear = ShelfPillButton(title: "", symbolName: "trash", style: .icon)
        clear.toolTip = "清空未置顶条目…"
        clear.onPress = { [weak self] in
            self?.controller?.confirmAndClearShelf()
        }
        clearButton = clear
        actionStack.addArrangedSubview(clear)

        let settings = ShelfPillButton(title: "", symbolName: "gearshape", style: .icon)
        settings.toolTip = "暂存坞设置"
        settings.onPress = { [weak self] in
            self?.controller?.openShelfSettings()
        }
        settingsButton = settings
        actionStack.addArrangedSubview(settings)

        applyHeaderLayoutMode(hasNotch: notchTopInset > 0)
    }

    /// 根据是否存在物理刘海动态切换顶栏编排：
    /// - **刘海屏**：物理刘海左侧放标题+防误触微标，右侧放主题+快捷操作（中间净空给硬件摄像头），下方放筛选与搜索；
    /// - **无刘海屏**：紧凑单行一体化顶栏。
    private func applyHeaderLayoutMode(hasNotch: Bool) {
        let shouldUseNotch = hasNotch
        if isUsingNotchHeaderLayout == shouldUseNotch && (!topBar.arrangedSubviews.isEmpty || !notchLeadingRow.arrangedSubviews.isEmpty) {
            return
        }
        isUsingNotchHeaderLayout = shouldUseNotch

        for stack in [topBar, notchLeadingRow, notchTrailingRow, notchFilterRow] {
            for view in stack.arrangedSubviews {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }

        if shouldUseNotch {
            topBar.isHidden = true
            notchLeadingRow.isHidden = false
            notchTrailingRow.isHidden = false
            notchFilterRow.isHidden = false

            notchLeadingRow.addArrangedSubview(titleLabel)
            notchLeadingRow.addArrangedSubview(antiTouchBadgeLabel)

            notchTrailingRow.addArrangedSubview(themeStack)
            notchTrailingRow.addArrangedSubview(actionDivider)
            notchTrailingRow.addArrangedSubview(actionStack)

            let filterSpacer = NSView()
            filterSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            filterSpacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            notchFilterRow.addArrangedSubview(filterBar)
            notchFilterRow.addArrangedSubview(filterSpacer)
            notchFilterRow.addArrangedSubview(searchCapsule)
        } else {
            topBar.isHidden = false
            notchLeadingRow.isHidden = true
            notchTrailingRow.isHidden = true
            notchFilterRow.isHidden = true

            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

            topBar.addArrangedSubview(titleLabel)
            topBar.addArrangedSubview(filterBar)
            topBar.addArrangedSubview(spacer)
            topBar.addArrangedSubview(searchCapsule)
            topBar.addArrangedSubview(divider)
            topBar.addArrangedSubview(themeStack)
            topBar.addArrangedSubview(actionDivider)
            topBar.addArrangedSubview(actionStack)
            topBar.setCustomSpacing(10, after: titleLabel)
            topBar.setCustomSpacing(8, after: searchCapsule)
            topBar.setCustomSpacing(6, after: divider)
            topBar.setCustomSpacing(6, after: themeStack)
            topBar.setCustomSpacing(6, after: actionDivider)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        controller?.updateSearchQuery(searchField.stringValue)
    }

    // MARK: 布局

    override func layout() {
        super.layout()

        // 仅当视图外框足以容纳投影边距时才留白，兼容离屏渲染单视图尺寸。
        let padX: CGFloat = bounds.width > 360 ? Self.horizontalShadowPad : 0
        let padBottom: CGFloat = bounds.height > 200 ? Self.bottomShadowPad : 0
        let stageFrame = NSRect(
            x: padX,
            y: 0,
            width: max(0, bounds.width - padX * 2),
            height: max(0, bounds.height - padBottom)
        )
        // 注意：动画期间 `stageShadowView.layer.transform` 可能非单位矩阵，
        // 只在尺寸变更时重设 bounds/position，避免打断进行中的 GPU 弹簧动画。
        if stageShadowView.bounds.size != stageFrame.size
            || stageShadowView.frame.origin != stageFrame.origin
        {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let savedTransform = stageShadowView.layer?.transform ?? CATransform3DIdentity
            stageShadowView.layer?.transform = CATransform3DIdentity
            stageShadowView.frame = stageFrame
            stageShadowView.layer?.transform = savedTransform
            CATransaction.commit()
        }

        if stageShadowView.frame != lastTrackedStageFrame {
            lastTrackedStageFrame = stageShadowView.frame
            updateTrackingAreas()
        }

        let stageBounds = NSRect(origin: .zero, size: stageFrame.size)
        stageClipView.frame = stageBounds
        effectView.frame = stageBounds
        fillView.frame = stageBounds
        decorationView.frame = stageBounds
        contentOverlayView.frame = stageBounds

        if !isMorphAnimating {
            applyCurrentMorphGeometry(isExpanding: morphTarget > 0.5)
        }

        let hasNotch = notchTopInset > 0
        applyHeaderLayoutMode(hasNotch: hasNotch)

        let horizontalInset: CGFloat = Self.earRadius + 14
        var contentTop: CGFloat
        if hasNotch {
            // 刘海左右对称眉区：严格避开居中 ~220pt 物理刘海摄像头区
            let wingGap: CGFloat = 120 // 距中轴线左右各留 120pt（总 240pt 绝对净空覆盖一切 MacBook 刘海）
            let leadingWidth = max(60, stageBounds.midX - wingGap - horizontalInset)
            let notchRowY = max(2, (notchTopInset - 26) / 2)
            notchLeadingRow.frame = NSRect(
                x: horizontalInset,
                y: notchRowY,
                width: leadingWidth,
                height: 26
            )
            notchLeadingRow.layoutSubtreeIfNeeded()

            let trailingSize = notchTrailingRow.fittingSize
            let trailingWidth = min(max(120, trailingSize.width), max(120, stageBounds.midX - wingGap - horizontalInset))
            notchTrailingRow.frame = NSRect(
                x: stageBounds.width - horizontalInset - trailingWidth,
                y: notchRowY,
                width: trailingWidth,
                height: 26
            )
            notchTrailingRow.layoutSubtreeIfNeeded()

            let filterY = notchTopInset + 4
            notchFilterRow.frame = NSRect(
                x: horizontalInset,
                y: filterY,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 26
            )
            notchFilterRow.layoutSubtreeIfNeeded()
            contentTop = filterY + 32
        } else {
            topBar.frame = NSRect(
                x: horizontalInset,
                y: 10,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 28
            )
            topBar.layoutSubtreeIfNeeded()
            contentTop = 44
        }

        collectionBar.frame = NSRect(
            x: horizontalInset,
            y: contentTop,
            width: max(0, stageBounds.width - horizontalInset * 2),
            height: 24
        )
        collectionBar.layoutSubtreeIfNeeded()
        contentTop += 28

        if !composer.isHidden {
            composer.frame = NSRect(
                x: horizontalInset,
                y: contentTop,
                width: max(0, stageBounds.width - horizontalInset * 2),
                height: 30
            )
            contentTop += 36
        }

        scrollView.frame = NSRect(
            x: Self.earRadius + 6,
            y: contentTop,
            width: max(0, stageBounds.width - (Self.earRadius + 6) * 2),
            height: max(0, stageBounds.height - contentTop - 8)
        )
        scrollView.layoutSubtreeIfNeeded()
        decorationView.ropeY = contentTop + 12

        emptyStateView.frame = NSRect(
            x: Self.earRadius + 24,
            y: contentTop,
            width: max(0, stageBounds.width - (Self.earRadius + 24) * 2),
            height: max(0, stageBounds.height - contentTop - 10)
        )

        let badgeSize = statsBadge.preferredSize()
        statsBadge.frame = NSRect(
            x: stageBounds.width - Self.earRadius - badgeSize.width - 16,
            y: stageBounds.height - badgeSize.height - 12,
            width: badgeSize.width,
            height: badgeSize.height
        )

        layoutDocument()
    }

    private func layoutDocument() {
        let clipSize = scrollView.contentSize
        let contentWidth = max(cardsContainer.requiredWidth(), clipSize.width)
        let contentHeight = clipSize.height
        let targetFrame = NSRect(
            x: 0,
            y: 0,
            width: contentWidth,
            height: contentHeight
        )
        if cardsContainer.frame != targetFrame {
            cardsContainer.frame = targetFrame
            cardsContainer.needsLayout = true
        }
        if cardsContainer.needsLayout {
            cardsContainer.layoutSubtreeIfNeeded()
        }
        let maxX = max(0, contentWidth - scrollView.contentView.bounds.width)
        if scrollView.contentView.bounds.origin.x > maxX {
            scrollView.contentView.scroll(to: NSPoint(x: maxX, y: 0))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeInk()
        needsDisplay = true
        cardsContainer.invalidateAllCardVisuals()
    }

    // MARK: 内容刷新

    func reloadContent(preserveScroll: Bool = true, animateFilterChange: Bool = false) {
        guard let controller else { return }
        let previousX = scrollView.contentView.bounds.origin.x
        let items = controller.filteredItemsForDisplay()
        let totalCount = controller.store.items.count
        let pinnedCount = controller.store.items.filter(\.isPinned).count
        let favoritesCount = controller.store.items.filter(\.isFavorite).count
        let collectionsWithCount = controller.store.collections.map {
            (collection: $0, count: controller.store.itemCount(inCollection: $0.id))
        }

        // 计算轻量内容指纹：再次展开时若数据、筛选与外观状态未变化，直接零重建复用现有卡片树（首帧 < 0.5ms）。
        let scopeDigest: String
        switch controller.selectedScope {
        case .all: scopeDigest = "all"
        case .favorites: scopeDigest = "fav"
        case .pinned: scopeDigest = "pin"
        case .collection(let id): scopeDigest = "col:\(id.uuidString)"
        }
        let collectionDigest = collectionsWithCount.map {
            "\($0.collection.id.uuidString)|\($0.collection.name)|\($0.collection.colorHex)|\($0.count)"
        }.joined(separator: ",")
        let itemDigest = items.map { item in
            let colStr = item.collectionIDs.map(\.uuidString).joined(separator: ".")
            let usedStamp = Int((item.lastUsedAt?.timeIntervalSinceReferenceDate ?? 0).rounded())
            return "\(item.id.uuidString)|\(item.isPinned ? 1 : 0)|\(item.isFavorite ? 1 : 0)|\(colStr)|\(usedStamp)|\(item.title)|\(item.tags.joined(separator: ","))|\(item.contentSignature)"
        }.joined(separator: ";")
        let snapshotKey = [
            theme.rawValue,
            scopeDigest,
            collectionDigest,
            controller.selectedKind?.rawValue ?? "all",
            controller.searchQuery,
            "\(totalCount):\(pinnedCount):\(favoritesCount)",
            controller.isPinnedOpen ? "1" : "0",
            controller.preferences.antiAccidentalTouch ? "1" : "0",
            controller.preferences.antiAccidentalModifier.rawValue,
            itemDigest,
        ].joined(separator: "#")

        if !animateFilterChange, snapshotKey == lastRenderedSnapshotKey {
            if !preserveScroll {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)
            cardsContainer.alphaValue = 1
            return
        }
        lastRenderedSnapshotKey = snapshotKey

        cardsContainer.topInset = theme == .clothesline ? 10 : 6
        cardsContainer.setItems(items, theme: theme, controller: controller) { [weak self] index in
            self?.rotationDegrees(for: index) ?? 0
        }
        emptyStateView.isHidden = !items.isEmpty
        titleLabel.stringValue = totalCount > 0 ? "暂存坞 · \(totalCount)" : "暂存坞"
        if controller.preferences.antiAccidentalTouch {
            antiTouchBadgeLabel.stringValue = "\(controller.preferences.antiAccidentalModifier.symbol) 防误触"
            antiTouchBadgeLabel.isHidden = false
        } else {
            antiTouchBadgeLabel.isHidden = true
        }

        updateFilterSelection(animated: animateFilterChange)
        collectionBar.update(
            selectedScope: controller.selectedScope,
            favoritesCount: favoritesCount,
            pinnedCount: pinnedCount,
            collections: collectionsWithCount
        )
        updateThemeSelection()
        updatePinAppearance()
        statsBadge.count = totalCount
        statsBadge.pinnedCount = pinnedCount

        needsLayout = true
        layoutSubtreeIfNeeded()

        let maxX = max(0, cardsContainer.frame.width - scrollView.contentView.bounds.width)
        let targetX = preserveScroll ? min(previousX, maxX) : 0
        scrollView.stopAllMomentumAndPhysics()
        scrollView.contentView.scroll(to: NSPoint(x: targetX, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        cardsContainer.syncVisibleCards(for: scrollView.contentView.bounds)

        // 切换分类时卡片区从极淡状态交叉浮现，避免整排卡片瞬间闪跳。
        if animateFilterChange, !ShelfMotion.reducesMotion, window != nil {
            cardsContainer.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = ShelfMotion.timingFunction(ShelfMotion.snappy)
                cardsContainer.animator().alphaValue = 1
            }
        } else {
            cardsContainer.alphaValue = 1
        }
    }

    private func rotationDegrees(for index: Int) -> CGFloat {
        guard theme == .clothesline else { return 0 }
        let pattern: [CGFloat] = [-1.0, 0.8, -0.5, 1.1, -0.7, 0.6]
        return pattern[index % pattern.count]
    }

    func updateFilterSelection(animated: Bool = false) {
        filterBar.apply(selectedKind: controller?.selectedKind, animated: animated)
    }

    private func updateThemeSelection() {
        themeMenuButton?.update(title: "", symbolName: theme.symbolName)
        themeMenuButton?.toolTip = "切换外观主题（当前：\(theme.displayName)）"
    }

    private func presentThemePickerMenu(from anchor: NSView) {
        let menu = NSMenu(title: "暂存坞外观主题")
        for option in TopDockShelfTheme.allCases {
            let item = ShelfMenuAction(title: option.displayName, symbolName: option.symbolName) { [weak self] in
                self?.controller?.selectTheme(option)
            }
            item.state = (option == self.theme) ? .on : .off
            menu.addItem(item)
        }
        controller?.pushInteractionLock()
        defer { controller?.popInteractionLock() }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    func updatePinAppearance() {
        let pinned = controller?.isPinnedOpen ?? false
        pinButton?.isSelectedStyle = pinned
        pinButton?.update(title: "", symbolName: pinned ? "pin.fill" : "pin")
    }

    // MARK: 便签输入

    var isNoteComposerVisible: Bool { !composer.isHidden }

    func showNoteComposer() {
        if composer.isHidden {
            composer.isHidden = false
            composer.reset()
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        composer.focus(in: window)
    }

    func hideNoteComposer() {
        guard !composer.isHidden else { return }
        composer.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    // MARK: 面板悬停与命中穿透

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard stageShadowView.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        // 光标位于面板壳体空白边距处滚动时同样转发到卡片横向滚动区，消除滑动死角。
        scrollView.scrollWheel(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // 注意：绝不传 `.inVisibleRect`（否则 AppKit 会忽略 rect 参数，把左右 18pt / 底部 22pt 透明阴影留白也误算成悬停区）。
        let trackRect = visibleStageFrame
        let area = NSTrackingArea(
            rect: trackRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        cardsContainer.clearAllHoverStates()
        onHoverChanged?(false)
    }

    /// 供测试观测：当前面板卡片容器中实际在内存里创建的卡片视图数。
    var liveCardViewCountForTesting: Int {
        cardsContainer.liveCardViewCountForTesting
    }

    /// 休眠释放前卸载全部可见卡片纹理与视图，防止离屏位图延迟回收。
    func releaseCardSurfacesForIdle() {
        scrollView.stopAllMomentumAndPhysics()
        cardsContainer.releaseAllMountedCards()
        lastRenderedSnapshotKey = nil
    }

    /// 清空卡片区全部悬停态（面板收起或鼠标滑离时调用；绝不在此处强杀进行中的滚动惯性）。
    func clearCardHoverStates() {
        cardsContainer.clearAllHoverStates()
    }

    /// 查找指定分组在顶部胶囊条中的芯片视图（用于弹出轻量内联编辑气泡）。
    func collectionChipView(for id: UUID) -> NSView? {
        collectionBar.chipView(forCollectionID: id)
    }
}

/// 顶栏的极细竖分割线。
final class ShelfDividerView: NSView {
    var theme: TopDockShelfTheme = .liquidGlass {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = ShelfPalette.resolve(theme: theme, isDark: dark)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: bounds.midX, y: 1))
        path.line(to: NSPoint(x: bounds.midX, y: bounds.height - 1))
        path.lineWidth = 1
        palette.panelBorder.withAlphaComponent(0.7).setStroke()
        path.stroke()
    }
}

// MARK: - 窗口

/// 暂存坞面板窗口：非激活浮层，仅在点击搜索框/便签框时按需成为 keyWindow，绝不在点卡片时抢夺用户输入框焦点。
final class ShelfPanelWindow: NSPanel {

    var onEscape: (() -> Void)?

    /// 自动粘贴 `⌘V` 投递窗口期内临时禁止成为 keyWindow，杜绝刚交还焦点又被面板截胡。
    var suppressKeyWindow: Bool = false

    override var canBecomeKey: Bool { !suppressKeyWindow }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// 顶边触发条窗口：永远不成为 key，只负责把悬停事件交给视图。
final class ShelfTriggerWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - 控制器

/// 顶边灵动暂存坞控制器。
///
/// 公开接入面：
/// ```swift
/// let preferences = TopDockShelfPreferences()
/// let controller = TopDockShelfController(store: store, preferences: preferences)
/// controller.onPinImage = { image, url in /* 交给贴图流程 */ }
/// controller.syncWithPreferences()          // 启动 / 设置变更后调用
/// controller.pushScreenshot(fileURL: url, title: "截图")
/// controller.toggleShelf()                  // 快捷键入口
/// controller.discard()                      // 停用 / 退出时调用
/// ```
@MainActor
public final class TopDockShelfController {

    // MARK: 公开回调

    /// 「钉在屏幕上」回调：把图片交给主程序的贴图流程。
    public var onPinImage: ((CGImage, URL?) -> Void)?

    /// 点击顶栏设置图标时的回调（打开设置窗口并定位至「暂存坞」页）。
    public var onOpenSettings: (() -> Void)?

    /// 右键「局域网直传给手机」回调：把原图或本地文件/文件夹登记到局域网流式下载列表。
    public var onShareToLANTransfer: ((ShelfClipboardItem) -> Void)?

    /// 右键「发送到附近 LocalSend 设备…」回调：按需扫描并发送到局域网 LocalSend 设备。
    public var onSendViaLocalSend: ((ShelfClipboardItem) -> Void)?

    /// 辅助功能权限提供器（测试可注入）。
    var accessibilityTrustProvider: @MainActor () -> Bool = { AXIsProcessTrusted() }

    /// 自动粘贴 `⌘V` 派发注入点（为 `nil` 时走真实 CGEvent 派发；测试注入后不向宿主机发按键）。
    var pasteCommandDispatcher: (@MainActor (_ targetApp: NSRunningApplication?) -> Bool)?

    /// 最近一次卡片激活的结果（测试断言用）。
    private(set) var lastActivationOutcomeForTesting: ShelfCardActivationOutcome?

    // MARK: 依赖

    public let store: ClipboardHistoryStore
    public let preferences: TopDockShelfPreferences

    // MARK: 节拍参数（测试可注入）

    private let hoverExpandDelay: TimeInterval
    private let hoverCollapseDelay: TimeInterval
    private let thumbnailPurgeDelay: TimeInterval

    /// 展开动画时长（Apple snappy 缓出）；测试置 0 以获得同步生命周期。
    var shelfAnimationDuration: TimeInterval = 0.26

    /// 收起动画时长：比展开更利落，形成「拉下柔、收回脆」的节奏对比。
    private var shelfCollapseDuration: TimeInterval {
        shelfAnimationDuration > 0 ? 0.19 : 0
    }

    // MARK: 状态

    /// 当前类型筛选（nil = 全部）。
    private(set) var selectedKind: ClipboardItemKind?

    /// 当前收藏 / 置顶 / 自定义分组筛选范围。
    private(set) var selectedScope: ShelfScopeFilter = .all

    /// 当前搜索关键词。
    private(set) var searchQuery = ""

    /// 面板是否可见（逻辑状态；动画结束时与窗口可见性一致）。
    public private(set) var isShelfVisible = false

    /// 是否锁住常开（图钉）。
    public private(set) var isPinnedOpen = false

    /// 缩略图缓存（面板收起 15s 后整体清空）。
    let thumbnailCache = NSCache<NSString, NSImage>()
    /// 已缓存缩略图键集合（防止同一键重复自增导致诊断计数漂移）。
    private var cachedThumbnailKeySet: Set<String> = []
    /// 受控缩略图解码队列：最大并发严格限制为 2，彻底杜绝全局并发队列线程暴涨与多路原图解码堆膨胀。
    private let thumbnailOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.anshot.shelf.thumbnail"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// 在途缩略图任务记录（用于卡片滑出视口或休眠时立即取消，避免浪费线程与内存）。
    private struct InFlightThumbnailTask {
        let operation: Operation
        let cancelFlag: ShelfAtomicCancelFlag
        var callbacks: [@MainActor (Bool) -> Void]
    }
    private var inFlightThumbnailTasks: [UUID: InFlightThumbnailTask] = [:]

    private(set) var thumbnailCacheCount = 0
    private(set) var purgeCount = 0
    private(set) var didRequestIdleReclaim = false

    /// 测试期间静音 Toast，避免复制断言时创建额外浮窗。
    var suppressesToast = false

    // MARK: 窗口与定时器

    private var triggerWindow: ShelfTriggerWindow?
    private var panelWindow: ShelfPanelWindow?
    private var rootView: ShelfRootView?
    private var collectionEditorPopover: NSPopover?
    private var collectionEditorDelegateProxy: ShelfPopoverCloseProxy?

    private var hoverExpandTimer: Timer?
    private var collapseTimer: Timer?
    private var purgeTimer: Timer?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalMouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?
    private var globalExternalClickMonitor: Any?
    private var screenParametersObserver: NSObjectProtocol?
    private var workspaceActivationObserver: NSObjectProtocol?
    /// 展开暂存坞之前的最近一个外部活跃应用（用于点击卡片后自动归还焦点并输入粘贴）。
    private weak var previousTargetApplication: NSRunningApplication?

    /// 交互锁：右键菜单 / 便签输入 / 模态标签框期间不允许自动收起。
    private var interactionLockCount = 0
    private var isMouseInsidePanel = false
    private var isMouseInsideTrigger = false
    /// 缓存顶边触发热区最低 Y 阈值（含 10pt 缓冲）：面板未展开时 95% 屏幕下方鼠标移动可 1 次浮点比较直接早退。
    private var cachedTriggerHotMinY: CGFloat = -.greatestFiniteMagnitude

    /// 动画代数令牌：展开/收起中途打断时让旧完成回调自动失效，彻底消除闪烁和迟到 orderOut。
    private var animationGeneration: UInt64 = 0
    /// 是否允许在收起动画途中鼠标移回时无缝打断反弹出（仅自动滑离收起允许；按 Esc/快捷键主动关闭不允许）。
    private var allowsMorphHoverReopen = false

    /// 最近一次展开所对齐的刘海几何（收起时精确缩回同一刘海位置）。
    private var activeNotchGeometry: TopDockNotchGeometry = .fallback(
        in: CGRect(x: 0, y: 0, width: 1440, height: 900)
    )

    /// 当前修饰键提供器（默认读取真实 `NSEvent.modifierFlags`，测试可注入以断言防误触）。
    var modifierFlagsProvider: @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    /// `discard()` 之后的最终态：任何迟到的动画完成回调都不得再建 Timer。
    private var isDiscarded = false

    // MARK: 常量

    /// 壳体内容基础尺寸（不含左右 12pt 刘海耳翼、不含顶部物理刘海预留高度、不含外圈投影留白）。
    private static let panelContentSize = NSSize(width: 860, height: 266)
    private static let fallbackTriggerSize = NSSize(width: 220, height: 8)
    /// 面板可见壳体边缘微容错（剔除 18pt/22pt 透明阴影留白后，仅留 4pt 防止操作边缘按钮误收）。
    private static let panelHitEdgeGrace: CGFloat = 4
    /// 光标明确甩离可见壳体超过此距离（pt）时，零等待立刻吸回刘海，手感干净利落。
    private static let quickCollapseDistance: CGFloat = 28

    /// 浮层等级：状态栏之上、非激活；不抢菜单栏焦点。
    private static var shelfLevel: NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    }

    // MARK: 初始化

    /// - Parameters:
    ///   - store: 剪贴板历史存储（注入后可与其他模块共享）。
    ///   - preferences: 持久化偏好。
    ///   - hoverExpandDelay: 悬停展开延时（默认 60ms，既过滤快速滑过菜单栏又几乎瞬时跟手）。
    ///   - hoverCollapseDelay: 移出面板微距缓冲延时（默认 100ms；移出超 28pt 则 0ms 瞬收）。
    ///   - thumbnailPurgeDelay: 收起后缩略图缓存清理延时（默认 15s）。
    public init(
        store: ClipboardHistoryStore,
        preferences: TopDockShelfPreferences,
        hoverExpandDelay: TimeInterval = 0.06,
        hoverCollapseDelay: TimeInterval = 0.10,
        thumbnailPurgeDelay: TimeInterval = 15
    ) {
        self.store = store
        self.preferences = preferences
        self.hoverExpandDelay = max(0, hoverExpandDelay)
        self.hoverCollapseDelay = max(0, hoverCollapseDelay)
        self.thumbnailPurgeDelay = max(0, thumbnailPurgeDelay)

        thumbnailCache.countLimit = 48
        // 缩略图已降采样至 320px，18 MB 上限足够容纳全部 48 张缓存并严格封顶峰值内存。
        thumbnailCache.totalCostLimit = 18 * 1024 * 1024

        store.blacklistMatcher = ClipboardBlacklistMatcher(
            customKeywords: preferences.blacklistKeywords
        )
        store.onChange = { [weak self] in
            self?.handleStoreChange()
        }
    }

    isolated deinit {
        hoverExpandTimer?.invalidate()
        collapseTimer?.invalidate()
        purgeTimer?.invalidate()
        stopModifierMonitors()
        stopMouseMoveMonitors()
        stopExternalClickMonitor()
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }
    }

    // MARK: 公开生命周期

    /// 按偏好同步窗口、轮询与主题。启动与设置变更后调用。
    ///
    /// 总开关关闭时严格保证 0 窗口、0 Timer：触发条、面板、剪贴板轮询
    /// 与缩略图清理定时器全部停止。
    public func syncWithPreferences() {
        isDiscarded = false
        store.blacklistMatcher = ClipboardBlacklistMatcher(
            customKeywords: preferences.blacklistKeywords
        )
        store.updatePolicy(preferences.retentionPolicy)

        guard preferences.isEnabled else {
            teardownWindowsAndTimers()
            return
        }

        store.onChange = { [weak self] in
            self?.handleStoreChange()
        }
        if preferences.monitorClipboard {
            store.startMonitoring()
        } else {
            store.stopMonitoring()
        }
        installScreenParametersObserverIfNeeded()
        installWorkspaceActivationObserverIfNeeded()
        syncTriggerWindow()
        if let rootView {
            rootView.applyTheme(preferences.theme)
        }
    }

    private func installWorkspaceActivationObserverIfNeeded() {
        guard workspaceActivationObserver == nil else { return }
        captureCurrentExternalFrontmostApp()
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app else { return }
                if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    self.previousTargetApplication = app
                }
            }
        }
    }

    private func captureCurrentExternalFrontmostApp() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousTargetApplication = front
        }
    }

    private func installScreenParametersObserverIfNeeded() {
        guard screenParametersObserver == nil else { return }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.preferences.isEnabled else { return }
                self.positionTriggerWindow()
                if let panel = self.panelWindow, self.isShelfVisible {
                    let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
                    self.activeNotchGeometry = geometry
                    self.rootView?.updateNotchTopInset(geometry.notchSafeTopInset)
                    self.positionPanel(panel, geometry: geometry)
                }
            }
        }
    }

    /// 快捷键 / 菜单栏入口：立即展开或收起（不受悬停延时影响）。
    public func toggleShelf() {
        guard preferences.isEnabled else { return }
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        if isShelfVisible {
            hideShelf(allowHoverReopen: false)
        } else {
            showShelf()
        }
    }

    /// 截图产物回调：按偏好自动挂进暂存坞。
    ///
    /// 只引用文件路径并透传可读标题与来源应用名，通过内容哈希与剪贴板轮询无缝去重合并。
    public func pushScreenshot(
        fileURL: URL,
        title: String?,
        sourceAppName: String? = nil
    ) {
        guard preferences.autoAddScreenshots else { return }
        // addImage 内部会触发 onChange；可见面板由 handleStoreChange 统一刷新。
        store.addImage(filePath: fileURL.path, title: title, sourceAppName: sourceAppName)
    }

    /// 停用 / 退出：立即销毁全部窗口与定时器，清空缓存并触发堆回收。
    public func discard() {
        isDiscarded = true
        store.onChange = nil
        teardownWindowsAndTimers()
    }

    // MARK: 面板展开 / 收起

    private func showShelf() {
        guard preferences.isEnabled, !isDiscarded, !isShelfVisible else { return }
        captureCurrentExternalFrontmostApp()
        purgeTimer?.invalidate()
        purgeTimer = nil
        stopModifierMonitors()

        let window = makePanelWindowIfNeeded()
        let geometry = TopDockNotchGeometry.resolve(for: Self.targetScreen())
        activeNotchGeometry = geometry
        rootView?.updateNotchTopInset(geometry.notchSafeTopInset)
        rootView?.reloadContent(preserveScroll: false)
        positionPanel(window, geometry: geometry)

        isShelfVisible = true
        animationGeneration &+= 1
        // 面板顶缘直接贴齐刘海：按真实可见壳体（不含透明阴影留白，含顶边包容判定）同步悬停态。
        if let hitRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveTop(hitRect, point: NSEvent.mouseLocation)
        {
            isMouseInsidePanel = true
        }
        startExternalClickMonitor()

        guard shelfAnimationDuration > 0 else {
            rootView?.resetToExpandedRestingState()
            window.alphaValue = 1
            window.orderFrontRegardless()
            return
        }

        // 窗口外框恒定不缩放，全程由 CoreAnimation 120Hz GPU 弹簧把壳体从物理刘海丝滑长出。
        window.alphaValue = 1
        window.orderFrontRegardless()
        rootView?.playNotchExpandAnimation(
            notchSize: geometry.notchRect.size,
            reducesMotion: ShelfMotion.reducesMotion
        )
    }

    private func hideShelf(allowHoverReopen: Bool = true, immediately: Bool = false) {
        guard isShelfVisible else { return }
        closeCollectionEditorPopover()
        rootView?.clearCardHoverStates()
        isShelfVisible = false
        isMouseInsidePanel = false
        allowsMorphHoverReopen = allowHoverReopen
        collapseTimer?.invalidate()
        collapseTimer = nil
        stopExternalClickMonitor()

        guard let window = panelWindow else {
            scheduleThumbnailPurge()
            return
        }

        // 收起瞬间立刻释放搜索框/便签框焦点并退出 keyWindow，防止收起动画期间拦截键盘事件
        window.makeFirstResponder(nil)
        if window.isKeyWindow {
            window.resignKey()
        }

        animationGeneration &+= 1
        let expectedGeneration = animationGeneration

        guard !immediately, shelfCollapseDuration > 0, let rootView else {
            rootView?.resetToExpandedRestingState()
            window.orderOut(nil)
            window.alphaValue = 1
            scheduleThumbnailPurge()
            return
        }

        let notchSize = activeNotchGeometry.notchRect.size
        rootView.playNotchCollapseAnimation(
            notchSize: notchSize,
            reducesMotion: ShelfMotion.reducesMotion
        ) { [weak self, weak window] in
            guard let self, let window, !self.isDiscarded else { return }
            guard !self.isShelfVisible, self.animationGeneration == expectedGeneration else { return }
            window.orderOut(nil)
            self.allowsMorphHoverReopen = false
            self.rootView?.resetToExpandedRestingState()
            self.scheduleThumbnailPurge()
        }
    }

    // MARK: 收藏级交互

    /// 单击卡片：默认直接输入到用户当前的焦点输入框（自动写剪贴板 + 最近使用置前 + 收起并投递 ⌘V）；
    /// 按住 `⌥` 单击或关闭自动粘贴开关时仅复制到剪贴板。返回是否成功（兼容旧调用点）。
    @discardableResult
    func activateCard(_ item: ShelfClipboardItem, forceCopyOnly: Bool = false) -> Bool {
        activateCardWithOutcome(item, forceCopyOnly: forceCopyOnly) != .failed
    }

    /// 单击卡片并返回精确执行结果（直接输入 / 仅复制 / 缺少辅助功能降级复制 / 失败）。
    @discardableResult
    func activateCardWithOutcome(
        _ item: ShelfClipboardItem,
        forceCopyOnly: Bool = false
    ) -> ShelfCardActivationOutcome {
        guard store.copyItemToPasteboard(item) else {
            lastActivationOutcomeForTesting = .failed
            presentToast("复制失败，来源文件可能已被移动", tone: .warning)
            return .failed
        }

        // 所有类型条目被点击使用后均更新最近使用时间并自动排到最前（置顶项仍在置顶区最前）。
        store.markItemUsed(id: item.id)

        let shouldAutoPaste = preferences.autoPasteOnClick && !forceCopyOnly
        guard shouldAutoPaste else {
            lastActivationOutcomeForTesting = .copiedOnly
            presentToast("已复制到剪贴板", tone: .success)
            return .copiedOnly
        }

        guard accessibilityTrustProvider() else {
            lastActivationOutcomeForTesting = .copiedNeedsAccessibility
            presentToast("已复制到剪贴板（在设置中开启辅助功能后点击即可直接输入）", tone: .info)
            return .copiedNeedsAccessibility
        }

        let targetApp = resolvePasteTargetApplication()
        // 记录本次点击前暂存坞是否持有键盘焦点（如刚使用过搜索框）或本进程处于激活态
        let panelWasKey = (panelWindow?.isKeyWindow == true)
            || (panelWindow?.firstResponder is NSText)
            || NSApp.isActive

        // 立刻解除搜索框/便签框焦点并封锁面板再次抢 keyWindow，杜绝 ⌘V 被暂存坞搜索框截胡
        panelWindow?.makeFirstResponder(nil)
        panelWindow?.suppressKeyWindow = true
        if panelWindow?.isKeyWindow == true {
            panelWindow?.resignKey()
        }

        let restorePinnedPanelAfterPaste: Bool
        if isShelfVisible, !isPinnedOpen {
            // 自动粘贴场景必须立刻 orderOut 交还 WindowServer 键盘焦点，绝不能等 190ms 收起动画结束
            hideShelf(allowHoverReopen: false, immediately: true)
            restorePinnedPanelAfterPaste = false
        } else if isShelfVisible, isPinnedOpen, panelWasKey {
            // 钉住模式下若刚用过搜索框，瞬时 orderOut 强迫 WindowServer 将键盘路由还给下层目标输入框
            panelWindow?.orderOut(nil)
            restorePinnedPanelAfterPaste = true
        } else {
            restorePinnedPanelAfterPaste = false
        }

        if let dispatcher = pasteCommandDispatcher {
            let ok = dispatcher(targetApp)
            panelWindow?.suppressKeyWindow = false
            if restorePinnedPanelAfterPaste, isShelfVisible, isPinnedOpen {
                panelWindow?.orderFrontRegardless()
            }
            let outcome: ShelfCardActivationOutcome = ok ? .pastedDirectly : .copiedOnly
            lastActivationOutcomeForTesting = outcome
            // 直接输入到光标处时内容已立即可见，不再弹「已输入到当前位置」打扰；仅回退为仅复制时告知。
            if !ok {
                presentToast("已复制到剪贴板", tone: .success)
            }
            return outcome
        }

        dispatchDirectPaste(
            to: targetApp,
            panelWasKey: panelWasKey,
            restorePinnedPanel: restorePinnedPanelAfterPaste
        )
        lastActivationOutcomeForTesting = .pastedDirectly
        return .pastedDirectly
    }

    private func resolvePasteTargetApplication() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousTargetApplication = front
            return front
        }
        if let prev = previousTargetApplication, !prev.isTerminated {
            return prev
        }
        return nil
    }

    /// 将焦点平滑交还给目标输入框所在应用并投递标准 `⌘V` 快捷键。
    private func dispatchDirectPaste(
        to targetApp: NSRunningApplication?,
        panelWasKey: Bool,
        restorePinnedPanel: Bool
    ) {
        if let targetApp, !targetApp.isTerminated {
            // 若本进程激活过或非激活面板曾抢过 keyWindow，主动把目标应用拉回键盘焦点
            if NSApp.isActive || panelWasKey {
                targetApp.activate(options: [])
            }
        }
        // 非激活且从未抢焦点时仅等 40ms 等剪贴板同步；曾聚焦过搜索框/便签框时等 95ms 让 WindowServer 稳定切回原输入框
        let delayMs: Int = (NSApp.isActive || panelWasKey) ? 95 : 40
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            if let self, let panel = self.panelWindow, panel.isKeyWindow {
                panel.makeFirstResponder(nil)
                panel.resignKey()
            }
            Self.postCommandVKeystroke()
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(70)) { [weak self] in
                guard let self else { return }
                self.panelWindow?.suppressKeyWindow = false
                if restorePinnedPanel, self.isShelfVisible, self.isPinnedOpen {
                    self.panelWindow?.orderFrontRegardless()
                }
            }
        }
    }

    private static func postCommandVKeystroke() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }

    /// 标记条目已被使用（如拖出或贴图后刷新最近使用顺序）。
    func markUsed(_ item: ShelfClipboardItem) {
        store.markItemUsed(id: item.id)
    }

    /// 右键「钉在屏幕上」：读图后交给 `onPinImage` 回调并记为最近使用。
    func pinImageOnScreen(_ item: ShelfClipboardItem) {
        guard item.kind == .image,
            let path = item.imagePath,
            let image = NSImage(contentsOfFile: path)
        else {
            presentToast("无法读取图片，文件可能已被移动", tone: .warning)
            return
        }
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            presentToast("无法读取图片像素", tone: .warning)
            return
        }
        store.markItemUsed(id: item.id)
        onPinImage?(cgImage, URL(fileURLWithPath: path))
    }

    func togglePin(_ item: ShelfClipboardItem) {
        store.togglePin(id: item.id)
    }

    func toggleFavorite(_ item: ShelfClipboardItem) {
        store.toggleFavorite(id: item.id)
    }

    func toggleItem(_ item: ShelfClipboardItem, inCollection collectionID: UUID) {
        store.toggleItem(item.id, inCollection: collectionID)
    }

    func addTag(_ tag: String, to item: ShelfClipboardItem) {
        store.addTag(tag, to: item.id)
    }

    func trash(_ item: ShelfClipboardItem) {
        store.moveToTrash(id: item.id)
    }

    /// 打开设置窗口并定位到「暂存坞」设置页。
    func openShelfSettings() {
        if isShelfVisible, !isPinnedOpen {
            hideShelf(allowHoverReopen: false)
        }
        onOpenSettings?()
    }

    /// 切换分组 / 收藏 / 置顶筛选范围。
    func selectScope(_ scope: ShelfScopeFilter) {
        guard scope != selectedScope else { return }
        selectedScope = scope
        rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
    }

    /// 一键直接新建自定义分组（不弹填写表单），建好后立即在分组芯片下方弹出轻量内联气泡供随时改名与选色点图标。
    @discardableResult
    func createCollectionImmediately(addingItem item: ShelfClipboardItem? = nil) -> ShelfCollection {
        let created = store.createAutoNamedCollection()
        if let item {
            store.addItem(item.id, toCollection: created.id)
        } else {
            selectedScope = .collection(created.id)
            rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
            if let anchor = rootView?.collectionChipView(for: created.id) {
                presentCollectionEditor(for: created, anchorView: anchor)
            }
        }
        return created
    }

    /// 在分组芯片正下方弹出轻量级内联编辑气泡：可直接改名、点纯彩色圆点图标换色或删除分组。
    func presentCollectionEditor(for collection: ShelfCollection, anchorView: NSView) {
        closeCollectionEditorPopover()
        guard anchorView.window != nil else { return }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true

        let editor = ShelfCollectionEditorViewController(
            collection: collection,
            onRename: { [weak self] newName in
                guard let self else { return }
                _ = self.store.updateCollection(id: collection.id, name: newName)
            },
            onColorChange: { [weak self] hex in
                guard let self else { return }
                if let latest = self.store.collection(for: collection.id) {
                    _ = self.store.updateCollection(id: latest.id, name: latest.name, colorHex: hex)
                }
            },
            onDelete: { [weak self] in
                guard let self else { return }
                if let latest = self.store.collection(for: collection.id) {
                    self.deleteCollection(latest)
                }
            },
            onClose: { [weak self] in
                self?.closeCollectionEditorPopover()
            }
        )
        popover.contentViewController = editor
        let proxy = ShelfPopoverCloseProxy { [weak self] in
            guard let self else { return }
            self.collectionEditorPopover = nil
            self.collectionEditorDelegateProxy = nil
            self.popInteractionLock()
        }
        popover.delegate = proxy
        collectionEditorPopover = popover
        collectionEditorDelegateProxy = proxy

        pushInteractionLock()
        NSApp.activate(ignoringOtherApps: true)
        panelWindow?.makeKeyAndOrderFront(nil)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
    }

    private func closeCollectionEditorPopover() {
        guard let popover = collectionEditorPopover else { return }
        collectionEditorPopover = nil
        popover.performClose(nil)
    }

    func updateCollectionColor(_ collection: ShelfCollection, colorHex: String) {
        _ = store.updateCollection(id: collection.id, name: collection.name, colorHex: colorHex)
    }

    func deleteCollection(_ collection: ShelfCollection) {
        if selectedScope == .collection(collection.id) {
            selectedScope = .all
        }
        store.deleteCollection(id: collection.id)
    }

    /// 新建标签输入框（模态；期间锁住自动收起）。
    func promptNewTag(for item: ShelfClipboardItem) {
        pushInteractionLock()
        defer { popInteractionLock() }
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "添加标签"
        alert.informativeText = "为「\(item.displayTitle)」添加一个标签"
        alert.alertStyle = .informational
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "标签名"
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            let tag = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { return }
            store.addTag(tag, to: item.id)
        }
    }

    /// 筛选类型（面板顶栏分段胶囊）。重复点击同一分类不产生无谓刷新。
    func selectKind(_ kind: ClipboardItemKind?) {
        guard kind != selectedKind else { return }
        selectedKind = kind
        rootView?.reloadContent(preserveScroll: false, animateFilterChange: true)
    }

    /// 实时搜索。
    func updateSearchQuery(_ query: String) {
        searchQuery = query
        rootView?.reloadContent(preserveScroll: false)
    }

    /// 切换主题并持久化。
    func selectTheme(_ theme: TopDockShelfTheme) {
        preferences.theme = theme
        rootView?.applyTheme(theme)
    }

    /// 图钉：锁住常开 / 解除锁定。
    func togglePinnedOpen() {
        isPinnedOpen.toggle()
        if isPinnedOpen {
            collapseTimer?.invalidate()
            collapseTimer = nil
        } else if !isMouseInsidePanel, interactionLockCount == 0, isShelfVisible {
            scheduleCollapse()
        }
        rootView?.updatePinAppearance()
    }

    /// 带二次确认的清空入口（顶栏垃圾桶按钮调用，防误触一键清空）。
    func confirmAndClearShelf() {
        pushInteractionLock()
        defer { popInteractionLock() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清空暂存坞未置顶内容？"
        alert.informativeText = "已置顶条目与便签会被保留，其余记录将移入回收站，可在设置中彻底清理。"
        let confirm = alert.addButton(withTitle: "清空")
        confirm.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        clearShelf()
    }

    /// 清空暂存坞（保留置顶条目，其余进回收站）。
    func clearShelf() {
        store.clearAllUnpinned()
        rootView?.reloadContent(preserveScroll: false)
    }

    // MARK: 便签

    func beginNoteComposition() {
        guard preferences.isEnabled else { return }
        if rootView?.isNoteComposerVisible == true {
            rootView?.showNoteComposer()
            return
        }
        if !isShelfVisible {
            showShelf()
        }
        pushInteractionLock()
        rootView?.showNoteComposer()
    }

    func commitNote(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            store.addNote(trimmed)
        }
        rootView?.hideNoteComposer()
        popInteractionLock()
    }

    func cancelNoteComposition() {
        rootView?.hideNoteComposer()
        popInteractionLock()
    }

    // MARK: 查询

    /// 面板当前展示的条目（收藏/置顶/分组范围 + 类型筛选 + 关键词，最近点击使用置前）。
    func filteredItemsForDisplay() -> [ShelfClipboardItem] {
        switch selectedScope {
        case .all:
            return store.filteredItems(kind: selectedKind, query: searchQuery)
        case .favorites:
            return store.filteredItems(kind: selectedKind, query: searchQuery, favoritesOnly: true)
        case .pinned:
            return store.filteredItems(kind: selectedKind, query: searchQuery, pinnedOnly: true)
        case .collection(let id):
            return store.filteredItems(kind: selectedKind, query: searchQuery, collectionID: id)
        }
    }

    /// O(1) 读取已命中内存缓存的缩略图（绝不触发磁盘 I/O 或解码，供滚动主线程零阻塞使用）。
    func cachedThumbnail(for item: ShelfClipboardItem) -> NSImage? {
        let key = "thumb-\(item.id.uuidString)" as NSString
        return thumbnailCache.object(forKey: key)
    }

    /// 异步在受控后台队列（最大并发 2）读取磁盘缩略图或降采样解码，全程包在 `autoreleasepool` 内；
    /// 完成后回到主线程写入缓存并通知目标卡片；解码失败或取消时传 `false` 以便卡片后续重试。
    func requestThumbnailAsync(
        for item: ShelfClipboardItem,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) {
        let keyString = "thumb-\(item.id.uuidString)"
        if thumbnailCache.object(forKey: keyString as NSString) != nil {
            onFinished(true)
            return
        }
        guard let url = item.imageURL else {
            onFinished(false)
            return
        }
        if var existing = inFlightThumbnailTasks[item.id] {
            existing.callbacks.append(onFinished)
            inFlightThumbnailTasks[item.id] = existing
            return
        }
        let itemID = item.id
        let diskCacheURL = store.diskThumbnailURL(for: itemID)
        let cancelFlag = ShelfAtomicCancelFlag()
        let operation = BlockOperation { [weak self] in
            guard !cancelFlag.isCancelled else { return }
            // 优先读取/懒生成 320px 磁盘轻缩略图（~15-25KB JPEG），全程在 autoreleasepool 内立即排空临时缓冲。
            let cgImage = ClipboardHistoryStore.loadOrCreateDiskThumbnailCGImage(
                sourceURL: url,
                cacheURL: diskCacheURL,
                maxPixelSize: 320
            )
            guard !cancelFlag.isCancelled else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let task = self.inFlightThumbnailTasks.removeValue(forKey: itemID) else {
                    return
                }
                guard !self.isDiscarded, !task.cancelFlag.isCancelled else {
                    for callback in task.callbacks {
                        callback(false)
                    }
                    return
                }
                if let cgImage {
                    let image = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    let cost = Self.estimatedCost(of: image)
                    self.thumbnailCache.setObject(image, forKey: keyString as NSString, cost: cost)
                    if self.cachedThumbnailKeySet.insert(keyString).inserted {
                        self.thumbnailCacheCount += 1
                    }
                    for callback in task.callbacks {
                        callback(true)
                    }
                } else {
                    for callback in task.callbacks {
                        callback(false)
                    }
                }
            }
        }
        inFlightThumbnailTasks[itemID] = InFlightThumbnailTask(
            operation: operation,
            cancelFlag: cancelFlag,
            callbacks: [onFinished]
        )
        thumbnailOperationQueue.addOperation(operation)
    }

    /// 取消单张卡片的在途缩略图解码（卡片滑出可视缓冲区时调用）。
    func cancelThumbnailRequest(for itemID: UUID) {
        guard let task = inFlightThumbnailTasks.removeValue(forKey: itemID) else { return }
        task.cancelFlag.cancel()
        task.operation.cancel()
    }

    /// 取消全部在途缩略图解码任务（面板休眠或销毁时调用）。
    private func cancelAllThumbnailRequests() {
        let tasks = inFlightThumbnailTasks.values
        inFlightThumbnailTasks.removeAll()
        for task in tasks {
            task.cancelFlag.cancel()
            task.operation.cancel()
        }
        thumbnailOperationQueue.cancelAllOperations()
    }

    /// 同步缩略图（供离屏快照、测试或兜底路径使用；按条目 id 缓存，收起 15s 后整体清空）。
    func thumbnail(for item: ShelfClipboardItem) -> NSImage? {
        let keyString = "thumb-\(item.id.uuidString)"
        let key = keyString as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        guard let image = store.thumbnail(for: item, maxPixelSize: 320) else { return nil }
        let cost = Self.estimatedCost(of: image)
        thumbnailCache.setObject(image, forKey: key, cost: cost)
        if cachedThumbnailKeySet.insert(keyString).inserted {
            thumbnailCacheCount += 1
        }
        return image
    }

    /// 拖出到其他应用时使用的剪贴板载荷（图片带 PNG + TIFF + 文件 URL）。
    func dragPasteboardItems(for item: ShelfClipboardItem) -> [NSPasteboardItem] {
        switch item.kind {
        case .image:
            if let path = item.imagePath,
                let data = try? Data(contentsOf: URL(fileURLWithPath: path))
            {
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(
                    URL(fileURLWithPath: path).absoluteString,
                    forType: .fileURL
                )
                pasteboardItem.setData(data, forType: .png)
                if let rep = NSBitmapImageRep(data: data),
                    let tiff = rep.tiffRepresentation
                {
                    pasteboardItem.setData(tiff, forType: .tiff)
                }
                return [pasteboardItem]
            }
            return stringPasteboardItems(item.textContent ?? item.displayTitle)

        case .file:
            let urls = item.fileURLs
                .map { URL(fileURLWithPath: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            return urls.map { url in
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(url.absoluteString, forType: .fileURL)
                return pasteboardItem
            }

        case .text, .link, .note:
            return stringPasteboardItems(item.textContent ?? item.title)

        case .color:
            return stringPasteboardItems(item.colorHex ?? item.textContent ?? item.title)
        }
    }

    private func stringPasteboardItems(_ text: String) -> [NSPasteboardItem] {
        guard !text.isEmpty else { return [] }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(text, forType: .string)
        return [pasteboardItem]
    }

    // MARK: 悬停与防误触修饰键

    /// 检查当前修饰键是否满足防误触要求（未开启防误触时恒为 true）。
    private func satisfiesAntiAccidentalModifier(_ flags: NSEvent.ModifierFlags? = nil) -> Bool {
        guard preferences.antiAccidentalTouch else { return true }
        let current = flags ?? modifierFlagsProvider()
        return current.contains(preferences.antiAccidentalModifier.eventFlag)
    }

    private func triggerEntered() {
        guard !isMouseInsideTrigger else { return }
        isMouseInsideTrigger = true
        (triggerWindow?.contentView as? ShelfTriggerView)?.setHovered(true)
        guard preferences.isEnabled, preferences.autoHoverExpand else { return }

        // 若正在播自动收起动画中途光标重入刘海且满足配合键，直接无缝打断收起、保留速度反弹展开。
        if !isShelfVisible,
            allowsMorphHoverReopen,
            rootView?.isMorphAnimatingForTesting == true,
            satisfiesAntiAccidentalModifier(),
            NSApp.modalWindow == nil
        {
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
            stopModifierMonitors()
            showShelf()
            return
        }

        if preferences.antiAccidentalTouch {
            let satisfied = satisfiesAntiAccidentalModifier()
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = !satisfied
            if satisfied {
                // 已主动按住配合键移入刘海：意图 100% 明确，0ms 瞬时破出刘海，零拖沓感。
                hoverExpandTimer?.invalidate()
                hoverExpandTimer = nil
                if !isShelfVisible, NSApp.modalWindow == nil {
                    showShelf()
                }
            } else {
                // 未按配合键：绝不误弹，按需挂起轻量修饰键监听器等待用户补按键。
                hoverExpandTimer?.invalidate()
                hoverExpandTimer = nil
                startModifierMonitors()
            }
            return
        }

        (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
        if hoverExpandDelay <= 0 {
            hoverExpandTimer?.invalidate()
            hoverExpandTimer = nil
            if !isShelfVisible, NSApp.modalWindow == nil {
                showShelf()
            }
        } else {
            scheduleHoverExpand(delay: hoverExpandDelay)
        }
    }

    private func scheduleHoverExpand(delay: TimeInterval) {
        hoverExpandTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverExpandTimer = nil
                guard self.preferences.isEnabled,
                    self.preferences.autoHoverExpand,
                    self.isMouseInsideTrigger,
                    !self.isShelfVisible,
                    self.satisfiesAntiAccidentalModifier(),
                    NSApp.modalWindow == nil
                else { return }
                self.showShelf()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverExpandTimer = timer
    }

    private func triggerExited() {
        guard isMouseInsideTrigger else { return }
        isMouseInsideTrigger = false
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        stopModifierMonitors()
        (triggerWindow?.contentView as? ShelfTriggerView)?.setHovered(false)
        (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
        guard isShelfVisible,
            !isMouseInsidePanel,
            !isPinnedOpen,
            interactionLockCount == 0
        else { return }
        scheduleCollapse()
    }

    /// 仅在鼠标停于刘海且防误触待命时挂载的轻量修饰键监听，移出刘海立刻移除（空闲 0 监听）。
    private func startModifierMonitors() {
        guard globalFlagsMonitor == nil, localFlagsMonitor == nil else { return }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleModifierFlagsChanged(flags)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleModifierFlagsChanged(flags)
            }
            return event
        }
    }

    private func stopModifierMonitors() {
        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = localFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            localFlagsMonitor = nil
        }
    }

    /// 悬停于刘海期间按下指定配合键 → 立刻从刘海生长展开！
    func handleModifierFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        guard preferences.isEnabled,
            preferences.autoHoverExpand,
            preferences.antiAccidentalTouch,
            isMouseInsideTrigger,
            !isShelfVisible,
            NSApp.modalWindow == nil
        else { return }
        if satisfiesAntiAccidentalModifier(flags) {
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
            stopModifierMonitors()
            showShelf()
        }
    }

    private func panelEntered() {
        isMouseInsidePanel = true
        collapseTimer?.invalidate()
        collapseTimer = nil
        // 自动收回动画途中用户反悔把光标移回壳体：立刻无缝打断收起，保留当前瞬时位置与物理速度丝滑弹回。
        if !isShelfVisible,
            allowsMorphHoverReopen,
            rootView?.isMorphAnimatingForTesting == true,
            preferences.isEnabled,
            !isDiscarded
        {
            showShelf()
        }
    }

    private func panelExited() {
        isMouseInsidePanel = false
        rootView?.clearCardHoverStates()
        guard isShelfVisible, !isPinnedOpen, interactionLockCount == 0 else { return }
        scheduleCollapse()
    }

    // MARK: 零延迟事件驱动指针追踪（静止期 0 唤醒 0 CPU）

    private func startMouseMoveMonitors() {
        guard globalMouseMoveMonitor == nil, localMouseMoveMonitor == nil else { return }
        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self else { return }
                // 极速早退：未展开、不在触发区且不在收起形变中途时，鼠标位于屏幕下方 95% 办公区直接跳过命中计算。
                if !self.isShelfVisible
                    && !self.isMouseInsideTrigger
                    && !(self.allowsMorphHoverReopen && self.rootView?.isMorphAnimatingForTesting == true)
                    && location.y < self.cachedTriggerHotMinY
                {
                    return
                }
                self.handlePointerMoved(to: location)
            }
        }
        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isShelfVisible
                    && !self.isMouseInsideTrigger
                    && !(self.allowsMorphHoverReopen && self.rootView?.isMorphAnimatingForTesting == true)
                    && location.y < self.cachedTriggerHotMinY
                {
                    return
                }
                self.handlePointerMoved(to: location)
            }
            return event
        }
    }

    private func stopMouseMoveMonitors() {
        if let monitor = globalMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMoveMonitor = nil
        }
        if let monitor = localMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMoveMonitor = nil
        }
    }

    /// 面板展开时监听外部点击：点向任意外部窗口/桌面立刻 0ms 干脆收回刘海。
    private func startExternalClickMonitor() {
        guard globalExternalClickMonitor == nil else { return }
        globalExternalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                self?.handleExternalClick(at: location)
            }
        }
    }

    private func stopExternalClickMonitor() {
        if let monitor = globalExternalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalExternalClickMonitor = nil
        }
    }

    private func handleExternalClick(at screenPoint: NSPoint) {
        guard isShelfVisible, !isPinnedOpen, interactionLockCount == 0 else { return }
        if let hitRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveTop(hitRect, point: screenPoint)
        {
            return
        }
        hideShelf()
    }

    /// 精准事件驱动悬停判定：剔除透明阴影留白、修复屏幕最顶沿 `y == maxY` 盲区，并支持果断移出瞬收与中途反悔打断。
    func handlePointerMoved(to screenPoint: NSPoint) {
        guard preferences.isEnabled, !isDiscarded else { return }

        let triggerRect = activeTriggerHitRect()
        let inTrigger = Self.rectContainsInclusiveTop(triggerRect, point: screenPoint)

        if isShelfVisible {
            let panelRect = visiblePanelHitRect()
            let inPanel = panelRect.map { Self.rectContainsInclusiveTop($0, point: screenPoint) } ?? false
            isMouseInsideTrigger = inTrigger

            if inPanel || inTrigger {
                if !isMouseInsidePanel || collapseTimer != nil {
                    panelEntered()
                }
                return
            }

            // 光标已明确离开真实可见壳体（不含透明阴影留白）
            isMouseInsidePanel = false
            guard !isPinnedOpen, interactionLockCount == 0 else { return }
            let outsideDistance = panelRect.map {
                Self.distanceOutsideInclusiveTop($0, point: screenPoint)
            } ?? Self.quickCollapseDistance
            if outsideDistance >= Self.quickCollapseDistance {
                // 果断甩出面板区 > 28pt：零延迟立刻干脆吸回刘海。
                hideShelf()
            } else if collapseTimer == nil {
                // 仅微离壳体边缘 1~28pt：走短缓冲防擦边误收。
                scheduleCollapse()
            }
            return
        }

        // 自动收回动画途中光标重新回到可见壳体：立刻无缝打断收起反转弹回！
        if allowsMorphHoverReopen,
            rootView?.isMorphAnimatingForTesting == true,
            let panelRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveTop(panelRect, point: screenPoint)
        {
            panelEntered()
            return
        }

        // 面板未展开：精准驱动触发条进/出状态（双保险弥补后台非激活 NSTrackingArea 滞后）。
        guard preferences.autoHoverExpand else { return }
        if inTrigger {
            if !isMouseInsideTrigger {
                triggerEntered()
            }
        } else if isMouseInsideTrigger {
            triggerExited()
        }
    }

    /// 真实可见壳体的屏幕命中区（剥离左右 18pt、底部 22pt 透明阴影留白，仅保留 4pt 边缘容错）。
    func visiblePanelHitRect() -> NSRect? {
        guard let window = panelWindow else { return nil }
        if let rootView {
            let stageInWindow = rootView.convert(rootView.visibleStageFrame, to: nil)
            let stageOnScreen = window.convertToScreen(stageInWindow)
            return NSRect(
                x: stageOnScreen.minX - Self.panelHitEdgeGrace,
                y: stageOnScreen.minY - Self.panelHitEdgeGrace,
                width: stageOnScreen.width + Self.panelHitEdgeGrace * 2,
                height: stageOnScreen.height + Self.panelHitEdgeGrace
            )
        }
        return window.frame
    }

    private func activeTriggerHitRect() -> NSRect {
        if let frame = triggerWindow?.frame, frame.width > 1, frame.height > 1 {
            return frame
        }
        return triggerFrame()
    }

    /// 顶部包容命中判定：修复 macOS 鼠标死顶屏幕最上沿（`y == screenFrame.maxY`）时 `CGRect.contains` 因开区间返回 false 的经典盲区。
    static func rectContainsInclusiveTop(_ rect: NSRect, point: NSPoint) -> Bool {
        point.x >= rect.minX
            && point.x <= rect.maxX
            && point.y >= rect.minY
            && point.y <= rect.maxY + 2
    }

    static func distanceOutsideInclusiveTop(_ rect: NSRect, point: NSPoint) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY + 2)
        return hypot(point.x - clampedX, point.y - clampedY)
    }

    private func scheduleCollapse() {
        collapseTimer?.invalidate()
        let timer = Timer(timeInterval: hoverCollapseDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.collapseTimer = nil
                guard self.isShelfVisible,
                    !self.isPinnedOpen,
                    self.interactionLockCount == 0,
                    !self.isMouseInsidePanel
                else { return }
                self.hideShelf()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        collapseTimer = timer
    }

    /// 右键菜单 / 便签输入期间压制自动收起。
    func pushInteractionLock() {
        interactionLockCount += 1
        collapseTimer?.invalidate()
        collapseTimer = nil
    }

    func popInteractionLock() {
        interactionLockCount = max(0, interactionLockCount - 1)
        guard interactionLockCount == 0,
            isShelfVisible,
            !isPinnedOpen
        else { return }
        let mouseInside = visiblePanelHitRect().map {
            Self.rectContainsInclusiveTop($0, point: NSEvent.mouseLocation)
        } ?? false
        if !mouseInside {
            scheduleCollapse()
        }
    }

    // MARK: 收尾与内存

    /// 面板收起后启动 15s 防抖深度休眠：清空缩略图缓存、销毁空闲面板窗口释放毛玻璃 IOSurface 与离屏光栅层，并归还堆页。
    private func scheduleThumbnailPurge() {
        guard !isDiscarded else { return }
        purgeTimer?.invalidate()
        let timer = Timer(timeInterval: thumbnailPurgeDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.purgeTimer = nil
                self.cancelAllThumbnailRequests()
                self.thumbnailCache.removeAllObjects()
                self.cachedThumbnailKeySet.removeAll()
                self.thumbnailCacheCount = 0
                self.purgeCount += 1

                // 若面板已彻底收起且未处于锁定/交互/动画期，销毁空闲面板窗口彻底释放 IOSurface、CoreAnimation 与卡片视图树。
                if !self.isShelfVisible,
                   !self.isPinnedOpen,
                   self.interactionLockCount == 0,
                   self.rootView?.isMorphAnimatingForTesting != true,
                   let panel = self.panelWindow
                {
                    self.closeCollectionEditorPopover()
                    self.rootView?.stopMorphDriver()
                    self.rootView?.releaseCardSurfacesForIdle()
                    panel.orderOut(nil)
                    panel.contentView = nil
                    panel.close()
                    self.panelWindow = nil
                    self.rootView = nil
                }

                IdleMemoryReclaimer.shared.schedule(after: 0.4)
                self.didRequestIdleReclaim = true
            }
        }
        timer.tolerance = min(1.0, thumbnailPurgeDelay * 0.15)
        RunLoop.main.add(timer, forMode: .common)
        purgeTimer = timer
    }

    /// 销毁全部窗口与 Timer（关闭总开关 / `discard()`）。
    private func teardownWindowsAndTimers() {
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        collapseTimer?.invalidate()
        collapseTimer = nil
        purgeTimer?.invalidate()
        purgeTimer = nil
        stopModifierMonitors()
        stopMouseMoveMonitors()
        stopExternalClickMonitor()
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }

        cancelAllThumbnailRequests()
        thumbnailCache.removeAllObjects()
        cachedThumbnailKeySet.removeAll()
        thumbnailCacheCount = 0

        isShelfVisible = false
        isPinnedOpen = false
        isMouseInsidePanel = false
        isMouseInsideTrigger = false
        allowsMorphHoverReopen = false
        interactionLockCount = 0

        if let panel = panelWindow {
            closeCollectionEditorPopover()
            rootView?.stopMorphDriver()
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panelWindow = nil
        rootView = nil

        if let trigger = triggerWindow {
            trigger.orderOut(nil)
            trigger.contentView = nil
            trigger.close()
        }
        triggerWindow = nil

        store.stopMonitoring()
        IdleMemoryReclaimer.shared.schedule()
    }

    private func handleStoreChange() {
        guard isShelfVisible else { return }
        rootView?.reloadContent()
    }

    private func presentToast(_ message: String, tone: ToastPresenter.Tone) {
        guard !suppressesToast else { return }
        ToastPresenter.show(message, tone: tone, category: .shelfAndSync)
    }

    private static func estimatedCost(of image: NSImage) -> Int {
        if let rep = image.representations.first {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        return 1
    }

    // MARK: 窗口装配

    private func syncTriggerWindow() {
        guard preferences.autoHoverExpand else {
            destroyTriggerWindow()
            return
        }
        if triggerWindow == nil {
            createTriggerWindow()
        } else {
            positionTriggerWindow()
        }
        startMouseMoveMonitors()
    }

    private func createTriggerWindow() {
        let frame = triggerFrame()
        let window = ShelfTriggerWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = Self.shelfLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let view = ShelfTriggerView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        view.onEnter = { [weak self] in self?.triggerEntered() }
        view.onExit = { [weak self] in self?.triggerExited() }
        window.contentView = view

        triggerWindow = window
        cachedTriggerHotMinY = frame.minY - 10
        window.orderFrontRegardless()
    }

    private func destroyTriggerWindow() {
        stopModifierMonitors()
        stopMouseMoveMonitors()
        isMouseInsideTrigger = false
        cachedTriggerHotMinY = -.greatestFiniteMagnitude
        triggerWindow?.orderOut(nil)
        triggerWindow?.contentView = nil
        triggerWindow?.close()
        triggerWindow = nil
    }

    private func positionTriggerWindow() {
        let frame = triggerFrame()
        cachedTriggerHotMinY = frame.minY - 10
        triggerWindow?.setFrame(frame, display: false)
    }

    /// 触发热区精准覆盖 MacBook 物理刘海（外扩 14pt 轻容错耳翼）；无刘海屏紧贴屏幕最顶缘中央。
    private func triggerFrame() -> NSRect {
        let geometry = TopDockNotchGeometry.resolve(for: Self.triggerTargetScreen())
        if geometry.hasNotch {
            let expandX: CGFloat = 14
            return NSRect(
                x: geometry.notchRect.minX - expandX,
                y: geometry.notchRect.minY,
                width: geometry.notchRect.width + expandX * 2,
                height: geometry.notchRect.height
            )
        }
        return NSRect(
            x: geometry.screenFrame.midX - Self.fallbackTriggerSize.width / 2,
            y: geometry.screenFrame.maxY - Self.fallbackTriggerSize.height,
            width: Self.fallbackTriggerSize.width,
            height: Self.fallbackTriggerSize.height
        )
    }

    private func makePanelWindowIfNeeded() -> ShelfPanelWindow {
        if let panelWindow {
            return panelWindow
        }

        let initialSize = Self.panelWindowSize(for: activeNotchGeometry)
        let window = ShelfPanelWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 关键：仅在用户点击搜索框/便签输入框时才按需成为 keyWindow；点击卡片时绝不抢夺焦点或自动聚焦搜索框！
        window.becomesKeyOnlyIfNeeded = true
        window.level = Self.shelfLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        // 阴影由跟随 GPU 变形的 `stageShadowView.layer.shadowPath` 实时绘制，
        // 关闭静态窗口盒阴影，避免 120Hz 刘海生长/收回动画时外围出现矩形残影框。
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.onEscape = { [weak self] in
            self?.handleEscapeKey()
        }

        let root = ShelfRootView(theme: preferences.theme)
        root.autoresizingMask = [.width, .height]
        root.onHoverChanged = { [weak self] inside in
            if inside {
                self?.panelEntered()
            } else {
                self?.panelExited()
            }
        }
        window.contentView = root

        panelWindow = window
        rootView = root
        root.bind(controller: self)
        return window
    }

    private static func panelWindowSize(for geometry: TopDockNotchGeometry) -> NSSize {
        let stageW = panelContentSize.width + ShelfRootView.earRadius * 2
        // 刘海屏时：顶部眉区承载标题与操作按钮，筛选栏 + 分组收藏栏紧贴刘海下沿，保持 5 张卡片完整舒展！
        let stageH = geometry.hasNotch
            ? (geometry.notchSafeTopInset + 246)
            : panelContentSize.height
        return NSSize(
            width: stageW + ShelfRootView.horizontalShadowPad * 2,
            height: stageH + ShelfRootView.bottomShadowPad
        )
    }

    /// 面板顶缘紧贴物理屏幕最顶部（`screenFrame.maxY`），水平居中对齐物理刘海中心。
    private func positionPanel(_ window: NSWindow, geometry: TopDockNotchGeometry) {
        let size = Self.panelWindowSize(for: geometry)
        let centerX = geometry.hasNotch ? geometry.notchRect.midX : geometry.screenFrame.midX
        let x = min(
            max(geometry.screenFrame.minX, (centerX - size.width / 2).rounded()),
            geometry.screenFrame.maxX - size.width
        )
        window.setFrame(
            NSRect(
                x: x,
                y: geometry.screenFrame.maxY - size.height,
                width: size.width,
                height: size.height
            ),
            display: false
        )
    }

    private func handleEscapeKey() {
        if rootView?.isNoteComposerVisible == true {
            cancelNoteComposition()
        } else if isShelfVisible {
            hideShelf(allowHoverReopen: false)
        }
    }

    /// 优先定位到鼠标当前所在的显示器（多屏场景精准呼出）；若未命中则优先带刘海主屏。
    private static func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return underMouse
        }
        return NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.screens.first
            ?? NSScreen.main
    }

    /// 顶边触发条固定锚定在系统带物理刘海的主屏（没有刘海屏则锚定系统主屏）。
    private static func triggerTargetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.screens.first
            ?? NSScreen.main
    }

    // MARK: 测试观测

    var windowCountForTesting: Int {
        (triggerWindow != nil ? 1 : 0) + (panelWindow != nil ? 1 : 0)
    }

    var hasActiveTimersForTesting: Bool {
        hoverExpandTimer != nil || collapseTimer != nil || purgeTimer != nil || store.isMonitoring
    }

    var hasPendingThumbnailPurgeForTesting: Bool { purgeTimer != nil }

    var hasActiveModifierMonitorsForTesting: Bool {
        globalFlagsMonitor != nil || localFlagsMonitor != nil
    }

    var triggerWindowForTesting: NSWindow? { triggerWindow }

    var panelWindowForTesting: NSWindow? { panelWindow }

    var currentThemeForTesting: TopDockShelfTheme? { rootView?.theme }

    var thumbnailCacheForTesting: NSCache<NSString, NSImage> { thumbnailCache }

    var thumbnailCacheCountForTesting: Int { thumbnailCacheCount }

    var thumbnailQueueMaxConcurrentForTesting: Int { thumbnailOperationQueue.maxConcurrentOperationCount }

    var inFlightThumbnailCountForTesting: Int { inFlightThumbnailTasks.count }

    var purgeCountForTesting: Int { purgeCount }

    var didRequestIdleReclaimForTesting: Bool { didRequestIdleReclaim }

    /// 测试注入：把缓存计数拉起来，验证 15s 清理确实发生。
    func primeThumbnailCacheForTesting(count: Int = 3) {
        guard count > 0 else { return }
        for index in 0..<count {
            let key = "prime-\(index)" as NSString
            thumbnailCache.setObject(NSImage(size: NSSize(width: 8, height: 8)), forKey: key)
        }
        thumbnailCacheCount += count
    }

    /// 测试辅助：走与真实鼠标进入触发条完全一致的路径。
    func simulateTriggerHoverForTesting(_ inside: Bool) {
        if inside {
            triggerEntered()
        } else {
            triggerExited()
        }
    }

    /// 测试辅助：走与真实鼠标进出面板完全一致的路径。
    func simulatePanelHoverForTesting(_ inside: Bool) {
        if inside {
            panelEntered()
        } else {
            panelExited()
        }
    }

    /// 测试辅助：走与真实鼠标移动完全一致的精准几何追踪路径。
    func simulatePointerMoveForTesting(to screenPoint: NSPoint) {
        handlePointerMoved(to: screenPoint)
    }

    /// 测试辅助：模拟外部窗口/桌面点击。
    func simulateExternalClickForTesting(at screenPoint: NSPoint) {
        handleExternalClick(at: screenPoint)
    }
}

/// 轻量 `NSPopoverDelegate` 代理：气泡关闭时通知控制器释放交互锁。
@MainActor
private final class ShelfPopoverCloseProxy: NSObject, NSPopoverDelegate {
    private let onDidClose: @MainActor () -> Void

    init(onDidClose: @escaping @MainActor () -> Void) {
        self.onDidClose = onDidClose
    }

    func popoverDidClose(_ notification: Notification) {
        onDidClose()
    }
}
