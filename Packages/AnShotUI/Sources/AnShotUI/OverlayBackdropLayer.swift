//
//  OverlayBackdropLayer.swift
//  AnShotUI
//
//  覆盖层底图的硬件分层（P0 性能改造）。
//
//  ── 为什么要拆成「底图硬件层 + 交互画布层」────────────────────
//
//  旧实现把底图、遮罩、标注、选框全部画在 `OverlayView.draw(_:)` 里：
//  拖拽选区 / 悬停手柄 / 拖动标注时，AppKit 都会整屏重绘一次，
//  其中 `context.draw(backdrop, in: bounds)` 会把一整块 4K/5K 视网膜底图
//  重新光栅化进全屏后备存储——这是拖拽掉帧与内存峰值的直接来源。
//
//  AppKit 的绘制顺序是「父视图内容在下、子视图在上」。因此：
//  - 底图交给**底层子视图**的 `CALayer.contents`，由 Core Animation 直接
//    用硬件纹理合成，状态变化时零 CPU 重绘；
//  - 交互内容（遮罩/选框/标注/HUD）画在**上层透明画布视图**里，
//    高频重绘只发生在这层，底图完全不参与。
//
//  ── 为什么不直接把底图塞进 `OverlayView` 自己的 layer ─────────
//
//  重写了 `draw(_:)` 的视图，其绘制输出就是该视图 backing layer 的
//  `contents`；任何 sublayer 都会盖在这份内容**之上**，无法给底图用。
//  同理，若把底图做成 `OverlayView` 的子视图，它又会盖住父视图的绘制。
//  所以底图与交互绘制必须是同级的两个图层，且底图在下。
//
//  ── 为什么它们挂在 `OverlayView` 内部而不是外部兄弟节点 ───────
//
//  `OverlayWindow` 的 `contentView` / 滚动编辑窗的 `documentView` 必须
//  保持是 `OverlayView` 本身：DEBUG 诊断（`window.contentView as? OverlayView`）、
//  第一响应者、居中裁剪与滚动都依赖这个身份。把两层作为它的内部子视图，
//  既满足 AppKit 的层级规范，又完全不改变窗口/滚动结构。
//

import AppKit
import QuartzCore

/// 覆盖层底图的硬件宿主视图。
///
/// 只负责把冻结底图写进 `CALayer.contents`，自身**不实现** `draw(_:)`：
/// - `wantsUpdateLayer = true` 让 AppKit 不分配视图后备存储，只调用
///   `updateLayer()` 同步图层内容；
/// - 底图与视图同尺寸、以 `.resize` 铺满，`contentsScale` 跟随窗口背板比例，
///   保证 Retina 下 1:1 像素映射不发虚；
/// - 底图在下方，所以必须对鼠标事件透明：`hitTest` 返回 nil，
///   事件原样落到上层的 `OverlayView`，选区命中/光标逻辑不受影响。
final class OverlayBackdropView: NSView {

    /// 当前底图。赋值只更新 `layer.contents`，不触发任何 CPU 光栅化。
    var image: CGImage? {
        didSet {
            guard image !== oldValue else { return }
            applyContents()
        }
    }

    /// 底图重采样质量。与旧的 `backdropInterpolationQuality` 完全等效：
    /// 1:1 像素映射时关闭插值保锐利，缩放预览时用线性插值抗锯齿。
    var interpolationQuality: CGInterpolationQuality = .none {
        didSet {
            guard interpolationQuality != oldValue else { return }
            applyFilters()
        }
    }

    /// 窗口背板比例（像素 ÷ 逻辑点）。底图铺满视图时，
    /// 这个值让图层的光栅面积与设备像素一一对应。
    var backingScale: CGFloat = 2 {
        didSet {
            guard backingScale != oldValue else { return }
            applyScale()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        // 底图未就绪时也要保持纯黑：某块显示器抓取失败时不应露出桌面，
        // 否则遮罩会叠在透明区域上而不产生压暗效果（与旧 `drawBackdrop` 的首行黑底一致）。
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resize
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayBackdropView 仅支持代码创建")
    }

    // **刻意保持非翻转**（不要改成 `isFlipped = true`）。
    //
    // 翻转视图的 backing layer 会让 `CALayer.contents` 里的 `CGImage`
    // 随图层几何一起翻转——底图会上下颠倒（真实屏幕上 `contentsAreFlipped()`
    // 为 true 即会复现）。本视图没有子视图、没有坐标绘制，只需铺满父视图
    // （frame = bounds），因此用默认的左下原点即可；父视图的翻转
    // 由 AppKit 在子层几何上补偿，不会影响同尺寸子视图的落点。

    /// 本视图整体视为不透明（黑底 + 底图），让合成器可以跳过下方内容的混合。
    override var isOpaque: Bool { true }

    /// 只接管图层内容，不在 `draw(_:)` 里绘制。
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        applyContents()
        applyFilters()
        applyScale()
    }

