//
//  ShelfModelsAndPreferences.swift
//  AnShotUI
//
//  灵动暂存坞核心模型、主题、刘海几何、弹簧物理、偏好与调色板。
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

/// 暂存坞停靠位置与展现形态（支持避让顶部刘海工具如 Kettu，或在多种桌面工作流间实时切换）。
public enum TopDockShelfPlacement: String, Codable, CaseIterable, Sendable {
    /// 经典顶部中央 / MacBook 物理刘海生长。
    case topNotch
    /// 屏幕底部中央悬浮托盘（自动避让系统 Dock，完整保留横向 5 卡）。
    case bottomDock
    /// 屏幕居中独立浮窗（零边缘触发条，搭配快捷键或菜单栏呼出）。
    case floatingCenter
    /// 屏幕左侧边竖向双列抽屉。
    case leftEdge
    /// 屏幕右侧边竖向双列抽屉。
    case rightEdge

    /// 是否采用竖向双列侧边抽屉布局。
    public var isVerticalLayout: Bool {
        self == .leftEdge || self == .rightEdge
    }

    /// 是否支持屏幕边缘鼠标悬停触发条（仅顶部刘海支持鼠标悬停；其余四种形态严格零边缘干扰，通过快捷键或菜单栏呼出）。
    public var supportsEdgeHover: Bool {
        self == .topNotch
    }

    /// 面向用户的中文名称。
    @MainActor
    public var displayName: String {
        switch self {
        case .topNotch: return L("shelf.placement.topNotch", fallback: "顶部刘海")
        case .bottomDock: return L("shelf.placement.bottomDock", fallback: "底部悬浮托盘")
        case .floatingCenter: return L("shelf.placement.floatingCenter", fallback: "屏幕居中浮窗")
        case .leftEdge: return L("shelf.placement.leftEdge", fallback: "左侧边抽屉")
        case .rightEdge: return L("shelf.placement.rightEdge", fallback: "右侧边抽屉")
        }
    }

    /// 顶栏 / 菜单中展示的 SF Symbol。
    public var symbolName: String {
        switch self {
        case .topNotch: return "menubar.dock.rectangle"
        case .bottomDock: return "dock.rectangle"
        case .floatingCenter: return "macwindow"
        case .leftEdge: return "sidebar.left"
        case .rightEdge: return "sidebar.right"
        }
    }

    /// 设置页中「悬停自动展开」开关的展示文案（仅顶部刘海生效）。
    public var hoverToggleTitle: String {
        "悬停刘海自动展开"
    }

    /// 设置页中「防误触」开关的展示文案（仅顶部刘海生效）。
    public var antiTouchToggleTitle: String {
        "刘海悬停防误触"
    }
}

/// 面板阴影留白（翻转坐标系下四侧透明投影边距；贴齐物理屏的边保持 0）。
struct ShelfShadowInsets: Equatable, Sendable {
    let top: CGFloat
    let left: CGFloat
    let bottom: CGFloat
    let right: CGFloat

