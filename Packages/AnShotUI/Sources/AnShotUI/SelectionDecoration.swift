//
//  SelectionDecoration.swift
//  AnShotUI
//
//  选区装饰的**几何与度量**：角括号 / 中点抓手的尺寸、手柄布局与命中判定。
//
//  抽出来的理由：这些是纯几何（输入选中矩形与半径，输出布局），
//  原先嵌在 `OverlayView` 里与鼠标事件、绘制、标注编辑混在一个 2000+ 行的类中，
//  既难核对「绘制与命中是不是同一份布局」，也无法单独验证。
//
//  一条硬约束：**绘制、命中、光标必须共用同一份布局**。
//  历史上它们曾各算一遍，于是出现「画在这里、要往那边点」与
//  「看不见却点得到」两类缺陷。现在布局只有 `SelectionHandleLayout.items(...)`
//  一个来源，调用方不得自己再算一遍。
//

import AnShotCore
import AnShotCapture
import CoreGraphics

/// 选区装饰的尺寸与阈值（逻辑点）。
///
/// 全是外观取值，不是推导出来的：每一条都对应一次目视修正，
/// 注释里记的是**当时看到的症状**，改数值前先读一遍。
struct SelectionDecoration {

    static let standard = SelectionDecoration()

    /// 连续曲率角弧的标准臂长：22pt 恰好完整包覆 12pt 连续曲率缓入段（18.34pt）并留出 3.6pt 优雅直臂收尾。
    let cornerArmLength: CGFloat = 22

    /// 中点缩放胶囊常态长度：18×3.5pt 修长精密硬件拨片比例，彻底告别粗胖短条。
    let midpointGripLength: CGFloat = 18

    /// 中点缩放胶囊常态厚度。
    let midpointGripThickness: CGFloat = 3.5

    /// 悬停中的中点抓手舒展倍数（长度与厚度柔顺放大，呈现灵动交互质感）。
    let midpointGripHoverScale: CGFloat = 1.22

    /// 拖动中的中点抓手放大倍数。
    let midpointGripActiveScale: CGFloat = 1.35

    /// 角手柄的不可见命中半径。
    ///
    /// 收窄至 12pt，与中点手柄一致：兼顾边角拖拽容错，同时显著降低贴近选区四角绘制标注时的误触。
    let cornerHitRadius: CGFloat = 12

    /// 中点手柄的不可见命中半径。
    let midpointHitRadius: CGFloat = 12

    /// 选区四条边线的带状缩放命中半宽（逻辑点）。
    /// 补齐除角点和中点之外整条边线的拖拽调整能力，避免微偏误废选区。
    let edgeHitBand: CGFloat = 6

    /// 选区短边小于此值时只保留四角手柄：8 个控件在几十点见方的选区里
    /// 会互相叠压，既看不清也点不准。
    let compactHandleThreshold: CGFloat = 44

    /// 尺寸提示胶囊的高度（24pt 精致紧凑，与工具栏体量协调）。
    let labelHeight: CGFloat = 24

    /// 尺寸提示胶囊的连续曲率圆角半径。
    let labelCornerRadius: CGFloat = 8

    /// 小于此尺寸的拖拽视为误触，不成立选区。
    let minimumSelectionSize: CGFloat = 8

    /// 角弧臂长：默认值按选区尺寸收窄，且确保覆盖该角的连续曲率缓入段（不小于圆角半径及实际延伸距）。
    func armLength(for size: CGSize, cornerRadius: CGFloat) -> CGFloat {
        let shortSide = min(size.width, size.height)
        guard shortSide > 0 else { return 0 }
        let capped = min(cornerArmLength, shortSide * CaptureFrameStyle.bracketArmShortSideRatio)
        let desiredSpread = min(
            CaptureFrameStyle.continuousCornerSpread(for: cornerRadius),
            shortSide * 0.45
        )
        return max(capped, cornerRadius, desiredSpread)
    }

    /// 该尺寸的选区是否使用紧凑模式（只留四角手柄）。
    func usesCompactHandles(for size: CGSize) -> Bool {
        min(size.width, size.height) < compactHandleThreshold
    }
}

/// 手柄布局与命中判定。
///
/// 无状态：绘制、命中、光标都从这里取同一份结果。
enum SelectionHandleLayout {

    /// 一个可交互手柄的布局结果。
    struct Item: Equatable {
        let handle: SelectionHandle
        /// 绘制与命中共同使用的中心。
        let center: CGPoint
        /// 不可见命中半径。
        let hitRadius: CGFloat
    }

