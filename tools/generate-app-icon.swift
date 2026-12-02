import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

setbuf(stdout, nil)

// ============================================================================
// anShot 统一品牌图标生成器（App Icon ↔ 菜单栏图标 100% 几何同源）
//
// 核心造型：
//   - 底板：macOS HIG 规范 824×824（1024 画布四周留白 100）深空午夜蓝光学玻璃底板
//   - 主体：四枚圆润光学取景角标（arm = 0.34S, cornerRadius = 0.20S）
//   - 焦点：居中饱满四芒快门星芒（radius = 0.258S, tension = 0.22）
//
// 与 Packages/AnShotUI/Sources/AnShotUI/AnShotBrandIcon.swift 共享完全一致的几何比例常量。
// ============================================================================

enum BrandGeometry {
    static let bracketArmRatio: CGFloat = 0.34
    static let bracketCornerRadiusRatio: CGFloat = 0.20
    static let sparkRadiusRatio: CGFloat = 0.275
    static let sparkTensionRatio: CGFloat = 0.27
}

func makeViewfinderBracketsPath(in rect: CGRect) -> CGPath {
    let side = min(rect.width, rect.height)
    let r = CGRect(x: rect.midX - side * 0.5, y: rect.midY - side * 0.5, width: side, height: side)
    let arm = side * BrandGeometry.bracketArmRatio
    let cr = side * BrandGeometry.bracketCornerRadiusRatio
    let path = CGMutablePath()

    // 左上
    path.move(to: CGPoint(x: r.minX, y: r.maxY - arm))
    path.addLine(to: CGPoint(x: r.minX, y: r.maxY - cr))
    path.addArc(center: CGPoint(x: r.minX + cr, y: r.maxY - cr), radius: cr, startAngle: .pi, endAngle: .pi * 0.5, clockwise: true)
    path.addLine(to: CGPoint(x: r.minX + arm, y: r.maxY))

    // 右上
    path.move(to: CGPoint(x: r.maxX - arm, y: r.maxY))
    path.addLine(to: CGPoint(x: r.maxX - cr, y: r.maxY))
    path.addArc(center: CGPoint(x: r.maxX - cr, y: r.maxY - cr), radius: cr, startAngle: .pi * 0.5, endAngle: 0, clockwise: true)
    path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - arm))

    // 右下
    path.move(to: CGPoint(x: r.maxX, y: r.minY + arm))
    path.addLine(to: CGPoint(x: r.maxX, y: r.minY + cr))
    path.addArc(center: CGPoint(x: r.maxX - cr, y: r.minY + cr), radius: cr, startAngle: 0, endAngle: -.pi * 0.5, clockwise: true)
    path.addLine(to: CGPoint(x: r.maxX - arm, y: r.minY))

    // 左下
    path.move(to: CGPoint(x: r.minX + arm, y: r.minY))
    path.addLine(to: CGPoint(x: r.minX + cr, y: r.minY))
    path.addArc(center: CGPoint(x: r.minX + cr, y: r.minY + cr), radius: cr, startAngle: -.pi * 0.5, endAngle: -.pi, clockwise: true)
    path.addLine(to: CGPoint(x: r.minX, y: r.minY + arm))

    return path
}

func makeCaptureSparkPath(center: CGPoint, radius: CGFloat) -> CGPath {
    let k = radius * BrandGeometry.sparkTensionRatio
    let top = CGPoint(x: center.x, y: center.y + radius)
    let right = CGPoint(x: center.x + radius, y: center.y)
    let bottom = CGPoint(x: center.x, y: center.y - radius)
    let left = CGPoint(x: center.x - radius, y: center.y)

    let path = CGMutablePath()
    path.move(to: top)
    path.addCurve(to: right, control1: CGPoint(x: center.x, y: center.y + k), control2: CGPoint(x: center.x + k, y: center.y))
    path.addCurve(to: bottom, control1: CGPoint(x: center.x + k, y: center.y), control2: CGPoint(x: center.x, y: center.y - k))
    path.addCurve(to: left, control1: CGPoint(x: center.x, y: center.y - k), control2: CGPoint(x: center.x - k, y: center.y))
    path.addCurve(to: top, control1: CGPoint(x: center.x - k, y: center.y), control2: CGPoint(x: center.x, y: center.y + k))
    path.closeSubpath()
    return path
}