    /// 事件穿透：底图层永远不参与命中测试，鼠标事件由覆盖层视图处理。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var acceptsFirstResponder: Bool { false }

    /// 硬件层是否真的持有一幅底图（供诊断/测试判断是否已进入硬件路径）。
    var hasHardwareContents: Bool {
        layer?.contents != nil
    }

    /// 主动释放硬件纹理（会话结束 / 进入长截图前调用），立刻归还显存。
    func releaseHardwareContents() {
        appliedImage = nil
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = nil
        CATransaction.commit()
    }

    // MARK: - 图层同步

    /// 已经写入硬件层的底图对象，用于避免重复上传同一张图。
    private var appliedImage: CGImage?

    private func applyContents() {
        guard let layer else {
            // 图层尚未创建：标记脏区，等 `updateLayer()` 时再写。
            needsDisplay = true
            return
        }
        // 记录值相同且图层里确实还持有内容时才跳过；图层被 AppKit 重建后
        // `contents` 会回到 nil，此时必须补写，否则会留黑屏。
        guard appliedImage !== image || layer.contents == nil else { return }

        // 关掉隐式动画：底图切换（多屏会话建立/释放）不能出现淡入淡出。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            layer.contents = image
            layer.contentsGravity = .resize
            layer.backgroundColor = NSColor.black.cgColor
        } else {
            layer.contents = nil
            // 底图释放后保留黑底：与旧实现「先铺黑再画图」的视觉语义一致。
            layer.backgroundColor = NSColor.black.cgColor
        }
        appliedImage = image
        CATransaction.commit()
    }

    private func applyFilters() {
        guard let layer else { return }
        let filter: CALayerContentsFilter = interpolationQuality == .none ? .nearest : .linear
        layer.magnificationFilter = filter
        layer.minificationFilter = filter
    }

    private func applyScale() {
        guard let layer else { return }
        let scale = backingScale > 0 ? backingScale : 1
        layer.contentsScale = scale
        layer.rasterizationScale = scale
    }
}

/// 屏上交互画布：遮罩、选框、标注与 HUD 的绘制都落在这一层。
///
/// 它只是一个「绘制出口」——所有状态与几何仍归 `OverlayView` 所有，
/// 这里把当前 `NSGraphicsContext` 交给宿主渲染，避免把 4000 行的绘制/交互
/// 逻辑拆成两个互相引用的类。
///
/// 对事件完全透明：`hitTest` 返回 nil，保证覆盖层的鼠标处理链路与改造前一致。
final class OverlayCanvasView: NSView {

    /// 宿主覆盖层视图（负责提供状态与绘制实现）。
    weak var host: OverlayView?

    #if DEBUG
    /// 最近一次收到的失效区域。
    ///
    /// 只用于测试验证「悬停手柄等轻量状态变化只失效手柄附近的脏区」，
    /// 不参与任何业务逻辑。
    private(set) var lastInvalidationRectForTesting: CGRect?
    #endif

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayCanvasView 仅支持代码创建")
    }

    override var isFlipped: Bool { true }

    override var acceptsFirstResponder: Bool { false }

    /// 事件穿透：画布只负责显示，鼠标/键盘全部由 `OverlayView` 处理。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        #if DEBUG
        lastInvalidationRectForTesting = invalidRect
        #endif
        super.setNeedsDisplay(invalidRect)
    }

    #if DEBUG
    /// 清空失效区域记录（测试在触发动作前调用）。
    func resetInvalidationTrackingForTesting() {
        lastInvalidationRectForTesting = nil
    }
    #endif

    override func draw(_ dirtyRect: NSRect) {
        guard let host, let graphicsContext = NSGraphicsContext.current else {
            return
        }
        let context = graphicsContext.cgContext
        // 只有屏上绘制（或测试显式模拟屏上）才由本层承担；
        // `dataWithPDF` 一类的离屏路径由 `OverlayView` 自己合成完整画面，
        // 本层若再画一遍会把半透明遮罩叠深。
        #if DEBUG
        let shouldDrawToCanvas = graphicsContext.isDrawingToScreen || host.simulatesOnscreenRedrawForTesting
        #else
        let shouldDrawToCanvas = graphicsContext.isDrawingToScreen
        #endif
        guard shouldDrawToCanvas else {
            return
        }
        host.renderCanvasContent(in: context, dirtyRect: dirtyRect)
    }
}