    /// 装饰矩形：选区向内缩半个最外层描边。
    ///
    /// 内缩的依据：路径是**描边**的，它的外边缘会向外扩半个线宽，
    /// 不内缩的话边框最外侧会压在选区之外——选区几何本身（裁剪、导出）保持严格矩形。
    static func decoratedRect(for selection: CGRect) -> CGRect {
        let outermost = CaptureFrameStyle.selectionStrokeWidth + CaptureFrameStyle.contrastExtraWidth
        return selection.insetBy(dx: CaptureFrameStyle.strokeInset(lineWidth: outermost),
                                 dy: CaptureFrameStyle.strokeInset(lineWidth: outermost))
    }

    /// 遮罩挖空选区的路径。
    ///
    /// 抽成函数而不是在 `drawMask` 里就地拼路径：绘制与断言必须读**同一份**
    /// 几何。否则「挖空是圆角」这件事只能靠肉眼看图，而它恰恰是
    /// 「边框圆角、挖空直角」这类不一致的藏身之处。
    static func maskPath(
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID
    ) -> CGPath {
        CaptureFrameStyle.roundedPath(
            in: selection,
            radii: maskRadii(for: selection, viewBounds: viewBounds, displayID: displayID)
        )
    }

    /// 遮罩挖空选区时所用的四角圆角。
    ///
    /// 与 `cornerRadii` 是**同一份几何的两种表达**，只差一个 `strokeInset`：
    ///
    /// - 边框路径画在**内缩了 `strokeInset`** 的矩形上，它的**描边外缘**
    ///   才是选区边界；
    /// - 而遮罩挖掉的正是选区边界。
    ///
    /// 两者用同一套 radii 就会差一个 `strokeInset` 的圆弧：四个角各露出一块
    /// 没被压暗的小月牙，看起来就是「边框明明是圆的，外面却还有一个直角」。
    ///
    /// 为什么是**统一**加 `strokeInset`（而不是只给贴屏幕角的那些加）：
    /// 基准半径与屏幕半径都定义在内缩矩形这一层，外缘半径一律等于它们
    /// 加 `strokeInset`；而 `concentricRadius` 正是取 `screenRadius - strokeInset`，
    /// 所以加上之后贴屏角的那几角恰好回到屏幕半径，圆心不变、外缘与之重合。
    static func maskRadii(
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID
    ) -> CaptureFrameStyle.CornerRadii {
        let radii = cornerRadii(for: selection, viewBounds: viewBounds, displayID: displayID)
        // 内缩量：内缩矩形的边在选区边的**内侧**，所以是「内缩矩形 − 选区」。
        // 写成反过来会得到负值，从而把圆角改小——那时遮罩会在圆角处反向地
        // 多压暗一小条，与边框仍然不贴合，只是月牙换了个方向。
        let inset = decoratedRect(for: selection).minX - selection.minX
        return CaptureFrameStyle.CornerRadii(
            minXMinY: radii.minXMinY + inset,
            maxXMinY: radii.maxXMinY + inset,
            minXMaxY: radii.minXMaxY + inset,
            maxXMaxY: radii.maxXMaxY + inset
        )
    }