/// 生成 macOS 连续圆角底板路径（贴近苹果 Squircle 超椭圆曲线质感）。
func makeContinuousPlatePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    let nsPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    var transform = CGAffineTransform.identity
    return nsPath.cgPath.copy(using: &transform) ?? CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func drawAppIcon(side: CGFloat) -> CGImage {
    let scale = side / 1024.0
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: Int(side),
        height: Int(side),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    let inset = 100.0 * scale
    let plate = CGRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
    let plateRadius = 186.0 * scale
    let platePath = makeContinuousPlatePath(in: plate, radius: plateRadius)
    let center = CGPoint(x: plate.midX, y: plate.midY)

    // ── ① 底板柔和悬浮投影（在浅色 Finder / 桌面壁纸上更有实体层次） ──
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18.0 * scale),
        blur: 34.0 * scale,
        color: CGColor(red: 0.02, green: 0.05, blue: 0.12, alpha: 0.34)
    )
    ctx.setFillColor(CGColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 1.0))
    ctx.addPath(platePath)
    ctx.fillPath()
    ctx.restoreGState()

    // ── ② 光学午夜蓝玻璃底板 ──
    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.clip()

    // 深邃高级午夜蓝三段对角渐变
    let bgGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.135, green: 0.195, blue: 0.315, alpha: 1.0), // #223250 顶部冷光蓝灰
            CGColor(red: 0.078, green: 0.114, blue: 0.192, alpha: 1.0), // #141D31 中段深海午夜
            CGColor(red: 0.043, green: 0.063, blue: 0.114, alpha: 1.0), // #0B101D 底部沉稳墨蓝
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: plate.minX + plate.width * 0.2, y: plate.maxY),
        end: CGPoint(x: plate.maxX - plate.width * 0.15, y: plate.minY),
        options: []
    )

    // 顶沿克制光学曲面反光（模拟镜头表镜的微弱天光）
    let topSheen = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.65, green: 0.84, blue: 1.0, alpha: 0.14),
            CGColor(red: 0.65, green: 0.84, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topSheen,
        startCenter: CGPoint(x: plate.midX, y: plate.maxY + 60.0 * scale),
        startRadius: 20.0 * scale,
        endCenter: CGPoint(x: plate.midX, y: plate.maxY - 60.0 * scale),
        endRadius: 560.0 * scale,
        options: []
    )

    // 中心光学景深辉光（托起天青快门星芒）
    let centerGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.30),
            CGColor(red: 0.15, green: 0.45, blue: 0.95, alpha: 0.11),
            CGColor(red: 0.05, green: 0.10, blue: 0.24, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 0.46, 1.0]
    )!
    ctx.drawRadialGradient(
        centerGlow,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: 340.0 * scale,
        options: []
    )

    // 极细精密对焦同心微环（大尺寸质感细节，小尺寸自然融化）
    let reticleRadius = 178.0 * scale
    ctx.setStrokeColor(CGColor(red: 0.75, green: 0.90, blue: 1.0, alpha: 0.08))
    ctx.setLineWidth(2.5 * scale)
    ctx.strokeEllipse(in: CGRect(x: center.x - reticleRadius, y: center.y - reticleRadius, width: reticleRadius * 2, height: reticleRadius * 2))

    // ── ③ 四枚圆润光学取景角标（与菜单栏图标 1:1 比例对应） ──
    let frameSide = 468.0 * scale
    let frameRect = CGRect(x: center.x - frameSide * 0.5, y: center.y - frameSide * 0.5, width: frameSide, height: frameSide)
    let bracketLineWidth = 48.0 * scale
    let rawBracketPath = makeViewfinderBracketsPath(in: frameRect)
    let strokedBracketPath = rawBracketPath.copy(
        strokingWithWidth: bracketLineWidth,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )

    // 角标悬浮软阴影
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10.0 * scale),
        blur: 22.0 * scale,
        color: CGColor(red: 0.0, green: 0.02, blue: 0.08, alpha: 0.48)
    )
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.addPath(strokedBracketPath)
    ctx.fillPath()
    ctx.restoreGState()

    // 角标银白微渐变（顶白底微银，更有立体反射感）
    ctx.saveGState()
    ctx.addPath(strokedBracketPath)
    ctx.clip()
    let bracketGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            CGColor(red: 0.91, green: 0.95, blue: 0.99, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        bracketGrad,
        start: CGPoint(x: center.x, y: frameRect.maxY + bracketLineWidth),
        end: CGPoint(x: center.x, y: frameRect.minY - bracketLineWidth),
        options: []
    )
    ctx.restoreGState()

    // ── ④ 居中流光四芒快门星芒（与菜单栏图标 1:1 比例对应） ──
    let sparkRadius = frameSide * BrandGeometry.sparkRadiusRatio
    let sparkPath = makeCaptureSparkPath(center: center, radius: sparkRadius)

    // 外散天青快门微光
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 0),
        blur: 40.0 * scale,
        color: CGColor(red: 0.22, green: 0.78, blue: 1.0, alpha: 0.65)
    )
    ctx.setFillColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0))
    ctx.addPath(sparkPath)
    ctx.fillPath()
    ctx.restoreGState()

    // 星芒主体：冰青 → 晶蓝宝石渐变
    ctx.saveGState()
    ctx.addPath(sparkPath)
    ctx.clip()
    let sparkGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.72, green: 0.96, blue: 1.0, alpha: 1.0),  // #B8F5FF 晶亮冰青高光
            CGColor(red: 0.22, green: 0.74, blue: 0.98, alpha: 1.0), // #38BDFA 鲜明苹果天青
            CGColor(red: 0.04, green: 0.48, blue: 0.96, alpha: 1.0), // #0A7AF5 深邃系统蓝
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawLinearGradient(
        sparkGrad,
        start: CGPoint(x: center.x - sparkRadius * 0.35, y: center.y + sparkRadius),
        end: CGPoint(x: center.x + sparkRadius * 0.45, y: center.y - sparkRadius),
        options: []
    )

    // 星芒中心晶透高光内核
    let coreGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.78),
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        coreGlow,
        startCenter: CGPoint(x: center.x - 10.0 * scale, y: center.y + 12.0 * scale),
        startRadius: 0,
        endCenter: center,
        endRadius: sparkRadius * 0.56,
        options: []
    )
    ctx.restoreGState()

    // ── ⑤ 底板内高光玻璃描边（Rim Light） ──
    let innerStrokePath = makeContinuousPlatePath(in: plate.insetBy(dx: 1.5 * scale, dy: 1.5 * scale), radius: plateRadius - 1.5 * scale)
    let rimStroked = innerStrokePath.copy(strokingWithWidth: 3.0 * scale, lineCap: .round, lineJoin: .round, miterLimit: 4)
    ctx.saveGState()
    ctx.addPath(rimStroked)
    ctx.clip()
    let rimGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.20),
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.05),
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.02),
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: plate.midX, y: plate.maxY),
        end: CGPoint(x: plate.midX, y: plate.minY),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState()
    return ctx.makeImage()!
}

