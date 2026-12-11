//
//  SettingsTheme.swift
//  AnShotUI
//
//  anShot 全域设计系统令牌（现代 macOS 毛玻璃 + 精致语义色层次）。
//
//  ── 动态色的纪律 ──────────────────────────────────────────────
//  凡是给 CALayer 赋色的视图一律走 `wantsUpdateLayer` + `updateLayer()`，
//  确保浅色 / 深色外观切换时实时重新解析动态色，绝不在 `init` 中冻结 `.cgColor`。
//
import AppKit

/// 全应用外观模式（契约 `ux-polish/model.md` §4.2：`settings.appearanceMode`）。
public enum AppAppearanceMode: String, CaseIterable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    @MainActor
    public var displayName: String {
        switch self {
        case .system: return L("appearance.system", fallback: "跟随系统")
        case .light: return L("appearance.light", fallback: "浅色")
        case .dark: return L("appearance.dark", fallback: "深色")
        }
    }

    /// 对应的 `NSAppearance`；`.system` 返回 `nil` 让系统接管动态浅/深外观。
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// 保留旧名兼容所有既有设置组件引用。
typealias SettingsTheme = AnShotTheme

/// anShot 全域设计系统令牌与通用外观调度器。
enum AnShotTheme {

    // ── 全局外观切换 ──

    @MainActor
    static func apply(appearanceMode: AppAppearanceMode) {
        guard let app = NSApp else { return }
        app.appearance = appearanceMode.nsAppearance
        for window in app.windows {
            window.invalidateShadow()
            window.contentView?.needsDisplay = true
        }
    }

    // ── 尺寸与比例 ──

    /// 分组卡片圆角（与 macOS Sequoia 原生设置及浮层主控制栏同值 12pt）。
    static let cardRadius: CGFloat = 12
    /// 浮层主控制栏圆角（01 精修版：12pt 连续曲率精致圆角，全软件浮条唯一基准）。
    static let toolbarRadius: CGFloat = 12
    /// 选项卡片与二级气泡浮层圆角（工具栏二级气泡、取色器、放大镜、单行轻提示）。
    static let optionRadius: CGFloat = 10
    static let popoverRadius: CGFloat = 10
    /// 内嵌表面圆角。
    static let surfaceRadius: CGFloat = 9
    /// 浮层内部控件圆角（遵循 12pt - 5pt = 7pt 同心圆角法则）。
    static let controlRadius: CGFloat = 7
    /// 键帽圆角。
    static let keycapRadius: CGFloat = 5
    /// 浮窗与弹出面板圆角（与 `toolbarRadius` 同源 12pt）。
    static let floatingRadius: CGFloat = 12

    /// 设置窗右侧「内容舞台」的连续曲率圆角（17pt：比卡片更宽阔，形成大圆角托盘层次）。
    static let stageRadius: CGFloat = 17
    /// 设置窗舞台与窗口边缘之间的呼吸留白。
    static let stageInset: CGFloat = 8
    /// 自适应双列胶囊网格的列间距（宽窗整齐对齐、12pt 呼吸感）。
    static let gridColumnGap: CGFloat = 12
    /// 自适应双列胶囊网格的行间距。
    static let gridRowGap: CGFloat = 10
    /// 双列胶囊卡片圆角。
    static let capsuleRadius: CGFloat = 10

    /// 侧边栏宽度（精炼干练 184pt，占总宽 21.4%，与 8 个分类项和搜索框精准贴合不空旷）。
    static let sidebarWidth: CGFloat = 184
    /// 内容区初始宽度（不含侧边栏；配 2 层舒展留白让双列胶囊与三联主题卡自然呼吸）。
    static let contentWidth: CGFloat = 676
    /// 设置窗口默认初始总宽度（860pt，且支持自由缩放）。
    static let windowWidth: CGFloat = sidebarWidth + contentWidth
    /// 设置窗口默认初始高度（680pt，宽高比 ≈ 1.265:1，首屏完整呈现核心卡片不腰斩）。
    static let windowHeight: CGFloat = 680
    /// 设置窗口最小可缩尺寸。
    static let windowMinSize = NSSize(width: 740, height: 560)
    /// 内容区外边距。
    static let margin: CGFloat = 20
    /// 卡片内边距（横向与纵向）。
    static let cardPadding: CGFloat = 16
    /// 同一卡片内行间间距。
    static let innerGap: CGFloat = 11
    /// 卡片之间垂直间距。
    static let cardGap: CGFloat = 16

    /// 键帽高度。
    static let keycapHeight: CGFloat = 22

