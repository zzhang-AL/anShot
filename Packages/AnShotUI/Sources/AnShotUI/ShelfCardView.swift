//
//  ShelfCardView.swift
//  AnShotUI
//
//  灵动暂存坞卡片视图与复制反馈胶囊。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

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
    /// 列表前 9 张卡片对应的快捷序号（1...9，配合 ⌘1~⌘9 一键秒贴；超过 9 为 nil）。
    let shortcutIndex: Int?
    private weak var controller: TopDockShelfController?

    /// 共享硬件阴影连续曲率路径（GPU 直接按路径渲染投影，彻底免除 CPU 软件高斯模糊光栅化）。
    private static let cardShadowPath: CGPath = CaptureFrameStyle.continuousRoundedRect(cardRect, radius: 12)

    /// 键盘焦点选中态（纯 GPU 驱动强调蓝焦点环与柔和抬升，绝不触发整卡 CPU 重光栅）。
    var isKeyboardSelected: Bool = false {
        didSet {
            guard oldValue != isKeyboardSelected else { return }
            applyInteractiveState(animated: window != nil)
        }
    }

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

    /// 悬停与按压离散目标状态（幂等守卫：鼠标在卡片内继续移动时绝不重复触发或打断动画）。
    private var isHovered: Bool = false
    private var isPressed: Bool = false

    /// 悬停进度 0...1（保留供单测直接驱动与微胶囊抬升计算，生产路径由 Render Server 120Hz 硬件动画直接插值）。
    private var hoverProgress: CGFloat = 0

    /// 按压进度 0...1（保留供单测直接驱动）。
    private var pressProgress: CGFloat = 0

    /// 独立静态卡片底图图层（与外层 `card.layer` 的展开涟漪变换彻底隔离）。
    private let visualContentLayer = CALayer()
    /// 悬停高光连续圆角描边图层（GPU 直接调节透明度，零 CPU 重绘）。
    private let hoverRingLayer = CAShapeLayer()
    /// 键盘焦点选中高亮描边图层（系统强调蓝 2pt 连续曲率光环，纯 GPU 零重绘）。
    private let keyboardFocusRingLayer = CAShapeLayer()
    /// 右上角收藏/置顶磨砂微胶囊独立轻量图层（仅 64×38pt，悬停期间零整卡重绘）。
    private let quickActionOverlayLayer = CALayer()

    /// 图层纹理脏标记：滚动平移与悬停动画时均保持 false，直接复用 GPU 缓存位图，0 次 CPU 重绘。
    private var needsCardRender = true
    private var needsQuickActionRender = true
    private var lastRenderedScale: CGFloat = 0
    private var lastRenderedAppearanceName: NSAppearance.Name?
    private var didRequestAsyncThumbnail = false
    #if DEBUG
    /// 单元测试观测：静态卡片 CPU 光栅化累计次数。
    private(set) var cardRasterizeCountForTesting = 0
    #endif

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
        shortcutIndex: Int? = nil,
        controller: TopDockShelfController?
    ) {
        self.item = item
        self.theme = theme
        self.rotationDegrees = rotationDegrees
        self.shortcutIndex = shortcutIndex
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
        visualContentLayer.shadowPath = Self.cardShadowPath
        visualContentLayer.shadowOpacity = 1.0
        visualContentLayer.shadowRadius = 4.5
        visualContentLayer.shadowOffset = CGSize(width: 0, height: 2.0)
        hostLayer.addSublayer(visualContentLayer)

        let insetRect = Self.cardRect.insetBy(dx: 0.6, dy: 0.6)
        hoverRingLayer.frame = bounds
        hoverRingLayer.isGeometryFlipped = true
        hoverRingLayer.fillColor = nil
        hoverRingLayer.path = CaptureFrameStyle.continuousRoundedRect(insetRect, radius: 11.4)
        hoverRingLayer.lineWidth = theme == .clothesline ? 1.0 : 1.25
        hoverRingLayer.opacity = 0
        visualContentLayer.addSublayer(hoverRingLayer)

        let focusRect = Self.cardRect.insetBy(dx: 0.4, dy: 0.4)
        keyboardFocusRingLayer.frame = bounds
        keyboardFocusRingLayer.isGeometryFlipped = true
        keyboardFocusRingLayer.fillColor = nil
        keyboardFocusRingLayer.path = CaptureFrameStyle.continuousRoundedRect(focusRect, radius: 11.8)
        keyboardFocusRingLayer.strokeColor = AnShotTheme.accent.cgColor
        keyboardFocusRingLayer.lineWidth = 2.0
        keyboardFocusRingLayer.opacity = 0
        visualContentLayer.addSublayer(keyboardFocusRingLayer)

        quickActionOverlayLayer.frame = Self.quickActionOverlayFrame
        quickActionOverlayLayer.isGeometryFlipped = true
        quickActionOverlayLayer.opacity = 0
        visualContentLayer.addSublayer(quickActionOverlayLayer)

        applyInteractiveState(animated: false)
    }

    /// 右上角快捷胶囊独立图层区域（含微投影安全外边距，仅 64×38pt）。
    private static var quickActionOverlayFrame: NSRect {
        actionPillRect.insetBy(dx: -9, dy: -8)
    }

    /// 纯 GPU Render Server 120Hz 硬件动画更新悬停抬升、晾衣绳回正、按压微缩、高光描边、阴影呼吸与快捷胶囊透明度
    /// （零 60Hz 主线程 Timer、零整卡 CPU 光栅化，中途快速反悔从 presentation 实时位置无缝接续）。
    private func applyInteractiveState(animated: Bool) {
        let rect = Self.cardRect
        let effectiveLiftFactor = max(hoverProgress, isKeyboardSelected ? 0.68 : 0)
        let lift = (theme == .clothesline ? 3.5 : 2.5) * effectiveLiftFactor
        let rotation = rotationDegrees * (1 - effectiveLiftFactor)
        let scale = 1 - 0.028 * pressProgress

        let cx = rect.midX
        let cy = rect.midY
        var targetTransform = CATransform3DIdentity
        targetTransform = CATransform3DTranslate(targetTransform, cx, cy - lift, 0)
        if abs(rotation) > 0.0001 {
            targetTransform = CATransform3DRotate(targetTransform, rotation * .pi / 180, 0, 0, 1)
        }
        if scale < 0.9999 {
            targetTransform = CATransform3DScale(targetTransform, scale, scale, 1)
        }
        targetTransform = CATransform3DTranslate(targetTransform, -cx, -cy, 0)

        let targetRingOpacity: Float
        if !isKeyboardSelected && hoverProgress > 0.02 {
            let ringAlpha = theme == .clothesline
                ? (0.08 + 0.18 * hoverProgress)
                : (0.14 + 0.38 * hoverProgress)
            targetRingOpacity = Float(ringAlpha)
        } else {
            targetRingOpacity = 0
        }
        let targetFocusOpacity: Float = isKeyboardSelected ? 1.0 : 0.0
        let targetQuickOpacity: Float = hoverProgress > 0.06 ? Float(min(1, hoverProgress)) : 0
        let targetShadowRadius: CGFloat = 4.5 + 2.5 * effectiveLiftFactor
        let targetShadowOffset = CGSize(width: 0, height: 2.0 + 1.8 * effectiveLiftFactor)

        if targetQuickOpacity > 0 && (needsQuickActionRender || quickActionOverlayLayer.contents == nil) {
            updateQuickActionOverlayIfNeeded()
        }

        let shouldAnimate = animated && !AnShotMotion.prefersReducedMotion && window != nil
        if shouldAnimate {
            let currentTransform = visualContentLayer.presentation()?.transform ?? visualContentLayer.transform
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: currentTransform)
            spring.toValue = NSValue(caTransform3D: targetTransform)
            // 干脆利落的无多余回弹弹簧（Render Server 120Hz 硬件插值，~130ms 落定，手感即时跟手）
            spring.stiffness = isPressed ? 680 : 520
            spring.damping = isPressed ? 38 : 33
            spring.mass = 0.72
            spring.duration = spring.settlingDuration
            visualContentLayer.add(spring, forKey: "shelf-card-transform")

            animateOpacity(of: hoverRingLayer, to: targetRingOpacity, entering: targetRingOpacity > hoverRingLayer.opacity, key: "shelf-card-hover-ring")
            animateOpacity(of: keyboardFocusRingLayer, to: targetFocusOpacity, entering: isKeyboardSelected, key: "shelf-card-focus-ring")
            animateOpacity(of: quickActionOverlayLayer, to: targetQuickOpacity, entering: targetQuickOpacity > quickActionOverlayLayer.opacity, key: "shelf-card-quick-actions")
        } else {
            visualContentLayer.removeAnimation(forKey: "shelf-card-transform")
            hoverRingLayer.removeAnimation(forKey: "shelf-card-hover-ring")
            keyboardFocusRingLayer.removeAnimation(forKey: "shelf-card-focus-ring")
            quickActionOverlayLayer.removeAnimation(forKey: "shelf-card-quick-actions")
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visualContentLayer.transform = targetTransform
        visualContentLayer.shadowRadius = targetShadowRadius
        visualContentLayer.shadowOffset = targetShadowOffset
        hoverRingLayer.opacity = targetRingOpacity
        keyboardFocusRingLayer.opacity = targetFocusOpacity
        quickActionOverlayLayer.opacity = targetQuickOpacity
        CATransaction.commit()
    }

    private func animateOpacity(of targetLayer: CALayer, to target: Float, entering: Bool, key: String) {
        let current = targetLayer.presentation()?.opacity ?? targetLayer.opacity
        guard abs(current - target) > 0.005 else {
            targetLayer.removeAnimation(forKey: key)
            return
        }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = current
        anim.toValue = target
        anim.duration = entering ? 0.11 : 0.085
        anim.timingFunction = CAMediaTimingFunction(name: entering ? .easeOut : .easeIn)
        targetLayer.add(anim, forKey: key)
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
        #if DEBUG
        cardRasterizeCountForTesting += 1
        #endif

        let palette = currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visualContentLayer.frame = bounds
        visualContentLayer.contentsScale = scale
        visualContentLayer.contents = image
        visualContentLayer.shadowColor = palette.cardShadow.cgColor
        hoverRingLayer.frame = bounds
        hoverRingLayer.strokeColor = palette.accent.cgColor
        hoverRingLayer.lineWidth = theme == .clothesline ? 1.0 : 1.25
        keyboardFocusRingLayer.frame = bounds
        keyboardFocusRingLayer.strokeColor = palette.accent.cgColor
        quickActionOverlayLayer.frame = Self.quickActionOverlayFrame
        CATransaction.commit()

        if hoverProgress > 0.06 {
            updateQuickActionOverlayIfNeeded()
        }
        applyInteractiveState(animated: false)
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

        // 主体底色（投影已迁至 visualContentLayer 硬件 GPU shadowPath，消除 CPU 模糊光栅开销）
        ctx.saveGState()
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
        var footerRect = NSRect(
            x: rect.minX + 10,
            y: rect.maxY - 19,
            width: rect.width - 20,
            height: 12
        )

        // 列表前 9 张卡片右下角淡显 `⌘1`~`⌘9` 极简微键帽，提示可纯键盘一键秒贴。
        if let slot = shortcutIndex, (1...9).contains(slot) {
            let badgeText = "⌘\(slot)"
            let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 8.2, weight: .medium)
            let dark = AnShotTheme.isDark(for: effectiveAppearance)
            let badgeW: CGFloat = 21
            let badgeH: CGFloat = 13
            let badgeRect = NSRect(
                x: footerRect.maxX - badgeW,
                y: footerRect.minY - 0.5,
                width: badgeW,
                height: badgeH
            )
            let bg = dark ? NSColor(white: 1, alpha: 0.08) : NSColor.black.withAlphaComponent(0.05)
            let border = dark ? NSColor(white: 1, alpha: 0.11) : NSColor.black.withAlphaComponent(0.07)
            let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 3.5, yRadius: 3.5)
            bg.setFill()
            badgePath.fill()
            border.setStroke()
            badgePath.lineWidth = 0.5
            badgePath.stroke()
            drawText(
                badgeText,
                in: NSRect(x: badgeRect.minX, y: badgeRect.minY + 1.2, width: badgeRect.width, height: 10.5),
                font: badgeFont,
                color: palette.tertiaryInk,
                alignment: .center
            )
            footerRect.size.width = max(16, footerRect.width - badgeW - 4)
        }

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

    /// 供容器互斥调用：立刻退回未悬停态，保证全屏至多 1 张卡片处于悬停态。
    func resetHoverState(animated: Bool = true) {
        guard isHovered || isPressed || hoverProgress > 0.001 || pressProgress > 0.001 || hoveredQuickAction != nil else {
            return
        }
        hoveredQuickAction = nil
        isHovered = false
        isPressed = false
        hoverProgress = 0
        pressProgress = 0
        applyInteractiveState(animated: animated)
    }

    /// 供滚停解冻后由容器主动同步当前光标位置（无需用户再晃动鼠标即可立刻浮起）。
    func activateHoverFromPointerSync(windowPoint: NSPoint) {
        if !isHovered {
            isHovered = true
            hoverProgress = 1
            applyInteractiveState(animated: true)
        }
        updateQuickActionHover(atWindowPoint: windowPoint)
    }

    override func mouseEntered(with event: NSEvent) {
        if let container = superview as? ShelfCardsContainerView {
            guard !container.isHoverSuspendedForScrolling else { return }
            container.setActiveHoveredCard(self)
        }
        if !isHovered {
            isHovered = true
            hoverProgress = 1
            applyInteractiveState(animated: true)
        }
        updateQuickActionHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        if !isHovered {
            if let container = superview as? ShelfCardsContainerView {
                guard !container.isHoverSuspendedForScrolling else { return }
                container.setActiveHoveredCard(self)
            }
            isHovered = true
            hoverProgress = 1
            applyInteractiveState(animated: true)
        }
        // 已处于悬停态时绝不再重启卡片动画或遍历容器，仅做 2 行轻量快捷图标命中检查。
        updateQuickActionHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        if let container = superview as? ShelfCardsContainerView,
           container.activeHoveredCardView === self
        {
            container.setActiveHoveredCard(nil)
        }
        resetHoverState(animated: true)
    }

    private func updateQuickActionHover(atWindowPoint windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        if Self.favoriteButtonRect.insetBy(dx: -1.5, dy: -1.5).contains(point) {
            hoveredQuickAction = .favorite
        } else if Self.pinButtonRect.insetBy(dx: -1.5, dy: -1.5).contains(point) {
            hoveredQuickAction = .pin
        } else {
            hoveredQuickAction = nil
        }
    }

    #if DEBUG
    /// 测试辅助：直接推进悬停/按压进度，验证 GPU 拆层下不会触发整卡 CPU 重光栅。
    func simulateHoverAndPressForTesting(hover: CGFloat, press: CGFloat) {
        isHovered = hover > 0.01
        isPressed = press > 0.01
        hoverProgress = hover
        pressProgress = press
        applyInteractiveState(animated: false)
    }
    #endif

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // 若正处于惯性滑行途中用户主动按下卡片，立刻稳住列表避免抬手点偏。
        if let horizontalScroll = enclosingScrollView as? ShelfHorizontalScrollView,
           horizontalScroll.isPhysicsAnimating
        {
            horizontalScroll.stopAllMomentumAndPhysics()
        }
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        didStartDrag = false
        if !Self.pinButtonRect.insetBy(dx: -2, dy: -2).contains(point),
           !Self.favoriteButtonRect.insetBy(dx: -2, dy: -2).contains(point)
        {
            isPressed = true
            pressProgress = 1
            applyInteractiveState(animated: true)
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
        if isPressed {
            isPressed = false
            pressProgress = 0
            applyInteractiveState(animated: true)
        }
        beginDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let downPoint = mouseDownPoint
        defer { mouseDownPoint = nil }
        let point = convert(event.locationInWindow, from: nil)
        if isPressed {
            isPressed = false
            pressProgress = 0
            applyInteractiveState(animated: true)
        }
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
        visualContentLayer.removeAllAnimations()
        hoverRingLayer.removeAllAnimations()
        keyboardFocusRingLayer.removeAllAnimations()
        quickActionOverlayLayer.removeAllAnimations()
        isHovered = false
        isPressed = false
        hoverProgress = 0
        pressProgress = 0
        badgeDismissTimer?.invalidate()
        badgeDismissTimer = nil
        copiedBadge?.removeFromSuperview()
        copiedBadge = nil
    }

    // MARK: 复制反馈

    /// 单击或键盘回车成功：卡片中央短暂浮现「✓ 已输入 / ✓ 已复制」胶囊，0.75s 后平滑淡出。
    func showCopiedBadge(text: String = "已复制") {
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

        if AnShotMotion.prefersReducedMotion {
            badge.frame = target
            badge.alphaValue = 1
        } else {
            badge.frame = target.offsetBy(dx: 0, dy: 3)
            badge.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = AnShotMotion.snappyEaseOut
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
                guard !AnShotMotion.prefersReducedMotion else {
                    badge.removeFromSuperview()
                    return
                }
                NSAnimationContext.runAnimationGroup(
                    { context in
                        context.duration = 0.22
                        context.timingFunction = AnShotMotion.crispEaseIn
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
            ShelfMenuAction(title: "快速预览（Space）", symbolName: "eye") { [weak self] in
                guard let self else { return }
                self.controller?.toggleQuickPreview(for: self.item, anchorCard: self)
            })

        menu.addItem(.separator())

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

