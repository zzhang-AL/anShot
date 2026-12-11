//
//  ContinuousCornerClip.swift
//  AnShotCore
//
//  Apple G2 连续曲率圆角（Squircle）几何与像素级裁切。
//
//  ── 为什么需要这个文件 ──────────────────────────────────────
//
//  `CGPath(roundedRect:cornerWidth:cornerHeight:)` 与 `addArc` 只能得到
//  **G1 切向连续**的普通圆角：直线段与圆弧相接处曲率从 0 突跳到 `1/r`，
//  人眼在浅色大圆角上能明显看出「折痕」。Apple 的 `CALayerCornerCurve.continuous`
//  采用超椭圆（G2 曲率连续）构造，直线段曲率 0 → 缓入贝塞尔平滑抬升 →
//  中段同心真圆弧 → 缓出贝塞尔对称回落 → 直线段曲率 0。
//
//  本文件把这套纯几何构造放进 AnShotCore：
//  - 不依赖 AppKit / SwiftUI，可在单元测试里逐段验证；
//  - 图片导出与拼图贴图共用同一套路径，避免「屏幕上圆、导出后尖」；
//  - 转角延伸距按短边比例安全夹取，小图/小圆角绝不自交。
//
//  ── 几何约定 ────────────────────────────────────────────────
//
//  全部使用 CoreGraphics 绘图坐标（原点左下、y 轴向上）。
//  路径本身是上下左右对称的，因此坐标轴方向不影响最终裁切形状。
//

import CoreGraphics
import Foundation

/// Apple G2 连续曲率圆角几何与透明四角裁切。
///
/// 提供从「圆角半径」到「超椭圆 CGPath」再到「带 alpha 通道的裁切图像」的完整链路，
/// 供选区导出、拼图合成、贴图圆角等所有需要 Apple 风格圆角的场景复用。
public enum ContinuousCornerClip {

    // MARK: - 常量

    /// Apple 连续曲率标准平滑系数。
    ///
    /// 标准延伸距为 `1.528665 × r`，其中 `1.528665 = 1 + 0.528665`。
    /// 该数值与 `CALayerCornerCurve.continuous` 的观感一致：
    /// 缓入/缓出段合计承担约 34.6% 的转角跨度，中段圆弧承担其余部分。
    public static let standardSmoothing: Double = 0.528665

    /// 标准延伸系数（延伸距 ÷ 半径）。
    public static let standardExtensionFactor: Double = 1 + standardSmoothing

    /// 四个角各自的圆角半径（仅使用绘图坐标系，不绑定上下左右语义）。
    public struct CornerRadii: Equatable, Sendable {
        public var minXMinY: CGFloat
        public var maxXMinY: CGFloat
        public var minXMaxY: CGFloat
        public var maxXMaxY: CGFloat

        public init(
            minXMinY: CGFloat,
            maxXMinY: CGFloat,
            minXMaxY: CGFloat,
            maxXMaxY: CGFloat
        ) {
            self.minXMinY = minXMinY
            self.maxXMinY = maxXMinY
            self.minXMaxY = minXMaxY
            self.maxXMaxY = maxXMaxY
        }

        /// 四角同值。
        public static func uniform(_ radius: CGFloat) -> CornerRadii {
            CornerRadii(
                minXMinY: radius,
                maxXMinY: radius,
                minXMaxY: radius,
                maxXMaxY: radius
            )
        }
    }

    /// 绘图坐标系下的四个角。
    public enum Corner: CaseIterable, Equatable, Sendable {
        case minXMinY
        case maxXMinY
        case minXMaxY
        case maxXMaxY
    }

    /// 把四角半径夹取到半边长以内，防路径自交。
    public static func clamped(_ radii: CornerRadii, to size: CGSize) -> CornerRadii {
        let limit = max(0, min(size.width, size.height) / 2)
        return CornerRadii(
            minXMinY: max(0, min(radii.minXMinY, limit)),
            maxXMinY: max(0, min(radii.maxXMinY, limit)),
            minXMaxY: max(0, min(radii.minXMaxY, limit)),
            maxXMaxY: max(0, min(radii.maxXMaxY, limit))
        )
    }

