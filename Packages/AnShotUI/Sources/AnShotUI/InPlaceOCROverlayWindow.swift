//
//  InPlaceOCROverlayWindow.swift
//  AnShotUI
//
//  原位 OCR / 翻译覆盖浮窗：支持原图直接划词、双击选行、缩放平移与译文原位覆盖。
//
//  ── 设计与交互升级 ─────────────────────────────────────────
//  1. 视觉同源：与 `OCRResultPanel` 共用 `OCRSharedControls` 控件库、
//     `AnShotGlassSurfaceView` 真毛玻璃底座与 `AnShotMotion` 动效原语；
//  2. 精准划词：复用 `InPlaceOCRLayoutEngine.selectionHighlightSegments` 单源算法，
//     高亮区与实际复制字符严丝合缝，支持拖拽划词、双击选整行、`⌘A` 全选与右键菜单；
//  3. 清晰阅读：支持 `⌘+`/`⌘-`/`⌘0` 与触控板捏合缩放/平移、译文悬停高清对照浮标
//     （彻底解决窄框译文缩字截断看不清）、按住空格键或眼睛按钮透视对比原图；
//  4. 清晰信息层级：清爽顶栏（模式分段 + 文本卡片 + 语种 + 对比 + 主复制 + 置顶/关闭）
//     + 画布舞台 + 纤细底栏（语义状态点 + 快捷提示 + 缩放控件），加载/翻译中支持随时取消；
//  5. P0 内存零驻留纪律：`discard()` 解绑全部闭包、清空位图与排版缓存、关闭窗口。
//

import AnShotCore
import AppKit

// MARK: - 独立面板窗口

/// 无红绿灯的原位浮窗：Esc / ⌘W 关闭、⌘C / Enter 复制、⌘A 全选、⌘T 切模式、⌘+/−/0 缩放、Space 长按对比原图。
@MainActor
private final class InPlaceOCRPanel: NSPanel {

    var onCloseShortcut: (() -> Void)?
    var onCopyShortcut: (() -> Void)?
    var onSelectAllShortcut: (() -> Void)?
    var onToggleModeShortcut: (() -> Void)?
    var onZoomInShortcut: (() -> Void)?
    var onZoomOutShortcut: (() -> Void)?
    var onZoomResetShortcut: (() -> Void)?
    var onSpaceCompareChanged: ((Bool) -> Void)?