    static func forPlacement(_ placement: TopDockShelfPlacement) -> ShelfShadowInsets {
        switch placement {
        case .topNotch:
            return ShelfShadowInsets(top: 0, left: 18, bottom: 22, right: 18)
        case .bottomDock:
            return ShelfShadowInsets(top: 18, left: 18, bottom: 18, right: 18)
        case .floatingCenter:
            return ShelfShadowInsets(top: 18, left: 18, bottom: 22, right: 18)
        case .leftEdge:
            return ShelfShadowInsets(top: 18, left: 0, bottom: 22, right: 22)
        case .rightEdge:
            return ShelfShadowInsets(top: 18, left: 22, bottom: 22, right: 0)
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
    /// 所在屏幕扣除菜单栏与常驻 Dock 后的可用区域。
    let visibleFrame: CGRect
    /// 是否存在物理刘海。
    let hasNotch: Bool
    /// 物理刘海（或无刘海时的隐形起点胶囊）的屏幕坐标矩形。
    let notchRect: CGRect

    init(
        screenFrame: CGRect,
        visibleFrame: CGRect? = nil,
        hasNotch: Bool,
        notchRect: CGRect
    ) {
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame ?? screenFrame
        self.hasNotch = hasNotch
        self.notchRect = notchRect
    }

    /// 物理刘海高度（无刘海屏为 0，供面板决定是否预留顶部刘海安全眉区）。
    var notchSafeTopInset: CGFloat {
        hasNotch ? notchRect.height : 0
    }

    /// 探测指定屏幕的刘海几何。
    @MainActor
    static func resolve(for screen: NSScreen?) -> TopDockNotchGeometry {
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = screen?.visibleFrame ?? frame
        guard let screen else {
            return fallback(in: frame, visibleFrame: visible)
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
                return TopDockNotchGeometry(
                    screenFrame: frame,
                    visibleFrame: visible,
                    hasNotch: true,
                    notchRect: rect
                )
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
            return TopDockNotchGeometry(
                screenFrame: frame,
                visibleFrame: visible,
                hasNotch: true,
                notchRect: rect
            )
        }
        return fallback(in: frame, visibleFrame: visible)
    }

    /// 无物理刘海屏幕的顶边中央灵动起点几何。
    static func fallback(in screenFrame: CGRect, visibleFrame: CGRect? = nil) -> TopDockNotchGeometry {
        let width: CGFloat = 188
        let height: CGFloat = 24
        let rect = CGRect(
            x: screenFrame.midX - width / 2,
            y: screenFrame.maxY - height,
            width: width,
            height: height
        )
        return TopDockNotchGeometry(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame ?? screenFrame,
            hasNotch: false,
            notchRect: rect
        )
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

    /// 四边 Apple G2 连续曲率圆角独立浮岛路径（供底部悬浮托盘与居中浮窗使用）。
    static func continuousRoundedRectPath(in rect: CGRect, cornerRadius: CGFloat = 20) -> CGPath {
        let r = min(cornerRadius, rect.width * 0.45, rect.height * 0.45)
        guard r > 0.5 else { return CGPath(rect: rect, transform: nil) }
        let smoothing = ContinuousCornerClip.smoothingFactor(
            radius: Double(r),
            in: rect.size
        )
        let spread = min(r * CGFloat(1 + smoothing), min(rect.width, rect.height) * 0.49)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + spread, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - spread, y: rect.minY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.minY),
            incomingDirection: CGVector(dx: -1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: 1),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - spread))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            incomingDirection: CGVector(dx: 0, dy: -1),
            outgoingDirection: CGVector(dx: -1, dy: 0),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.minX + spread, y: rect.maxY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            incomingDirection: CGVector(dx: 1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: -1),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + spread))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.minY),
            incomingDirection: CGVector(dx: 0, dy: 1),
            outgoingDirection: CGVector(dx: 1, dy: 0),
            radius: r,
            smoothing: smoothing
        )
        path.closeSubpath()
        return path
    }

    /// 左侧贴壁抽屉轮廓：左缘贴齐屏幕左壁，右侧上下角为 Apple G2 连续曲率大圆角。
    static func leftEdgeSilhouettePath(in rect: CGRect, cornerRadius: CGFloat = 20) -> CGPath {
        let r = min(cornerRadius, rect.width * 0.48, rect.height * 0.45)
        guard r > 0.5 else { return CGPath(rect: rect, transform: nil) }
        let smoothing = ContinuousCornerClip.smoothingFactor(radius: Double(r), in: rect.size)
        let spreadX = min(r * CGFloat(1 + smoothing), rect.width * 0.92)
        let spreadY = min(r * CGFloat(1 + smoothing), rect.height * 0.49)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - spreadX, y: rect.minY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.minY),
            incomingDirection: CGVector(dx: -1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: 1),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - spreadY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            incomingDirection: CGVector(dx: 0, dy: -1),
            outgoingDirection: CGVector(dx: -1, dy: 0),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    /// 右侧贴壁抽屉轮廓：右缘贴齐屏幕右壁，左侧上下角为 Apple G2 连续曲率大圆角。
    static func rightEdgeSilhouettePath(in rect: CGRect, cornerRadius: CGFloat = 20) -> CGPath {
        let r = min(cornerRadius, rect.width * 0.48, rect.height * 0.45)
        guard r > 0.5 else { return CGPath(rect: rect, transform: nil) }
        let smoothing = ContinuousCornerClip.smoothingFactor(radius: Double(r), in: rect.size)
        let spreadX = min(r * CGFloat(1 + smoothing), rect.width * 0.92)
        let spreadY = min(r * CGFloat(1 + smoothing), rect.height * 0.49)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + spreadX, y: rect.maxY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            incomingDirection: CGVector(dx: 1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: -1),
            radius: r,
            smoothing: smoothing
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + spreadY))
        ContinuousCornerClip.appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.minY),
            incomingDirection: CGVector(dx: 0, dy: 1),
            outgoingDirection: CGVector(dx: 1, dy: 0),
            radius: r,
            smoothing: smoothing
        )
        path.closeSubpath()
        return path
    }

    /// 多形态统一 120Hz 实时几何形变轮廓计算。
    static func morphedSilhouette(
        for placement: TopDockShelfPlacement,
        stageSize: CGSize,
        notchSize: CGSize,
        widthProgress: CGFloat,
        heightProgress: CGFloat,
        expandedEarRadius: CGFloat = 12,
        expandedBottomRadius: CGFloat = 20
    ) -> (rect: CGRect, earRadius: CGFloat, bottomRadius: CGFloat, path: CGPath) {
        let wp = max(0, min(1, widthProgress))
        let hp = max(0, min(1, heightProgress))

        switch placement {
        case .topNotch:
            return morphedSilhouette(
                stageSize: stageSize,
                notchSize: notchSize,
                widthProgress: wp,
                heightProgress: hp,
                expandedEarRadius: expandedEarRadius,
                expandedBottomRadius: expandedBottomRadius
            )

        case .bottomDock:
            let minW = min(stageSize.width, 220)
            let minH = min(stageSize.height, 26)
            let w = minW + (stageSize.width - minW) * wp
            let h = minH + (stageSize.height - minH) * hp
            let r = 12 + (expandedBottomRadius - 12) * hp
            let rect = CGRect(
                x: (stageSize.width - w) * 0.5,
                y: stageSize.height - h,
                width: w,
                height: h
            )
            return (rect, 0, r, continuousRoundedRectPath(in: rect, cornerRadius: r))

        case .floatingCenter:
            let scaleW = 0.94 + 0.06 * wp
            let scaleH = 0.93 + 0.07 * hp
            let w = stageSize.width * scaleW
            let h = stageSize.height * scaleH
            let rect = CGRect(
                x: (stageSize.width - w) * 0.5,
                y: (stageSize.height - h) * 0.5,
                width: w,
                height: h
            )
            return (rect, 0, expandedBottomRadius, continuousRoundedRectPath(in: rect, cornerRadius: expandedBottomRadius))

        case .leftEdge:
            let minW = min(stageSize.width, 16)
            let minH = min(stageSize.height, 220)
            let w = minW + (stageSize.width - minW) * wp
            let h = minH + (stageSize.height - minH) * hp
            let r = 10 + (expandedBottomRadius - 10) * wp
            let rect = CGRect(
                x: 0,
                y: (stageSize.height - h) * 0.5,
                width: w,
                height: h
            )
            return (rect, 0, r, leftEdgeSilhouettePath(in: rect, cornerRadius: r))

        case .rightEdge:
            let minW = min(stageSize.width, 16)
            let minH = min(stageSize.height, 220)
            let w = minW + (stageSize.width - minW) * wp
            let h = minH + (stageSize.height - minH) * hp
            let r = 10 + (expandedBottomRadius - 10) * wp
            let rect = CGRect(
                x: stageSize.width - w,
                y: (stageSize.height - h) * 0.5,
                width: w,
                height: h
            )
            return (rect, 0, r, rightEdgeSilhouettePath(in: rect, cornerRadius: r))
        }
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
struct ShelfSpring1D {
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
        static let placement = "topDock.placement"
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

    /// 防误触模式下配合边缘悬停展开所需的修饰键（默认 `⌥ Option`）。
    public var antiAccidentalModifier: TopDockShelfModifierKey {
        get {
            guard let raw = defaults.string(forKey: Key.antiAccidentalModifier),
                let key = TopDockShelfModifierKey(rawValue: raw)
            else { return .option }
            return key
        }
        set { defaults.set(newValue.rawValue, forKey: Key.antiAccidentalModifier) }
    }

    /// 暂存坞停靠位置与展现形态（默认顶部刘海；可随时切至底部托盘 / 居中浮窗 / 左右侧边抽屉以避让其他顶部工具）。
    public var placement: TopDockShelfPlacement {
        get {
            guard let raw = defaults.string(forKey: Key.placement),
                let value = TopDockShelfPlacement(rawValue: raw)
            else { return .topNotch }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: Key.placement) }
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