    /// 表单文本输入框最大宽度。
    static let maxFieldWidth: CGFloat = 320

    // ── 现代 macOS 语义色体系 ──

    /// 主强调色：跟随用户 macOS 系统强调色（默认苹果蓝），用于选中态、激活徽章与主按钮。
    static var accent: NSColor { .controlAccentColor }

    /// 强调色块上的高对比前景色。
    static var onAccent: NSColor { .white }

    /// 强调色柔和底（用于侧边栏选中、选项卡片选中与胶囊微底）。
    static var accentSoft: NSColor {
        dynamic(
            light: NSColor.controlAccentColor.withAlphaComponent(0.11),
            dark: NSColor.controlAccentColor.withAlphaComponent(0.20)
        )
    }

    /// 窗口内容区底色 = 右侧内容「舞台」：#FAFAFB 纯净柔白 / #141415 略深炭黑。
    ///
    /// 「退半步」的无眩光中性色阶：舞台比侧栏更深一档（浅色模式则更亮一档），
    /// 让侧栏像承托舞台的底座，而不是两块同亮度的白板叠在一起。
    static var windowBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.980, green: 0.980, blue: 0.984, alpha: 1),
            dark: NSColor(srgbRed: 0.078, green: 0.078, blue: 0.082, alpha: 1)
        )
    }

    /// 内容舞台底色（设置窗右侧大圆角舞台的填充；与窗口底色同源）。
    static var stageBackground: NSColor { windowBackground }

    /// 舞台的大圆角轮廓：浅色 8% 黑、深色 9% 白，极细一圈划清舞台与承托沟槽。
    static var stageBorder: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.08),
            dark: NSColor(white: 1, alpha: 0.09)
        )
    }

    /// 卡片背景：浅色纯白、深色 #1C1C1E（比舞台抬升一档，不刺眼）。
    static var cardBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1),
            dark: NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1)
        )
    }

    /// 侧边栏降级底色：#F2F2F4 柔和浅灰 / #1E1E1F 微暖炭灰
    ///（运行时叠加 `NSVisualEffectView(.sidebar)` 真毛玻璃）。
    static var sidebarBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.949, green: 0.949, blue: 0.957, alpha: 1),
            dark: NSColor(srgbRed: 0.118, green: 0.118, blue: 0.122, alpha: 1)
        )
    }

    /// 侧边栏与内容区之间的极细竖向分割线。
    static var sidebarDivider: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.06),
            dark: NSColor(white: 1, alpha: 0.06)
        )
    }

    /// 控件面 / 轨道 / 内嵌表面：#EAEAEA 柔灰 / #2C2C2E（避开刺眼纯白眩光）。
    static var insetBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.918, green: 0.918, blue: 0.918, alpha: 1),
            dark: NSColor(srgbRed: 0.173, green: 0.173, blue: 0.180, alpha: 1)
        )
    }

    /// 实心控件面悬停表面：与 `insetBackground` 同为不透明色（浅色微压实 #E0E0E4，深色柔和提亮 #38383C），
    /// 避免不透明底色与低透明纯白叠色插值产生中段白闪。
    static var insetHoverBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.878, green: 0.878, blue: 0.894, alpha: 1),
            dark: NSColor(srgbRed: 0.220, green: 0.220, blue: 0.235, alpha: 1)
        )
    }

    /// 双列胶囊卡片的表面：比卡片再内凹半档，形成「胶囊」的独立小层次。
    static var capsuleBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.969, green: 0.969, blue: 0.973, alpha: 1),
            dark: NSColor(srgbRed: 0.137, green: 0.137, blue: 0.149, alpha: 1)
        )
    }

    /// 悬停微亮表面。
    static var hoverSurface: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.05),
            dark: NSColor(white: 1, alpha: 0.08)
        )
    }

    /// 卡片细描边：浅色 6% 黑、深色 7% 白，极细 1px 只负责收边。
    static var cardBorder: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.06),
            dark: NSColor(white: 1, alpha: 0.07)
        )
    }

    /// 卡片内部行与行之间的极细内缩分隔线。
    static var rowSeparator: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.045),
            dark: NSColor(white: 1, alpha: 0.05)
        )
    }

    // ── 极性反色焦点令牌（分段胶囊的一眼聚焦语法） ──

    /// 极性反色选中底：浅色模式用深炭 #1C1C1E，深色模式用柔白 #F2F2F4。
    static var polarSelectedBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1),
            dark: NSColor(srgbRed: 0.949, green: 0.949, blue: 0.957, alpha: 1)
        )
    }

    /// 极性反色选中前景：与选中底严格反色，保证主动作一眼可读。
    static var polarSelectedForeground: NSColor {
        dynamic(
            light: NSColor(white: 1.0, alpha: 1),
            dark: NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1)
        )
    }

    /// 分段胶囊的未选中文字：克制的中性辅助色。
    static var polarIdleForeground: NSColor { secondaryIcon }

    /// 分段胶囊轨道底：与控件面同源的柔和凹槽。
    static var polarTrackBackground: NSColor { insetBackground }

    // ── 克制的图标与标题色 ──

    /// 常规辅助图标：浅色 #515151 中深灰（避开死黑）、深色 #A1A1A6（避开刺眼纯白）。
    static var secondaryIcon: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.318, green: 0.318, blue: 0.318, alpha: 1),
            dark: NSColor(srgbRed: 0.631, green: 0.631, blue: 0.651, alpha: 1)
        )
    }

    /// `?` 渐进帮助按钮的极浅灰底。
    static var helpHintBackground: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.055),
            dark: NSColor(white: 1, alpha: 0.09)
        )
    }

    /// 把分类色向中性辅助色收敛，保留识别度但告别高饱和色块。
    static func subduedAccent(_ color: NSColor, amount: CGFloat = 0.5) -> NSColor {
        let base = color.usingColorSpace(.sRGB) ?? color
        let neutral = secondaryIcon.usingColorSpace(.sRGB) ?? secondaryIcon
        return base.blended(withFraction: amount, of: neutral) ?? base
    }

    /// 键帽表面。
    static var keycapBackground: NSColor {
        dynamic(
            light: NSColor(white: 1.0, alpha: 1),
            dark: NSColor(srgbRed: 0.255, green: 0.266, blue: 0.292, alpha: 1)
        )
    }

    /// 键帽边框与底部立体微边。
    static var keycapEdge: NSColor {
        dynamic(
            light: NSColor(white: 0, alpha: 0.16),
            dark: NSColor(white: 1, alpha: 0.16)
        )
    }

    /// 分组标题颜色：小字号、低饱和的中性灰，克制地居于卡片群上方。
    static var sectionLabel: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.431, green: 0.431, blue: 0.451, alpha: 1),
            dark: NSColor(srgbRed: 0.596, green: 0.596, blue: 0.616, alpha: 1)
        )
    }

    /// 语义状态色（危险 / 警告 / 成功）。
    static var danger: NSColor { .systemRed }
    static var warning: NSColor { .systemOrange }
    static var success: NSColor { .systemGreen }

    /// 浮窗与控制栏表面色（纯正中性冰晶白 / 烟熏深灰）。
    static var floatingSurface: NSColor {
        dynamic(
            light: NSColor(white: 0.99, alpha: 0.88),
            dark: NSColor(srgbRed: 0.118, green: 0.118, blue: 0.132, alpha: 0.86)
        )
    }

    /// 浮窗细描边（与 `GlassPalette.border` 同源）。
    static var floatingBorder: NSColor {
        dynamic(
            light: NSColor.black.withAlphaComponent(0.095),
            dark: NSColor.white.withAlphaComponent(0.17)
        )
    }

    /// 图像预览衬底（长截图结果窗、历史预览窗、独立图片编辑画布共用）。
    static var previewCanvasBackground: NSColor {
        dynamic(
            light: NSColor(srgbRed: 0.925, green: 0.925, blue: 0.937, alpha: 1),
            dark: NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
        )
    }

    // ── 全域「01 精修版 · 原生真毛玻璃 + 12pt 精致圆角」视觉体系 ──

    /// 判断外观是否为深色（默认遵循系统/应用 `effectiveAppearance`）。
    static func isDark(for appearance: NSAppearance?) -> Bool {
        let resolved = appearance ?? NSAppearance.currentDrawing()
        return resolved.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 全软件浮层与控制栏共享的原生毛玻璃调色板（单源真相）。
    ///
    /// - 在带真实 `NSVisualEffectView` 的浮层上，叠加极轻透的 `glassTint` + `topInnerHighlight` + `border`；
    /// - 在离屏或高频 `CGContext` 胶囊上，使用纯净中性冰晶白 / 烟熏深灰 `barTop`/`barBottom`；
    /// - 主确认动作与激活工具统一收口至系统强调色 `accentFill + accentInk`，告别杂色块。
    struct GlassPalette {
        let glassTint: NSColor
        let barTop: NSColor
        let barBottom: NSColor
        let panelTop: NSColor
        let panelBottom: NSColor
        let border: NSColor
        let topInnerHighlight: NSColor
        let separator: NSColor
        let primaryInk: NSColor
        let secondaryInk: NSColor
        let tertiaryInk: NSColor
        let hoverFill: NSColor
        let controlFill: NSColor
        let controlBorder: NSColor
        let accentFill: NSColor
        let accentHoverFill: NSColor
        let accentInk: NSColor
        let positiveIdleFill: NSColor
        let positiveHoverFill: NSColor
        let positiveInk: NSColor
        let dangerIdleFill: NSColor
        let dangerHoverFill: NSColor
        let dangerInk: NSColor
        let warningIdleFill: NSColor
        let warningHoverFill: NSColor
        let warningInk: NSColor
        let sliderTrack: NSColor
        let swatchSelectedRing: NSColor
        let swatchHoverRing: NSColor
        let shadowColor: NSColor

        static func resolve(isDark: Bool) -> GlassPalette {
            let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
            if isDark {
                return GlassPalette(
                    glassTint: NSColor(srgbRed: 0.09, green: 0.095, blue: 0.115, alpha: 0.24),
                    barTop: NSColor(srgbRed: 0.145, green: 0.148, blue: 0.168, alpha: 0.84),
                    barBottom: NSColor(srgbRed: 0.098, green: 0.100, blue: 0.116, alpha: 0.88),
                    panelTop: NSColor(srgbRed: 0.135, green: 0.138, blue: 0.156, alpha: 0.86),
                    panelBottom: NSColor(srgbRed: 0.090, green: 0.092, blue: 0.108, alpha: 0.90),
                    border: NSColor.white.withAlphaComponent(0.17),
                    topInnerHighlight: NSColor.white.withAlphaComponent(0.16),
                    separator: NSColor.white.withAlphaComponent(0.14),
                    primaryInk: NSColor.white.withAlphaComponent(0.95),
                    secondaryInk: NSColor.white.withAlphaComponent(0.68),
                    tertiaryInk: NSColor.white.withAlphaComponent(0.46),
                    hoverFill: NSColor.white.withAlphaComponent(0.12),
                    controlFill: NSColor.white.withAlphaComponent(0.10),
                    controlBorder: NSColor.white.withAlphaComponent(0.14),
                    accentFill: accent,
                    accentHoverFill: accent.blended(withFraction: 0.12, of: .white) ?? accent,
                    accentInk: .white,
                    positiveIdleFill: accent,
                    positiveHoverFill: accent.blended(withFraction: 0.12, of: .white) ?? accent,
                    positiveInk: .white,
                    dangerIdleFill: NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 0.18),
                    dangerHoverFill: NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 0.28),
                    dangerInk: NSColor(srgbRed: 1.0, green: 0.42, blue: 0.38, alpha: 1.0),
                    warningIdleFill: NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 0.18),
                    warningHoverFill: NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 0.28),
                    warningInk: NSColor(srgbRed: 1.0, green: 0.75, blue: 0.28, alpha: 1.0),
                    sliderTrack: NSColor.white.withAlphaComponent(0.22),
                    swatchSelectedRing: NSColor.white.withAlphaComponent(0.95),
                    swatchHoverRing: NSColor.white.withAlphaComponent(0.48),
                    shadowColor: NSColor.black.withAlphaComponent(0.44)
                )
            } else {
                return GlassPalette(
                    glassTint: NSColor(white: 1.0, alpha: 0.30),
                    barTop: NSColor(white: 1.0, alpha: 0.86),
                    barBottom: NSColor(srgbRed: 0.968, green: 0.970, blue: 0.978, alpha: 0.90),
                    panelTop: NSColor(white: 1.0, alpha: 0.88),
                    panelBottom: NSColor(srgbRed: 0.960, green: 0.963, blue: 0.973, alpha: 0.92),
                    border: NSColor.black.withAlphaComponent(0.095),
                    topInnerHighlight: NSColor.white.withAlphaComponent(0.88),
                    separator: NSColor.black.withAlphaComponent(0.10),
                    primaryInk: NSColor(srgbRed: 0.09, green: 0.095, blue: 0.11, alpha: 0.92),
                    secondaryInk: NSColor(srgbRed: 0.28, green: 0.30, blue: 0.34, alpha: 0.78),
                    tertiaryInk: NSColor(srgbRed: 0.38, green: 0.40, blue: 0.45, alpha: 0.56),
                    hoverFill: NSColor.black.withAlphaComponent(0.06),
                    controlFill: NSColor.black.withAlphaComponent(0.055),
                    controlBorder: NSColor.black.withAlphaComponent(0.085),
                    accentFill: accent,
                    accentHoverFill: accent.blended(withFraction: 0.10, of: .black) ?? accent,
                    accentInk: .white,
                    positiveIdleFill: accent,
                    positiveHoverFill: accent.blended(withFraction: 0.10, of: .black) ?? accent,
                    positiveInk: .white,
                    dangerIdleFill: NSColor(srgbRed: 0.94, green: 0.22, blue: 0.20, alpha: 0.11),
                    dangerHoverFill: NSColor(srgbRed: 0.94, green: 0.22, blue: 0.20, alpha: 0.18),
                    dangerInk: NSColor(srgbRed: 0.84, green: 0.16, blue: 0.15, alpha: 1.0),
                    warningIdleFill: NSColor(srgbRed: 0.95, green: 0.55, blue: 0.05, alpha: 0.12),
                    warningHoverFill: NSColor(srgbRed: 0.95, green: 0.55, blue: 0.05, alpha: 0.20),
                    warningInk: NSColor(srgbRed: 0.72, green: 0.36, blue: 0.0, alpha: 1.0),
                    sliderTrack: NSColor.black.withAlphaComponent(0.14),
                    swatchSelectedRing: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.90),
                    swatchHoverRing: NSColor.black.withAlphaComponent(0.32),
                    shadowColor: NSColor.black.withAlphaComponent(0.16)
                )
            }
        }

        static func resolve(for appearance: NSAppearance?) -> GlassPalette {
            resolve(isDark: AnShotTheme.isDark(for: appearance))
        }
    }

    /// 原生毛玻璃晶透装饰层绘制。
    ///
    /// - Parameter usesRealBackdropBlur: 为 `true` 时，下方已有真实 `NSVisualEffectView` 实时模糊，
    ///   仅叠一层清透微润色、顶边内反光与 0.85pt 晶透外描边，绝不盖住实时背景模糊；
    ///   为 `false` 时（如高频 `CGContext` 胶囊或离线渲染），绘制同色调的冰晶白/烟熏深灰高透底。
    static func drawGlassSurface(
        path: CGPath,
        bounds: CGRect,
        palette: GlassPalette,
        isSecondaryPanel: Bool = false,
        usesRealBackdropBlur: Bool = false,
        borderColor: NSColor? = nil,
        borderWidth: CGFloat = 0.85,
        drawsTopHighlight: Bool = true,
        highlightCornerRadius: CGFloat = 0,
        isFlipped: Bool = true,
        in context: CGContext
    ) {
        context.saveGState()
        context.addPath(path)
        context.clip()
        if usesRealBackdropBlur {
            context.setFillColor(palette.glassTint.cgColor)
            context.fill(bounds)
        } else {
            let topColor = isSecondaryPanel ? palette.panelTop : palette.barTop
            let bottomColor = isSecondaryPanel ? palette.panelBottom : palette.barBottom
            let startPoint = CGPoint(x: bounds.midX, y: isFlipped ? bounds.minY : bounds.maxY)
            let endPoint = CGPoint(x: bounds.midX, y: isFlipped ? bounds.maxY : bounds.minY)
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
                locations: [0, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: startPoint,
                    end: endPoint,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            } else {
                context.setFillColor(bottomColor.cgColor)
                context.fill(bounds)
            }
        }
        context.restoreGState()

        if drawsTopHighlight {
            let insetX = min(bounds.width / 2, highlightCornerRadius + 3)
            let highlightRect = bounds.insetBy(dx: insetX, dy: 0)
            if highlightRect.width > 4 {
                let highlightY = isFlipped ? (bounds.minY + 1.0) : (bounds.maxY - 1.0)
                context.saveGState()
                context.setStrokeColor(palette.topInnerHighlight.cgColor)
                context.setLineWidth(0.75)
                context.beginPath()
                context.move(to: CGPoint(x: highlightRect.minX, y: highlightY))
                context.addLine(to: CGPoint(x: highlightRect.maxX, y: highlightY))
                context.strokePath()
                context.restoreGState()
            }
        }

        context.saveGState()
        context.addPath(path)
        context.setStrokeColor((borderColor ?? palette.border).cgColor)
        context.setLineWidth(borderWidth)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }

    /// 便捷圆角矩形原生毛玻璃装饰绘制。
    static func drawGlassRoundedRect(
        _ rect: CGRect,
        radius: CGFloat,
        palette: GlassPalette,
        isSecondaryPanel: Bool = false,
        usesRealBackdropBlur: Bool = false,
        borderColor: NSColor? = nil,
        borderWidth: CGFloat = 0.85,
        drawsTopHighlight: Bool = true,
        isFlipped: Bool = true,
        in context: CGContext
    ) {
        let clampedRadius = min(radius, min(rect.width, rect.height) / 2)
        let insetRect = rect.insetBy(dx: 0.45, dy: 0.45)
        let path = CGPath(
            roundedRect: insetRect,
            cornerWidth: clampedRadius,
            cornerHeight: clampedRadius,
            transform: nil
        )
        drawGlassSurface(
            path: path,
            bounds: insetRect,
            palette: palette,
            isSecondaryPanel: isSecondaryPanel,
            usesRealBackdropBlur: usesRealBackdropBlur,
            borderColor: borderColor,
            borderWidth: borderWidth,
            drawsTopHighlight: drawsTopHighlight,
            highlightCornerRadius: clampedRadius,
            isFlipped: isFlipped,
            in: context
        )
    }

    /// 绘制工具栏同款 6 点微粒拖拽握把（2 列 × 3 行），低干扰暗示浮条可自由拖动移位。
    static func drawDragHandleDots(
        centeredAt center: CGPoint,
        palette: GlassPalette,
        isDark: Bool,
        in context: CGContext
    ) {
        let dotSize: CGFloat = 1.9
        let colGap: CGFloat = 3.2
        let rowGap: CGFloat = 3.8

        context.saveGState()
        context.setFillColor(palette.secondaryInk.withAlphaComponent(isDark ? 0.38 : 0.34).cgColor)
        for col in 0 ..< 2 {
            for row in -1 ... 1 {
                let x = center.x + (CGFloat(col) - 0.5) * colGap - dotSize / 2
                let y = center.y + CGFloat(row) * rowGap - dotSize / 2
                context.fillEllipse(in: CGRect(x: x, y: y, width: dotSize, height: dotSize))
            }
        }
        context.restoreGState()
    }

    // ── 绘制辅助 ──

    /// 动态色构造器。
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// 填充圆角矩形（兼容 macOS 13.0）。
    static func fillRoundedRect(
        _ rect: CGRect,
        radius: CGFloat,
        color: NSColor,
        in context: CGContext
    ) {
        context.saveGState()
        context.setFillColor(color.cgColor)
        context.addPath(CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.fillPath()
        context.restoreGState()
    }

    /// 描边圆角矩形。
    static func strokeRoundedRect(
        _ rect: CGRect,
        radius: CGFloat,
        color: NSColor,
        lineWidth: CGFloat,
        in context: CGContext
    ) {
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.addPath(CGPath(
            roundedRect: rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.strokePath()
        context.restoreGState()
    }

    /// 绘制现代 macOS 风格的彩色微光泽圆角图标徽章（用于侧边栏 22×22 与页头 40×40）。
    static func drawBadgeTile(
        in rect: CGRect,
        radius: CGFloat,
        baseColor: NSColor,
        symbolName: String,
        symbolPointSize: CGFloat,
        symbolWeight: NSFont.Weight = .semibold,
        in context: CGContext
    ) {
        let clipPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(clipPath)
        context.clip()

        let rgb = baseColor.usingColorSpace(.sRGB) ?? baseColor
        let topColor = NSColor(
            srgbRed: min(1, rgb.redComponent * 1.12 + 0.06),
            green: min(1, rgb.greenComponent * 1.12 + 0.06),
            blue: min(1, rgb.blueComponent * 1.12 + 0.06),
            alpha: 1
        )
        let bottomColor = NSColor(
            srgbRed: max(0, rgb.redComponent * 0.86),
            green: max(0, rgb.greenComponent * 0.86),
            blue: max(0, rgb.blueComponent * 0.86),
            alpha: 1
        )
        let colors = [topColor.cgColor, bottomColor.cgColor] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
        } else {
            context.setFillColor(baseColor.cgColor)
            context.fill(rect)
        }

        // 顶部极细高光描边，塑造通透亚克力微立体感。
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.26).cgColor)
        context.setLineWidth(1.0)
        context.addPath(CGPath(
            roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(1, radius - 0.5),
            cornerHeight: max(1, radius - 0.5),
            transform: nil
        ))
        context.strokePath()
        context.restoreGState()

        // 绘制居中纯白符号。
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let size = symbol.size
            symbol.draw(in: NSRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    /// 绘制克制的线性符号徽章：中性半透明圆角底 + 极细描边 + 低饱和着色符号。
    ///
    /// 侧边栏与页头统一使用这一套「中性线性圆角符号 + 低饱和强调」语法，
    /// 不再堆叠五颜六色的高饱和方块徽章。
    static func drawNeutralGlyphTile(
        in rect: CGRect,
        radius: CGFloat,
        fillColor: NSColor,
        borderColor: NSColor,
        symbolName: String,
        symbolPointSize: CGFloat,
        symbolWeight: NSFont.Weight = .medium,
        symbolTint: NSColor,
        in context: CGContext
    ) {
        let clampedRadius = min(radius, min(rect.width, rect.height) / 2)
        let path = CGPath(
            roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(1, clampedRadius - 0.5),
            cornerHeight: max(1, clampedRadius - 0.5),
            transform: nil
        )
        context.saveGState()
        context.addPath(path)
        context.setFillColor(fillColor.cgColor)
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(borderColor.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()

        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [symbolTint]))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let size = symbol.size
        symbol.draw(in: NSRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }
}

// MARK: - 全域动态主题表面（自动响应浅/深外观切换）

/// 统一动态背景表面容器：所有窗口/面板背景与内嵌卡片共用，彻底消除在 `init` 中写死 `.cgColor` 的外观冻结。
final class ThemedSurfaceView: NSView {
    enum SurfaceKind {
        case windowBackground
        /// 设置窗右侧大圆角「内容舞台」：舞台底色 + 极细轮廓。
        case stage
        case card
        case inset
        case previewCanvas
        case floating(cornerRadius: CGFloat)
    }

    private let kind: SurfaceKind
    private let customCornerRadius: CGFloat?

    init(kind: SurfaceKind, cornerRadius: CGFloat? = nil, frame: NSRect = .zero) {
        self.kind = kind
        self.customCornerRadius = cornerRadius
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        switch kind {
        case .windowBackground:
            layer?.backgroundColor = AnShotTheme.windowBackground.cgColor
            layer?.cornerRadius = customCornerRadius ?? 0
            layer?.borderWidth = 0
            layer?.borderColor = nil
        case .stage:
            layer?.backgroundColor = AnShotTheme.stageBackground.cgColor
            layer?.cornerRadius = customCornerRadius ?? AnShotTheme.stageRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            layer?.borderColor = AnShotTheme.stageBorder.cgColor
        case .card:
            layer?.backgroundColor = AnShotTheme.cardBackground.cgColor
            layer?.cornerRadius = customCornerRadius ?? AnShotTheme.cardRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            layer?.borderColor = AnShotTheme.cardBorder.cgColor
        case .inset:
            layer?.backgroundColor = AnShotTheme.insetBackground.cgColor
            layer?.cornerRadius = customCornerRadius ?? AnShotTheme.surfaceRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 0
            layer?.borderColor = nil
        case .previewCanvas:
            layer?.backgroundColor = AnShotTheme.previewCanvasBackground.cgColor
            layer?.cornerRadius = customCornerRadius ?? 6
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            layer?.borderColor = AnShotTheme.cardBorder.cgColor
            layer?.masksToBounds = true
        case .floating(let radius):
            layer?.backgroundColor = AnShotTheme.floatingSurface.cgColor
            layer?.cornerRadius = customCornerRadius ?? radius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            layer?.borderColor = AnShotTheme.floatingBorder.cgColor
            layer?.masksToBounds = true
        }
    }
}

/// 全域 macOS 原生真毛玻璃容器视图（01 精修版：真实 `NSVisualEffectView` 实时背景模糊 + 12pt 连续曲率圆角 + 晶透边光）。
///
/// 底层永久驻留 `NSVisualEffectView(state: .active)` 与透明晶透边框装饰层，
/// 任何通过 `addSubview` 加入的业务控件均自动叠加于毛玻璃之上且不被遮挡，彻底告别假渐变塑料感。
class AnShotGlassSurfaceView: NSView {

    var onHoverChanged: ((Bool) -> Void)?
    var onClick: (() -> Void)?

    let cornerRadius: CGFloat
    let isSecondaryPanel: Bool
    let showsDragHandle: Bool
    let dragHandleLeadingInset: CGFloat
    var drawsTopHighlight: Bool

    private let effectView: GlassBackdropEffectView
    private let rimView: GlassFrostRimView
    private var hoverArea: NSTrackingArea?
    private var isAdjustingBackdropOrder = false

    #if DEBUG
    /// 供测试校验本容器是否真实挂载了激活态 `NSVisualEffectView`。
    var hasRealBackdropBlurForTesting: Bool {
        effectView.superview === self && effectView.state == .active
    }
    #endif

    init(
        frame frameRect: NSRect = .zero,
        cornerRadius: CGFloat = AnShotTheme.toolbarRadius,
        isSecondaryPanel: Bool = false,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        showsDragHandle: Bool = false,
        dragHandleLeadingInset: CGFloat = 9.5,
        drawsTopHighlight: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.isSecondaryPanel = isSecondaryPanel
        self.showsDragHandle = showsDragHandle
        self.dragHandleLeadingInset = dragHandleLeadingInset
        self.drawsTopHighlight = drawsTopHighlight

        let effect = GlassBackdropEffectView(frame: CGRect(origin: .zero, size: frameRect.size))
        effect.material = isSecondaryPanel ? .popover : .hudWindow
        effect.blendingMode = blendingMode
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        self.effectView = effect

        let rim = GlassFrostRimView(
            frame: CGRect(origin: .zero, size: frameRect.size),
            cornerRadius: cornerRadius,
            isSecondaryPanel: isSecondaryPanel,
            showsDragHandle: showsDragHandle,
            dragHandleLeadingInset: dragHandleLeadingInset,
            drawsTopHighlight: drawsTopHighlight
        )
        rim.autoresizingMask = [.width, .height]
        self.rimView = rim

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        super.addSubview(effect)
        super.addSubview(rim)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isOpaque: Bool { false }

    override var isHidden: Bool {
        didSet {
            if oldValue != isHidden {
                effectView.state = isHidden ? .inactive : .active
            }
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard !isAdjustingBackdropOrder, subview !== effectView, subview !== rimView else { return }
        ensureBackdropAtBottom()
    }

    private func ensureBackdropAtBottom() {
        isAdjustingBackdropOrder = true
        defer { isAdjustingBackdropOrder = false }
        let ordered = subviews
        if ordered.first !== effectView || (ordered.count > 1 && ordered[1] !== rimView) {
            effectView.removeFromSuperviewWithoutNeedingDisplay()
            rimView.removeFromSuperviewWithoutNeedingDisplay()
            if let firstBusiness = subviews.first {
                super.addSubview(effectView, positioned: .below, relativeTo: firstBusiness)
                super.addSubview(rimView, positioned: .above, relativeTo: effectView)
            } else {
                super.addSubview(effectView)
                super.addSubview(rimView)
            }
        }
    }

    override func layout() {
        super.layout()
        effectView.frame = bounds
        rimView.frame = bounds
        rimView.drawsTopHighlight = drawsTopHighlight
        let clampedRadius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        effectView.layer?.cornerRadius = clampedRadius
        layer?.cornerRadius = clampedRadius
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rimView.needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        guard onHoverChanged != nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        if let onClick {
            onClick()
            return
        }
        super.mouseDown(with: event)
    }
}

/// 透传命中事件的原生毛玻璃背板（不抢占子按钮点击与窗口拖动）。
final class GlassBackdropEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 贴合于真毛玻璃之上的轻透晶光装饰层（微润色 + 顶边反光 + 0.85pt 晶透外框 + 可选 6 点握把）。
private final class GlassFrostRimView: NSView {
    let cornerRadius: CGFloat
    let isSecondaryPanel: Bool
    let showsDragHandle: Bool
    let dragHandleLeadingInset: CGFloat
    var drawsTopHighlight: Bool {
        didSet { if oldValue != drawsTopHighlight { needsDisplay = true } }
    }

    init(
        frame frameRect: NSRect,
        cornerRadius: CGFloat,
        isSecondaryPanel: Bool,
        showsDragHandle: Bool,
        dragHandleLeadingInset: CGFloat,
        drawsTopHighlight: Bool
    ) {
        self.cornerRadius = cornerRadius
        self.isSecondaryPanel = isSecondaryPanel
        self.showsDragHandle = showsDragHandle
        self.dragHandleLeadingInset = dragHandleLeadingInset
        self.drawsTopHighlight = drawsTopHighlight
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = AnShotTheme.GlassPalette.resolve(isDark: isDark)

        AnShotTheme.drawGlassRoundedRect(
            bounds,
            radius: cornerRadius,
            palette: palette,
            isSecondaryPanel: isSecondaryPanel,
            usesRealBackdropBlur: true,
            drawsTopHighlight: drawsTopHighlight,
            isFlipped: isFlipped,
            in: ctx
        )

        if showsDragHandle {
            AnShotTheme.drawDragHandleDots(
                centeredAt: CGPoint(x: dragHandleLeadingInset, y: bounds.midY),
                palette: palette,
                isDark: isDark,
                in: ctx
            )
        }
    }
}