    /// 选区四角的圆角半径。
    ///
    /// 默认是基准半径；**当选框的某个角与本屏的物理屏角对齐时**，改用该屏幕角的
    /// 实际圆角半径——屏幕的四角是圆的，用固定半径会在屏幕圆弧与框的圆弧之间
    /// 露出一块月牙形错位（用户反馈的「上方圆角没贴合」就是这个）。
    ///
    /// 只有「两条边都贴」才采用屏幕轮廓：只贴上边中段时屏幕在那里是**直线**，
    /// 用屏幕半径反而会把框的角提前弯向屏幕内部。不贴边时完全不碰屏幕值。
    ///
    /// 屏幕半径取不到（符号不可用、返回值不可信）时保持基准半径——
    /// **不把「读不到」当成「直角」**。
    ///
    /// - Parameters:
    ///   - viewBounds: 本视图（= 本屏）的边界，用于判断某条边是否贴屏幕边。
    ///   - displayID: 本视图所在显示器，决定读谁的物理圆角。
    static func cornerRadii(
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID
    ) -> CaptureFrameStyle.CornerRadii {
        let rect = decoratedRect(for: selection)
        var radii = CaptureFrameStyle.cornerRadii(for: rect.size)
        guard let screen = DisplayCornerGeometry.radii(for: displayID) else {
            return CaptureFrameStyle.clamped(radii, to: rect.size)
        }

        // **覆盖层视图是左上原点**：绘图坐标系的 minY 侧就是屏幕上方、maxY 侧是屏幕下方，
        // 因此 `.minXMinY ↔ 屏幕左上角`、`.minXMaxY ↔ 屏幕左下角`（其余同理）。
        // 「屏幕角 → 绘图角」的映射只在这一处，写错就会把上下贴合搞反。
        // 内缩量为正值（`decoratedRect` 在 `selection` 内侧，故为 `rect.minX - selection.minX`）。
        let strokeInset = rect.minX - selection.minX
        let minXGap = selection.minX - viewBounds.minX
        let maxXGap = viewBounds.maxX - selection.maxX
        let minYGap = selection.minY - viewBounds.minY      // 上边
        let maxYGap = viewBounds.maxY - selection.maxY      // 下边

        func apply(
            _ corner: CaptureFrameStyle.Corner,
            _ screenRadius: CGFloat,
            minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat
        ) -> CaptureFrameStyle.CornerRadii {
            guard CaptureFrameStyle.isCornerAligned(
                corner,
                minXGap: minX, maxXGap: maxX, minYGap: minY, maxYGap: maxY
            ) else { return radii }
            return CaptureFrameStyle.alignedRadius(
                for: corner, in: radii, screenRadius: screenRadius, strokeInset: strokeInset
            )
        }

        radii = apply(.minXMinY, screen.topLeft, minX: minXGap, maxX: maxXGap, minY: minYGap, maxY: maxYGap)
        radii = apply(.maxXMinY, screen.topRight, minX: minXGap, maxX: maxXGap, minY: minYGap, maxY: maxYGap)
        radii = apply(.minXMaxY, screen.bottomLeft, minX: minXGap, maxX: maxXGap, minY: minYGap, maxY: maxYGap)
        radii = apply(.maxXMaxY, screen.bottomRight, minX: minXGap, maxX: maxXGap, minY: minYGap, maxY: maxYGap)
        return CaptureFrameStyle.clamped(radii, to: rect.size)
    }

    /// 从选区一次算出布局：装饰矩形、四角圆角、手柄。
    ///
    /// 绘制、命中测试、光标都走这里，保证三者看到同一份几何
    /// （分开算就是「画在这里、要往那边点」那类缺陷的来源）。
    static func items(
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID,
        decoration: SelectionDecoration = .standard,
        activeHandle: SelectionHandle? = nil
    ) -> [Item] {
        items(
            decoratedRect: decoratedRect(for: selection),
            radii: cornerRadii(for: selection, viewBounds: viewBounds, displayID: displayID),
            decoration: decoration,
            activeHandle: activeHandle
        )
    }

    /// 当前应显示且可交互的手柄。
    ///
    /// 几何取自 `decoratedRect`（与边框同一矩形），而不是选区本身：
    /// 手柄中心必须落在它实际压着的那条边框线上，否则会重现
    /// 「手柄看着在框上、命中却在框外」的旧缺陷。
    ///
    /// - Parameters:
    ///   - decoratedRect: 选区向内缩半个最外层描边之后的矩形。
    ///   - radii: 四角圆角（贴屏幕角时各角可能不同）。
    ///   - activeHandle: 正在拖动的手柄；紧凑模式必须保留它，
    ///     否则把选区缩到阈值以下时手柄会从指针下方消失、拖动立刻中断。
    static func items(
        decoratedRect: CGRect,
        radii: CaptureFrameStyle.CornerRadii,
        decoration: SelectionDecoration = .standard,
        activeHandle: SelectionHandle? = nil
    ) -> [Item] {
        var handles: [SelectionHandle]
        if decoration.usesCompactHandles(for: decoratedRect.size) {
            handles = [.topLeft, .topRight, .bottomRight, .bottomLeft]
            if let activeHandle, !handles.contains(activeHandle) {
                handles.append(activeHandle)
            }
        } else {
            handles = SelectionHandle.allCases
        }

        let isCompact = decoration.usesCompactHandles(for: decoratedRect.size)
        let shortSide = min(decoratedRect.width, decoratedRect.height)
        // 紧凑小选区（短边 < 44pt）动态收缩角热区基线，避免四角 12pt 热区吃光中心平移空间。
        let cornerBaseRadius: CGFloat = isCompact
            ? min(decoration.cornerHitRadius, max(6, shortSide * 0.28))
            : decoration.cornerHitRadius

        return handles.map { handle in
            // 命中半径必须覆盖**可见**的括号范围：贴屏幕角时臂长会跟着圆角变长
            // （可达 20pt+），命中半径若仍是 20pt，多出来那段就成了
            // 「看得见却点不到」——正是此前修过一次的那类缺陷。
            let hitRadius: CGFloat
            if isCorner(handle) {
                let arm = decoration.armLength(
                    for: decoratedRect.size,
                    cornerRadius: radius(of: handle, in: radii)
                )
                hitRadius = max(cornerBaseRadius, arm)
            } else {
                hitRadius = decoration.midpointHitRadius
            }
            return Item(
                handle: handle,
                center: SelectionGeometry.center(of: handle, in: decoratedRect),
                hitRadius: hitRadius
            )
        }
    }

