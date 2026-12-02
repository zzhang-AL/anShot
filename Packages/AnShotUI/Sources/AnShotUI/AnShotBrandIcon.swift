import AppKit
import CoreGraphics
import Foundation

/// anShot 统一品牌几何图腾（App Icon、菜单栏图标、配对页图标共享同一套几何比例）。
///
/// 核心造型：四枚圆润光学取景角标 + 居中饱满四芒快门星芒，
/// 保证应用图标（彩色光学材质）与菜单栏图标（18pt 单色 Template 线稿）视觉严格对应。
public enum AnShotBrandIcon {

    /// 同源几何比例常量（相对于取景框外缘正方形边长 S）。
    public enum Geometry {
        /// 角标沿边延伸臂长占边长比例（每边中央自然形成 32% 的通透呼吸开口）。
        public static let bracketArmRatio: CGFloat = 0.34
        /// 角标转角圆弧半径占边长比例（连续柔润观感，非尖锐工业直角）。
        public static let bracketCornerRadiusRatio: CGFloat = 0.20
        /// 居中快门四芒星外接半半径占边长比例。
        public static let sparkRadiusRatio: CGFloat = 0.275
        /// 四芒星贝塞尔腰部控制点张力系数（饱满灵动，小尺寸不发虚）。
        public static let sparkTensionRatio: CGFloat = 0.27
    }

    /// 构造四枚对称圆润光学取景角标路径（CoreGraphics 坐标系，左下原点）。
    public static func makeViewfinderBracketsPath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let r = CGRect(
            x: rect.midX - side * 0.5,
            y: rect.midY - side * 0.5,
            width: side,
            height: side
        )
        let arm = side * Geometry.bracketArmRatio
        let cr = side * Geometry.bracketCornerRadiusRatio
        let path = CGMutablePath()

