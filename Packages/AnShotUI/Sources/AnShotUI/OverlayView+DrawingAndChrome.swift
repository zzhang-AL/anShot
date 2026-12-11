//
//  OverlayView+DrawingAndChrome.swift
//  AnShotUI
//
//  覆盖层视图：绘制、重绘路由、硬件层同步、识别胶囊、光标与录制目标选取。
//

import AppKit
import AnShotCapture
import AnShotCore
import CoreText

private let logger = AnShotLog.overlay

@MainActor
extension OverlayView {

    // MARK: - 绘制

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 窗口（及其背板比例）变化后重新对齐硬件层的 contentsScale / 滤波，
        // 并让交互画布整层重绘一次（主题色可能随窗口外观变化）。
        syncBackdropLayerConfiguration()
        canvasView.needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackdropLayerConfiguration()
        canvasView.needsDisplay = true
    }

    /// 视图尺寸变化时让两个子层严格等于 bounds。
    ///
    /// 自动布局的 autoresizing 已经处理尺寸跟随；这里再对齐一次，
    /// 是为了覆盖滚动编辑窗里手动修改画布尺寸/位置的非典型路径，
    /// 避免底图与交互层错位一两个像素。
    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = bounds.size != newSize
        super.setFrameSize(newSize)
        if backdropView.frame != bounds { backdropView.frame = bounds }
        if canvasView.frame != bounds { canvasView.frame = bounds }
        if sizeChanged {
            // 尺寸变了，上一帧的整画布内容不再可复用；局部脏区的安全前提失效。
            hasRenderedFullCanvas = false
            canvasView.needsDisplay = true
        }
    }

    // MARK: - 重绘路由

    /// 父视图不承载任何绘制内容：底图在底层硬件视图、交互内容在上层画布。
    ///
    /// 声明 `wantsUpdateLayer` 有两个作用：
    /// 1. AppKit 不会为 5K 全屏父视图分配后备存储（省下数十 MB 的整屏纹理）；
    /// 2. 屏上显示周期不会调用 `draw(_:)`，从根上避免「每次鼠标移动就整屏重画」。
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // 父层只是容器，不写入任何内容。
    }

    /// 把重绘请求转发给交互画布。
    ///
    /// 视图自身的状态变化全部通过 `needsDisplay = true` / `setNeedsDisplay(_:)`
    /// 表达；屏上真正需要重画的是画布，父视图只是状态持有者。
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue {
                canvasView.needsDisplay = true
            }
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        // 父子坐标系完全重合（同尺寸、同为左上原点），脏区可以直接下传。
        canvasView.setNeedsDisplay(invalidRect)
    }

    /// 屏上路径：交互内容的绘制入口（由 `OverlayCanvasView.draw` 调用）。
    ///
    /// 不画底图——底图由硬件层合成，这一层每帧只处理遮罩/选框/标注/HUD。
    func renderCanvasContent(in context: CGContext, dirtyRect: NSRect) {
        #if DEBUG
        canvasRenderCountForTesting += 1
        #endif
        if backdrop == nil {
            logger.error("OverlayView.canvas: backdrop is nil; display=\(self.displayID, privacy: .public) will show black")
        }

        if isRenderingCachedDisplay {
            // 缓存截图拿不到硬件层的 `contents`，必须在画布里补画完整合成。
            renderFullComposite(in: context)
        } else {
            renderInteractiveContent(in: context)
        }

        if dirtyRect.contains(bounds) {
            hasRenderedFullCanvas = true
        }
    }

    /// 只绘制交互层（不含底图）。
    func renderInteractiveContent(in context: CGContext) {
        // 录制准备切到「全屏 / 窗口 / 应用」时，隐藏旧截图选区的压暗挖空与蓝框手柄，
        // 防止旧截图框与全屏/窗口录制预览框同时出现误导用户以为仍在录旧区域。
        let hidesAllScreenshotChrome = isRecordSetupActive
            && recordSetupScopeKind != nil
            && recordSetupScopeKind != .region
        let hidesScreenshotSelectionChrome = isRecordSetupActive && recordSetupScopeKind != nil

        if !hidesAllScreenshotChrome {
            drawAnnotations(in: context)
            drawMask(in: context)
        }
        if !hidesScreenshotSelectionChrome {
            drawAnnotationSelection(in: context)
            drawSelection(in: context)
            drawDetectionBadge(in: context)
        } else if isRecordSetupActive && recordSetupScopeKind == .region {
            // 区域录屏准备态：与 RecordingRegionFrame 预览框共融绘制 8 边角极简缩放手柄，
            // 让用户一眼看出选区可直接拖拽 8 点缩放与内部平移微调。
            drawRecordSetupResizeHandles(in: context)
        }
        drawRecordingPickSpotlight(in: context)
        drawDraftOutline(in: context)
        drawWindowPickerHUD(in: context)
        OverlayShortcutHUD.draw(shortcutHUDState(), in: context)
    }

    /// 完整 CPU 合成（底图 + 交互层），只用于离屏/缓存截图/未挂载硬件层时。
    func renderFullComposite(in context: CGContext) {
        drawBackdrop(in: context)
        renderInteractiveContent(in: context)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCount += 1
        guard let graphicsContext = NSGraphicsContext.current else {
            logger.error("OverlayView.draw #\(self.drawCount, privacy: .public): no CGContext; aborting")
            return
        }
        let context = graphicsContext.cgContext
        // 正常路径不记日志（绘制会频繁发生）。
        // 但底图为 nil 时必须留痕：那意味着该屏显示为纯黑，是用户可感知的故障。
        if backdrop == nil {
            logger.error("OverlayView.draw #\(self.drawCount, privacy: .public): backdrop is nil; display=\(self.displayID, privacy: .public) will show black")
        }

        // 屏上且硬件底图已就位：底图由硬件层、交互内容由画布子视图承担，
        // `draw(_:)` 不再做任何整屏重绘。
        //
        // 离屏路径必须回退：
        // - `NSGraphicsContext.currentContextDrawingToScreen == false`（打印/PDF）；
        // - 目标是位图上下文（测试/诊断的 `cacheDisplay`、直接 `draw` 到离屏 CGContext）。
        //   **注意**：`isDrawingToScreen` 对位图上下文同样返回 true，
        //   不能只看它；位图上下文可用 `CGContext.data != nil` / 非零尺寸识别，
        //   而窗口屏上上下文的 data 为 nil、宽高为 0（实测）。
        // - `cacheDisplay`（硬件层内容不会被缓存截图捕获）；
        // - 硬件底图层尚未挂载（例如未加入窗口的视图）。
        //
        // `simulatesOnscreenRedrawForTesting` 显式强制屏上语义，
        // 让单元测试能在位图上下文里复现「屏上重绘跳过底图」这条路径。
        let isBitmapDestination = context.data != nil || context.width > 0
        #if DEBUG
        let simulatedOnscreen = simulatesOnscreenRedrawForTesting
        #else
        let simulatedOnscreen = false
        #endif
        let treatsAsScreen = (simulatedOnscreen
            || (graphicsContext.isDrawingToScreen && !isBitmapDestination))
            && !isRenderingCachedDisplay
            && isHardwareBackdropActive
        guard !treatsAsScreen else { return }

        renderFullComposite(in: context)
    }

    /// 缓存截图：强制走完整 CPU 合成，保证底图出现在诊断截图里。
    ///
    /// 不能依赖 `NSGraphicsContext.currentContextDrawingToScreen`：AppKit
    /// 为 `cacheDisplay` 建立的是 `NSBitmapGraphicsContext`，该值仍为 true。
    override func cacheDisplay(in rect: NSRect, to rep: NSBitmapImageRep) {
        isRenderingCachedDisplay = true
        defer { isRenderingCachedDisplay = false }
        super.cacheDisplay(in: rect, to: rep)
    }

    // MARK: - 硬件层同步

    /// 把窗口背板比例与插值质量同步给硬件底图层。
    func syncBackdropLayerConfiguration() {
        let scale = window?.backingScaleFactor ?? scaleFactor
        backdropView.backingScale = scale > 0 ? scale : 1
        backdropView.interpolationQuality = backdropInterpolationQuality
    }

    // MARK: - 轻量状态脏区

    /// 手柄悬停强调色的脏区：只覆盖新旧两个手柄及其外发光。
    ///
    /// 手柄绘制只依赖自身中心与命中半径（角弧臂长不超过命中半径），
    /// 悬停也只改变该手柄的描边/光晕配色，因此两个手柄的小方块
    /// 就是全部受影响像素；边框、遮罩、标注、尺寸胶囊都不变。
    func invalidateHandleEmphasis(from oldHandle: SelectionHandle?, to newHandle: SelectionHandle?) {
        // 首帧整画布尚未画过时，局部重绘会留下空白；回退整层。
        guard hasRenderedFullCanvas,
              let selection = effectiveSelection,
              isSelectionConfirmed, !isCreating else {
            needsDisplay = true
            return
        }

        let items = SelectionHandleLayout.items(
            for: selection,
            viewBounds: bounds,
            displayID: displayID,
            decoration: decoration,
            activeHandle: activeHandle
        )
        var union: CGRect?
        for handle in [oldHandle, newHandle].compactMap({ $0 }) {
            guard let item = items.first(where: { $0.handle == handle }) else { continue }
            // 命中半径已包住角弧臂长/中点胶囊；再加 16pt 覆盖阴影与外发光。
            let reach = item.hitRadius + 16
            let rect = CGRect(
                x: item.center.x - reach,
                y: item.center.y - reach,
                width: reach * 2,
                height: reach * 2
            )
            union = union.map { $0.union(rect) } ?? rect
        }

        guard let union else {
            // 手柄在当前布局里不存在（紧凑选区/状态切换）：安全起见整层重绘。
            needsDisplay = true
            return
        }
        setNeedsDisplay(union)
    }

    /// 尺寸胶囊悬停/拖动高亮的脏区：胶囊本体 + 阴影/描边余量。
    func invalidateSizeLabelEmphasis() {
        guard hasRenderedFullCanvas,
              isSelectionConfirmed, !isCreating,
              let labelRect = sizeLabelDragRect() else {
            needsDisplay = true
            return
        }
        setNeedsDisplay(labelRect.insetBy(dx: -14, dy: -14))
    }

    /// 构造左下角快捷微提示与 `?` 速查卡的当前输入快照（绘制与命中同源）。
    func shortcutHUDState() -> OverlayShortcutHUD.State {
        var avoidRects: [CGRect] = []
        if let selection = effectiveSelection {
            avoidRects.append(selection)
        }
        if !toolbar.isHidden, toolbar.frame.width > 0, toolbar.frame.height > 0 {
            avoidRects.append(toolbar.frame)
        }
        if let labelRect = sizeLabelDragRect() {
            avoidRects.append(labelRect)
        }
        // 常驻微胶囊在滚动编辑窗内没有意义（左下角是滚动内容，不是画布），直接隐藏；
        // 但 `?` 速查卡仍应是可用功能，因此两种抑制必须分开表达。
        let isPillSuppressed = isShortcutCheatSheetSuppressed
            || isInteracting
            || editorState?.hasDraft == true
            || enclosingScrollView != nil
        let isCheatSheetSuppressed = isShortcutCheatSheetSuppressed
            || isInteracting
            || editorState?.hasDraft == true
        return OverlayShortcutHUD.State(
            // 滚动编辑窗内以当前可见视口为绘制边界，避免速查卡画到滚出屏幕的区域。
            viewBounds: toolbarLayoutBounds,
            safeInsets: effectiveSafeAreaInsets,
            isSelectionConfirmed: isSelectionConfirmed,
            isHintEnabled: appSettings?.showOverlayShortcutHint ?? true,
            isCheatSheetVisible: isShortcutCheatSheetVisible,
            isPillSuppressed: isPillSuppressed,
            isCheatSheetSuppressed: isCheatSheetSuppressed,
            avoidRects: avoidRects,
            isEnglish: AnShotLocalization.isEnglish,
            isDarkAppearance: AnShotTheme.isDark(for: effectiveAppearance)
        )
    }

    /// 真正会抑制完整速查卡的模式：窗体选择、录制准备、录制目标选取、文本/编号输入。
    ///
    /// 与「仅隐藏常驻微胶囊」区分开：滚动编辑窗口只需要收起左下角胶囊，
    /// 用户按 `?` 查看快捷键仍然是有效需求，不应一并封死。
    var isShortcutCheatSheetSuppressed: Bool {
        isWindowPickerMode
            || isRecordSetupActive
            || recordingPick.isActive
            || editorState?.isEditingText == true
            || numberingEditorField != nil
    }

    /// 当前已确认选区外侧「像素尺寸胶囊」的几何矩形（仅非创建态返回，作为全局平移选区把手）。
    func sizeLabelDragRect() -> CGRect? {
        guard isSelectionConfirmed, !isCreating, let selection = effectiveSelection else { return nil }
        return SelectionChromeRenderer.sizeLabelRect(
            for: SelectionChromeRenderer.Chrome(
                selection: selection,
                viewBounds: bounds,
                displayID: displayID,
                scaleFactor: pixelsPerPoint,
                decoration: decoration,
                isConfirmed: true,
                isCreating: false,
                activeHandle: activeHandle,
                hoveredHandle: hoveredHandle,
                topSafeInset: effectiveSafeAreaInsets.top,
                isSizeLabelHovered: isHoveringSizeLabel,
                isSizeLabelActive: isDraggingSizeLabel,
                exportCornerRadius: exportCornerRadius,
                isCornerBadgeHovered: isHoveringCornerBadge,
                isCornerBadgeActive: isDraggingCornerBadge
            )
        )
    }

    /// 圆角调节徽章的当前矩形（仅已确认、非创建态存在）。
    ///
    /// 绘制（`drawSelection`）与命中（`mouseDown` / `scrollWheel`）都读这一份几何。
    func cornerBadgeRect() -> CGRect? {
        guard isSelectionConfirmed, !isCreating, let selection = effectiveSelection else { return nil }
        return SelectionChromeRenderer.cornerBadgeRect(
            for: SelectionChromeRenderer.Chrome(
                selection: selection,
                viewBounds: bounds,
                displayID: displayID,
                scaleFactor: pixelsPerPoint,
                decoration: decoration,
                isConfirmed: true,
                isCreating: false,
                activeHandle: activeHandle,
                hoveredHandle: hoveredHandle,
                topSafeInset: effectiveSafeAreaInsets.top,
                isSizeLabelHovered: isHoveringSizeLabel,
                isSizeLabelActive: isDraggingSizeLabel,
                exportCornerRadius: exportCornerRadius,
                isCornerBadgeHovered: isHoveringCornerBadge,
                isCornerBadgeActive: isDraggingCornerBadge
            )
        )
    }

    /// 圆角徽章的脏区：徽章本体 + 阴影/描边余量。
    func invalidateCornerBadgeEmphasis() {
        guard hasRenderedFullCanvas else {
            needsDisplay = true
            return
        }
        guard let rect = cornerBadgeRect() else {
            needsDisplay = true
            return
        }
        setNeedsDisplay(rect.insetBy(dx: -12, dy: -12))
    }

    /// 单击徽章：在常用档位 `0 → 8 → 12 → 16 → 24 → 0` 间循环。
    func cycleExportCornerRadius() {
        exportCornerRadius = SelectionCornerRadiusPreference.nextPreset(after: exportCornerRadius)
    }

    /// 滚轮微调徽章：按 2pt 步进在 `0...48` 内调整。
    func stepExportCornerRadius(by direction: Double) {
        exportCornerRadius = SelectionCornerRadiusPreference.stepped(
            exportCornerRadius,
            direction: direction
        )
    }

    /// 正在拖拽的标注草稿的辅助轮廓。
    ///
    /// 只有马赛克框选需要它：马赛克的效果是**像素化**，在低对比、大面积纯色
    /// 或不重复的纹理里，拖拽时画面几乎没有变化，用户根本判断不出
    /// 「这一块框到哪了」。其余形状（矩形/直线/箭头）本身就有可见的描边，
    /// 再加一层反而是噪声。
    ///
    /// 轮廓**只在草稿期间**画，也不进入合成位图：它是编辑期的辅助提示，
    /// 不该出现在导出的图里。所以这里直接画在视图坐标系上，
    /// 而不是塞进 `AnnotationRenderer` 的模型（那样会改变持久化格式，
    /// 也会把提示线一起导出）。
    func drawDraftOutline(in context: CGContext) {
        guard let editorState,
              let draft = editorState.draft,
              let viewRect = Self.draftOutlineRect(for: draft, scaleFactor: scaleFactor),
              viewRect.width >= 1, viewRect.height >= 1 else { return }

        // 虚线：与选区那条实线边框区分开，读得出「这是临时的待确认区域」。
        // 白色 + 自动对比层（`strokePath` 自带），在明暗两种底上都看得见。
        CaptureFrameStyle.strokePath(
            CGPath(rect: viewRect, transform: nil),
            color: RGBAColor(r: 1, g: 1, b: 1, a: 0.95),
            lineWidth: 1,
            dash: [4, 3],
            in: context
        )
    }

    /// 某个草稿标注需要画的辅助轮廓矩形（**视图逻辑点**）；不需要时为 nil。
    ///
    /// 抽成静态函数是为了让诊断能直接断言「哪种草稿该有轮廓、换算落在哪」，
    /// 而不必真开一个覆盖层窗口——那会要求屏幕录制权限，
    /// 而命令行启动的进程拿不到它（已有断言就是因此长期假失败）。
    static func draftOutlineRect(
        for annotation: Annotation,
        scaleFactor: CGFloat
    ) -> CGRect? {
        guard scaleFactor > 0 else { return nil }
        let rect: PixelRect
        switch annotation.kind {
        case let .mosaic(r, _, _, _), let .spotlight(r, _, _, _, _):
            rect = r
        default:
            return nil
        }
        // 模型坐标是底图像素，视图坐标是逻辑点。
        return CGRect(
            x: CGFloat(rect.origin.x) / scaleFactor,
            y: CGFloat(rect.origin.y) / scaleFactor,
            width: CGFloat(rect.size.width) / scaleFactor,
            height: CGFloat(rect.size.height) / scaleFactor
        )
    }

    /// 绘制标注。
    ///
    /// 必须夹在底图与遮罩之间：遮罩会把选区外压暗，
    /// 因此选区外的标注随之变暗，而选区内的保持原亮度。
    ///
    /// 实现上不以屏幕上下文直接画标注，而是先用 `AnnotationRenderer.render`
    /// 合成一幅**原生像素分辨率的选区位图**再画上去。原因：
    /// 马赛克要直接读写 `context.data` 才能拿到已知的 BGRA 存储，
    /// 而 AppKit 的屏幕上下文不提供这个前提。
    /// 这样显示与导出走的是同一个 `render`（`model.md` §7.2），
    /// 屏幕上看到的标注必然与导出图一致。
    func drawAnnotations(in context: CGContext) {
        guard let editorState, let backdrop, let selection = effectiveSelection,
              bounds.width > 0, bounds.height > 0 else {
            return
        }
        let editingID = editorState.textDraft?.annotationID
        let committed = editorState.annotations.filter { $0.id != editingID }
        let draft = editorState.draft
        guard !committed.isEmpty || draft != nil else {
            composedCache = nil
            return
        }

        let sx = backdropScaleX
        let sy = backdropScaleY
        guard sx > 0, sy > 0 else {
            return
        }

        let allAnnotations = committed + (draft.map { [$0] } ?? [])

        // ── 纯矢量集合：零位图分配 ────────────────────────────────
        //
        // 矩形/椭圆/直线/箭头/曲线箭头/画笔/文字/编号/测距都能直接画在
        // 屏幕上下文里（`drawDirectVectorAnnotation` 与 `render` 内部走
        // 同一套 `apply`，屏幕与导出像素一致）。
        // 只有含像素读回语义的标注（马赛克/聚光灯/放大镜/高亮）才需要
        // 把整张选区合成成位图——它们的输出取决于画布当前像素。
        //
        // 这样「选中一个纯矢量标注拖动/改色」不会每帧新分配一份
        // 整选区原生分辨率位图（4K 全屏约 33 MB，5K 约 66 MB）。
        let requiresPixelComposite = allAnnotations.contains {
            !AnnotationRenderer.supportsDirectVectorOverlay($0)
        }
        if !requiresPixelComposite {
            composedCache = nil
            drawVectorAnnotationsDirectly(
                allAnnotations,
                selection: selection,
                scaleX: sx,
                scaleY: sy,
                in: context
            )
            return
        }

        // ── 含像素读回标注：走位图合成 + 缓存 ─────────────────────
        //
        // 已提交标注（以及当前的像素级草稿）合成成一张选区原位图，
        // 输入（选区 + 标注集合）没变时直接复用；若当前草稿本身是纯矢量，
        // 它仍然直接叠加在屏幕上下文上，不进入这份位图。
        let directVectorDraft: Annotation? = {
            guard let draft, AnnotationRenderer.supportsDirectVectorOverlay(draft) else {
                return nil
            }
            return draft
        }()
        let bitmapAnnotations: [Annotation] = directVectorDraft != nil ? committed : allAnnotations

        if !bitmapAnnotations.isEmpty {
            let image: CGImage
            if let cache = composedCache,
               cache.selection == selection,
               cache.annotations == bitmapAnnotations {
                // 光标或纯矢量草稿拖拽期间，已提交标注的位图缓存直接命中复用。
                image = cache.image
            } else {
                // 先断开旧缓存再分配新画布：两者都是整张选区大小的位图，
                // 同时在场只会白白抬高峰值内存（释放发生在 render 分配之前）。
                composedCache = nil
                guard let pixelSelection = pixelSelection(from: selection),
                      let composed = AnnotationRenderer.render(
                          backdrop: backdrop,
                          selection: pixelSelection,
                          annotations: bitmapAnnotations
                      ) else {
                    return
                }

                composedCache = (selection, bitmapAnnotations, composed)
                image = composed
            }

            // 视图是左上原点，CGImage 绘制以左下原点为准，因此翻回来再画。
            // 目标矩形就是选区本身（不缩到 bounds，因为只画选区那一块）。
            context.saveGState()
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = backdropInterpolationQuality
            context.draw(
                image,
                in: CGRect(
                    x: selection.minX,
                    y: bounds.height - selection.maxY,
                    width: selection.width,
                    height: selection.height
                )
            )
            context.restoreGState()
        }

        if let directVectorDraft {
            drawVectorAnnotationsDirectly(
                [directVectorDraft],
                selection: selection,
                scaleX: sx,
                scaleY: sy,
                in: context
            )
        }
    }

    /// 把一组纯矢量标注按 z 序直接画在屏幕上下文里（不分配位图）。
    ///
    /// 视图是左上原点、标注几何是底图像素：只做纯缩放，不做 y 翻转。
    /// `clip(to: selection)` 与位图路径的裁剪范围一致——选区外的标注
    /// 本来就会随遮罩一起被压暗，不能被画到选区之外。
    func drawVectorAnnotationsDirectly(
        _ annotations: [Annotation],
        selection: CGRect,
        scaleX sx: CGFloat,
        scaleY sy: CGFloat,
        in context: CGContext
    ) {
        guard !annotations.isEmpty,
              let pixelSelection = pixelSelection(from: selection) else {
            return
        }
        let canvasWidth = Int(pixelSelection.size.width.rounded())
        let canvasHeight = Int(pixelSelection.size.height.rounded())
        guard canvasWidth > 0, canvasHeight > 0 else { return }

        context.saveGState()
        context.clip(to: selection)
        context.scaleBy(x: 1 / sx, y: 1 / sy)
        for annotation in annotations {
            AnnotationRenderer.drawDirectVectorAnnotation(
                annotation,
                in: context,
                canvasOrigin: pixelSelection.origin,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight
            )
        }
        context.restoreGState()
    }

    /// 选中标注的虚线高亮框。
    ///
    /// 只画在本视图上，**不进入合成**：导出的像素只来自 `AnnotationRenderer`
    /// 与底图，这条辅助线永远不会出现在成图里（与选区手柄同理）。
    /// 几何取 `hitBoundingRect` 而不是 `boundingRect`——后者的文字盒是零尺寸，
    /// 那样选中文字时看不到任何框。
    func drawAnnotationSelection(in context: CGContext) {
        guard let annotation = editorState?.selectedAnnotation else { return }
        guard backdrop != nil, bounds.width > 0, bounds.height > 0 else { return }
        let sx = backdropScaleX
        let sy = backdropScaleY
        guard sx > 0, sy > 0 else { return }

        let pixelRect = annotation.hitBoundingRect
        // 外扩几像素：虚线贴着内容边缘会被笔画本身挡住，
        // 看起来像「框只画了一半」；这是纯装饰量，不影响命中。
        let rect = CGRect(
            x: CGFloat(pixelRect.origin.x) / sx,
            y: CGFloat(pixelRect.origin.y) / sy,
            width: CGFloat(pixelRect.size.width) / sx,
            height: CGFloat(pixelRect.size.height) / sy
        ).insetBy(dx: -3, dy: -3)

        context.saveGState()
        // 先画一条深色实底，再叠亮色虚线：纯亮色虚线在浅色内容上会糊掉。
        context.setLineWidth(1)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        context.stroke(rect)
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineDash(phase: 0, lengths: [4, 3])
        context.stroke(rect)

        // 绘制指针二次编辑几何控制手柄。
        let handles = AnnotationEditorState.controlHandles(for: annotation)
        for item in handles {
            let viewPoint = CGPoint(x: item.point.x / sx, y: item.point.y / sy)
            let radius: CGFloat = 4
            let handleRect = CGRect(
                x: viewPoint.x - radius,
                y: viewPoint.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            let fillColor: NSColor
            switch item.handle {
            case .control:
                fillColor = .systemYellow
            case .cornerRadius:
                fillColor = .systemOrange
            default:
                fillColor = .white
            }
            context.setFillColor(fillColor.cgColor)
            context.fillEllipse(in: handleRect)
            context.setLineDash(phase: 0, lengths: [])
            context.setLineWidth(1.25)
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.strokeEllipse(in: handleRect)
        }
        context.restoreGState()
    }

    /// 命中选中标注的几何控制手柄（视图逻辑点坐标）。
    func annotationControlHandle(at point: CGPoint) -> AnnotationControlHandle? {
        guard let annotation = editorState?.selectedAnnotation, backdrop != nil,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let sx = backdropScaleX
        let sy = backdropScaleY
        guard sx > 0, sy > 0 else { return nil }
        let handles = AnnotationEditorState.controlHandles(for: annotation)
        var best: (handle: AnnotationControlHandle, dist: CGFloat)?
        for item in handles {
            let center = CGPoint(x: item.point.x / sx, y: item.point.y / sy)
            let dist = hypot(point.x - center.x, point.y - center.y)
            guard dist <= 8 else { continue }
            if let current = best, dist >= current.dist { continue }
            best = (item.handle, dist)
        }
        return best?.handle
    }

    /// 底图缩放预览时启用 `.high` 抗锯齿插值；1:1 像素映射时关闭插值保锐利。
    var backdropInterpolationQuality: CGInterpolationQuality {
        let displayScale = window?.backingScaleFactor ?? scaleFactor
        let diffX = abs(backdropScaleX - displayScale)
        let diffY = abs(backdropScaleY - displayScale)
        return (diffX > 0.01 || diffY > 0.01) ? .high : .none
    }

    func drawBackdrop(in context: CGContext) {
        // 先铺黑底：某块显示器抓取失败时不应露出桌面，
        // 否则遮罩会叠在透明区域上而不产生压暗效果。
        context.setFillColor(NSColor.black.cgColor)
        context.fill(bounds)

        guard let backdrop else { return }

        // 这是纯 CPU 回退路径：屏上渲染时底图由硬件 `CALayer.contents` 承担，
        // 根本不会走到这里。计数供测试证明交互重绘不再重画底图。
        #if DEBUG
        backdropCPUFallbackDrawCountForTesting += 1
        #endif

        context.saveGState()
        // 本视图是左上原点，而 CGImage 的绘制以左下原点为准。
        // 临时翻回左下原点绘制，否则底图上下颠倒。
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = backdropInterpolationQuality
        context.draw(backdrop, in: CGRect(origin: .zero, size: bounds.size))
        context.restoreGState()
    }

    func drawMask(in context: CGContext) {
        // 零闪屏护城河：
        // - 普通区域截图的未确认候选态（!isSelectionConfirmed && !isCreating && !isWindowPickerMode）
        //   保持屏幕 100% 原亮度静止，仅由 `SelectionChromeRenderer` 绘制清晰蓝框 + 柔和微光填充，
        //   彻底杜绝控件悬停慢移时全屏在 0% ↔ 45% 压暗之间剧烈明暗频闪；
        // - 独立窗体选择模式使用柔和 0.28 压暗突出目标窗；
        // - 拖拽框选（isCreating）与确认态（isSelectionConfirmed）正常压暗选区外 `dimAlpha`（0.45）。
        guard dimAlpha > 0, let selection = effectiveSelection else { return }
        let effectiveDimAlpha: CGFloat
        if isSelectionConfirmed || isCreating {
            effectiveDimAlpha = dimAlpha
        } else if isWindowPickerMode {
            effectiveDimAlpha = min(dimAlpha, 0.28)
        } else {
            return
        }

        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(effectiveDimAlpha).cgColor)

        // 用 even-odd 规则挖空选区：选区内保持原始亮度，
        // 挖空路径必须与边框**同形**（同一份圆角几何，只差一个 strokeInset）。
        // 显式导出圆角 > 0 时，挖空外缘直接使用该半径，与导出图的透明四角逐像素一致。
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addPath(SelectionChromeRenderer.selectionMaskPath(
            selection: selection,
            viewBounds: bounds,
            displayID: displayID,
            exportCornerRadius: exportCornerRadius,
            isConfirmed: isSelectionConfirmed
        ))
        context.addPath(path)
        context.fillPath(using: .evenOdd)
        context.restoreGState()
    }

    /// 顶部胶囊提示静态缓存 CoreText 字体（文字色随 `AnShotTheme.GlassPalette` 动态解析）。
    static let windowPickerHUDFont: CTFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium) as CTFont

    /// 录制目标选取态专属电影级聚光暗幕与目标身份浮标：
    /// 悬停命中窗口/应用时，对目标以外做柔和 34% 聚光压暗（目标内 100% 原始高亮清晰），
    /// 并在目标框上沿绘制同源液态玻璃身份徽章，彻底消除「只有细虚线看不清选中了谁」的困惑。
    func drawRecordingPickSpotlight(in context: CGContext) {
        guard recordingPick.isActive, let pickKind = recordingPick.kind else { return }

        guard let target = recordingPick.candidate else {
            context.saveGState()
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.16))
            context.fill(bounds)
            context.restoreGState()
            return
        }

        // 1. 聚光暗幕（even-odd 挖空目标区域，带 macOS 窗口连续曲率圆角）
        let spotRect = target.rect.intersection(bounds)
        let spotRadius = min(10.0, min(spotRect.width, spotRect.height) * 0.25)
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)
        if !spotRect.isNull, spotRect.width > 1, spotRect.height > 1 {
            maskPath.addPath(CaptureFrameStyle.continuousRoundedRect(spotRect, radius: spotRadius))
        }
        context.saveGState()
        context.addPath(maskPath)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.34))
        context.fillPath(using: .evenOdd)
        context.restoreGState()

        // 2. 在目标框顶部居中绘制同源液态玻璃身份徽章
        guard !spotRect.isNull, spotRect.width > 20, spotRect.height > 20 else { return }
        let badgeText: String
        switch pickKind {
        case .window:
            let app = target.applicationName ?? target.title ?? "窗口"
            let rawTitle = (target.title?.isEmpty == false && target.title != app) ? " — \(target.title!)" : ""
            let w = Int((target.rect.width * pixelsPerPoint).rounded())
            let h = Int((target.rect.height * pixelsPerPoint).rounded())
            let stackPrefix = recordingPickWindowCandidates.count > 1
                ? "\(recordingPickWindowIndex + 1)/\(recordingPickWindowCandidates.count) · "
                : ""
            badgeText = "\(stackPrefix)窗口 · \(app)\(rawTitle) · \(w) × \(h)"
        case .application:
            let app = target.title ?? target.applicationName ?? "应用"
            let count = target.processID.map { detectionSession?.applicationWindowCount(for: $0) ?? 1 } ?? 1
            let countText = count > 1 ? "共 \(count) 个窗口 · " : ""
            badgeText = "应用 · \(app)（\(countText)仅录此应用）"
        default:
            return
        }

        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = AnShotTheme.GlassPalette.resolve(isDark: isDark)
        let textColor = palette.primaryInk.cgColor

        let attrStr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attrStr, CFRange(location: 0, length: 0), badgeText as CFString)
        let fullRange = CFRange(location: 0, length: CFAttributedStringGetLength(attrStr))
        CFAttributedStringSetAttribute(attrStr, fullRange, kCTFontAttributeName, Self.windowPickerHUDFont)
        CFAttributedStringSetAttribute(attrStr, fullRange, kCTForegroundColorAttributeName, textColor)
        let rawLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let rawWidth = CGFloat(CTLineGetTypographicBounds(rawLine, &ascent, &descent, &leading))
        let textHeight = ascent + descent

        let padX: CGFloat = 12
        let height: CGFloat = 26
        let maxPillWidth = min(max(180, spotRect.width - 16), bounds.width - 40)
        let maxTextWidth = max(1, maxPillWidth - padX * 2)
        let line: CTLine
        let drawWidth: CGFloat
        if rawWidth > maxTextWidth {
            let ellipsisAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
            CFAttributedStringReplaceString(ellipsisAttr, CFRange(location: 0, length: 0), "…" as CFString)
            let eRange = CFRange(location: 0, length: CFAttributedStringGetLength(ellipsisAttr))
            CFAttributedStringSetAttribute(ellipsisAttr, eRange, kCTFontAttributeName, Self.windowPickerHUDFont)
            CFAttributedStringSetAttribute(ellipsisAttr, eRange, kCTForegroundColorAttributeName, textColor)
            let token = CTLineCreateWithAttributedString(ellipsisAttr)
            line = CTLineCreateTruncatedLine(rawLine, Double(maxTextWidth), .middle, token) ?? rawLine
            drawWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        } else {
            line = rawLine
            drawWidth = rawWidth
        }

        let pillW = min(maxPillWidth, ceil(drawWidth) + padX * 2 + 2)
        let topSafe = max(56, effectiveSafeAreaInsets.top + 48) // 避开顶部引导胶囊
        var pillY = spotRect.minY - height - 8
        if pillY < topSafe {
            // 上方空间不足或贴顶时，优雅落到目标框内顶部
            pillY = max(topSafe, spotRect.minY + 10)
        }
        let pillX = min(max(12, (spotRect.midX - pillW * 0.5).rounded()), bounds.width - pillW - 12)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: height)

        let pillRadius: CGFloat = 9
        let pillPath = CaptureFrameStyle.continuousRoundedRect(pillRect, radius: pillRadius)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 6,
            color: palette.shadowColor.cgColor
        )
        context.setFillColor(palette.barBottom.cgColor)
        context.addPath(pillPath)
        context.fillPath()
        context.restoreGState()

        AnShotTheme.drawGlassSurface(
            path: pillPath,
            bounds: pillRect,
            palette: palette,
            isSecondaryPanel: false,
            drawsTopHighlight: true,
            highlightCornerRadius: pillRadius,
            isFlipped: true,
            in: context
        )

        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: pillRect.minX + padX,
            y: pillRect.midY - textHeight / 2 + ascent
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// 独立窗体捕获模式顶部信息胶囊（展示序号/总数、应用名、尺寸、无阴影状态及快捷键提示）。
    func drawWindowPickerHUD(in context: CGContext) {
        let text: String
        if recordingPick.isActive, let kind = recordingPick.kind {
            switch kind {
            case .window:
                if recordingPickWindowCandidates.count > 1 {
                    text = "选择要录制的窗口 · 单击锁定 · Tab 穿透叠窗（\(recordingPickWindowIndex + 1)/\(recordingPickWindowCandidates.count)）· Esc 取消"
                } else {
                    text = "选择要录制的窗口 · 移动指针瞄准并单击锁定 · Esc 取消"
                }
            case .application:
                text = "选择要录制的应用 · 仅录该应用全部窗口（屏蔽其他应用）· 单击锁定 · Esc 取消"
            default:
                return
            }
        } else if isWindowPickerMode {
            let total = windowPickerCandidates.count
            let noShadowActive: Bool = {
                let base = appSettings?.windowCaptureShadow ?? true
                let optionFlipped = NSEvent.modifierFlags.contains(.option)
                return !(optionFlipped ? !base : base)
            }()

            if total > 0, windowPickerIndex < total {
                let target = windowPickerCandidates[windowPickerIndex]
                let app = target.applicationName ?? target.title ?? "窗口"
                let w = Int((target.rect.width * pixelsPerPoint).rounded())
                let h = Int((target.rect.height * pixelsPerPoint).rounded())
                let shadowSuffix = noShadowActive ? " · 无阴影" : ""
                text = "\(windowPickerIndex + 1)/\(total) · \(app) · \(w) × \(h)\(shadowSuffix)   Tab 穿透 · ⌥ 阴影 · Space 区域"
            } else {
                text = "独立窗体模式 · 移动指针选择窗口 · Space 切换区域框选"
            }
        } else if let banner = intentBannerText, !banner.isEmpty, effectiveSelection == nil {
            text = banner
        } else {
            return
        }

        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = AnShotTheme.GlassPalette.resolve(isDark: isDark)
        let textColor = palette.primaryInk.cgColor

        let attrStr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attrStr, CFRange(location: 0, length: 0), text as CFString)
        let fullRange = CFRange(location: 0, length: CFAttributedStringGetLength(attrStr))
        CFAttributedStringSetAttribute(attrStr, fullRange, kCTFontAttributeName, Self.windowPickerHUDFont)
        CFAttributedStringSetAttribute(attrStr, fullRange, kCTForegroundColorAttributeName, textColor)
        let rawLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let rawWidth = CGFloat(CTLineGetTypographicBounds(rawLine, &ascent, &descent, &leading))
        let textHeight = ascent + descent

        let padX: CGFloat = 14
        let height: CGFloat = 28
        let maxPillWidth = max(220, bounds.width - 40)
        let maxTextWidth = max(1, maxPillWidth - padX * 2)
        let line: CTLine
        let drawWidth: CGFloat
        if rawWidth > maxTextWidth {
            let ellipsisAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
            CFAttributedStringReplaceString(ellipsisAttr, CFRange(location: 0, length: 0), "…" as CFString)
            let eRange = CFRange(location: 0, length: CFAttributedStringGetLength(ellipsisAttr))
            CFAttributedStringSetAttribute(ellipsisAttr, eRange, kCTFontAttributeName, Self.windowPickerHUDFont)
            CFAttributedStringSetAttribute(ellipsisAttr, eRange, kCTForegroundColorAttributeName, textColor)
            let token = CTLineCreateWithAttributedString(ellipsisAttr)
            line = CTLineCreateTruncatedLine(rawLine, Double(maxTextWidth), .middle, token) ?? rawLine
            drawWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        } else {
            line = rawLine
            drawWidth = rawWidth
        }

        let width = min(maxPillWidth, ceil(drawWidth) + padX * 2 + 2)
        let topSafe = max(16, effectiveSafeAreaInsets.top + 12)
        let pillRect = CGRect(
            x: ((bounds.width - width) / 2).rounded(),
            y: topSafe,
            width: width,
            height: height
        )

        let radius = AnShotTheme.popoverRadius
        let path = CaptureFrameStyle.continuousRoundedRect(pillRect, radius: radius)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 5,
            color: palette.shadowColor.cgColor
        )
        context.setFillColor(palette.barBottom.cgColor)
        context.addPath(path)
        context.fillPath()
        context.restoreGState()

        AnShotTheme.drawGlassSurface(
            path: path,
            bounds: pillRect,
            palette: palette,
            isSecondaryPanel: false,
            drawsTopHighlight: true,
            highlightCornerRadius: radius,
            isFlipped: true,
            in: context
        )

        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: pillRect.minX + padX,
            y: pillRect.midY - textHeight / 2 + ascent
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// 绘制选区外观：边框、手柄、像素尺寸标签。
    ///
    /// 几何与绘制都在 `SelectionChromeRenderer`：它只接收值、不持有视图状态，
    /// 因此渲染结果可以脱离视图验证。这里只负责把本视图的状态摊平传进去。
    func drawSelection(in context: CGContext) {
        guard let selection = effectiveSelection else { return }
        SelectionChromeRenderer.draw(
            SelectionChromeRenderer.Chrome(
                selection: selection,
                viewBounds: bounds,
                displayID: displayID,
                // 尺寸标签必须用「底图像素 ÷ 视图逻辑点」，而不是显示器比例。
                // 磁盘图片编辑时二者不同（图片可能被缩放到 90% 屏幕内），
                // 用显示器比例会把 1360×1196 的图标成 1892×1664。
                scaleFactor: pixelsPerPoint,
                decoration: decoration,
                isConfirmed: isSelectionConfirmed,
                isCreating: isCreating,
                activeHandle: activeHandle,
                hoveredHandle: hoveredHandle,
                topSafeInset: effectiveSafeAreaInsets.top,
                isSizeLabelHovered: isHoveringSizeLabel,
                isSizeLabelActive: isDraggingSizeLabel,
                isDarkAppearance: AnShotTheme.isDark(for: effectiveAppearance),
                exportCornerRadius: exportCornerRadius,
                isCornerBadgeHovered: isHoveringCornerBadge,
                isCornerBadgeActive: isDraggingCornerBadge
            ),
            in: context
        )
    }

    /// 区域录屏准备态专属 8 边角极简缩放手柄：与 `SelectionHandleLayout` 命中区 100% 同源，
    /// 与 `RecordingRegionFrame` 蓝色预览框融为一体，直观提示用户可拖拽缩放或内部平移录制范围。
    func drawRecordSetupResizeHandles(in context: CGContext) {
        guard let selection = effectiveSelection else { return }
        let decorated = SelectionHandleLayout.decoratedRect(for: selection)
        let currentRadii = SelectionChromeRenderer.borderRadii(
            for: selection,
            viewBounds: bounds,
            displayID: displayID,
            exportCornerRadius: exportCornerRadius,
            isConfirmed: true,
            isCreating: false
        )
        let items = SelectionHandleLayout.items(
            decoratedRect: decorated,
            radii: currentRadii,
            decoration: decoration
        )
        let accent = CaptureFrameStyle.selection
        let strokeColor = CGColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.96)
        let activeColor = CGColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 1.0)

        for item in items {
            let isEmphasized = (item.handle == hoveredHandle || item.handle == activeHandle)
            let isCorner = SelectionHandleLayout.isCorner(item.handle)
            let baseR: CGFloat = isCorner ? 4.8 : 4.0
            let r: CGFloat = isEmphasized ? (baseR + 1.4) : baseR
            let dotRect = CGRect(x: item.center.x - r, y: item.center.y - r, width: r * 2, height: r * 2)

            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -1),
                blur: isEmphasized ? 5 : 3,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: isEmphasized ? 0.42 : 0.28)
            )
            context.setFillColor(isEmphasized ? activeColor : CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
            context.fillEllipse(in: dotRect)
            context.restoreGState()

            context.setStrokeColor(isEmphasized ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.98) : strokeColor)
            context.setLineWidth(isEmphasized ? 2.0 : 1.7)
            context.strokeEllipse(in: dotRect)
        }
    }

    // MARK: - 识别语义胶囊

    /// 识别语义胶囊字体（文字色与背景均跟随 `AnShotTheme.GlassPalette` 动态解析）。
    static let detectionBadgeFont: CTFont =
        NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium) as CTFont

    /// 组合识别信息胶囊文案；没有任何可读信息时返回 nil。
    ///
    /// 像素尺寸已由紧邻的 `SelectionChromeRenderer` 尺寸胶囊常驻呈现，
    /// 因此识别胶囊只专注表达「吸附的是谁 + 什么层级」，避免两枚胶囊上下重复显示同一串数字：
    /// - 有标题与层级：`"Safari · 窗口"` / `"发送 · 控件"`
    /// - 无标题或标题与层级相同：`"窗口"` / `"整屏"`（不出现 `"窗口 · 窗口"` 或孤立分隔符）
    /// - 标题超过 24 个字符时截断补省略号，避免超长网页标题撑满屏幕边缘。
    nonisolated static func detectionBadgeText(
        title: String?,
        layerName: String?,
        rect _: CGRect
    ) -> String? {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTitle = trimmedTitle.count > 24
            ? String(trimmedTitle.prefix(23)) + "…"
            : trimmedTitle
        let trimmedLayer = layerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var parts: [String] = []
        if !displayTitle.isEmpty { parts.append(displayTitle) }
        if !trimmedLayer.isEmpty, trimmedLayer != displayTitle {
            parts.append(trimmedLayer)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 候选态识别语义微胶囊。
    ///
    /// 只在普通截图的未确认候选态绘制：此时用户正在选目标，最需要知道
    /// 「现在吸附的是谁」；确认后选区已定型，这枚标签只会变成遮挡。
    /// 胶囊沿用 `SelectionChromeRenderer` 尺寸胶囊的深底（黑 0.78）+ 细描边
    /// （白 0.18）+ 白字语言，但更矮更小，视觉上明确从属于选区边框。
    func drawDetectionBadge(in context: CGContext) {
        guard !isSelectionConfirmed,
              !isCreating,
              !isWindowPickerMode,
              !isRecordSetupActive,
              !recordingPick.isActive,
              let selection = effectiveSelection else { return }

        let pixelRect = CGRect(
            x: 0,
            y: 0,
            width: selection.width * pixelsPerPoint,
            height: selection.height * pixelsPerPoint
        )
        guard let text = Self.detectionBadgeText(
            title: detectionTitle,
            layerName: detectionLayerName,
            rect: pixelRect
        ) else { return }

        let palette = AnShotTheme.GlassPalette.resolve(for: effectiveAppearance)
        let measured = Self.makeDetectionBadgeLine(text, color: palette.primaryInk.cgColor)
        guard measured.width > 0 else { return }

        let padX: CGFloat = 8
        let height: CGFloat = 20
        let badgeRect = detectionBadgeRect(
            selection: selection,
            size: CGSize(width: ceil(measured.width) + padX * 2, height: height)
        )

        let radius = AnShotTheme.controlRadius
        let path = CaptureFrameStyle.continuousRoundedRect(badgeRect, radius: radius)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 4,
            color: palette.shadowColor.cgColor
        )
        context.setFillColor(palette.barBottom.cgColor)
        context.addPath(path)
        context.fillPath()
        context.restoreGState()

        AnShotTheme.drawGlassSurface(
            path: path,
            bounds: badgeRect,
            palette: palette,
            isSecondaryPanel: false,
            drawsTopHighlight: true,
            highlightCornerRadius: radius,
            isFlipped: true,
            in: context
        )

        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: badgeRect.minX + padX,
            y: badgeRect.midY - measured.height / 2 + measured.ascent
        )
        CTLineDraw(measured.line, context)
        context.restoreGState()
    }

    /// 识别胶囊的落点：优先候选框正上方外侧；与尺寸胶囊相撞时再叠高一格；
    /// 顶边实在放不下就翻入候选框内侧顶部（底部留给工具栏与右下角元素）。
    func detectionBadgeRect(selection: CGRect, size: CGSize) -> CGRect {
        let margin: CGFloat = 4
        let x = min(
            max(margin, selection.midX - size.width / 2),
            max(margin, bounds.maxX - size.width - margin)
        )
        let gap: CGFloat = 6
        let topMinY = max(4, effectiveSafeAreaInsets.top + 4)
        // 尺寸胶囊也停靠在选区上方；绘制前先拿到它的实际几何，
        // 与识别胶囊错开一层，避免两枚胶囊叠在一起互相遮字。
        let sizeLabel = SelectionChromeRenderer.sizeLabelRect(for: SelectionChromeRenderer.Chrome(
            selection: selection,
            viewBounds: bounds,
            displayID: displayID,
            scaleFactor: pixelsPerPoint,
            decoration: decoration,
            isConfirmed: isSelectionConfirmed,
            isCreating: isCreating,
            activeHandle: activeHandle,
            hoveredHandle: hoveredHandle,
            topSafeInset: effectiveSafeAreaInsets.top
        ))
        func frame(atY y: CGFloat) -> CGRect {
            CGRect(x: x, y: y, width: size.width, height: size.height)
        }

        let above = frame(atY: selection.minY - size.height - gap)
        if above.minY >= topMinY, !above.intersects(sizeLabel) {
            return above
        }

        // 只有尺寸胶囊确实停在选区上方时，才值得往上再叠一层；
        // 它在下方（整屏兜底候选）或内侧时直接走「翻入内侧顶部」，
        // 不在底部区域堆第二枚胶囊。
        if sizeLabel.maxY <= selection.minY {
            let stacked = frame(atY: sizeLabel.minY - size.height - 4)
            if stacked.minY >= topMinY, !stacked.intersects(sizeLabel) {
                return stacked
            }
        }

        // 顶边没有空间：翻入候选框内侧顶部，贴住上边线，
        // 不压到右下角的尺寸胶囊与底部工具栏。
        let insideY = min(
            max(topMinY, selection.minY + gap),
            max(topMinY, bounds.maxY - size.height - margin)
        )
        return frame(atY: insideY)
    }

    /// 构造识别胶囊的 CoreText 文本行（沿用手写属性串，避免高频重绘下
    /// `NSAttributedString` 字典深拷贝的开销）。
    static func makeDetectionBadgeLine(
        _ text: String,
        color: CGColor
    ) -> (line: CTLine, width: CGFloat, height: CGFloat, ascent: CGFloat) {
        let attrStr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attrStr, CFRange(location: 0, length: 0), text as CFString)
        let range = CFRange(location: 0, length: CFAttributedStringGetLength(attrStr))
        CFAttributedStringSetAttribute(attrStr, range, kCTFontAttributeName, detectionBadgeFont)
        CFAttributedStringSetAttribute(attrStr, range, kCTForegroundColorAttributeName, color)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (line, width, ascent + descent, ascent)
    }

    // MARK: - 光标

    /// 覆盖层刚展示时立即按当前鼠标位置显示像素放大镜（并在窗体模式下刷新候选窗）。
    ///
    /// 普通截图会话同样补跑一次识别：用户常常把指针停在目标窗口上直接按热键，
    /// 若只在 `mouseMoved` 里识别，他必须先「晃一下鼠标」才能看到候选高亮框。
    /// `updateDetection` 自带确认态 / 手势中 / 录屏准备态等全部闸门，
    /// 重复调用至多是空操作。
    func presentInitialLoupeAndHint() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        if isWindowPickerMode {
            updateWindowPicker(at: point, resetIndex: true)
        } else {
            updateDetection(at: point)
            updateLoupe(at: point)
        }
    }

    /// 识别数据（窗口列表 / AX 树）异步加载完成后调用。
    ///
    /// 窗体模式下按指针位置刷新 Z-order 候选栈；普通截图模式下同样补跑一次识别。
    /// 后者是关键的首帧体验：覆盖层出现时 `load()` 往往还没完成，此刻
    /// `immediateTarget` 会返回 nil，首帧只能是「空候选静默态」。加载完成后
    /// 若不再补跑，用户不移动鼠标就看不到任何高亮，直到下一次 `mouseMoved`。
    /// 这里清掉 3pt 探测死区的记忆再触发，保证「指针没动」也能拿到新结果。
    func refreshWindowPickerAfterDetectionLoad() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        if isWindowPickerMode {
            updateWindowPicker(at: point, resetIndex: true)
            return
        }
        // 与 `isDetectionAllowed` 同源的前置闸门：确认态 / 手势中 / 录屏准备态
        // 一律不打扰（这些状态下更新选区会造成跳框或改变已定范围）。
        guard !isSelectionConfirmed,
              !isInteracting,
              !isRecordSetupActive,
              !recordingPick.isActive else { return }
        lastDetectionProbePoint = nil
        lastDetectionProbePreference = nil
        updateDetection(at: point)
    }

    /// 按光标位置更新独立窗体模式下的 Z-order 候选栈。
    func updateWindowPicker(at viewPoint: CGPoint, resetIndex: Bool) {
        guard isWindowPickerMode, let session = detectionSession else { return }
        let globalPoint = globalScreenPoint(fromViewPoint: viewPoint)
        let candidates = session.windowCandidates(atGlobalPoint: globalPoint)

        if resetIndex || lastWindowPickerPoint == nil || hypot(viewPoint.x - (lastWindowPickerPoint?.x ?? 0), viewPoint.y - (lastWindowPickerPoint?.y ?? 0)) > 4 {
            lastWindowPickerPoint = viewPoint
            windowPickerCandidates = candidates
            windowPickerIndex = 0
        } else if windowPickerCandidates != candidates {
            windowPickerCandidates = candidates
            windowPickerIndex = min(windowPickerIndex, max(0, candidates.count - 1))
        }

        if windowPickerIndex < windowPickerCandidates.count {
            applyDetectionTarget(windowPickerCandidates[windowPickerIndex])
        } else {
            clearPreviewCandidate()
        }
        loupeView.isHidden = true
        // 窗体模式不显示像素放大镜，缓存样本随之失效。
        lastLoupeSample = nil
        needsDisplay = true
    }

    /// 窗体模式下按 `Tab` / `⇧Tab` 在光标下所有叠放窗口间循环穿透。
    @discardableResult
    func cycleWindowPickerCandidate(reverse: Bool) -> Bool {
        guard isWindowPickerMode else { return false }
        if windowPickerCandidates.isEmpty, let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            updateWindowPicker(at: point, resetIndex: true)
        }
        guard !windowPickerCandidates.isEmpty else { return false }
        let count = windowPickerCandidates.count
        windowPickerIndex = reverse
            ? (windowPickerIndex - 1 + count) % count
            : (windowPickerIndex + 1) % count
        applyDetectionTarget(windowPickerCandidates[windowPickerIndex])
        needsDisplay = true
        return true
    }

    /// 清空未确认态下的候选预览框，回归 100% 原亮度静默画面。
    func clearPreviewCandidate() {
        guard !isSelectionConfirmed else { return }
        // 若当前已经处于空候选静默态，直接跳过，避免重复触发无效重绘。
        if currentDetectionTarget == nil, effectiveSelection == nil {
            return
        }
        currentDetectionTarget = nil
        detectionTitle = nil
        detectionLayerName = nil
        lastDetectionDescription = nil
        editorState?.setPreviewSelection(PixelRect(origin: .zero, size: PixelSize(width: 0, height: 0)))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 选取目标优先于一切截图侧处理：此时鼠标的职责是「指向要录的对象」，
        // 若再走一遍识别，候选会被写进编辑器，把用户的截图选区抢走。
        if updateRecordingPick(at: point) {
            loupeView.isHidden = true
            lastLoupeSample = nil
            return
        }
        if isWindowPickerMode {
            updateWindowPicker(at: point, resetIndex: false)
            NSCursor.pointingHand.set()
            return
        }
        // 录屏准备阶段（非目标选取态）：
        // - 区域模式下允许二次微调选区 8 边角手柄或拖动平移（手柄显示拉伸光标、内部显示抓手），选区外一律保持系统箭头；
        // - 全屏 / 窗口 / 应用模式下全屏强制保持系统默认箭头，绝不停留十字准星。
        if isRecordSetupActive {
            loupeView.isHidden = true
            lastLoupeSample = nil
            if recordSetupScopeKind == .region, let selection = selectionRect {
                let hit = handle(at: point, in: selection)
                hoveredHandle = hit
                if let hit {
                    SelectionCursor.cursor(for: hit).set()
                    return
                }
                if selection.contains(point) {
                    NSCursor.openHand.set()
                    return
                }
            }
            hoveredHandle = nil
            NSCursor.arrow.set()
            return
        }
        if isPointInsideToolbar(point) {
            updateCursor(at: point)
            updateLoupe(at: point)
            return
        }
        updateCursor(at: point)
        updateDetection(at: point)
        updateLoupe(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        loupeView.isHidden = true
        // 指针离开覆盖层后放大镜不再更新；缓存必须清空，
        // 否则再次进入窗口时按 `C` 会复制离开前那个像素的色值。
        lastLoupeSample = nil
        isHoveringSizeLabel = false
        isHoveringCornerBadge = false
        detectionSession?.cancelPendingControlLookup()
        super.mouseExited(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    /// 刷新光标下像素放大镜：仅在候选态或调整选区边界时显示，标注绘制期间克制隐藏。
    func updateLoupe(at viewPoint: CGPoint) {
        guard let backdrop,
              !isRecordSetupActive,
              !recordingPick.isActive,
              editorState?.isEditingText != true,
              !colorPicker.isPresented else {
            loupeView.isHidden = true
            lastLoupeSample = nil
            return
        }

        let isAdjustingSelection: Bool = {
            switch interaction {
            case .creating, .resizing: return true
            default: return false
            }
        }()
        let shouldShow = !isSelectionConfirmed || isAdjustingSelection
        guard shouldShow, !isPointInsideToolbar(viewPoint) else {
            loupeView.isHidden = true
            // 隐藏即失效：确认选区转入非微调态后放大镜不再跟随鼠标，
            // 留着旧样本会让 `C` / `⇧C` 复制到确认那一刻的过期色值。
            lastLoupeSample = nil
            return
        }

        if loupeView.superview == nil {
            addSubview(loupeView)
        } else if subviews.last !== loupeView {
            // 仅在放大镜不在最顶层时置顶一次，避免每次 mouseMoved 反复重排子视图树引发闪烁。
            addSubview(loupeView, positioned: .above, relativeTo: nil)
        }

        // 同一物理像素内亚像素微移直接复用上次采样结果，跳过 cropping + CGContext + makeImage 分配。
        let sample: LoupeSample?
        if let cached = lastLoupeSample,
           let coord = OverlayLoupeSampler.pixelCoordinate(
               for: viewPoint,
               scaleFactor: backdropScale,
               backdropWidth: backdrop.width,
               backdropHeight: backdrop.height
           ),
           cached.pixelX == coord.x,
           cached.pixelY == coord.y {
            sample = cached
        } else {
            sample = OverlayLoupeSampler.sample(
                from: backdrop,
                at: viewPoint,
                scaleFactor: backdropScale
            )
            lastLoupeSample = sample
        }
        loupeView.update(
            sample: sample,
            cursorPoint: viewPoint,
            viewBounds: bounds,
            safeTopInset: effectiveSafeAreaInsets.top,
            showsCopyHint: !isSelectionConfirmed
        )
    }

    /// 修饰键变化时立即重算识别结果。
    ///
    /// 只监听鼠标移动是不够的：用户按住 `⌥` 但没动鼠标时不会产生
    /// `mouseMoved`，选区会停在上一层的识别结果上，看起来像「按键没反应」。
    override func flagsChanged(with event: NSEvent) {
        if isWindowPickerMode {
            // 按下/松开 ⌥ 切换无阴影提示胶囊。
            needsDisplay = true
            super.flagsChanged(with: event)
            return
        }
        guard let lastMouse = window?.mouseLocationOutsideOfEventStream else {
            super.flagsChanged(with: event)
            return
        }
        // 选取目标时修饰键不参与决定层级（层级由所选范围强制），
        // 更不能让它触发一次截图侧识别。
        let localPoint = convert(lastMouse, from: nil)
        if !updateRecordingPick(at: localPoint) {
            updateDetection(at: localPoint)
            updateCursor(at: localPoint)
        }
        super.flagsChanged(with: event)
    }

    /// 修饰键决定的识别层级。
    ///
    /// 读 `NSEvent.modifierFlags` 这类**实时状态**而不是事件里的 flags：
    /// 用户可能先按住键再移动鼠标，此时事件携带的 flags 未必反映当下。
    var detectionPreference: DetectionLayerPreference {
        let flags = NSEvent.modifierFlags
        // 顺序有意义：⌥ 优先级最高（它是「别识别」的逃生口），
        // 其次是 ⌘（应用级）、⇧（窗口级）。
        if flags.contains(.option) { return .disabled }
        if flags.contains(.command) { return .application }
        if flags.contains(.shift) { return .window }
        return .automatic
    }

    /// 此刻自动识别是否应当生效。
    ///
    /// 三个条件各自独立，但它们失效时用户看到的现象一模一样
    /// （选区被抢走，或者拖着跳），因此只能靠单一入口分辨到底谁拦住的。
    var isDetectionAllowed: Bool {
        guard detectionSession != nil else { return false }
        // 准备阶段（面板已弹出）：识别一律暂停。
        // 面板里的「区域」范围与预览框取自打开面板那一刻的选区，
        // 此时再把识别结果写进选区，两边会当场矛盾。
        if isRecordSetupActive { return false }
        // 已确认选区：识别到此为止。否则新候选会把用户刚定下的框抢走，
        // 而且它会静默退回候选态，让下一次拖拽又变成重新框选。
        if isSelectionConfirmed { return false }
        // 手势进行中（含按住未动）不再识别：拖到一半被识别结果接管，
        // 表现就是「拖着拖着自己跳了」。
        if isInteracting { return false }
        return true
    }

    /// 按当前鼠标位置更新识别结果（两阶段防闪烁异步探测）：
    ///
    /// 若光标仍在当前已命中的控件/目标区域内且未切换顶层窗口，**不**在同步阶段把选区
    /// 强行退回整窗或清空（否则鼠标在同一区域缓慢移动会引发「控件 ↔ 整窗/空白」的高频乒乓闪烁），
    /// 而是保持当前高亮稳定，交由后台去抖查询确认后再平滑切换或回退。
    func updateDetection(at viewPoint: CGPoint) {
        guard isDetectionAllowed, let session = detectionSession else { return }
        // 画标注时选区是画布，不该被识别抢走。
        if let editorState, editorState.tool.isDrawingTool {
            session.cancelPendingControlLookup()
            return
        }

        let globalPoint = globalScreenPoint(fromViewPoint: viewPoint)
        let preference = detectionPreference

        // 3pt 移动死区：同一偏好下像素级微移不重复发起跨进程 AX 查询。
        if let lastPt = lastDetectionProbePoint,
           lastDetectionProbePreference == preference,
           hypot(viewPoint.x - lastPt.x, viewPoint.y - lastPt.y) < 3 {
            return
        }
        lastDetectionProbePoint = viewPoint
        lastDetectionProbePreference = preference

        // 粘性保稳判定：自动模式下，只要当前已命中控件且光标仍在同一个顶层窗口内，
        // 同步阶段暂不提前覆盖为整窗或清屏（避免同一控件内慢移、以及相邻控件切换时出现
        // 乒乓抖动），统一由后台 AX 回调无缝切换或平滑回退。
        let topWindowID = session.topWindowID(atGlobalPoint: globalPoint)
        let shouldHoldCurrentControl: Bool = {
            guard preference == .automatic,
                  let current = currentDetectionTarget,
                  current.layer == .control,
                  current.displayID == displayID,
                  current.windowID == topWindowID else {
                return false
            }
            return true
        }()

        if !shouldHoldCurrentControl {
            if let immediate = session.immediateTarget(
                atGlobalPoint: globalPoint,
                preference: preference
            ) {
                applyDetectionTarget(immediate)
            } else {
                clearPreviewCandidate()
            }
        }

        session.scheduleControlTarget(
            atGlobalPoint: globalPoint,
            preference: preference
        ) { [weak self] controlTarget in
            guard let self,
                  self.isDetectionAllowed,
                  !self.isWindowPickerMode,
                  self.editorState?.tool.isDrawingTool != true else {
                return
            }
            if let controlTarget {
                self.applyDetectionTarget(controlTarget)
            } else if shouldHoldCurrentControl {
                // 后台确认光标下已无细控件命中时，平滑回退到窗口候选或当前整屏兜底（按住 ⌥ 时清空）。
                if let fallback = session.immediateTarget(
                    atGlobalPoint: globalPoint,
                    preference: preference
                ) {
                    self.applyDetectionTarget(fallback)
                } else {
                    self.clearPreviewCandidate()
                }
            }
        }
    }

    /// 视图坐标（左上原点）→ 全局屏幕坐标（CoreGraphics 左上原点，与 `SCWindow.frame` / `AXUIElement` 同源）。
    ///
    /// 全屏覆盖层视图直接按 `CGDisplayBounds(displayID).origin + point` 映射，
    /// 避免经由 `NSScreen.screens.first` 二次翻转导致多屏或刘海屏偏移；
    /// 非全屏窗口（如图片编辑）回落至以 `CGMainDisplayID()` 高度为基准的屏幕坐标翻转。
    func globalScreenPoint(fromViewPoint point: CGPoint) -> CGPoint {
        let displayBounds = DisplayGeometry.bounds(for: displayID)
        if enclosingScrollView == nil,
           displayBounds.width > 0, displayBounds.height > 0,
           abs(bounds.width - displayBounds.width) <= 2,
           abs(bounds.height - displayBounds.height) <= 2 {
            return CGPoint(
                x: displayBounds.origin.x + point.x,
                y: displayBounds.origin.y + point.y
            )
        }
        guard let window else { return point }
        let inWindow = convert(point, to: nil)
        let onScreen = window.convertPoint(toScreen: inWindow)
        let mainHeight = DisplayGeometry.bounds(for: DisplayGeometry.mainDisplay()).height
        let flipHeight = mainHeight > 0 ? mainHeight : (NSScreen.screens.first?.frame.maxY ?? 0)
        return CGPoint(
            x: onScreen.x,
            y: flipHeight - onScreen.y
        )
    }

    /// 把识别结果落到选区上（同目标去重，避免鼠标微移触发无效整屏重绘）。
    func applyDetectionTarget(_ target: DetectionTarget) {
        let scale = backdropScale
        let pixel = CoordinateConversion.pixelRect(
            fromLogical: target.rect,
            scaleFactor: scale
        )
        guard pixel.isNonEmpty else { return }

        // 候选语义先于「矩形是否变化」更新：同一矩形可能对应不同标题
        //（例如窗口标题随网页切换而变），若等短路之后才写，
        // 识别胶囊会一直停在旧标题上。
        let semanticsChanged = detectionTitle != target.title
            || detectionLayerName != target.layer.displayName
        detectionTitle = target.title
        detectionLayerName = target.layer.displayName
        if semanticsChanged {
            needsDisplay = true
        }

        // 若新候选与当前已显示的候选完全相同，直接短路，避免重复触发视图重绘。
        if let existing = currentDetectionTarget,
           existing.layer == target.layer,
           existing.displayID == target.displayID,
           existing.windowID == target.windowID,
           existing.rect == target.rect,
           editorState?.selection == pixel {
            return
        }

        // 留存当前命中目标：录制准备面板需要它的身份（windowID / processID）
        // 才能提供「窗口」「应用」范围。身份只在命中测试那一刻有效，
        // 事后再查会因窗口移动或被遮挡而得到不同结果。
        currentDetectionTarget = target

        // 仅在层级或标题变化时记录：鼠标在同一目标上移动会高频触发，
        // 每次都记会刷满日志且看不出规律。
        let description = "\(target.layer.rawValue)/\(target.title ?? "-")"
        if description != lastDetectionDescription {
            lastDetectionDescription = description
            logger.notice("""
                detection hit: \(description, privacy: .public) \
                rect=\(Int(target.rect.minX.rounded()), privacy: .public),\
                \(Int(target.rect.minY.rounded()), privacy: .public) \
                \(Int(target.rect.width.rounded()), privacy: .public)x\
                \(Int(target.rect.height.rounded()), privacy: .public)
                """)
        }

        // 先告知归属，再更新选区：控制器要用它决定把选区同步到哪块屏的窗口。
        onDetectedDisplayID?(target.displayID)

        // 只更新预览，不写历史。
        editorState?.setPreviewSelection(pixel)
    }

    // MARK: - 录制目标选取

    /// 进入录制目标选取。
    ///
    /// 只接受需要目标的范围类型（窗口 / 应用）：区域与全屏不需要选对象。
    func beginRecordingTargetPick(_ kind: RecordingScopeKind) {
        guard recordingPick.begin(kind) else { return }
        recordingPickWindowCandidates = []
        recordingPickWindowIndex = 0
        // 选取期间光标固定为十字：它不依赖选区几何，也不会因为候选项
        // 恰好压在截图选区边界上而变成「移动」的样子。
        NSCursor.crosshair.set()
        needsDisplay = true
    }

    /// 退出录制目标选取（保留手势标记，理由见 `RecordingTargetPick.end()`）。
    func endRecordingTargetPick() {
        recordingPick.end()
        recordingPickWindowCandidates = []
        recordingPickWindowIndex = 0
        if isRecordSetupActive {
            NSCursor.arrow.set()
        }
        needsDisplay = true
    }

    /// 以当前鼠标位置重算一次候选。
    ///
    /// 进入选取时必须调用：用户点「窗口」时指针通常已经停在目标上，
    /// 而他没移动鼠标就不会有 `mouseMoved`，候选会一直是空的——
    /// 看起来像「选取根本没生效」。
    func refreshRecordingTargetPick() {
        guard recordingPick.isActive, let window else { return }
        _ = updateRecordingPick(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// 选取模式下按鼠标位置更新候选目标。
    ///
    /// - Returns: 是否处在选取模式。true 时调用方不得再做截图侧处理。
    func updateRecordingPick(at viewPoint: CGPoint) -> Bool {
        guard recordingPick.isActive else { return false }
        let target: DetectionTarget?
        if recordingPick.kind == .window, let session = detectionSession {
            let candidates = session.windowCandidates(atGlobalPoint: globalScreenPoint(fromViewPoint: viewPoint))
            let sameStack = candidates.map(\.windowID) == recordingPickWindowCandidates.map(\.windowID)
            recordingPickWindowCandidates = candidates
            if !sameStack {
                recordingPickWindowIndex = 0
            } else if recordingPickWindowIndex >= candidates.count {
                recordingPickWindowIndex = 0
            }
            let picked = candidates.isEmpty ? hitTarget(at: viewPoint) : candidates[recordingPickWindowIndex]
            target = recordingPick.accept(picked)
        } else {
            recordingPickWindowCandidates = []
            recordingPickWindowIndex = 0
            target = recordingPick.accept(hitTarget(at: viewPoint))
        }
        // 上报本身不去重（理由见 `RecordingTargetPick.update(candidate:)`）。
        recordingPick.update(candidate: target)
        needsDisplay = true
        onRecordingPickHover?(target)
        return true
    }

    /// 窗口录制选取下按 Tab / ⇧Tab 在重叠窗口间穿透循环。
    func cycleRecordingPickWindowCandidate(step: Int) {
        guard recordingPick.isActive, recordingPick.kind == .window else { return }
        if recordingPickWindowCandidates.isEmpty, let window {
            let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if let session = detectionSession {
                recordingPickWindowCandidates = session.windowCandidates(atGlobalPoint: globalScreenPoint(fromViewPoint: pt))
            }
        }
        guard !recordingPickWindowCandidates.isEmpty else { return }
        let count = recordingPickWindowCandidates.count
        recordingPickWindowIndex = (recordingPickWindowIndex + step % count + count) % count
        let target = recordingPick.accept(recordingPickWindowCandidates[recordingPickWindowIndex])
        recordingPick.update(candidate: target)
        needsDisplay = true
        onRecordingPickHover?(target)
    }

    /// 按位置取一次**原始命中**（层级校验由 `RecordingTargetPick.accept` 做）。
    ///
    /// 点击锁定**必须**走这里重新命中，不能直接消费上一次悬停的缓存：
    /// 用户可能没有先移动鼠标（刚进选取就点），也可能按下与松开之间指针已移动，
    /// 缓存值此时要么为空要么已经过时。
    func hitTarget(at viewPoint: CGPoint) -> DetectionTarget? {
        guard let preference = recordingPick.preference, let session = detectionSession else {
            return nil
        }
        return session.target(
            atGlobalPoint: globalScreenPoint(fromViewPoint: viewPoint),
            preference: preference
        )
    }

    /// 绘制模式下的光标。
    ///
    /// 绝大多数绘图工具用十字即可，但**马赛克涂抹是笔刷**：
    /// 十字光标无法表达「笔刷有多大」，用户落笔前不知道会盖住多少内容。
    /// 这里换成与笔刷同直径的圆，与 `mouseDown` / `mouseDragged`
    /// 实际生效的笔刷半径读同一个值（`style.mosaicBrushRadius`）。
    func setDrawingCursor(for editorState: AnnotationEditorState) {
        if editorState.tool == .mosaic, editorState.style.mosaicMode == .brush {
            MosaicBrushCursor
                .cursor(radius: CGFloat(editorState.style.mosaicBrushRadius))
                .set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    /// 依据指针位置切换光标，让「哪里可拖」在视觉上可预期。
    ///
    /// 判定顺序必须与 `mouseDown` 完全一致（手柄 → 选区内部 → 空白），
    /// 否则会出现「光标说是移动、结果却改了尺寸」的错位。
    func updateCursor(at point: CGPoint) {
        isHoveringSizeLabel = false
        isHoveringCornerBadge = false
        // 指针位于工具栏交互区内时，交由工具栏决定手型/滑块/抓手光标，绝不覆写为画布十字准星。
        if isPointInsideToolbar(point) {
            hoveredHandle = nil
            let local = CGPoint(x: point.x - toolbar.frame.minX, y: point.y - toolbar.frame.minY)
            toolbar.updateCursor(at: local)
            return
        }
        // 悬停在左下角快捷微提示或速查卡开关上时显示手型光标。
        if let hudHit = OverlayShortcutHUD.hitTest(point, state: shortcutHUDState()) {
            hoveredHandle = nil
            switch hudHit {
            case .toggleCheatSheet, .toggleHintVisibility:
                NSCursor.pointingHand.set()
            case .cheatSheetBody:
                NSCursor.arrow.set()
            }
            return
        }

        guard let selection = effectiveSelection else {
            hoveredHandle = nil
            NSCursor.crosshair.set()
            return
        }

        // 候选态：整个候选都是「按这里开始框选」的靶面，没有可拖的控件。
        // 光标因此统一为十字，与 `mouseDown` 的判定一致（那里候选内一律进 pending）。
        if !isSelectionConfirmed {
            hoveredHandle = nil
            NSCursor.crosshair.set()
            return
        }

        // 确认态按住 Space：临时抓手平移选区（不限于指针工具）。
        if isSpaceKeyPressed, selection.contains(point) {
            hoveredHandle = nil
            NSCursor.openHand.set()
            return
        }

        // 绘制优先：无论处于指针还是绘图工具，命中当前选中标注的控制手柄都优先给出调整光标（不限于选区内部，保证贴边控点 360° 可点）。
        if let annoHandle = annotationControlHandle(at: point) {
            hoveredHandle = nil
            switch annoHandle {
            case let .rect(rectHandle):
                SelectionCursor.cursor(for: rectHandle).set()
            case .start, .control, .end, .radius, .cornerRadius:
                NSCursor.crosshair.set()
            }
            return
        }

        // 命中可直接拖动的标注（刚画好/已选中的标注含空心框内部，或非背景型已有标注，或按住 ⌘/⌃ 命中任意标注）时
        // 立刻切换为抓手光标，与 `mouseDown` 共用同一份 `directMoveTarget` 判定。
        if let editorState {
            let flags = NSEvent.modifierFlags
            let forceMove = flags.contains(.command) || flags.contains(.control)
            let pixel = pixelPoint(from: point)
            let tolerance = Double(Self.annotationHitTolerance) * Double(backdropScale)
            let canCheckAnnotation = selection.contains(point) || editorState.hasSelectedAnnotation
            if canCheckAnnotation,
               editorState.directMoveTarget(at: pixel, tolerance: tolerance, forceMove: forceMove) != nil {
                hoveredHandle = nil
                NSCursor.openHand.set()
                return
            }
        }

        // 选区 8 个边角缩放手柄：未命中标注及标注控点时，无论指针还是绘图工具均可直接拉动调整截图边界。
        let hit = handle(at: point, in: selection)
        hoveredHandle = hit
        if let hit {
            SelectionCursor.cursor(for: hit).set()
            return
        }

        // 圆角调节徽章（严格排在缩放手柄之后、尺寸胶囊之前）：
        // 悬停显示手型与强调色高亮，单击步进 / 滚轮微调。
        if let badgeRect = cornerBadgeRect(), badgeRect.contains(point) {
            isHoveringCornerBadge = true
            NSCursor.pointingHand.set()
            return
        }

        // 尺寸胶囊平移把手（严格排在选区 8 个边角缩放手柄之后，绝不抢占角/边缩放）：
        // 任意工具下悬停在选区外侧尺寸胶囊上显示抓手与高亮边框，可直接按住平移整个截图框。
        if let labelRect = sizeLabelDragRect(), labelRect.contains(point) {
            isHoveringSizeLabel = true
            NSCursor.openHand.set()
            return
        }

        // 选区内部其余区域：绘图工具显示绘制光标，指针工具显示抓手平移选区。
        if selection.contains(point) {
            if let editorState, editorState.tool.isDrawingTool {
                setDrawingCursor(for: editorState)
            } else {
                NSCursor.openHand.set()
            }
            return
        }

        // 已确认选区外暗区：若已有标注则提示默认箭头（点击仅取消选中不清空选区），无标注则显示十字允许拖拽重框。
        if editorState?.annotations.isEmpty == false {
            NSCursor.arrow.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    // MARK: - 坐标换算

    var backdropScaleX: CGFloat {
        guard let backdrop, bounds.width > 0 else { return 1 }
        return CGFloat(backdrop.width) / bounds.width
    }

    var backdropScaleY: CGFloat {
        guard let backdrop, bounds.height > 0 else { return 1 }
        return CGFloat(backdrop.height) / bounds.height
    }

    /// 底图像素 / 视图逻辑点的比例。
    ///
    /// 视图用逻辑点、模型用像素，所有跨边界的换算都必须走这一处，
    /// 否则字号、笔刷半径、行高这些「既出现在界面又写进模型」的值会各算各的。
    var backdropScale: CGFloat {
        backdropScaleX
    }

    /// 底图像素 ÷ 视图逻辑点。**会话外的换算必须用它**，不要另查显示器比例。
    ///
    /// ── 为什么不能让调用方自己算 ────────────────────────────────
    ///
    /// 选区最终要与**这张底图**一起送进渲染器裁剪，所以「逻辑点 → 像素」的
    /// 比例只能是「底图宽度 ÷ 视图宽度」。而
    /// `DisplayGeometry.scaleFactor(for:)` 是**实时查询**显示器 mode 得到的：
    /// 它在显示器切换分辨率、睡眠唤醒、系统繁忙时会瞬时失手。
    ///
    /// 曾经控制器用后者、视图用前者，同一块选区于是有了两套像素尺寸：
    /// 控制器提交给模型的选区只有真实尺寸的一半（原点也减半），
    /// 而导出按模型裁剪底图——用户看到的现象正是
    /// **「框选一大片，导出的图只有左上角一小块」**。
    ///
    /// 底图未绑定（会话尚未展示）时退回显示器比例，保证属性恒为正值。
    var pixelsPerPoint: CGFloat {
        let scale = backdropScale
        return scale > 0 ? scale : scaleFactor
    }

    /// 选区在**冻结底图**上的画面（含已提交的标注），供文字识别使用。
    ///
    /// 不重新截屏，原因有三：
    /// * 单帧截图不排除本应用的窗口（「还原用户所见」），重截拿到的是**覆盖层自己**——
    ///   选区边框、拖拽手柄、贴边时落进选区的工具栏都会混进识别结果；
    /// * 用户框选、核对的是冻结的画面，识别对象应当与它逐像素一致；
    /// * 底图已在内存里，省掉一次可共享内容查询与抓帧。
    ///
    /// 带上标注：与导出保持「所见即所得」。尤其是马赛克——用户打码的内容
    /// 不应被识别出来，更不应在选用云端识别时被发出去。
    func recognitionImage(for logicalRect: CGRect) -> CGImage? {
        guard let backdrop, let pixelSelection = pixelSelection(from: logicalRect) else { return nil }
        return Exporter.compose(
            backdrop: backdrop,
            selection: pixelSelection,
            annotations: editorState?.annotations ?? []
        )
    }

    /// 视图逻辑点 → 底图像素（双轴独立映射，消除极端比例缩放下的累计偏差）。
    func pixelPoint(from viewPoint: CGPoint) -> PixelPoint {
        PixelPoint(
            x: Double(viewPoint.x) * Double(backdropScaleX),
            y: Double(viewPoint.y) * Double(backdropScaleY)
        )
    }

    /// 视图逻辑矩形 → 底图像素矩形。
    func pixelSelection(from selection: CGRect) -> PixelRect? {
        guard backdrop != nil, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let sx = Double(backdropScaleX)
        let sy = Double(backdropScaleY)
        return PixelRect(
            origin: PixelPoint(
                x: Double(selection.minX) * sx,
                y: Double(selection.minY) * sy
            ),
            size: PixelSize(
                width: Double(selection.width) * sx,
                height: Double(selection.height) * sy
            )
        )
    }

}