    private var isHoldingSpaceCompare = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCloseShortcut?()
    }

    override func resignKey() {
        super.resignKey()
        releaseSpaceCompareIfNeeded()
    }

    func releaseSpaceCompareIfNeeded() {
        guard isHoldingSpaceCompare else { return }
        isHoldingSpaceCompare = false
        onSpaceCompareChanged?(false)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 空格键长按：译文模式下临时透视原图（忽略键盘连发重复事件）
        if flags.isEmpty, event.keyCode == 49 {
            if !event.isARepeat, !isHoldingSpaceCompare {
                isHoldingSpaceCompare = true
                onSpaceCompareChanged?(true)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            releaseSpaceCompareIfNeeded()
            return
        }
        super.keyUp(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        // ⌘W 关闭
        if flags == .command, key == "w" {
            onCloseShortcut?()
            return true
        }
        // ⌘C 复制选中片段 / 全文
        if flags == .command, key == "c" {
            onCopyShortcut?()
            return true
        }
        // ⌘A 全选画布文本
        if flags == .command, key == "a" {
            onSelectAllShortcut?()
            return true
        }
        // ⌘T 原文 / 译文快速切换
        if flags == .command, key == "t" {
            onToggleModeShortcut?()
            return true
        }
        // ⌘+ / ⌘= 放大、⌘- 缩小、⌘0 适应窗口
        if flags == .command || flags == [.command, .shift] {
            if key == "=" || key == "+" {
                onZoomInShortcut?()
                return true
            }
            if key == "-" {
                onZoomOutShortcut?()
                return true
            }
            if key == "0" {
                onZoomResetShortcut?()
                return true
            }
        }
        // Esc 关闭
        if flags.isEmpty, event.keyCode == 53 {
            onCloseShortcut?()
            return true
        }
        // Enter / 小键盘 Enter 复制（下拉框等控件获焦时不抢键）
        if flags.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            if let responder = firstResponder,
               responder is NSControl,
               !(responder is InPlaceOCRCanvasView) {
                return super.performKeyEquivalent(with: event)
            }
            onCopyShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 原图画布

/// 原图画布：等比/缩放显示截图、绘制定位描边 / 译文覆盖 / 字符级划词高亮 / 译文悬停对照浮标。
///
/// 坐标契约：`pixelSize` 与 `InPlaceTextOverlayBlock.pixelRect` 完全一致
/// （像素、原点左上）。`imageRect` 统一承载自适应适配与用户缩放平移，
/// 渲染、命中、划词、悬停全部共用同一坐标换算。
final class InPlaceOCRCanvasView: NSView {

    /// 译文块排版测量缓存项（避免拖动窗口缩放时每帧重复跑 while 缩字循环，并复用多行 2D 划词布局）。
    private struct CachedBlockLayout {
        let attributed: NSAttributedString
        let fontSize: CGFloat
        let drawHeight: CGFloat
        let isClippedOrCompressed: Bool
        let isParagraphBlock: Bool
    }

    private var displayImage: NSImage?
    private var pixelSize = PixelSize.zero
    private var blocks: [InPlaceTextOverlayBlock] = []
    private var blocksVersion: UInt64 = 0
    private var hoveredBlockIndex: Int?
    private var dragOriginViewPoint: CGPoint?
    private var isDraggingSelection = false
    private var isPanningCanvas = false
    private var lastPanViewPoint: CGPoint?

    private struct CachedTextKitEngine {
        let width: CGFloat
        let textStorage: NSTextStorage
        let layoutManager: NSLayoutManager
        let textContainer: NSTextContainer
    }

    private struct MultiLineSelectionKey: Equatable {
        let blocksVersion: UInt64
        let scaleBucket: Int
        let mode: InPlaceOCROverlayWindow.Mode
        let startX: Double
        let startY: Double
        let endX: Double
        let endY: Double
    }

    // 排版缓存
    private var cachedLayoutVersion: UInt64 = 0
    private var cachedLayoutScaleBucket: Int = -1
    private var cachedBlockLayouts: [Int: CachedBlockLayout] = [:]
    private var cachedTextKitEngines: [Int: CachedTextKitEngine] = [:]
    private var lastMultiLineSelectionCache: (key: MultiLineSelectionKey, result: (text: String, highlightRects: [CGRect])?)?

    /// 缩放倍率（1.0 = 完整适应画布，最大 4.0×）。
    private(set) var zoomFactor: CGFloat = 1.0
    /// 放大状态下的画布平移偏移（视图坐标系，自动钳制在图像边缘以内）。
    private var panOffset: CGPoint = .zero

    static let minimumZoom: CGFloat = 1.0
    static let maximumZoom: CGFloat = 4.0

    /// 当前展示模式（原文 / 译文）。译文模式决定复制与划词是否优先取译文。
    var mode: InPlaceOCROverlayWindow.Mode = .original {
        didSet {
            guard oldValue != mode else { return }
            applySoftContentTransition()
            needsDisplay = true
        }
    }

    /// 是否透视原图（按住 / 保持「对比原图」或长按空格）。
    var isComparingOriginal = false {
        didSet {
            guard oldValue != isComparingOriginal else { return }
            applySoftContentTransition()
            needsDisplay = true
        }
    }

    private func applySoftContentTransition() {
        guard window != nil else { return }
        AnShotMotion.animateLayerCrossDissolve(layer, duration: 0.16)
    }

    private(set) var selectionStart: PixelPoint?
    private(set) var selectionEnd: PixelPoint?

    /// 划词状态变化回调。
    var onSelectionChanged: (() -> Void)?
    /// 缩放倍率变化回调（通知底栏刷新缩放百分比）。
    var onZoomChanged: ((CGFloat) -> Void)?
    /// 构建右键上下文菜单。
    var menuProvider: (() -> NSMenu)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = AnShotTheme.surfaceRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// 画布内部承载划词、双击选行与放大平移，绝不能被窗口背景拖拽劫持。
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        clampPanOffset()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    // MARK: 数据更新

    func update(image: CGImage?, blocks: [InPlaceTextOverlayBlock], pixelSize: PixelSize) {
        let imageSizeChanged = self.pixelSize != pixelSize
        displayImage = image.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
        self.blocks = blocks
        self.pixelSize = pixelSize
        blocksVersion &+= 1
        invalidateLayoutCache()

        if imageSizeChanged {
            zoomFactor = 1.0
            panOffset = .zero
            onZoomChanged?(zoomFactor)
        }
        if let hoveredBlockIndex, hoveredBlockIndex >= blocks.count {
            self.hoveredBlockIndex = nil
        }
        if selectionStart != nil || selectionEnd != nil {
            selectionStart = nil
            selectionEnd = nil
            onSelectionChanged?()
        }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    /// 关闭前释放全部图像、文本块与排版缓存引用。
    func releaseResources() {
        layer?.removeAllAnimations()
        displayImage = nil
        blocks = []
        pixelSize = .zero
        hoveredBlockIndex = nil
        selectionStart = nil
        selectionEnd = nil
        zoomFactor = 1.0
        panOffset = .zero
        invalidateLayoutCache()
        needsDisplay = true
    }

    private func invalidateLayoutCache() {
        cachedLayoutScaleBucket = -1
        cachedBlockLayouts.removeAll(keepingCapacity: false)
        cachedTextKitEngines.removeAll(keepingCapacity: false)
        lastMultiLineSelectionCache = nil
    }

    // MARK: 缩放与平移

    func setZoom(_ factor: CGFloat, anchorViewPoint: CGPoint? = nil) {
        let clamped = min(max(factor, Self.minimumZoom), Self.maximumZoom)
        guard abs(clamped - zoomFactor) > 0.005 else {
            if clamped <= 1.005, panOffset != .zero {
                panOffset = .zero
                needsDisplay = true
            }
            return
        }

        let oldRect = imageRect
        let anchor = anchorViewPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let normalizedX = oldRect.width > 1 ? (anchor.x - oldRect.minX) / oldRect.width : 0.5
        let normalizedY = oldRect.height > 1 ? (anchor.y - oldRect.minY) / oldRect.height : 0.5

        zoomFactor = clamped
        if zoomFactor <= 1.005 {
            zoomFactor = 1.0
            panOffset = .zero
        } else {
            // 尽量维持鼠标/中心锚点下的像素停留在原地，缩放不漂移。
            let base = fittedImageRect
            let newWidth = base.width * zoomFactor
            let newHeight = base.height * zoomFactor
            let centeredOriginX = bounds.midX - newWidth / 2
            let centeredOriginY = bounds.midY - newHeight / 2
            let desiredOriginX = anchor.x - normalizedX * newWidth
            let desiredOriginY = anchor.y - normalizedY * newHeight
            panOffset = CGPoint(
                x: desiredOriginX - centeredOriginX,
                y: desiredOriginY - centeredOriginY
            )
            clampPanOffset()
        }
        window?.invalidateCursorRects(for: self)
        onZoomChanged?(zoomFactor)
        needsDisplay = true
    }

    func zoomIn() {
        setZoom(zoomFactor * 1.25)
    }

    func zoomOut() {
        setZoom(zoomFactor / 1.25)
    }

    func resetZoom() {
        setZoom(1.0)
    }

    private func clampPanOffset() {
        guard zoomFactor > 1.005 else {
            panOffset = .zero
            return
        }
        let base = fittedImageRect
        let scaledW = base.width * zoomFactor
        let scaledH = base.height * zoomFactor
        let maxPanX = max(0, (scaledW - bounds.width) / 2 + 24)
        let maxPanY = max(0, (scaledH - bounds.height) / 2 + 24)
        panOffset.x = min(max(panOffset.x, -maxPanX), maxPanX)
        panOffset.y = min(max(panOffset.y, -maxPanY), maxPanY)
    }

    // MARK: 只读状态

    var blocksForTesting: [InPlaceTextOverlayBlock] { blocks }

    var hasSelection: Bool {
        selectionStart != nil && selectionEnd != nil && !selectedText.isEmpty
    }

    var selectedText: String {
        guard let start = selectionStart, let end = selectionEnd else { return "" }
        if let multiline = resolveMultiLineParagraphSelection(from: start, to: end) {
            return multiline.text
        }
        return InPlaceOCRLayoutEngine.selectedText(
            from: start,
            to: end,
            in: blocks,
            preferTranslation: mode == .translation
        )
    }

    // MARK: 坐标换算

    /// 未缩放时图像在视图内的等比适应矩形（居中、留白在四周）。
    private var fittedImageRect: CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        let width = pixelSize.width * scale
        let height = pixelSize.height * scale
        return CGRect(
            x: bounds.midX - width / 2,
            y: bounds.midY - height / 2,
            width: width,
            height: height
        )
    }

    /// 图像在视图内的实际绘制矩形（叠合缩放倍率与平移偏移）。
    var imageRect: CGRect {
        let base = fittedImageRect
        guard base.width > 0, base.height > 0 else { return .zero }
        if zoomFactor <= 1.005 {
            return base
        }
        let width = base.width * zoomFactor
        let height = base.height * zoomFactor
        return CGRect(
            x: bounds.midX - width / 2 + panOffset.x,
            y: bounds.midY - height / 2 + panOffset.y,
            width: width,
            height: height
        )
    }

    private var displayScale: CGFloat {
        guard pixelSize.width > 0 else { return 1 }
        return imageRect.width / pixelSize.width
    }

    private func viewRect(for pixelRect: PixelRect) -> CGRect {
        let rect = imageRect
        let scale = displayScale
        return CGRect(
            x: rect.minX + pixelRect.origin.x * scale,
            y: rect.minY + pixelRect.origin.y * scale,
            width: pixelRect.size.width * scale,
            height: pixelRect.size.height * scale
        )
    }

    private func pixelPoint(forViewPoint point: CGPoint) -> PixelPoint {
        let rect = imageRect
        let scale = max(displayScale, 0.0001)
        return PixelPoint(
            x: (point.x - rect.minX) / scale,
            y: (point.y - rect.minY) / scale
        )
    }

    // MARK: 划词入口

    func setSelection(startPixel: PixelPoint, endPixel: PixelPoint) {
        selectionStart = startPixel
        selectionEnd = endPixel
        needsDisplay = true
        onSelectionChanged?()
    }

    func selectAllBlocks() {
        guard let anchors = InPlaceOCRLayoutEngine.fullSelectionAnchors(in: blocks) else { return }
        setSelection(startPixel: anchors.start, endPixel: anchors.end)
    }

    func clearSelection() {
        guard selectionStart != nil || selectionEnd != nil else { return }
        selectionStart = nil
        selectionEnd = nil
        needsDisplay = true
        onSelectionChanged?()
    }

    @discardableResult
    func hitTestBlock(at pixelPoint: PixelPoint) -> Int? {
        InPlaceOCRLayoutEngine.hitTest(pixelPoint: pixelPoint, in: blocks)
    }

    // MARK: 鼠标与手势交互

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)

        // 点击图像外部留白区：显式交由窗口执行背景拖动，避免阻塞挪动浮窗。
        guard imageRect.contains(point) else {
            clearSelection()
            window?.performDrag(with: event)
            return
        }

        let pixel = pixelPoint(forViewPoint: point)
        let hitTolerance = Double(6 / max(displayScale, 0.1))
        let hitIndex = InPlaceOCRLayoutEngine.hitTest(
            pixelPoint: pixel,
            in: blocks,
            tolerance: hitTolerance
        )

        // 双击文本块：直接选中整行，极大提升高频选句效率。
        if event.clickCount == 2,
           let hitIndex,
           let anchors = InPlaceOCRLayoutEngine.fullSelectionAnchors(forBlockAt: hitIndex, in: blocks) {
            isDraggingSelection = false
            isPanningCanvas = false
            dragOriginViewPoint = nil
            setSelection(startPixel: anchors.start, endPixel: anchors.end)
            return
        }

        // 三击：直接全选全部文本块。
        if event.clickCount >= 3, !blocks.isEmpty {
            isDraggingSelection = false
            isPanningCanvas = false
            dragOriginViewPoint = nil
            selectAllBlocks()
            return
        }

        // 放大状态下点击非文字空白区域：拖拽平移画布；未放大时点空白可拖动窗口。
        if hitIndex == nil {
            clearSelection()
            if zoomFactor > 1.005 {
                isPanningCanvas = true
                lastPanViewPoint = point
                NSCursor.closedHand.push()
                return
            }
            // 未放大时，如果图像内点击位置离任何块都很远，依然允许拖拽划词（跨区框选习惯），
            // 但若只是单击抬手则自然清空选区。
        }

        dragOriginViewPoint = point
        isDraggingSelection = true
        clearSelection()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isPanningCanvas, let last = lastPanViewPoint {
            panOffset.x += point.x - last.x
            panOffset.y += point.y - last.y
            lastPanViewPoint = point
            clampPanOffset()
            needsDisplay = true
            return
        }

        guard isDraggingSelection, let origin = dragOriginViewPoint else { return }
        guard hypot(point.x - origin.x, point.y - origin.y) >= 2 else { return }
        setSelection(
            startPixel: pixelPoint(forViewPoint: origin),
            endPixel: pixelPoint(forViewPoint: point)
        )
    }

    override func mouseUp(with event: NSEvent) {
        if isPanningCanvas {
            isPanningCanvas = false
            lastPanViewPoint = nil
            NSCursor.pop()
            window?.invalidateCursorRects(for: self)
            return
        }
        isDraggingSelection = false
        dragOriginViewPoint = nil
        onSelectionChanged?()
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDraggingSelection, !isPanningCanvas else { return }
        let point = convert(event.locationInWindow, from: nil)
        let index: Int?
        if imageRect.contains(point) {
            index = hitTestBlock(at: pixelPoint(forViewPoint: point))
        } else {
            index = nil
        }
        guard index != hoveredBlockIndex else { return }
        hoveredBlockIndex = index
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard hoveredBlockIndex != nil else { return }
        hoveredBlockIndex = nil
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil)
        setZoom(zoomFactor * (1 + event.magnification), anchorViewPoint: anchor)
    }

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            let anchor = convert(event.locationInWindow, from: nil)
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.08)
            setZoom(zoomFactor * (1 + delta), anchorViewPoint: anchor)
            return
        }
        guard zoomFactor > 1.005 else {
            super.scrollWheel(with: event)
            return
        }
        panOffset.x += event.scrollingDeltaX
        panOffset.y += event.scrollingDeltaY
        clampPanOffset()
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        return menuProvider?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func resetCursorRects() {
        // 仅在有效文本块上显示 IBeam 光标；放大后空白区显示抓手，未放大空白区保留箭头。
        if zoomFactor > 1.005 {
            addCursorRect(imageRect.intersection(bounds), cursor: .openHand)
        }
        for block in blocks {
            let rect = viewRect(for: block.pixelRect).intersection(bounds)
            if rect.width > 1, rect.height > 1 {
                addCursorRect(rect, cursor: .iBeam)
            }
        }
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. 舞台衬底与同心细描边
        AnShotTheme.previewCanvasBackground.setFill()
        bounds.fill()
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: AnShotTheme.surfaceRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.85,
            in: ctx
        )

        // 2. 绘制原图（裁剪在画布内，确保放大平移时绝不越出圆角舞台）
        let rect = imageRect
        if rect.width > 1, rect.height > 1, let displayImage {
            ctx.saveGState()
            let clipRadius: CGFloat = zoomFactor > 1.005 ? 0 : 6
            ctx.addPath(CGPath(
                roundedRect: rect,
                cornerWidth: clipRadius,
                cornerHeight: clipRadius,
                transform: nil
            ))
            ctx.clip()
            displayImage.draw(
                in: rect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
            ctx.restoreGState()
        }

        if isComparingOriginal {
            drawCompareBadge(in: bounds, in: ctx)
            return
        }

        // 3. 文本覆盖层（裁剪至图像绘制区）
        ctx.saveGState()
        ctx.clip(to: bounds.insetBy(dx: 1, dy: 1))
        switch mode {
        case .original:
            drawBlockOutlines(in: ctx)
        case .translation:
            drawTranslationBlocks(in: ctx)
        }
        drawSelection(in: ctx)
        ctx.restoreGState()

        // 4. 译文悬停高清对照浮标（在非拖选时展示完整原文 + 译文，解决窄框缩字截断看不清）
        if mode == .translation,
           !isDraggingSelection,
           !isPanningCanvas,
           let hoveredBlockIndex,
           blocks.indices.contains(hoveredBlockIndex) {
            drawTranslationInspectorCard(forBlockAt: hoveredBlockIndex, in: ctx)
        }
    }

    /// 原文模式：极淡柔和描边 + 悬停轻高亮。
    private func drawBlockOutlines(in ctx: CGContext) {
        for (index, block) in blocks.enumerated() {
            let rect = viewRect(for: block.pixelRect)
            guard rect.width > 1, rect.height > 1, rect.intersects(bounds) else { continue }
            let isHovered = index == hoveredBlockIndex
            let radius = min(4, max(1.5, min(rect.width, rect.height) * 0.14))

            if isHovered {
                AnShotTheme.fillRoundedRect(
                    rect,
                    radius: radius,
                    color: AnShotTheme.accent.withAlphaComponent(0.11),
                    in: ctx
                )
            }
            AnShotTheme.strokeRoundedRect(
                rect,
                radius: radius,
                color: AnShotTheme.accent.withAlphaComponent(isHovered ? 0.58 : 0.18),
                lineWidth: isHovered ? 1.25 : 0.9,
                in: ctx
            )
        }
    }

    /// 译文模式：采样底色柔和盖住原文，高对比文字画回原位置（带轻量缓存防抖）。
    private func drawTranslationBlocks(in ctx: CGContext) {
        let scale = displayScale
        let scaleBucket = Int((scale * 40).rounded())
        if cachedLayoutVersion != blocksVersion || cachedLayoutScaleBucket != scaleBucket {
            cachedLayoutVersion = blocksVersion
            cachedLayoutScaleBucket = scaleBucket
            cachedBlockLayouts.removeAll(keepingCapacity: true)
            cachedTextKitEngines.removeAll(keepingCapacity: true)
            lastMultiLineSelectionCache = nil
        }

        for (index, block) in blocks.enumerated() {
            let geometry = blockDrawingGeometry(for: block, scale: scale)
            let rect = geometry.coverRect
            guard rect.width > 1.5, rect.height > 1.5, rect.intersects(bounds) else { continue }
            let radius = min(6, max(2.0, min(rect.width, geometry.estimatedLineHeight) * 0.18))
            let bgColor = Self.nsColor(block.backgroundColor)
            let fgColor = Self.nsColor(block.foregroundColor)

            // 纯净无痕采样铺底：常态不画多余灰框，悬停时再呈现强调描边提示可对照。
            AnShotTheme.fillRoundedRect(rect, radius: radius, color: bgColor, in: ctx)

            if index == hoveredBlockIndex {
                AnShotTheme.strokeRoundedRect(
                    rect,
                    radius: radius,
                    color: AnShotTheme.accent.withAlphaComponent(0.60),
                    lineWidth: 1.25,
                    in: ctx
                )
            }

            let text = block.displayText(preferTranslation: true)
            let textRect = geometry.textRect
            let isVertical = block.orientation == .vertical && !block.needsReflow && text.count <= 8
            let prefersMediumWeight = block.fontSize >= 22

            if isVertical, text.count > 1, !text.contains("\n") {
                let baseSize = max(6, CGFloat(block.fontSize) * scale)
                drawVerticalText(text, in: textRect, color: fgColor, baseSize: baseSize)
            } else {
                let layout = cachedOrMeasureLayout(
                    for: index,
                    text: text,
                    in: textRect,
                    color: fgColor,
                    pixelFontSize: block.fontSize,
                    scale: scale,
                    weight: prefersMediumWeight ? .medium : .regular,
                    isParagraphBlock: geometry.isParagraphBlock
                )
                let drawRect = Self.alignedDrawRect(
                    in: textRect,
                    drawHeight: layout.drawHeight,
                    isParagraphBlock: geometry.isParagraphBlock
                )
                layout.attributed.draw(
                    with: drawRect,
                    options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
                )
            }
        }
    }

    private struct BlockDrawingGeometry {
        let baseRect: CGRect
        let coverRect: CGRect
        let textRect: CGRect
        let estimatedLineHeight: CGFloat
        let isParagraphBlock: Bool
    }

    /// 统一计算覆盖块铺底与正文排版框，确保绘制与多行 2D 划词命中严格同源。
    private func blockDrawingGeometry(
        for block: InPlaceTextOverlayBlock,
        scale: CGFloat
    ) -> BlockDrawingGeometry {
        let baseRect = viewRect(for: block.pixelRect)
        let estimatedLineHeight = min(baseRect.height, max(12, CGFloat(block.fontSize) * scale * 1.4))
        let isParagraphBlock = block.orientation == .horizontal
            && block.needsReflow
            && baseRect.height > CGFloat(block.fontSize) * scale * 1.75
        let padLeft = min(5.0, max(3.0, estimatedLineHeight * 0.14))
        let padRight = min(5.0, max(2.5, estimatedLineHeight * 0.12))
        let padY = min(3.5, max(1.5, estimatedLineHeight * 0.10))
        let coverRect = CGRect(
            x: baseRect.minX - padLeft,
            y: baseRect.minY - padY,
            width: baseRect.width + padLeft + padRight,
            height: baseRect.height + padY * 2
        )
        let insetX = max(4.5, min(7.0, estimatedLineHeight * 0.16))
        let insetY = max(1.5, min(3.5, estimatedLineHeight * 0.08))
        let textRect = coverRect.insetBy(dx: insetX, dy: insetY)
        return BlockDrawingGeometry(
            baseRect: baseRect,
            coverRect: coverRect,
            textRect: textRect,
            estimatedLineHeight: estimatedLineHeight,
            isParagraphBlock: isParagraphBlock
        )
    }

    private static func alignedDrawRect(
        in textRect: CGRect,
        drawHeight: CGFloat,
        isParagraphBlock: Bool
    ) -> CGRect {
        let drawY: CGFloat = isParagraphBlock
            ? textRect.minY + min(6.0, max(0, (textRect.height - drawHeight) * 0.16))
            : textRect.midY - drawHeight / 2
        return CGRect(
            x: textRect.minX,
            y: drawY,
            width: textRect.width,
            height: drawHeight
        )
    }

    private func cachedOrMeasureLayout(
        for index: Int,
        text: String,
        in rect: CGRect,
        color: NSColor,
        pixelFontSize: Double,
        scale: CGFloat,
        weight: NSFont.Weight = .regular,
        isParagraphBlock: Bool = false
    ) -> CachedBlockLayout {
        if let hit = cachedBlockLayouts[index] {
            return hit
        }
        let baseSize = max(6, CGFloat(pixelFontSize) * scale)
        var fontSize = baseSize
        let minimumSize = max(6.5, baseSize * 0.50)
        var lineSpacingFactor: CGFloat = isParagraphBlock ? 0.28 : 0

        func buildAndMeasure() -> (NSAttributedString, CGRect) {
            let spacing = isParagraphBlock ? max(1.2, fontSize * lineSpacingFactor) : 0
            let attr = Self.attributedText(
                text,
                fontSize: fontSize,
                color: color,
                weight: weight,
                lineSpacing: spacing
            )
            let bounds = attr.boundingRect(
                with: CGSize(width: max(1, rect.width), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            return (attr, bounds)
        }

        var (attributed, measured) = buildAndMeasure()

        // 多行整段块内容偏长（如中译英）时，优先平滑收紧行距，尽量保留清晰字号不截断。
        if isParagraphBlock && measured.height > rect.height {
            for tighterFactor in [CGFloat(0.18), CGFloat(0.10)] {
                lineSpacingFactor = tighterFactor
                (attributed, measured) = buildAndMeasure()
                if measured.height <= rect.height {
                    break
                }
            }
        }

        while (measured.height > rect.height || measured.width > rect.width + 0.5),
              fontSize > minimumSize {
            fontSize = max(minimumSize, fontSize * 0.92)
            (attributed, measured) = buildAndMeasure()
        }
        let clipped = measured.height > rect.height + 1 || fontSize < baseSize * 0.82
        let drawHeight = min(max(measured.height, fontSize), rect.height)
        let entry = CachedBlockLayout(
            attributed: attributed,
            fontSize: fontSize,
            drawHeight: drawHeight,
            isClippedOrCompressed: clipped,
            isParagraphBlock: isParagraphBlock
        )
        cachedBlockLayouts[index] = entry
        return entry
    }

    private func drawVerticalText(_ text: String, in rect: CGRect, color: NSColor, baseSize: CGFloat) {
        let characters = Array(text)
        guard !characters.isEmpty else { return }
        let cellHeight = rect.height / CGFloat(characters.count)
        let fontSize = min(baseSize, rect.width * 0.92, cellHeight * 0.92)
        guard fontSize >= 4 else { return }

        for (index, character) in characters.enumerated() {
            let attributed = Self.attributedText(String(character), fontSize: fontSize, color: color)
            let size = attributed.size()
            attributed.draw(at: CGPoint(
                x: rect.midX - size.width / 2,
                y: rect.minY + cellHeight * CGFloat(index) + (cellHeight - size.height) / 2
            ))
        }
    }

    /// 译文悬停对照浮标卡：在悬停块上方/下方清晰呈现完整原文与完整译文。
    private func drawTranslationInspectorCard(forBlockAt index: Int, in ctx: CGContext) {
        let block = blocks[index]
        guard let translated = block.translatedText, !translated.isEmpty else { return }
        let anchorRect = viewRect(for: block.pixelRect)
        let maxContentWidth = min(max(240, bounds.width - 36), 440)
        let padX: CGFloat = 11
        let padY: CGFloat = 8
        let gapY: CGFloat = 4
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)

        let sourceParagraph = NSMutableParagraphStyle()
        sourceParagraph.lineBreakMode = .byWordWrapping
        sourceParagraph.lineHeightMultiple = 1.25
        let sourceAttr = NSAttributedString(string: block.sourceText, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: isDark ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.40, alpha: 1),
            .paragraphStyle: sourceParagraph,
        ])

        let transParagraph = NSMutableParagraphStyle()
        transParagraph.lineBreakMode = .byWordWrapping
        transParagraph.lineHeightMultiple = 1.32
        let transAttr = NSAttributedString(string: translated, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: isDark ? NSColor(white: 0.96, alpha: 1) : NSColor(white: 0.10, alpha: 1),
            .paragraphStyle: transParagraph,
        ])

        let sourceBounds = sourceAttr.boundingRect(
            with: CGSize(width: maxContentWidth, height: 84),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let transBounds = transAttr.boundingRect(
            with: CGSize(width: maxContentWidth, height: 168),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let cardWidth = min(maxContentWidth, max(ceil(sourceBounds.width), ceil(transBounds.width))) + padX * 2
        let sourceH = min(ceil(sourceBounds.height), 76)
        let transH = min(ceil(transBounds.height), 160)
        let cardHeight = padY * 2 + sourceH + gapY + transH

        // 优先放块上方，放不下翻到块下方，水平钳制在画布安全区内。
        let margin: CGFloat = 10
        var originX = anchorRect.midX - cardWidth / 2
        originX = min(max(originX, bounds.minX + margin), max(bounds.minX + margin, bounds.maxX - cardWidth - margin))

        let aboveY = anchorRect.minY - cardHeight - 8
        let belowY = anchorRect.maxY + 8
        let originY: CGFloat
        if aboveY >= bounds.minY + margin {
            originY = aboveY
        } else if belowY + cardHeight <= bounds.maxY - margin {
            originY = belowY
        } else {
            originY = min(max(bounds.minY + margin, aboveY), max(bounds.minY + margin, bounds.maxY - cardHeight - margin))
        }

        let cardRect = CGRect(x: originX, y: originY, width: cardWidth, height: cardHeight)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: 14,
            color: NSColor.black.withAlphaComponent(isDark ? 0.42 : 0.16).cgColor
        )
        let cardFill = isDark
            ? NSColor(srgbRed: 0.125, green: 0.128, blue: 0.145, alpha: 0.94)
            : NSColor(white: 0.995, alpha: 0.96)
        AnShotTheme.fillRoundedRect(cardRect, radius: 9, color: cardFill, in: ctx)
        ctx.restoreGState()

        let cardBorder = isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.10)
        AnShotTheme.strokeRoundedRect(cardRect, radius: 9, color: cardBorder, lineWidth: 0.85, in: ctx)

        sourceAttr.draw(
            with: CGRect(x: cardRect.minX + padX, y: cardRect.minY + padY, width: cardWidth - padX * 2, height: sourceH),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
        transAttr.draw(
            with: CGRect(
                x: cardRect.minX + padX,
                y: cardRect.minY + padY + sourceH + gapY,
                width: cardWidth - padX * 2,
                height: transH
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
    }

    /// 系统强调蓝半透明划词高亮（多行整段译文块采用 2D `NSLayoutManager` 逐行精确高亮，单行块复用单源算法）。
    private func drawSelection(in ctx: CGContext) {
        guard let start = selectionStart, let end = selectionEnd, !blocks.isEmpty else { return }
        if let multiline = resolveMultiLineParagraphSelection(from: start, to: end) {
            for rect in multiline.highlightRects where rect.width > 0.5 && rect.height > 0.5 && rect.intersects(bounds) {
                AnShotTheme.fillRoundedRect(
                    rect,
                    radius: 3.5,
                    color: NSColor.controlAccentColor.withAlphaComponent(0.28),
                    in: ctx
                )
                AnShotTheme.strokeRoundedRect(
                    rect,
                    radius: 3.5,
                    color: NSColor.controlAccentColor.withAlphaComponent(0.42),
                    lineWidth: 0.75,
                    in: ctx
                )
            }
            return
        }

        let segments = InPlaceOCRLayoutEngine.selectionHighlightSegments(
            from: start,
            to: end,
            in: blocks,
            preferTranslation: mode == .translation
        )
        for segment in segments {
            guard blocks.indices.contains(segment.blockIndex) else { continue }
            let rect = partialRect(
                for: blocks[segment.blockIndex],
                fromFraction: segment.startFraction,
                toFraction: segment.endFraction
            )
            guard rect.width > 0.5, rect.height > 0.5, rect.intersects(bounds) else { continue }
            AnShotTheme.fillRoundedRect(
                rect,
                radius: 3.5,
                color: NSColor.controlAccentColor.withAlphaComponent(0.28),
                in: ctx
            )
            AnShotTheme.strokeRoundedRect(
                rect,
                radius: 3.5,
                color: NSColor.controlAccentColor.withAlphaComponent(0.42),
                lineWidth: 0.75,
                in: ctx
            )
        }
    }

    /// 译文模式下多行整段块的 2D 精准划词：复用真实绘制排版，按行算出被选文字与逐行高亮矩形。
    private func resolveMultiLineParagraphSelection(
        from startPixel: PixelPoint,
        to endPixel: PixelPoint
    ) -> (text: String, highlightRects: [CGRect])? {
        guard mode == .translation, !blocks.isEmpty, bounds.width > 1, bounds.height > 1 else {
            return nil
        }
        let scale = displayScale
        guard scale > 0 else { return nil }
        let scaleBucket = Int((scale * 40).rounded())
        if cachedLayoutVersion != blocksVersion || cachedLayoutScaleBucket != scaleBucket {
            cachedLayoutVersion = blocksVersion
            cachedLayoutScaleBucket = scaleBucket
            cachedBlockLayouts.removeAll(keepingCapacity: true)
            cachedTextKitEngines.removeAll(keepingCapacity: true)
            lastMultiLineSelectionCache = nil
        }

        let cacheKey = MultiLineSelectionKey(
            blocksVersion: blocksVersion,
            scaleBucket: scaleBucket,
            mode: mode,
            startX: startPixel.x,
            startY: startPixel.y,
            endX: endPixel.x,
            endY: endPixel.y
        )
        if let cached = lastMultiLineSelectionCache, cached.key == cacheKey {
            return cached.result
        }

        // 仅当存在多行整段译文块且选区端点命中或全覆盖它时启用 2D 排版选区。
        let startView = viewPoint(for: startPixel)
        let endView = viewPoint(for: endPixel)
        let startBlockIdx = nearestBlockIndex(for: startPixel)
        let endBlockIdx = nearestBlockIndex(for: endPixel)
        guard let sIdx = startBlockIdx, let eIdx = endBlockIdx else { return nil }

        // 检查涉及的块中是否有任意一个多行整段块。
        let order = InPlaceOCRLayoutEngine.readingOrderIndices(of: blocks)
        guard let sPos = order.firstIndex(of: sIdx), let ePos = order.firstIndex(of: eIdx) else {
            return nil
        }
        let minPos = min(sPos, ePos)
        let maxPos = max(sPos, ePos)
        let touchedBlocks = order[minPos...maxPos]
        let hasAnyParagraphBlock = touchedBlocks.contains { idx in
            blockDrawingGeometry(for: blocks[idx], scale: scale).isParagraphBlock
        }
        guard hasAnyParagraphBlock else {
            lastMultiLineSelectionCache = (cacheKey, nil)
            return nil
        }

        // 若单块内全选（如双击整段或 ⌘A），直接用完整多行高亮矩形返回。
        let isForward: Bool
        if sPos != ePos {
            isForward = sPos < ePos
        } else {
            // 同块内按 2D 阅读顺序比较（先 Y 后 X）。
            isForward = (abs(startView.y - endView.y) > 4) ? (startView.y < endView.y) : (startView.x <= endView.x)
        }
        let firstPos = isForward ? sPos : ePos
        let lastPos = isForward ? ePos : sPos
        let firstPt = isForward ? startView : endView
        let lastPt = isForward ? endView : startView
        let firstPixel = isForward ? startPixel : endPixel
        let lastPixel = isForward ? endPixel : startPixel

        var selectedPieces: [String] = []
        var highlightRects: [CGRect] = []

        for pos in firstPos...lastPos {
            let blockIndex = order[pos]
            let block = blocks[blockIndex]
            let geometry = blockDrawingGeometry(for: block, scale: scale)
            let fullText = block.displayText(preferTranslation: true)
            guard !fullText.isEmpty else { continue }

            if geometry.isParagraphBlock {
                let textRect = geometry.textRect
                let fgColor = Self.nsColor(block.foregroundColor)
                let prefersMediumWeight = block.fontSize >= 22
                let layout = cachedOrMeasureLayout(
                    for: blockIndex,
                    text: fullText,
                    in: textRect,
                    color: fgColor,
                    pixelFontSize: block.fontSize,
                    scale: scale,
                    weight: prefersMediumWeight ? .medium : .regular,
                    isParagraphBlock: true
                )
                let drawRect = Self.alignedDrawRect(
                    in: textRect,
                    drawHeight: layout.drawHeight,
                    isParagraphBlock: true
                )
                let nsText = layout.attributed.string as NSString
                let totalLen = nsText.length
                guard totalLen > 0 else { continue }

                let containerWidth = max(1, drawRect.width)
                let engine: CachedTextKitEngine
                if let cachedEngine = cachedTextKitEngines[blockIndex], abs(cachedEngine.width - containerWidth) <= 0.5 {
                    engine = cachedEngine
                } else {
                    let textStorage = NSTextStorage(attributedString: layout.attributed)
                    let layoutManager = NSLayoutManager()
                    let textContainer = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
                    textContainer.lineFragmentPadding = 0
                    textContainer.lineBreakMode = .byWordWrapping
                    layoutManager.addTextContainer(textContainer)
                    textStorage.addLayoutManager(layoutManager)
                    layoutManager.ensureLayout(for: textContainer)
                    let created = CachedTextKitEngine(
                        width: containerWidth,
                        textStorage: textStorage,
                        layoutManager: layoutManager,
                        textContainer: textContainer
                    )
                    cachedTextKitEngines[blockIndex] = created
                    engine = created
                }
                let layoutManager = engine.layoutManager
                let textContainer = engine.textContainer

                let rangeStart: Int
                let rangeEnd: Int
                if firstPos == lastPos {
                    // 双击/全选锚点（左右两端水平跨越整块）直接全选整段。
                    let spansFullWidth = abs(firstPixel.x - block.pixelRect.origin.x) <= 2
                        && abs(lastPixel.x - (block.pixelRect.origin.x + block.pixelRect.size.width)) <= 2
                    if spansFullWidth {
                        rangeStart = 0
                        rangeEnd = totalLen
                    } else {
                        let a = Self.utf16Index(
                            for: firstPt,
                            in: drawRect,
                            layoutManager: layoutManager,
                            textContainer: textContainer,
                            totalLength: totalLen
                        )
                        let b = Self.utf16Index(
                            for: lastPt,
                            in: drawRect,
                            layoutManager: layoutManager,
                            textContainer: textContainer,
                            totalLength: totalLen
                        )
                        rangeStart = min(a, b)
                        rangeEnd = max(a, b)
                    }
                } else if pos == firstPos {
                    rangeStart = Self.utf16Index(
                        for: firstPt,
                        in: drawRect,
                        layoutManager: layoutManager,
                        textContainer: textContainer,
                        totalLength: totalLen
                    )
                    rangeEnd = totalLen
                } else if pos == lastPos {
                    rangeStart = 0
                    rangeEnd = Self.utf16Index(
                        for: lastPt,
                        in: drawRect,
                        layoutManager: layoutManager,
                        textContainer: textContainer,
                        totalLength: totalLen
                    )
                } else {
                    rangeStart = 0
                    rangeEnd = totalLen
                }

                guard rangeEnd > rangeStart else { continue }
                let charRange = NSRange(location: rangeStart, length: rangeEnd - rangeStart)
                let piece = nsText.substring(with: charRange)
                if !piece.isEmpty {
                    selectedPieces.append(piece)
                }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, lineGlyphRange, _ in
                    let interLoc = max(glyphRange.location, lineGlyphRange.location)
                    let interEnd = min(NSMaxRange(glyphRange), NSMaxRange(lineGlyphRange))
                    guard interEnd > interLoc else { return }
                    let subGlyphs = NSRange(location: interLoc, length: interEnd - interLoc)
                    var lineBox = layoutManager.boundingRect(forGlyphRange: subGlyphs, in: textContainer)
                    lineBox.origin.x += drawRect.minX
                    lineBox.origin.y += drawRect.minY
                    if lineBox.width > 0.5 && lineBox.height > 0.5 {
                        highlightRects.append(lineBox.insetBy(dx: -1.5, dy: -0.5))
                    }
                }
            } else {
                // 非多行整段块：按原有单行选区算法无缝衔接。
                let subStart: PixelPoint = (pos == firstPos) ? firstPixel : PixelPoint(x: block.pixelRect.origin.x, y: block.pixelRect.origin.y)
                let subEnd: PixelPoint = (pos == lastPos) ? lastPixel : PixelPoint(x: block.pixelRect.origin.x + block.pixelRect.size.width, y: block.pixelRect.origin.y + block.pixelRect.size.height)
                let piece = InPlaceOCRLayoutEngine.selectedText(
                    from: subStart,
                    to: subEnd,
                    in: [block],
                    preferTranslation: true
                )
                if !piece.isEmpty {
                    selectedPieces.append(piece)
                }
                let segs = InPlaceOCRLayoutEngine.selectionHighlightSegments(
                    from: subStart,
                    to: subEnd,
                    in: [block],
                    preferTranslation: true
                )
                for seg in segs {
                    highlightRects.append(partialRect(for: block, fromFraction: seg.startFraction, toFraction: seg.endFraction))
                }
            }
        }

        let resolved = (selectedPieces.joined(separator: "\n"), highlightRects)
        lastMultiLineSelectionCache = (cacheKey, resolved)
        return resolved
    }

    private func nearestBlockIndex(for point: PixelPoint) -> Int? {
        if let exact = InPlaceOCRLayoutEngine.hitTest(pixelPoint: point, in: blocks) {
            return exact
        }
        var bestIndex: Int?
        var bestDist = Double.infinity
        for (idx, block) in blocks.enumerated() {
            let r = block.pixelRect
            let dx = point.x < r.origin.x ? r.origin.x - point.x : (point.x > r.origin.x + r.size.width ? point.x - (r.origin.x + r.size.width) : 0)
            let dy = point.y < r.origin.y ? r.origin.y - point.y : (point.y > r.origin.y + r.size.height ? point.y - (r.origin.y + r.size.height) : 0)
            let d = dx * dx + dy * dy
            if d < bestDist {
                bestDist = d
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func utf16Index(
        for viewPoint: CGPoint,
        in drawRect: CGRect,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        totalLength: Int
    ) -> Int {
        guard totalLength > 0 else { return 0 }
        if viewPoint.y < drawRect.minY { return 0 }
        if viewPoint.y > drawRect.maxY { return totalLength }

        let localPt = CGPoint(
            x: min(max(0, viewPoint.x - drawRect.minX), max(0, drawRect.width)),
            y: min(max(0, viewPoint.y - drawRect.minY), max(0, drawRect.height))
        )
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: localPt,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return totalLength }

        // 若光标点在当前视觉行最后一个字形右侧空白处，对齐到该行末尾。
        var lineGlyphRange = NSRange(location: 0, length: 0)
        _ = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: &lineGlyphRange)
        let usedRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        if localPt.x >= usedRect.maxX - 1 {
            let lineCharRange = layoutManager.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
            return min(totalLength, NSMaxRange(lineCharRange))
        }

        var charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        if fraction >= 0.5 && charIndex < totalLength {
            charIndex += 1
        }
        return min(max(0, charIndex), totalLength)
    }

    private func viewPoint(for pixel: PixelPoint) -> CGPoint {
        let imgRect = imageRect
        guard pixelSize.width > 0, pixelSize.height > 0 else { return .zero }
        return CGPoint(
            x: imgRect.minX + CGFloat(pixel.x / pixelSize.width) * imgRect.width,
            y: imgRect.minY + CGFloat(pixel.y / pixelSize.height) * imgRect.height
        )
    }

    private func partialRect(
        for block: InPlaceTextOverlayBlock,
        fromFraction: Double,
        toFraction: Double
    ) -> CGRect {
        let rect = viewRect(for: block.pixelRect)
        let clampedStart = min(max(fromFraction, 0), 1)
        let clampedEnd = min(max(toFraction, 0), 1)
        guard clampedEnd > clampedStart else { return .zero }

        switch block.orientation {
        case .horizontal:
            // 按真实字形宽占比映射字符起止边界，避免非等宽英文字母（i/l vs W/m）被选区切裂。
            let text = block.displayText(preferTranslation: mode == .translation)
            let visual = Self.visualHorizontalSpan(
                for: text,
                fromCharacterFraction: clampedStart,
                toCharacterFraction: clampedEnd
            )
            return CGRect(
                x: rect.minX + rect.width * visual.start,
                y: rect.minY,
                width: rect.width * max(0, visual.end - visual.start),
                height: rect.height
            )
        case .vertical:
            return CGRect(
                x: rect.minX,
                y: rect.minY + rect.height * CGFloat(clampedStart),
                width: rect.width,
                height: rect.height * CGFloat(max(0, clampedEnd - clampedStart))
            )
        }
    }

    /// 用系统字体字形宽度将逻辑字符边界映射为水平视觉比例，让英文窄/宽字符的高亮边界紧贴字缝。
    private static func visualHorizontalSpan(
        for text: String,
        fromCharacterFraction startFrac: Double,
        toCharacterFraction endFrac: Double
    ) -> (start: CGFloat, end: CGFloat) {
        let count = text.count
        guard count > 1 else { return (CGFloat(startFrac), CGFloat(endFrac)) }
        let startIndex = min(max(0, Int((startFrac * Double(count)).rounded())), count)
        let endIndex = min(max(startIndex, Int((endFrac * Double(count)).rounded())), count)
        guard endIndex > startIndex else { return (0, 0) }
        if startIndex == 0 && endIndex == count { return (0, 1) }

        let font = NSFont.systemFont(ofSize: 14, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let fullWidth = (text as NSString).size(withAttributes: attrs).width
        guard fullWidth > 0.5 else { return (CGFloat(startFrac), CGFloat(endFrac)) }

        let prefixStr = String(text.prefix(startIndex))
        let uptoEndStr = String(text.prefix(endIndex))
        let startX = prefixStr.isEmpty ? 0 : (prefixStr as NSString).size(withAttributes: attrs).width
        let endX = uptoEndStr.isEmpty ? 0 : (uptoEndStr as NSString).size(withAttributes: attrs).width
        return (
            min(max(startX / fullWidth, 0), 1),
            min(max(endX / fullWidth, 0), 1)
        )
    }

    private func drawCompareBadge(in containerRect: CGRect, in ctx: CGContext) {
        guard containerRect.width > 100, containerRect.height > 48 else { return }
        let text = "原图透视中"
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ])
        let size = attributed.size()
        let capsuleWidth = ceil(size.width) + 20
        let capsuleHeight: CGFloat = 24
        let capsule = CGRect(
            x: containerRect.maxX - capsuleWidth - 12,
            y: containerRect.minY + 12,
            width: capsuleWidth,
            height: capsuleHeight
        )
        AnShotTheme.fillRoundedRect(
            capsule,
            radius: capsuleHeight / 2,
            color: NSColor.black.withAlphaComponent(0.66),
            in: ctx
        )
        AnShotTheme.strokeRoundedRect(
            capsule,
            radius: capsuleHeight / 2,
            color: NSColor.white.withAlphaComponent(0.18),
            lineWidth: 0.75,
            in: ctx
        )
        attributed.draw(
            with: CGRect(
                x: capsule.minX,
                y: capsule.midY - size.height / 2,
                width: capsule.width,
                height: size.height
            ),
            options: [.usesLineFragmentOrigin]
        )
    }

    // MARK: 文本与颜色工具

    private static func attributedText(
        _ text: String,
        fontSize: CGFloat,
        color: NSColor,
        weight: NSFont.Weight = .regular,
        lineSpacing: CGFloat = 0
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        paragraph.lineSpacing = lineSpacing
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    private static func nsColor(_ color: RGBAColor) -> NSColor {
        NSColor(
            srgbRed: min(max(color.r, 0), 1),
            green: min(max(color.g, 0), 1),
            blue: min(max(color.b, 0), 1),
            alpha: min(max(color.a, 0), 1)
        )
    }
}

// MARK: - 原位浮窗控制器

/// 原位 OCR / 翻译浮窗。
///
/// 生命周期由 `OverlayController` 持有：识别出现时懒建，用户关闭后
/// 解绑回调并销毁；本类型自身不缓存任何跨会话图像。
@MainActor
final class InPlaceOCROverlayWindow: NSObject, NSWindowDelegate {

    /// 原位浮窗的展示模式。
    enum Mode: Int {
        /// 原图 + 淡淡定位框，支持划词复制。
        case original = 0
        /// 译文覆盖原文字位置，支持透视原图与悬停对照。
        case translation = 1
    }

    // MARK: - 回调

    /// 用户关闭浮窗（Esc / ⌘W / 右上角）。控制器据此销毁本窗口。
    var onClose: (() -> Void)?
    /// 复制请求（选中片段优先，否则全文）。
    var onCopyText: ((String) -> Void)?
    /// 请求翻译：`(源语言覆盖 nil=自动, 目标语言 BCP-47)`。
    var onRequestTranslation: ((String?, String) -> Void)?
    /// 顶栏切换目标语种且处于翻译态时触发（由控制器持久化并重新翻译）。
    var onTargetLanguageChanged: ((String) -> Void)?
    /// 顶栏在原文态（未翻译）仅修改目标语种偏好时触发（只持久化，不强发翻译请求）。
    var onTargetLanguagePreferenceChanged: ((String) -> Void)?
    /// 点击「文本卡片」：无缝切换到经典 `OCRResultPanel`。
    var onSwitchToTextCard: (() -> Void)?
    /// 识别中或翻译中点击「取消」：`(isTranslating)` 告知上层中止识别或仅取消翻译。
    var onCancelRequest: ((Bool) -> Void)?
    /// 空结果提示条点击「OCR 设置」直达偏好设置。
    var onOpenOCRSettings: (() -> Void)?

    // MARK: - 静态常量

    /// 目标语种选项（与 OCR 卡片共用 7 语种定义）。
    static let targetLanguages: [(id: String, name: String)] = TranslationLanguage.commonTargetLanguages

    /// 浮窗最小尺寸（顶栏与纤细底栏在 520pt 内舒适排布）。
    static let minimumSize = CGSize(width: 520, height: 340)

    /// 工具条、底栏与内边距占用的固定高度。
    private static let chromeHeight: CGFloat = 86

    private static let defaultSize = CGSize(width: 720, height: 520)

    // MARK: - 窗口与视图

    private let panel: InPlaceOCRPanel
    private let canvas = InPlaceOCRCanvasView()
    private let contentSurface = AnShotGlassSurfaceView(
        cornerRadius: AnShotTheme.floatingRadius,
        isSecondaryPanel: true,
        drawsTopHighlight: false
    )

    // 顶栏控件
    private var modeControl: OCRSegmentedControl!
    private var textCardButton: OCRPillButton!
    private var languagePopUp: NSPopUpButton!
    private var languageContainer: OCRCompactPopUpContainer!
    private var compareButton: OCRCompareHoldButton!
    private var copyButton: OCRPillButton!
    private let topDivider = OCRVerticalDivider(height: 14)
    private var pinButton: OCRPillButton!
    private var closeButton: SettingsIconButton!

    // 纤细底栏控件
    private let statusIndicator = OCRStatusIndicatorView()
    private let shortcutHintLabel = NSTextField(labelWithString: "")
    private var zoomOutButton: OCRPillButton!
    private var zoomResetButton: OCRPillButton!
    private var zoomInButton: OCRPillButton!

    // 加载 / 翻译中悬浮毛玻璃胶囊（带可点击「取消」）
    private let loadingOverlay = AnShotGlassSurfaceView(cornerRadius: 10, isSecondaryPanel: true)
    private let loadingSpinner = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "")
    private var loadingCancelButton: OCRPillButton!

    // 空结果引导胶囊
    private let emptyBanner = AnShotGlassSurfaceView(cornerRadius: 9, isSecondaryPanel: true)
    private let emptyBannerLabel = NSTextField(labelWithString: "未识别到文字，可调整识别语言或重新框选")
    private var emptySettingsButton: OCRPillButton!

    // MARK: - 状态

    private var sourceImage: CGImage?
    private var ocrResult: OCRResult?
    /// 按几何与语法特征聚类得到的自然段（用于整段连贯翻译与原位整段块渲染）。
    private var paragraphGroups: [OCRParagraphGroup] = []
    private var translationResult: TranslationResult?
    /// 用户通过右键菜单手动指定的源语言覆盖（`nil` 表示自动检测，重新截图时重置）。
    private(set) var selectedSourceLanguageOverride: String?

    private var isLoading = false
    private var isTranslating = false
    private var loadingMessage = ""
    private var statusText = ""
    private var statusTone: OCRStatusIndicatorView.Tone = .neutral
    private(set) var mode: Mode = .original
    private(set) var isAlwaysOnTop = true

    // MARK: - 初始化

    override init() {
        panel = InPlaceOCRPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: true
        )
        super.init()

        panel.title = "原位识别"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.minimumSize
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.appearance = nil
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.delegate = self

        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(buttonType)?.isHidden = true
        }

        panel.onCloseShortcut = { [weak self] in self?.hide() }
        panel.onCopyShortcut = { [weak self] in self?.copyCurrentText() }
        panel.onSelectAllShortcut = { [weak self] in self?.canvas.selectAllBlocks() }
        panel.onToggleModeShortcut = { [weak self] in self?.toggleModeShortcut() }
        panel.onZoomInShortcut = { [weak self] in self?.canvas.zoomIn() }
        panel.onZoomOutShortcut = { [weak self] in self?.canvas.zoomOut() }
        panel.onZoomResetShortcut = { [weak self] in self?.canvas.resetZoom() }
        panel.onSpaceCompareChanged = { [weak self] holding in
            self?.handleSpaceCompareChanged(holding)
        }

        buildInterface()
        refreshToolbar()
        updateOverlays()
    }

    // MARK: - 界面构建

    private func buildInterface() {
        contentSurface.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = contentSurface

        // ── 1. 顶栏 ───────────────────────────────────────────
        modeControl = OCRSegmentedControl(segments: [
            .init(title: "原文", symbolName: "doc.plaintext"),
            .init(title: "译文", symbolName: "character.book.closed"),
        ])
        modeControl.toolTip = "原文：在图上拖拽划词或双击选行；译文：原位覆盖并悬停对照（⌘T 切换）"
        modeControl.onSelectionChanged = { [weak self] index in
            guard let self else { return }
            if index == 0 {
                self.handleOriginalMode()
            } else {
                self.handleTranslationMode()
            }
        }

        textCardButton = OCRPillButton(
            title: "文本卡片",
            symbolName: "rectangle.grid.1x2",
            style: .subtle,
            size: .toolbar,
            target: self,
            action: #selector(handleShowTextCard)
        )
        textCardButton.toolTip = "切换到可编辑的文本卡片窗"

        languagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        languagePopUp.addItems(withTitles: Self.targetLanguages.map(\.name))
        languagePopUp.target = self
        languagePopUp.action = #selector(handleTargetLanguageChanged)
        languagePopUp.toolTip = "翻译目标语言"
        languageContainer = OCRCompactPopUpContainer(
            popUp: languagePopUp,
            leadingSymbol: "globe",
            minWidth: 80,
            height: 26
        )

        compareButton = OCRCompareHoldButton()
        compareButton.setAccessibilityLabel("对比原图")
        compareButton.onComparingChanged = { [weak self] comparing in
            guard let self else { return }
            self.canvas.isComparingOriginal = comparing
            self.refreshToolbar()
        }

        copyButton = OCRPillButton(
            title: "复制",
            symbolName: "doc.on.doc",
            style: .primary,
            size: .toolbar,
            target: self,
            action: #selector(handleCopy)
        )
        copyButton.toolTip = "复制选中片段；未划词时复制全文（⌘C / ↩）"
        copyButton.setAccessibilityLabel("复制")

        pinButton = OCRPillButton(
            title: "",
            symbolName: "pin.fill",
            style: .ghost,
            size: .toolbar,
            target: self,
            action: #selector(handleTogglePin)
        )
        pinButton.toolTip = "置顶（点击取消置顶）"
        pinButton.setAccessibilityLabel("置顶")

        closeButton = SettingsIconButton(
            symbolName: "xmark",
            toolTip: "关闭（Esc / ⌘W）",
            target: self,
            action: #selector(handleClose)
        )

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toolbar = NSStackView(views: [
            modeControl,
            textCardButton,
            topSpacer,
            languageContainer,
            compareButton,
            copyButton,
            topDivider,
            pinButton,
            closeButton,
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        // ── 2. 画布 ───────────────────────────────────────────
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.onSelectionChanged = { [weak self] in
            self?.refreshToolbar()
        }
        canvas.onZoomChanged = { [weak self] factor in
            self?.refreshZoomControls(factor)
        }
        canvas.menuProvider = { [weak self] in
            self?.buildCanvasContextMenu() ?? NSMenu()
        }

        // ── 3. 加载 / 翻译中毛玻璃胶囊（带「取消」） ───────────
        loadingOverlay.translatesAutoresizingMaskIntoConstraints = false
        loadingOverlay.isHidden = true

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isIndeterminate = true
        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false

        loadingLabel.font = .systemFont(ofSize: 12, weight: .medium)
        loadingLabel.textColor = .labelColor
        loadingLabel.lineBreakMode = .byTruncatingTail

        loadingCancelButton = OCRPillButton(
            title: "取消",
            symbolName: "xmark",
            style: .subtle,
            size: .compact,
            target: self,
            action: #selector(handleCancelRequest)
        )
        loadingCancelButton.toolTip = "取消当前识别或翻译"

        let loadingStack = NSStackView(views: [loadingSpinner, loadingLabel, loadingCancelButton])
        loadingStack.orientation = .horizontal
        loadingStack.alignment = .centerY
        loadingStack.spacing = 8
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        loadingOverlay.addSubview(loadingStack)

        // ── 4. 空结果轻引导胶囊 ────────────────────────────────
        emptyBanner.translatesAutoresizingMaskIntoConstraints = false
        emptyBanner.isHidden = true

        let emptyIcon = NSImageView()
        let emptyIconCfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [AnShotTheme.warning]))
        emptyIcon.image = NSImage(systemSymbolName: "text.magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(emptyIconCfg)
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false

        emptyBannerLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        emptyBannerLabel.textColor = .labelColor
        emptyBannerLabel.lineBreakMode = .byTruncatingTail

        emptySettingsButton = OCRPillButton(
            title: "识别设置",
            symbolName: "gearshape",
            style: .accent,
            size: .compact,
            target: self,
            action: #selector(handleOpenOCRSettings)
        )

        let emptyStack = NSStackView(views: [emptyIcon, emptyBannerLabel, emptySettingsButton])
        emptyStack.orientation = .horizontal
        emptyStack.alignment = .centerY
        emptyStack.spacing = 8
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyBanner.addSubview(emptyStack)

        // ── 5. 纤细底栏（状态 + 快捷提示 + 缩放控件） ──────────
        shortcutHintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        shortcutHintLabel.textColor = .tertiaryLabelColor
        shortcutHintLabel.lineBreakMode = .byTruncatingTail
        shortcutHintLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        shortcutHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        zoomOutButton = OCRPillButton(
            title: "",
            symbolName: "minus",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleZoomOut)
        )
        zoomOutButton.toolTip = "缩小（⌘-）"
        zoomOutButton.setAccessibilityLabel("缩小")

        zoomResetButton = OCRPillButton(
            title: "100%",
            symbolName: nil,
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleZoomReset)
        )
        zoomResetButton.toolTip = "重置适应窗口（⌘0）"

        zoomInButton = OCRPillButton(
            title: "",
            symbolName: "plus",
            style: .ghost,
            size: .compact,
            target: self,
            action: #selector(handleZoomIn)
        )
        zoomInButton.toolTip = "放大（⌘+）"
        zoomInButton.setAccessibilityLabel("放大")

        let zoomStack = NSStackView(views: [zoomOutButton, zoomResetButton, zoomInButton])
        zoomStack.orientation = .horizontal
        zoomStack.alignment = .centerY
        zoomStack.spacing = 2
        zoomStack.setContentHuggingPriority(.required, for: .horizontal)

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footerBar = NSStackView(views: [
            statusIndicator,
            footerSpacer,
            shortcutHintLabel,
            OCRVerticalDivider(height: 12),
            zoomStack,
        ])
        footerBar.orientation = .horizontal
        footerBar.alignment = .centerY
        footerBar.spacing = 8
        footerBar.translatesAutoresizingMaskIntoConstraints = false

        contentSurface.addSubview(toolbar)
        contentSurface.addSubview(canvas)
        contentSurface.addSubview(loadingOverlay)
        contentSurface.addSubview(emptyBanner)
        contentSurface.addSubview(footerBar)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: contentSurface.topAnchor, constant: 10),
            toolbar.leadingAnchor.constraint(equalTo: contentSurface.leadingAnchor, constant: 14),
            toolbar.trailingAnchor.constraint(equalTo: contentSurface.trailingAnchor, constant: -14),
            toolbar.heightAnchor.constraint(equalToConstant: 32),

            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            canvas.leadingAnchor.constraint(equalTo: contentSurface.leadingAnchor, constant: 12),
            canvas.trailingAnchor.constraint(equalTo: contentSurface.trailingAnchor, constant: -12),
            canvas.bottomAnchor.constraint(equalTo: footerBar.topAnchor, constant: -6),

            footerBar.leadingAnchor.constraint(equalTo: contentSurface.leadingAnchor, constant: 14),
            footerBar.trailingAnchor.constraint(equalTo: contentSurface.trailingAnchor, constant: -14),
            footerBar.bottomAnchor.constraint(equalTo: contentSurface.bottomAnchor, constant: -8),
            footerBar.heightAnchor.constraint(equalToConstant: 24),

            loadingOverlay.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            loadingOverlay.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),

            loadingStack.topAnchor.constraint(equalTo: loadingOverlay.topAnchor, constant: 8),
            loadingStack.bottomAnchor.constraint(equalTo: loadingOverlay.bottomAnchor, constant: -8),
            loadingStack.leadingAnchor.constraint(equalTo: loadingOverlay.leadingAnchor, constant: 14),
            loadingStack.trailingAnchor.constraint(equalTo: loadingOverlay.trailingAnchor, constant: -12),

            emptyBanner.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            emptyBanner.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14),

            emptyStack.topAnchor.constraint(equalTo: emptyBanner.topAnchor, constant: 7),
            emptyStack.bottomAnchor.constraint(equalTo: emptyBanner.bottomAnchor, constant: -7),
            emptyStack.leadingAnchor.constraint(equalTo: emptyBanner.leadingAnchor, constant: 12),
            emptyStack.trailingAnchor.constraint(equalTo: emptyBanner.trailingAnchor, constant: -10),
        ])

        refreshZoomControls(1.0)
    }

    // MARK: - 只读状态（对外及单测契约）

    var isVisible: Bool { panel.isVisible }

    /// 窗口当前屏幕 frame（切换至文本卡片时用于原地衔接）。
    var currentFrameForTransfer: CGRect? {
        panel.isVisible ? panel.frame : nil
    }

    /// 当前 OCR 结果（切到文本卡片时由控制器取走）。
    var currentOCRResultForTransfer: OCRResult? { ocrResult }

    /// 当前译文（切到文本卡片时随结果一起带走，避免用户再等一次翻译）。
    var currentTranslationResultForTransfer: TranslationResult? { translationResult }

    /// 供控制器翻译任务使用的自然段行数组（软换行自然段合段送翻，彻底消除跨行断句错译）。
    func linesForTranslation() -> [OCRTextLine] {
        if !paragraphGroups.isEmpty {
            return paragraphGroups.map(\.asOCRTextLine)
        }
        return ocrResult?.lines ?? []
    }

    /// 当前目标语种。
    var selectedTargetLanguage: String {
        let index = languagePopUp.indexOfSelectedItem
        guard index >= 0, index < Self.targetLanguages.count else {
            return Self.targetLanguages[0].id
        }
        return Self.targetLanguages[index].id
    }

    /// 同步外部持久化的目标语种（不触发翻译）。
    func applyTargetLanguage(_ identifier: String) {
        guard let index = Self.targetLanguages.firstIndex(where: {
            $0.id.caseInsensitiveCompare(identifier) == .orderedSame
                || TranslationLanguage.isSameLanguage($0.id, identifier)
        }) else { return }
        languagePopUp.selectItem(at: index)
    }

    /// 切换置顶状态。
    func setAlwaysOnTop(_ alwaysOnTop: Bool) {
        isAlwaysOnTop = alwaysOnTop
        panel.level = alwaysOnTop ? .floating : .normal
        refreshToolbar()
    }

    // MARK: - 展示入口

    /// 识别中：立即展示原图与加载态（支持随时点击「取消」）。
    func showLoading(
        sourceImage: CGImage,
        near anchorScreenRect: CGRect,
        message: String = "正在识别文字…"
    ) {
        self.sourceImage = sourceImage
        ocrResult = nil
        paragraphGroups = []
        translationResult = nil
        selectedSourceLanguageOverride = nil
        isLoading = true
        isTranslating = false
        loadingMessage = message
        setStatus(message, tone: .accent)
        mode = .original
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        canvas.mode = .original
        canvas.update(
            image: sourceImage,
            blocks: [],
            pixelSize: Self.pixelSize(of: sourceImage)
        )
        refreshToolbar()
        updateOverlays()
        present(near: anchorScreenRect)
    }

    /// 识别完成：渲染精简定位框与原图。
    func show(result: OCRResult, sourceImage: CGImage?, near anchorScreenRect: CGRect) {
        self.sourceImage = sourceImage
        self.ocrResult = result
        self.paragraphGroups = OCRParagraphGrouper.group(lines: result.lines)
        translationResult = nil
        selectedSourceLanguageOverride = nil
        isLoading = false
        isTranslating = false
        mode = .original
        let summary = Self.summary(for: result)
        setStatus(summary, tone: result.lines.isEmpty ? .warning : .neutral)
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        canvas.mode = .original
        rebuildBlocks()
        refreshToolbar()
        updateOverlays()
        present(near: anchorScreenRect)
    }

    /// 翻译完成：原位刷新译文块并切到译文模式。
    func showTranslation(_ result: TranslationResult, diagnosticMessage: String? = nil) {
        translationResult = result
        isLoading = false
        isTranslating = false

        let detail = diagnosticMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEntirelyUntranslated {
            mode = .original
            let msg = (detail?.isEmpty == false) ? "翻译失败：\(detail!)" : "翻译不可用，已保留原文"
            setStatus(msg, tone: .warning)
        } else {
            mode = .translation
            let totalSourceLines = ocrResult?.lines.count ?? result.segments.count
            let isParagraphMerged = !paragraphGroups.isEmpty
                && result.segments.count == paragraphGroups.count
                && paragraphGroups.count < totalSourceLines
            if result.isPartiallyTranslated {
                if isParagraphMerged {
                    setStatus("已译 \(result.translatedCount)/\(result.segments.count) 段 · 部分保留原文", tone: .warning)
                } else {
                    setStatus("已译 \(result.translatedCount)/\(result.segments.count) 行 · 部分保留原文", tone: .warning)
                }
            } else {
                if isParagraphMerged {
                    setStatus("已译 \(result.translatedCount) 段（共 \(totalSourceLines) 行）", tone: .success)
                } else {
                    setStatus("已译 \(result.translatedCount) 行", tone: .success)
                }
            }
        }

        canvas.mode = mode
        rebuildBlocks()
        refreshToolbar()
        updateOverlays()
    }

    /// 翻译不可用：回到原文模式并给出可读警告原因，绝不留空白覆盖块。
    func showTranslationUnavailable(_ availability: TranslationAvailability) {
        translationResult = nil
        isTranslating = false
        isLoading = false
        mode = .original
        setStatus(availability.explanation, tone: .warning)
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        canvas.mode = .original
        rebuildBlocks()
        refreshToolbar()
        updateOverlays()
    }

    /// 翻译开关：展示转圈与「取消」并同步底栏状态。
    func setTranslating(_ translating: Bool) {
        isTranslating = translating
        if translating {
            isLoading = false
            setStatus("正在翻译…", tone: .accent)
            mode = .original
            canvas.mode = .original
            panel.releaseSpaceCompareIfNeeded()
            compareButton.resetComparingState(notify: false)
            canvas.isComparingOriginal = false
        } else if statusText == "正在翻译…", let result = ocrResult {
            setStatus(Self.summary(for: result), tone: result.lines.isEmpty ? .warning : .neutral)
        }
        refreshToolbar()
        updateOverlays()
    }

    // MARK: - 复制

    /// 当前应复制的文本：划词片段优先，否则全文（译文模式取译文）。
    var currentCopyText: String {
        let selected = canvas.selectedText
        if !selected.isEmpty { return selected }
        return fullDisplayText
    }

    /// 执行复制（⌘C / Enter / 顶栏按钮共用）。
    @discardableResult
    func copyCurrentText() -> String {
        let text = currentCopyText
        guard !text.isEmpty else {
            NSSound.beep()
            return ""
        }
        onCopyText?(text)
        copyButton.flashCopiedFeedback()
        return text
    }

    private var fullDisplayText: String {
        if mode == .translation,
           let translation = translationResult,
           !translation.isEntirelyUntranslated {
            return translation.segments.map(\.displayText).joined(separator: "\n")
        }
        return ocrResult?.plainText ?? ""
    }

    // MARK: - 展示定位

    /// 计算不越出屏幕安全区的浮窗落点（纯函数，便于单测断言；传入 `backingScale` 自动适配 Retina 逻辑尺寸）。
    static func preferredFrame(
        near anchorScreenRect: CGRect,
        imagePixelSize: PixelSize,
        visibleFrame: CGRect,
        backingScale: CGFloat = 1
    ) -> CGRect {
        let padding: CGFloat = 20
        let maxWidth = max(360, visibleFrame.width - padding * 2)
        let maxHeight = max(260, visibleFrame.height - padding * 2)

        let effectiveBackingScale = max(1, backingScale)
        let logicalWidth = imagePixelSize.width > 0 ? imagePixelSize.width / Double(effectiveBackingScale) : 680
        let logicalHeight = imagePixelSize.height > 0 ? imagePixelSize.height / Double(effectiveBackingScale) : 440

        let canvasMaxWidth = max(320, maxWidth - 24)
        let canvasMaxHeight = max(200, maxHeight - chromeHeight)
        let fitScale = min(canvasMaxWidth / logicalWidth, canvasMaxHeight / logicalHeight)
        // 小图允许适度放大（最多 1.6×）方便划词；大图只缩不放，绝不溢出屏幕。
        let scale = max(0.05, min(fitScale, 1.6))

        let canvasWidth = min(canvasMaxWidth, max(380, logicalWidth * scale))
        let canvasHeight = min(canvasMaxHeight, max(230, logicalHeight * scale))
        let width = min(maxWidth, max(minimumSize.width, canvasWidth + 24))
        let height = min(maxHeight, max(minimumSize.height, canvasHeight + chromeHeight))

        var originX = anchorScreenRect.midX - width / 2
        var originY = anchorScreenRect.midY - height / 2
        originX = min(
            max(originX, visibleFrame.minX + padding),
            max(visibleFrame.minX + padding, visibleFrame.maxX - width - padding)
        )
        originY = min(
            max(originY, visibleFrame.minY + padding),
            max(visibleFrame.minY + padding, visibleFrame.maxY - height - padding)
        )
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    private func present(near anchorScreenRect: CGRect) {
        guard !panel.isVisible else {
            panel.orderFrontRegardless()
            panel.makeKey()
            return
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchorScreenRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let backingScale = screen?.backingScaleFactor ?? 1
        let frame = Self.preferredFrame(
            near: anchorScreenRect,
            imagePixelSize: effectivePixelSize,
            visibleFrame: visible,
            backingScale: backingScale
        )
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.makeKey()
        AnShotMotion.animatePanelPresent(panel, offsetY: 6)
    }

    /// 供文本卡片切回原位浮窗时在原位居中衔接（避免窗口跳回旧锚点）。
    func presentCentered(on referenceFrame: CGRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(referenceFrame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let backingScale = screen?.backingScaleFactor ?? 1
        let frame = Self.preferredFrame(
            near: referenceFrame,
            imagePixelSize: effectivePixelSize,
            visibleFrame: visible,
            backingScale: backingScale
        )
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    // MARK: - 关闭与销毁

    func hide() {
        panel.releaseSpaceCompareIfNeeded()
        panel.orderOut(nil)
        onClose?()
    }

    func windowWillClose(_ notification: Notification) {
        hide()
    }

    func discard() {
        onClose = nil
        onCopyText = nil
        onRequestTranslation = nil
        onTargetLanguageChanged = nil
        onTargetLanguagePreferenceChanged = nil
        onSwitchToTextCard = nil
        onCancelRequest = nil
        onOpenOCRSettings = nil
        panel.onCloseShortcut = nil
        panel.onCopyShortcut = nil
        panel.onSelectAllShortcut = nil
        panel.onToggleModeShortcut = nil
        panel.onZoomInShortcut = nil
        panel.onZoomOutShortcut = nil
        panel.onZoomResetShortcut = nil
        panel.onSpaceCompareChanged = nil
        panel.delegate = nil

        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetFeedbackForDiscard()
        copyButton.resetFeedback()
        loadingSpinner.stopAnimation(nil)

        canvas.onSelectionChanged = nil
        canvas.onZoomChanged = nil
        canvas.menuProvider = nil
        canvas.releaseResources()
        sourceImage = nil
        ocrResult = nil
        paragraphGroups = []
        translationResult = nil
        selectedSourceLanguageOverride = nil
        loadingLabel.stringValue = ""

        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - 内部刷新

    private var effectivePixelSize: PixelSize {
        if let result = ocrResult,
           result.imagePixelSize.width > 0,
           result.imagePixelSize.height > 0 {
            return result.imagePixelSize
        }
        if let image = sourceImage {
            return Self.pixelSize(of: image)
        }
        return .zero
    }

    private static func pixelSize(of image: CGImage?) -> PixelSize {
        guard let image else { return .zero }
        return PixelSize(width: Double(image.width), height: Double(image.height))
    }

    private func setStatus(_ text: String, tone: OCRStatusIndicatorView.Tone) {
        statusText = text
        statusTone = tone
        statusIndicator.set(text: text, tone: tone)
    }

    private func rebuildBlocks() {
        guard let result = ocrResult else {
            canvas.update(image: sourceImage, blocks: [], pixelSize: effectivePixelSize)
            return
        }

        // 译文模式优先按自然段整块渲染（整段统一字号、无缝铺底、舒展自动换行）；
        // 原文模式始终按原始 OCR 逐行渲染，保持逐行双击与字符级划词精度。
        if mode == .translation, let translation = translationResult {
            let usesParagraphGroups = !paragraphGroups.isEmpty
                && translation.segments.count == paragraphGroups.count
                && (paragraphGroups.count != result.lines.count
                    || paragraphGroups.indices.allSatisfy { paragraphGroups[$0].mergedText == translation.segments[$0].sourceText })
            if usesParagraphGroups {
                let translations = paragraphGroups.indices.map { index in
                    translation.segments[index].translatedText
                }
                let blocks = InPlaceOCRLayoutEngine.buildParagraphBlocks(
                    from: paragraphGroups,
                    translations: translations,
                    image: sourceImage,
                    imagePixelSize: effectivePixelSize
                )
                canvas.update(image: sourceImage, blocks: blocks, pixelSize: effectivePixelSize)
                return
            }

            let lineTranslations: [String?] = result.lines.indices.map { index in
                index < translation.segments.count
                    ? translation.segments[index].translatedText
                    : nil
            }
            let blocks = InPlaceOCRLayoutEngine.buildBlocks(
                from: result.lines,
                translations: lineTranslations,
                image: sourceImage,
                imagePixelSize: effectivePixelSize
            )
            canvas.update(image: sourceImage, blocks: blocks, pixelSize: effectivePixelSize)
            return
        }

        // 原文模式直接透视原图，不绘制覆盖底色，传 image: nil 彻底跳过逐块背景环带像素采样。
        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: result.lines,
            translations: nil,
            image: nil,
            imagePixelSize: effectivePixelSize
        )
        canvas.update(image: sourceImage, blocks: blocks, pixelSize: effectivePixelSize)
    }

    private func refreshToolbar() {
        let hasLines = !(ocrResult?.lines.isEmpty ?? true)
        modeControl.setSelectedIndex(mode == .translation ? 1 : 0, animated: true)
        modeControl.setSegmentEnabled(true, at: 0)
        modeControl.setSegmentEnabled(!isLoading && !isTranslating && hasLines, at: 1)

        textCardButton.isEnabled = (ocrResult != nil)
        languageContainer.isHidden = (ocrResult == nil)
        languagePopUp.isEnabled = hasLines && !isLoading
        languageContainer.needsDisplay = true

        let selectedText = canvas.selectedText
        let hasSelection = !selectedText.isEmpty
        copyButton.isEnabled = !currentCopyText.isEmpty
        copyButton.title = hasSelection ? "复制选中" : "复制"
        copyButton.toolTip = hasSelection
            ? "复制已选中的 \(selectedText.count) 个字符（⌘C / ↩）"
            : (mode == .translation ? "复制全部译文（⌘C / ↩）" : "复制全部原文（⌘C / ↩）")

        // 原文模式下原图本就完整可见，隐藏「对比原图」避免灰哑占位破坏顶栏节奏。
        let showCompare = (mode == .translation)
        compareButton.isHidden = !showCompare
        compareButton.isEnabled = (showCompare && !isTranslating)
        compareButton.toolTip = "按住透视原图，点击保持对比（或长按空格键）"

        pinButton.isActiveState = isAlwaysOnTop
        pinButton.setSymbolName(isAlwaysOnTop ? "pin.fill" : "pin")
        pinButton.toolTip = isAlwaysOnTop ? "已置顶（点击取消置顶）" : "未置顶（点击置顶）"

        // 底栏状态与实时快捷提示
        if hasSelection {
            statusIndicator.set(text: "已选中 \(selectedText.count) 字", tone: .accent)
        } else {
            statusIndicator.set(text: statusText, tone: statusTone)
        }

        if mode == .translation {
            shortcutHintLabel.stringValue = "悬停对照 · 空格透视原图"
        } else if hasLines {
            shortcutHintLabel.stringValue = "拖拽划词 · 双击选行 · ⌘C 复制"
        } else {
            shortcutHintLabel.stringValue = "Esc 关闭"
        }
    }

    private func refreshZoomControls(_ factor: CGFloat) {
        let percent = Int((factor * 100).rounded())
        zoomResetButton.title = "\(percent)%"
        zoomOutButton.isEnabled = factor > InPlaceOCRCanvasView.minimumZoom + 0.01
        zoomInButton.isEnabled = factor < InPlaceOCRCanvasView.maximumZoom - 0.01
        zoomResetButton.isEnabled = factor > InPlaceOCRCanvasView.minimumZoom + 0.01
    }

    private func updateOverlays() {
        let activeLoading = isLoading || isTranslating
        loadingOverlay.isHidden = !activeLoading
        if activeLoading {
            loadingLabel.stringValue = isLoading ? loadingMessage : "正在翻译…"
            loadingCancelButton.isHidden = (onCancelRequest == nil)
            loadingSpinner.startAnimation(nil)
        } else {
            loadingSpinner.stopAnimation(nil)
        }

        let isEmptyResult = !activeLoading && ocrResult != nil && (ocrResult?.lines.isEmpty == true)
        emptyBanner.isHidden = !isEmptyResult
        emptySettingsButton.isHidden = (onOpenOCRSettings == nil)
    }

    private static func summary(for result: OCRResult) -> String {
        let lineCount = result.lines.count
        let barcodeCount = result.barcodes.count
        if lineCount == 0 && barcodeCount == 0 {
            return "未识别到文字或二维码"
        }
        var parts: [String] = []
        if lineCount > 0 { parts.append("\(lineCount) 行文字") }
        if barcodeCount > 0 { parts.append("\(barcodeCount) 个码") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 右键快捷菜单

    private func buildCanvasContextMenu() -> NSMenu {
        let menu = NSMenu()
        let hasSelection = canvas.hasSelection
        let copyTitle = hasSelection ? "复制选中文字" : (mode == .translation ? "复制全部译文" : "复制全部原文")
        let copyItem = NSMenuItem(title: copyTitle, action: #selector(handleCopy), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = !currentCopyText.isEmpty
        menu.addItem(copyItem)

        let selectAllItem = NSMenuItem(title: "全选全部文字", action: #selector(handleSelectAll), keyEquivalent: "a")
        selectAllItem.target = self
        selectAllItem.isEnabled = !(ocrResult?.lines.isEmpty ?? true)
        menu.addItem(selectAllItem)

        if hasSelection {
            let clearItem = NSMenuItem(title: "清除选区", action: #selector(handleClearSelection), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }

        menu.addItem(.separator())

        let toggleTitle = mode == .translation ? "切回原文划词" : "原位翻译此图"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(handleToggleModeFromMenu), keyEquivalent: "t")
        toggleItem.target = self
        toggleItem.isEnabled = !(ocrResult?.lines.isEmpty ?? true) && !isTranslating
        menu.addItem(toggleItem)

        if mode == .translation {
            let compareTitle = canvas.isComparingOriginal ? "恢复译文覆盖" : "对比原图"
            let compareItem = NSMenuItem(title: compareTitle, action: #selector(handleToggleCompareFromMenu), keyEquivalent: "")
            compareItem.target = self
            menu.addItem(compareItem)
        }

        // 右键「指定源语言重译」子菜单：保持顶栏清爽的同时为中英混排/小语种提供即时纠错入口。
        let sourceSubmenu = NSMenu()
        for (index, option) in TranslationLanguage.commonSourceLanguages.enumerated() {
            let item = NSMenuItem(
                title: option.name,
                action: #selector(handleSelectSourceLanguageFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = index
            let isCurrent: Bool
            if let override = selectedSourceLanguageOverride, let optId = option.id {
                isCurrent = TranslationLanguage.isSameLanguage(override, optId)
            } else {
                isCurrent = (selectedSourceLanguageOverride == nil && option.id == nil)
            }
            item.state = isCurrent ? .on : .off
            sourceSubmenu.addItem(item)
        }
        let sourceMenuItem = NSMenuItem(title: "指定源语言重译", action: nil, keyEquivalent: "")
        sourceMenuItem.submenu = sourceSubmenu
        sourceMenuItem.isEnabled = !(ocrResult?.lines.isEmpty ?? true) && !isTranslating
        menu.addItem(sourceMenuItem)

        let cardItem = NSMenuItem(title: "在文本卡片中编辑…", action: #selector(handleShowTextCard), keyEquivalent: "")
        cardItem.target = self
        cardItem.isEnabled = (ocrResult != nil)
        menu.addItem(cardItem)

        if canvas.zoomFactor > 1.01 {
            menu.addItem(.separator())
            let resetZoomItem = NSMenuItem(title: "重置缩放（适应窗口）", action: #selector(handleZoomReset), keyEquivalent: "0")
            resetZoomItem.target = self
            menu.addItem(resetZoomItem)
        }

        return menu
    }

    // MARK: - 动作

    func toggleModeShortcut() {
        if mode == .translation {
            handleOriginalMode()
        } else {
            handleTranslationMode()
        }
    }

    private func handleSpaceCompareChanged(_ holding: Bool) {
        guard mode == .translation, !isTranslating else { return }
        let next = holding || compareButton.isLatched
        guard canvas.isComparingOriginal != next else { return }
        canvas.isComparingOriginal = next
        refreshToolbar()
    }

    @objc private func handleOriginalMode() {
        guard ocrResult != nil else {
            refreshToolbar()
            return
        }
        mode = .original
        canvas.mode = .original
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        rebuildBlocks()
        refreshToolbar()
    }

    @objc private func handleTranslationMode() {
        guard let result = ocrResult, !result.lines.isEmpty else {
            NSSound.beep()
            refreshToolbar()
            return
        }
        if let translation = translationResult, !translation.isEntirelyUntranslated {
            mode = .translation
            canvas.mode = .translation
            rebuildBlocks()
            refreshToolbar()
            return
        }
        guard !isTranslating else {
            refreshToolbar()
            return
        }
        setStatus("正在翻译…", tone: .accent)
        mode = .original
        canvas.mode = .original
        refreshToolbar()
        onRequestTranslation?(selectedSourceLanguageOverride, selectedTargetLanguage)
    }

    @objc private func handleSelectSourceLanguageFromMenu(_ sender: NSMenuItem) {
        let options = TranslationLanguage.commonSourceLanguages
        guard sender.tag >= 0, sender.tag < options.count else { return }
        applySourceLanguageOverrideAndRetranslate(options[sender.tag].id)
    }

    /// 手动指定（或恢复自动检测）源语言并立即重译（右键菜单与单测共用）。
    func applySourceLanguageOverrideAndRetranslate(_ sourceLanguage: String?) {
        guard let result = ocrResult, !result.lines.isEmpty else {
            NSSound.beep()
            return
        }
        selectedSourceLanguageOverride = sourceLanguage
        translationResult = nil
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        mode = .original
        canvas.mode = .original
        rebuildBlocks()
        setStatus("正在翻译…", tone: .accent)
        refreshToolbar()
        onRequestTranslation?(selectedSourceLanguageOverride, selectedTargetLanguage)
    }

    @objc private func handleShowTextCard() {
        guard ocrResult != nil else {
            NSSound.beep()
            return
        }
        onSwitchToTextCard?()
    }

    @objc private func handleTargetLanguageChanged() {
        let target = selectedTargetLanguage
        let hadTranslationFlow = (mode == .translation) || (translationResult != nil) || isTranslating
        let hasLines = !(ocrResult?.lines.isEmpty ?? true)

        // 作废旧译文：绝不出现「下拉写着日语、画布还是中文」的错配。
        translationResult = nil
        panel.releaseSpaceCompareIfNeeded()
        compareButton.resetComparingState(notify: false)
        canvas.isComparingOriginal = false
        mode = .original
        canvas.mode = .original
        rebuildBlocks()

        if hadTranslationFlow && hasLines {
            setStatus("正在翻译…", tone: .accent)
            refreshToolbar()
            onTargetLanguageChanged?(target)
        } else {
            // 原文模式下尚未翻译时切换目标语言：仅持久化偏好并清晰提示，不贸然强发网络请求或卡死状态。
            let langName = Self.targetLanguages.first { $0.id == target }?.name ?? target
            setStatus("目标语言：\(langName)", tone: .neutral)
            refreshToolbar()
            onTargetLanguagePreferenceChanged?(target)
        }
    }

    @objc private func handleCopy() {
        copyCurrentText()
    }

    @objc private func handleSelectAll() {
        canvas.selectAllBlocks()
    }

    @objc private func handleClearSelection() {
        canvas.clearSelection()
    }

    @objc private func handleToggleModeFromMenu() {
        toggleModeShortcut()
    }

    @objc private func handleToggleCompareFromMenu() {
        guard mode == .translation else { return }
        let next = !canvas.isComparingOriginal
        compareButton.isLatched = next
        canvas.isComparingOriginal = next
        refreshToolbar()
    }

    @objc private func handleTogglePin() {
        setAlwaysOnTop(!isAlwaysOnTop)
    }

    @objc private func handleClose() {
        hide()
    }

    @objc private func handleCancelRequest() {
        onCancelRequest?(isTranslating)
    }

    @objc private func handleOpenOCRSettings() {
        onOpenOCRSettings?()
    }

    @objc private func handleZoomIn() {
        canvas.zoomIn()
    }

    @objc private func handleZoomOut() {
        canvas.zoomOut()
    }

    @objc private func handleZoomReset() {
        canvas.resetZoom()
    }

    // MARK: - 诊断与单测契约

    var windowForDiagnostics: NSWindow { panel }

    var debugModeForTesting: Mode { mode }
    var debugBlocksForTesting: [InPlaceTextOverlayBlock] { canvas.blocksForTesting }
    var debugSelectedTextForTesting: String { canvas.selectedText }
    var debugCurrentCopyTextForTesting: String { currentCopyText }
    var debugHasTranslationForTesting: Bool { translationResult != nil }
    var debugIsComparingOriginalForTesting: Bool { canvas.isComparingOriginal }
    var debugStatusTextForTesting: String { statusText }
    var debugIsAlwaysOnTopForTesting: Bool { isAlwaysOnTop }
    var debugModeSegmentIndexForTesting: Int { modeControl.selectedIndexForTesting }
    var debugCopyFeedbackActiveForTesting: Bool { copyButton.isShowingSuccessForTesting }
    var debugTranslationSegmentEnabledForTesting: Bool {
        modeControl.isSegmentEnabledForTesting(at: 1)
    }
    var debugZoomFactorForTesting: CGFloat { canvas.zoomFactor }

    func setSelectionForTesting(fromPixels start: PixelPoint, toPixels end: PixelPoint) {
        canvas.setSelection(startPixel: start, endPixel: end)
    }

    func clearSelectionForTesting() {
        canvas.clearSelection()
    }

    func setComparingOriginalForTesting(_ comparing: Bool) {
        canvas.isComparingOriginal = comparing
        compareButton.setLatchedForTesting(comparing)
        refreshToolbar()
    }
}