        // 左上角
        path.move(to: CGPoint(x: r.minX, y: r.maxY - arm))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY - cr))
        path.addArc(
            center: CGPoint(x: r.minX + cr, y: r.maxY - cr),
            radius: cr,
            startAngle: .pi,
            endAngle: .pi * 0.5,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: r.minX + arm, y: r.maxY))

        // 右上角
        path.move(to: CGPoint(x: r.maxX - arm, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX - cr, y: r.maxY))
        path.addArc(
            center: CGPoint(x: r.maxX - cr, y: r.maxY - cr),
            radius: cr,
            startAngle: .pi * 0.5,
            endAngle: 0,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - arm))

        // 右下角
        path.move(to: CGPoint(x: r.maxX, y: r.minY + arm))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + cr))
        path.addArc(
            center: CGPoint(x: r.maxX - cr, y: r.minY + cr),
            radius: cr,
            startAngle: 0,
            endAngle: -.pi * 0.5,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: r.maxX - arm, y: r.minY))

        // 左下角
        path.move(to: CGPoint(x: r.minX + arm, y: r.minY))
        path.addLine(to: CGPoint(x: r.minX + cr, y: r.minY))
        path.addArc(
            center: CGPoint(x: r.minX + cr, y: r.minY + cr),
            radius: cr,
            startAngle: -.pi * 0.5,
            endAngle: -.pi,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + arm))

        return path
    }

    /// 构造居中四芒快门星芒路径（三次贝塞尔内凹弧，小尺寸依然饱满锐利）。
    public static func makeCaptureSparkPath(center: CGPoint, radius: CGFloat) -> CGPath {
        let k = radius * Geometry.sparkTensionRatio
        let top = CGPoint(x: center.x, y: center.y + radius)
        let right = CGPoint(x: center.x + radius, y: center.y)
        let bottom = CGPoint(x: center.x, y: center.y - radius)
        let left = CGPoint(x: center.x - radius, y: center.y)

        let path = CGMutablePath()
        path.move(to: top)
        path.addCurve(
            to: right,
            control1: CGPoint(x: center.x, y: center.y + k),
            control2: CGPoint(x: center.x + k, y: center.y)
        )
        path.addCurve(
            to: bottom,
            control1: CGPoint(x: center.x + k, y: center.y),
            control2: CGPoint(x: center.x, y: center.y - k)
        )
        path.addCurve(
            to: left,
            control1: CGPoint(x: center.x, y: center.y - k),
            control2: CGPoint(x: center.x - k, y: center.y)
        )
        path.addCurve(
            to: top,
            control1: CGPoint(x: center.x - k, y: center.y),
            control2: CGPoint(x: center.x, y: center.y + k)
        )
        path.closeSubpath()
        return path
    }

    /// 生成 macOS 顶部菜单栏专用同源 Template 矢量图标（默认 18×18pt，Retina 下自动高清渲染）。
    ///
    /// 与 App Icon 共享同一套四角取景框与居中快门星芒几何造型，系统自动随浅色/深色菜单栏反色。
    public static func makeMenuBarIcon(canvasSize: CGFloat = 18.0) -> NSImage {
        let size = NSSize(width: canvasSize, height: canvasSize)
        let image = NSImage(size: size, flipped: false) { bounds in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            defer { ctx.restoreGState() }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            // 18pt 画布内留出上下左右舒适呼吸边，取景框中心线区域为 13.8pt，叠加 1.65pt 线宽后光学高度约 15.45pt（完美契合 macOS HIG）。
            let frameSide = canvasSize * (13.8 / 18.0)
            let frameRect = CGRect(
                x: bounds.midX - frameSide * 0.5,
                y: bounds.midY - frameSide * 0.5,
                width: frameSide,
                height: frameSide
            )
            let lineWidth = canvasSize * (1.65 / 18.0)

            let color = NSColor.black.cgColor
            ctx.setStrokeColor(color)
            ctx.setFillColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // 1) 四枚同源圆润取景角标
            ctx.addPath(makeViewfinderBracketsPath(in: frameRect))
            ctx.strokePath()

            // 2) 居中同源四芒快门星芒
            let sparkRadius = frameSide * Geometry.sparkRadiusRatio
            ctx.addPath(makeCaptureSparkPath(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: sparkRadius))
            ctx.fillPath()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "anShot"
        return image
    }

    /// 生成彩色光学玻璃品牌图标（用于关于页与欢迎引导页）。
    ///
    /// 优先从打包后的 `.app` 主 Bundle 加载正式 `AppIcon` 资源；在开发单测或无图标宿主环境中
    /// 回退为同源几何路径绘制的高清深空蓝圆角光学图标，避免系统通用占位文件夹图。
    public static func makeAppIconImage(size: CGFloat = 40.0) -> NSImage {
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let bundled = NSImage(contentsOf: icnsURL) {
            bundled.size = NSSize(width: size, height: size)
            bundled.accessibilityDescription = "anShot"
            return bundled
        }
        if let iconName = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let bundled = Bundle.main.image(forResource: NSImage.Name(iconName)) {
            let copy = bundled.copy() as? NSImage ?? bundled
            copy.size = NSSize(width: size, height: size)
            copy.accessibilityDescription = "anShot"
            return copy
        }
        return makeRenderedAppIcon(size: size)
    }

    /// 使用同源取景框与四芒星几何直接渲染高清彩色品牌图标。
    public static func makeRenderedAppIcon(size: CGFloat = 40.0) -> NSImage {
        let canvas = NSSize(width: size, height: size)
        let image = NSImage(size: canvas, flipped: false) { bounds in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            defer { ctx.restoreGState() }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let inset = max(0.75, size * 0.03)
            let plate = bounds.insetBy(dx: inset, dy: inset)
            let radius = plate.width * 0.225
            let platePath = NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius)

            // 1) 深海蓝到靛青的光学镜片渐变底座
            ctx.saveGState()
            platePath.addClip()
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let gradientColors = [
                NSColor(srgbRed: 0.17, green: 0.56, blue: 1.0, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.09, green: 0.36, blue: 0.86, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.07, green: 0.22, blue: 0.58, alpha: 1.0).cgColor,
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: gradientColors, locations: [0.0, 0.52, 1.0]) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: plate.minX, y: plate.maxY),
                    end: CGPoint(x: plate.maxX, y: plate.minY),
                    options: []
                )
            }
            // 顶部微弱玻璃高光柔晕
            let glowColors = [
                NSColor.white.withAlphaComponent(0.32).cgColor,
                NSColor.white.withAlphaComponent(0.0).cgColor,
            ] as CFArray
            if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
                ctx.drawRadialGradient(
                    glow,
                    startCenter: CGPoint(x: plate.midX, y: plate.maxY * 0.92),
                    startRadius: 0,
                    endCenter: CGPoint(x: plate.midX, y: plate.maxY * 0.72),
                    endRadius: plate.width * 0.68,
                    options: []
                )
            }
            ctx.restoreGState()

            // 2) 外缘细腻玻璃内高光描边
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
            ctx.setLineWidth(max(0.75, size * 0.022))
            platePath.stroke()

            // 3) 同源取景角标 + 居中四芒快门星芒
            let frameSide = plate.width * 0.56
            let frameRect = CGRect(
                x: plate.midX - frameSide * 0.5,
                y: plate.midY - frameSide * 0.5,
                width: frameSide,
                height: frameSide
            )
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.98).cgColor)
            ctx.setLineWidth(max(1.5, size * 0.068))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            ctx.addPath(makeViewfinderBracketsPath(in: frameRect))
            ctx.strokePath()

            let sparkRadius = frameSide * Geometry.sparkRadiusRatio
            ctx.addPath(makeCaptureSparkPath(center: CGPoint(x: plate.midX, y: plate.midY), radius: sparkRadius))
            ctx.fillPath()

            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "anShot"
        return image
    }
}