    /// 计算矩形中某个角在给定四角半径下的实际连续曲率平滑系数 `s ∈ [0, standardSmoothing]`。
    public static func cornerSmoothing(
        for corner: Corner,
        in size: CGSize,
        radii: CornerRadii
    ) -> CGFloat {
        let clampedRadii = clamped(radii, to: size)
        let r: CGFloat
        let hNeighbor: CGFloat
        let vNeighbor: CGFloat
        switch corner {
        case .minXMinY:
            r = clampedRadii.minXMinY
            hNeighbor = clampedRadii.maxXMinY
            vNeighbor = clampedRadii.minXMaxY
        case .maxXMinY:
            r = clampedRadii.maxXMinY
            hNeighbor = clampedRadii.minXMinY
            vNeighbor = clampedRadii.maxXMaxY
        case .minXMaxY:
            r = clampedRadii.minXMaxY
            hNeighbor = clampedRadii.maxXMaxY
            vNeighbor = clampedRadii.minXMinY
        case .maxXMaxY:
            r = clampedRadii.maxXMaxY
            hNeighbor = clampedRadii.minXMaxY
            vNeighbor = clampedRadii.maxXMinY
        }
        guard r > 0 else { return 0 }
        let hSum = r + hNeighbor
        let vSum = r + vNeighbor
        let sH = hSum > 0 ? max(0, (size.width - hSum) / hSum) : 0
        let sV = vSum > 0 ? max(0, (size.height - vSum) / vSum) : 0
        return min(CGFloat(standardSmoothing), sH, sV)
    }

    /// 连续曲率角沿单边距角点的起始延伸距离 `(1 + s) * r`。
    public static func cornerSpread(radius: CGFloat, smoothing: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        return radius * (1 + max(0, smoothing))
    }