/// 生成视觉验收对比画布（App Icon 大/中/小 + 浅色/深色菜单栏图标放大与 1:1 真实渲染对照）。
func drawPreviewSheet(masterAppIcon: CGImage) -> CGImage {
    let w = 960
    let h = 440
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    // 左侧浅色展示底、右侧深色展示底
    ctx.setFillColor(CGColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
    ctx.setFillColor(CGColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1.0))
    ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))

    // 浅色背景上的 App Icon（220px & 64px）
    ctx.draw(masterAppIcon, in: CGRect(x: 42, y: 155, width: 220, height: 220))
    ctx.draw(masterAppIcon, in: CGRect(x: 288, y: 233, width: 64, height: 64))
    ctx.draw(masterAppIcon, in: CGRect(x: 374, y: 249, width: 32, height: 32))

    // 深色背景上的 App Icon（220px & 64px）
    ctx.draw(masterAppIcon, in: CGRect(x: 522, y: 155, width: 220, height: 220))
    ctx.draw(masterAppIcon, in: CGRect(x: 768, y: 233, width: 64, height: 64))
    ctx.draw(masterAppIcon, in: CGRect(x: 854, y: 249, width: 32, height: 32))

    // 模拟浅色 & 深色菜单栏条（并排呈现 36px 2x 真实大小 + 128px 放大细节检验）
    func drawMenuGlyph(in rect: CGRect, color: CGColor) {
        let side = min(rect.width, rect.height)
        let frameSide = side * (13.8 / 18.0)
        let frameRect = CGRect(x: rect.midX - frameSide * 0.5, y: rect.midY - frameSide * 0.5, width: frameSide, height: frameSide)
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(side * (1.65 / 18.0))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(makeViewfinderBracketsPath(in: frameRect))
        ctx.strokePath()
        ctx.addPath(makeCaptureSparkPath(center: CGPoint(x: rect.midX, y: rect.midY), radius: frameSide * BrandGeometry.sparkRadiusRatio))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 浅色菜单栏模拟条
    let lightBar = CGRect(x: 42, y: 42, width: 396, height: 84)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
    ctx.addPath(CGPath(roundedRect: lightBar, cornerWidth: 16, cornerHeight: 16, transform: nil))
    ctx.fillPath()
    drawMenuGlyph(in: CGRect(x: 76, y: 66, width: 36, height: 36), color: CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    drawMenuGlyph(in: CGRect(x: 150, y: 56, width: 56, height: 56), color: CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    drawMenuGlyph(in: CGRect(x: 244, y: 48, width: 72, height: 72), color: CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))

    // 深色菜单栏模拟条
    let darkBar = CGRect(x: 522, y: 42, width: 396, height: 84)
    ctx.setFillColor(CGColor(red: 0.16, green: 0.19, blue: 0.25, alpha: 0.95))
    ctx.addPath(CGPath(roundedRect: darkBar, cornerWidth: 16, cornerHeight: 16, transform: nil))
    ctx.fillPath()
    drawMenuGlyph(in: CGRect(x: 556, y: 66, width: 36, height: 36), color: CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    drawMenuGlyph(in: CGRect(x: 630, y: 56, width: 56, height: 56), color: CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    drawMenuGlyph(in: CGRect(x: 724, y: 48, width: 72, height: 72), color: CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))

    return ctx.makeImage()!
}

/// 去除 CoreGraphics 渐变默认注入的 1–2 bit 肉眼不可见随机抖动噪点，
/// 同时完整保留 8-bit Alpha 抗锯齿并将全透明外围像素 RGB 归零，
/// 使 `Assets.car` 的 LZFSE/ZIP 体积直降 ~60%（PSNR ≈ 48 dB，视觉零色带）。
func stripImperceptibleGradientDither(_ image: CGImage) -> CGImage {
    let w = image.width
    let h = image.height
    let bytesPerRow = w * 4
    var pixels = [UInt8](repeating: 0, count: h * bytesPerRow)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return image
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    for i in stride(from: 0, to: pixels.count, by: 4) {
        let a = pixels[i + 3]
        if a == 0 {
            pixels[i] = 0
            pixels[i + 1] = 0
            pixels[i + 2] = 0
        } else {
            // 四舍五入到最近 4 的倍数（最大误差 ±2/255 ≈ 0.78%，低于人眼分辨阈值）
            for c in 0..<3 {
                let v = Int(pixels[i + c])
                let rounded = min(Int(a), ((v + 2) >> 2) << 2)
                pixels[i + c] = UInt8(max(0, min(255, rounded)))
            }
        }
    }
    return ctx.makeImage() ?? image
}

func write(_ image: CGImage, to path: String) {
    let finalImage = image.width >= 256 ? stripImperceptibleGradientDither(image) : image
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        print("❌ 无法创建 \(path)")
        return
    }
    CGImageDestinationAddImage(dest, finalImage, nil)
    if CGImageDestinationFinalize(dest) {
        print("✅ \(path)")
    } else {
        print("❌ 写入失败 \(path)")
    }
}

let args = CommandLine.arguments
let assetsDir = args.count > 1 ? args[1] : "App/Assets.xcassets/AppIcon.appiconset"
let previewPath = args.count > 2 ? args[2] : nil

let variants: [(name: String, side: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

let master = drawAppIcon(side: 1024)
for variant in variants {
    if variant.side == 1024 {
        write(master, to: "\(assetsDir)/\(variant.name).png")
        continue
    }
    let ctx = CGContext(
        data: nil,
        width: variant.side,
        height: variant.side,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(master, in: CGRect(x: 0, y: 0, width: CGFloat(variant.side), height: CGFloat(variant.side)))
    write(ctx.makeImage()!, to: "\(assetsDir)/\(variant.name).png")
}

if let previewPath, !previewPath.isEmpty {
    write(drawPreviewSheet(masterAppIcon: master), to: previewPath)
}