    /// 命中测试。多个手柄的判定区重叠时取**最近**的一个：
    /// 角附近两个手柄必然重叠，按固定顺序遍历会让「点的是中点」变成「拖的是角」。
    static func hit(at point: CGPoint, in items: [Item]) -> SelectionHandle? {
        var best: (handle: SelectionHandle, distance: CGFloat)?
        for item in items {
            // Chebyshev 距离：判定区是沿边界方向的方形邻域而非圆形，
            // 贴着边拖时不会因斜向偏差脱靶。
            let distance = max(abs(point.x - item.center.x), abs(point.y - item.center.y))
            guard distance <= item.hitRadius else { continue }
            // 已有一个更近（或同样近）的手柄时保留它：平手时取先出现的那个，
            // 结果稳定。写成 `if let` 而不是 `best == nil || distance < best!.distance`，
            // 避免对同一个值既判空又强解。
            if let best, distance >= best.distance { continue }
            best = (item.handle, distance)
        }
        return best?.handle
    }

    /// 完整选区命中测试：角手柄与中点手柄优先，其次命中所在线段的带状缩放热区。
    static func hit(
        at point: CGPoint,
        for selection: CGRect,
        viewBounds: CGRect,
        displayID: CGDirectDisplayID,
        decoration: SelectionDecoration = .standard,
        activeHandle: SelectionHandle? = nil
    ) -> SelectionHandle? {
        let decorated = decoratedRect(for: selection)
        let radii = cornerRadii(for: selection, viewBounds: viewBounds, displayID: displayID)
        return hit(
            at: point,
            decoratedRect: decorated,
            radii: radii,
            decoration: decoration,
            activeHandle: activeHandle
        )
    }

    /// 完整选区命中测试（纯几何重载，不依赖真实显示器状态）。
    static func hit(
        at point: CGPoint,
        decoratedRect: CGRect,
        radii: CaptureFrameStyle.CornerRadii,
        decoration: SelectionDecoration = .standard,
        activeHandle: SelectionHandle? = nil
    ) -> SelectionHandle? {
        let layoutItems = items(
            decoratedRect: decoratedRect,
            radii: radii,
            decoration: decoration,
            activeHandle: activeHandle
        )
        if let handleHit = hit(at: point, in: layoutItems) {
            return handleHit
        }

        // 紧凑选区仅留四角，避免小选区内边线热区与内部移动冲突。
        guard !decoration.usesCompactHandles(for: decoratedRect.size) else {
            return nil
        }

        let band = decoration.edgeHitBand
        var candidates: [(handle: SelectionHandle, distance: CGFloat)] = []
        if point.x >= decoratedRect.minX && point.x <= decoratedRect.maxX {
            let topDist = abs(point.y - decoratedRect.minY)
            if topDist <= band { candidates.append((.top, topDist)) }
            let bottomDist = abs(point.y - decoratedRect.maxY)
            if bottomDist <= band { candidates.append((.bottom, bottomDist)) }
        }
        if point.y >= decoratedRect.minY && point.y <= decoratedRect.maxY {
            let leftDist = abs(point.x - decoratedRect.minX)
            if leftDist <= band { candidates.append((.left, leftDist)) }
            let rightDist = abs(point.x - decoratedRect.maxX)
            if rightDist <= band { candidates.append((.right, rightDist)) }
        }
        return candidates.min(by: { $0.distance < $1.distance })?.handle
    }

    /// 手柄是否位于角上（同时推动水平与垂直两条边）。
    static func isCorner(_ handle: SelectionHandle) -> Bool {
        (handle.movesLeftEdge || handle.movesRightEdge)
            && (handle.movesTopEdge || handle.movesBottomEdge)
    }

    /// 某个手柄所在角的圆角半径（中点手柄不关心圆角）。
    static func radius(
        of handle: SelectionHandle,
        in radii: CaptureFrameStyle.CornerRadii
    ) -> CGFloat {
        switch handle {
        case .topLeft: return radii.minXMinY
        case .topRight: return radii.maxXMinY
        case .bottomLeft: return radii.minXMaxY
        case .bottomRight: return radii.maxXMaxY
        default: return 0
        }
    }
}