    /// 构造允许四角半径各不相同的 Apple G2 连续曲率圆角矩形路径。
    public static func continuousRoundedPath(
        in rect: CGRect,
        radii: CornerRadii
    ) -> CGPath {
        let path = CGMutablePath()
        guard rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let clampedRadii = clamped(radii, to: rect.size)
        let sTL = cornerSmoothing(for: .minXMinY, in: rect.size, radii: clampedRadii)
        let sTR = cornerSmoothing(for: .maxXMinY, in: rect.size, radii: clampedRadii)
        let sBR = cornerSmoothing(for: .maxXMaxY, in: rect.size, radii: clampedRadii)
        let sBL = cornerSmoothing(for: .minXMaxY, in: rect.size, radii: clampedRadii)

        let pTL = cornerSpread(radius: clampedRadii.minXMinY, smoothing: sTL)
        let pTR = cornerSpread(radius: clampedRadii.maxXMinY, smoothing: sTR)
        let pBR = cornerSpread(radius: clampedRadii.maxXMaxY, smoothing: sBR)
        let pBL = cornerSpread(radius: clampedRadii.minXMaxY, smoothing: sBL)

        path.move(to: CGPoint(x: rect.minX + pTL, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - pTR, y: rect.minY))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.minY),
            incomingDirection: CGVector(dx: -1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: 1),
            radius: clampedRadii.maxXMinY,
            smoothing: Double(sTR)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - pBR))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            incomingDirection: CGVector(dx: 0, dy: -1),
            outgoingDirection: CGVector(dx: -1, dy: 0),
            radius: clampedRadii.maxXMaxY,
            smoothing: Double(sBR)
        )
        path.addLine(to: CGPoint(x: rect.minX + pBL, y: rect.maxY))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            incomingDirection: CGVector(dx: 1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: -1),
            radius: clampedRadii.minXMaxY,
            smoothing: Double(sBL)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + pTL))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.minY),
            incomingDirection: CGVector(dx: 0, dy: 1),
            outgoingDirection: CGVector(dx: 1, dy: 0),
            radius: clampedRadii.minXMinY,
            smoothing: Double(sTL)
        )
        path.closeSubpath()
        return path
    }

    // MARK: - 半径夹取

    /// 把圆角半径夹取到不会让路径自交的安全范围。
    ///
    /// 上限为短边的一半：再大就退化成胶囊/圆，几何上无意义。
    /// 注意「半径合法」还不等于「满平滑延伸距合法」——
    /// 延伸距 `(1+s)r` 在 `r` 接近短边一半时会超过半边长，
    /// 因此路径构造还会按空间自动衰减平滑系数（见 `smoothingFactor`）。
    public static func clampedCornerRadius(_ radius: Double, in size: CGSize) -> Double {
        let shortSide = min(size.width, size.height)
        guard shortSide.isFinite, shortSide > 0, radius.isFinite, radius > 0 else {
            return 0
        }
        return min(radius, Double(shortSide) / 2)
    }

    /// 在给定尺寸下实际可用的平滑系数。
    ///
    /// 同一条边上相邻两角的延伸距之和为 `2 × (1 + s) × r`，
    /// 必须不超过边长。设 `s = (L - 2r) / (2r)` 即恰好贴满；
    /// 再与标准系数取小，就得到「空间足够时保持 Apple 观感、
    /// 空间不足时连续柔化退化、任何尺寸都不自交」的结果。
    ///
    /// - Parameters:
    ///   - radius: 已夹取的圆角半径（`0...短边/2`）。
    ///   - size: 目标矩形尺寸。
    public static func smoothingFactor(radius: Double, in size: CGSize) -> Double {
        let shortSide = Double(min(size.width, size.height))
        guard shortSide.isFinite, shortSide > 0, radius.isFinite, radius > 0 else {
            return 0
        }
        let limited = min(radius, shortSide / 2)
        guard limited > 0 else { return 0 }
        let available = max(0, (shortSide - 2 * limited) / (2 * limited))
        return min(standardSmoothing, available)
    }

    // MARK: - 路径构造

    /// 构造四角同值的 Apple G2 连续曲率圆角矩形路径。
    ///
    /// - Parameters:
    ///   - rect: 目标矩形（CoreGraphics 绘图坐标）。
    ///   - cornerRadius: 圆角半径；`<= 0` 时返回普通矩形路径。
    /// - Returns: 顺时针闭合的 G2 超椭圆路径。
    public static func continuousRoundedPath(
        in rect: CGRect,
        cornerRadius: Double
    ) -> CGPath {
        let path = CGMutablePath()
        guard rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }

        let radius = clampedCornerRadius(cornerRadius, in: rect.size)
        guard radius > 0.000_1 else {
            path.addRect(rect)
            return path
        }

        let smoothing = smoothingFactor(radius: radius, in: rect.size)
        let spread = radius * (1 + smoothing)
        let cgRadius = CGFloat(radius)

        // 顺时针一圈：下边 → 右下角 → 右边 → 右上角 → 上边 → 左上角 → 左边 → 左下角。
        // 从「左下角连续曲率段结束点」起笔，保证每段角弧的当前点都位于
        // `corner + incomingDir × spread`，与 `appendContinuousCorner` 的前置条件一致。
        path.move(to: CGPoint(x: rect.minX + spread, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - spread, y: rect.minY))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.minY),
            incomingDirection: CGVector(dx: -1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: 1),
            radius: cgRadius,
            smoothing: smoothing
        )

        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - spread))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            incomingDirection: CGVector(dx: 0, dy: -1),
            outgoingDirection: CGVector(dx: -1, dy: 0),
            radius: cgRadius,
            smoothing: smoothing
        )

        path.addLine(to: CGPoint(x: rect.minX + spread, y: rect.maxY))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            incomingDirection: CGVector(dx: 1, dy: 0),
            outgoingDirection: CGVector(dx: 0, dy: -1),
            radius: cgRadius,
            smoothing: smoothing
        )

        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + spread))
        appendContinuousCorner(
            to: path,
            corner: CGPoint(x: rect.minX, y: rect.minY),
            incomingDirection: CGVector(dx: 0, dy: 1),
            outgoingDirection: CGVector(dx: 1, dy: 0),
            radius: cgRadius,
            smoothing: smoothing
        )
        path.closeSubpath()
        return path
    }

    /// 向路径追加一个严格 G2 曲率连续的转角。
    ///
    /// 三段解析构造（与 `CALayerCornerCurve.continuous` 同源思路）：
    /// 1. **缓入三次贝塞尔**：起点切线沿入边、起点曲率为 0（P0/C1/C2 共线），
    ///    终点 `A = (r(1−sinθ), r(1−cosθ))` 处的切线与曲率严格匹配中段圆弧的 `1/r`；
    /// 2. **中段真圆弧**：从 `A` 扫过 `π/2 − 2θ` 到对称点 `B`，圆心严格位于 `(r, r)`；
    /// 3. **缓出三次贝塞尔**：`B → (0,c2) → (0,c1) → (0,p)`，关于角平分线完全对称。
    ///
    /// 其中 `θ = (π/4) × s`，`p = r(1+s)` 为单边延伸距。当 `s` 接近 0 时无缝退化为
    /// 标准切线圆弧，避免零长度贝塞尔段带来的数值噪声。
    ///
    /// - Parameters:
    ///   - path: 目标路径；调用前当前点必须位于 `corner + incomingDirection × spread`。
    ///   - corner: 角的直角顶点。
    ///   - incomingDirection: 从角点指向「入边起点」的单位正交向量。
    ///   - outgoingDirection: 从角点指向「出边终点」的单位正交向量。
    ///   - radius: 该角圆角半径；`<= 0` 时退化为直角。
    ///   - smoothing: 平滑系数 `0...standardSmoothing`。
    public static func appendContinuousCorner(
        to path: CGMutablePath,
        corner: CGPoint,
        incomingDirection: CGVector,
        outgoingDirection: CGVector,
        radius: CGFloat,
        smoothing: Double
    ) {
        guard radius > 0 else {
            path.addLine(to: corner)
            return
        }

        let u = incomingDirection
        let v = outgoingDirection

        func point(_ alongIncoming: CGFloat, _ alongOutgoing: CGFloat) -> CGPoint {
            CGPoint(
                x: corner.x + u.dx * alongIncoming + v.dx * alongOutgoing,
                y: corner.y + u.dy * alongIncoming + v.dy * alongOutgoing
            )
        }

        let effectiveSmoothing = max(0, min(standardSmoothing, smoothing))
        guard effectiveSmoothing > 0.001 else {
            // 空间极小时退化为标准切线圆弧：G1 但绝不自交，是安全的兜底。
            path.addArc(
                tangent1End: corner,
                tangent2End: point(0, radius),
                radius: radius
            )
            return
        }

        let theta = (.pi / 4) * effectiveSmoothing
        let halfTheta = theta / 2
        let sinTheta = sin(theta)
        let cosTheta = cos(theta)
        let tanHalf = tan(halfTheta)
        let cosHalf = cos(halfTheta)
        let r = Double(radius)

        // 单边延伸距与贝塞尔控制点位置。
        let spread = r * (1 + effectiveSmoothing)
        let secondControlOffset = r * tanHalf
        let secondControl = r - secondControlOffset
        let firstControlOffset = (3 * r * tanHalf) / (4 * cosHalf * cosHalf)
        // 控制点必须严格落在起点与角点之间，夹一个极小的安全余量防退化。
        let firstControl = min(spread - 0.000_1, secondControl + firstControlOffset)

        let arcStart = point(
            CGFloat(r * (1 - sinTheta)),
            CGFloat(r * (1 - cosTheta))
        )
        let arcEnd = point(
            CGFloat(r * (1 - cosTheta)),
            CGFloat(r * (1 - sinTheta))
        )

        // 段 1：G2 缓入。
        path.addCurve(
            to: arcStart,
            control1: point(CGFloat(firstControl), 0),
            control2: point(CGFloat(secondControl), 0)
        )

        // 段 2：中段精确真圆弧。用标准三次贝塞尔逼近，
        // κ = 4/3 × tan(β/4) × r，误差小于 0.0002r，肉眼不可辨。
        let arcAngle = (.pi / 2) - 2 * theta
        let kappa = (4.0 / 3.0) * tan(arcAngle / 4.0) * r
        let arcControl1 = point(
            CGFloat(r * (1 - sinTheta) - kappa * cosTheta),
            CGFloat(r * (1 - cosTheta) + kappa * sinTheta)
        )
        let arcControl2 = point(
            CGFloat(r * (1 - cosTheta) + kappa * sinTheta),
            CGFloat(r * (1 - sinTheta) - kappa * cosTheta)
        )
        path.addCurve(to: arcEnd, control1: arcControl1, control2: arcControl2)

        // 段 3：G2 缓出（与段 1 关于角平分线镜像）。
        path.addCurve(
            to: point(0, CGFloat(spread)),
            control1: point(0, CGFloat(secondControl)),
            control2: point(0, CGFloat(firstControl))
        )
    }

    // MARK: - 图像裁切

    /// 对图像应用 Apple G2 连续曲率圆角裁切，四角输出透明 alpha。
    ///
    /// - 半径按像素单位传入（导出图与底图同为像素坐标）；
    /// - `cornerRadius <= 0` 时**原样返回同一对象**，零上下文、零拷贝；
    /// - 半径超过短边一半时自动夹取，路径不会自交；
    /// - 输出为带 alpha 通道的 RGBA 位图，可直接编码 PNG/WebP 或作为贴图使用。
    ///
    /// - Parameters:
    ///   - image: 源图像。
    ///   - cornerRadius: 圆角半径（像素）。
    /// - Returns: 圆角裁切后的图像；仅在上下文创建失败时返回 `nil`。
    public static func applyContinuousCornerClip(
        to image: CGImage,
        cornerRadius: CGFloat
    ) -> CGImage? {
        let requestedRadius = Double(cornerRadius)
        guard requestedRadius.isFinite, requestedRadius > 0 else {
            return image
        }

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let radius = clampedCornerRadius(requestedRadius, in: bounds.size)
        // 极小的图（如 1×1）夹取后仍可能 > 0，但路径已退化为内切圆，
        // 这里不做提前返回——保留裁切语义，由路径自行退化。
        guard radius > 0 else { return image }

        // premultipliedLast + byteOrder32Big = 内存布局 RGBA，带 alpha。
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        let colorSpace = ImageColorSpace.canvasColorSpace(for: image)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) ?? (colorSpace !== ImageColorSpace.sRGB ? CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ImageColorSpace.sRGB,
            bitmapInfo: bitmapInfo
        ) : nil) else {
            return nil
        }

        context.interpolationQuality = .none
        context.setAllowsAntialiasing(true)
        context.addPath(continuousRoundedPath(in: bounds, cornerRadius: radius))
        context.clip()
        context.draw(image, in: bounds)
        return context.makeImage()
    }
}
