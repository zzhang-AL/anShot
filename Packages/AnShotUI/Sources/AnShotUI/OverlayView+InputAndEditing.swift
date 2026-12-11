//
//  OverlayView+InputAndEditing.swift
//  AnShotUI
//
//  覆盖层视图：文字编辑、取色器、鼠标与键盘事件处理。
//

import AppKit
import AnShotCapture
import AnShotCore
import CoreText

private let logger = AnShotLog.overlay

@MainActor
extension OverlayView {

    // MARK: - 文字编辑


    /// 把编辑器状态里的文字草稿同步到输入控件。
    ///
    /// 视图**不保存**文字内容：字号、颜色、文本都在 `AnnotationEditorState` 里。
    /// 用户改设置时状态先变，再由这里推给控件，
    /// 于是「输入中看到的」与「提交后写进模型的」不会各记一份而分叉。
    func syncTextEditor() {
        textEditorHost.sync(
            draft: editorState?.textDraft,
            scaleFactor: backdropScale,
            selectionBounds: effectiveSelection,
            host: self
        )
    }

    // MARK: - 取色器


    /// 合成当前会话并交给会话层导出。
    ///
    /// 合成失败（选区非法等）时只响一声，**不结束会话**——
    /// 用户的标注还在，静默关掉窗口等于把工作丢掉。
    /// 合成结果优先复用显示侧缓存（见 `composedImageForExport()`）。
    func performExport(_ action: ExportAction) {
        guard editorState != nil, backdrop != nil else {
            NSSound.beep()
            return
        }

        // 先落定进行中的编号就地编辑（若有）。
        commitNumberingEditing()

        // 静默首帧兜底：若用户呼出普通截图后尚未框选就直接按 Enter / ⌘C / ⌘S / ⌘P，
        // 自动以当前屏整屏作为选区执行导出；但在直达长截图模式下拦截隐式全屏，避免误触普通截图。
        if effectiveSelection == nil, !isInteracting, !isWindowPickerMode, bounds.width >= 8, bounds.height >= 8 {
            if preventsImplicitFullScreenExport {
                NSSound.beep()
                ToastPresenter.show("请先拖拽框选滚动区域（按住 ⌥ 可横向滚动）")
                return
            }
            selectionRect = bounds
            onSelectionChanged?(bounds)
            onSelectionCommitted?(bounds)
        }

        // 先把仍在进行中的选区手势落定，再合成。
        guard settleSelectionGestureForExport() else {
            NSSound.beep()
            return
        }

        guard let image = composedImageForExport() else {
            NSSound.beep()
            return
        }

        onExport?(image, action)
    }

    /// 导出用的合成图，优先复用显示侧那份缓存。
    ///
    /// 显示侧（`drawAnnotations`）已经把当前输入合成过一次；导出再合一遍
    /// 等于在用户按下 ⌘C 的那一帧上多分配一张整选区大小的位图。缓存里那幅
    /// 图**本来就是选区原像素尺寸的成品**，输入（选区 + 标注）没变就能直接用，
    /// 也因此仍然满足「显示与导出走同一个 `AnnotationRenderer.render`」。
    ///
    /// 不直接裁 `backdrop` 走捷径：渲染器会归一化到 BGRA/sRGB，
    /// 裸裁剪会改变色彩语义，看到的与存下来的就不一致了。
    ///
    /// - Returns: 合成结果；选区非法或渲染失败时为 `nil`（调用方响一声并留在会话里）。
    func composedImageForExport() -> CGImage? {
        croppedImage(exportCornerRadius: exportCornerRadius)
    }

    /// 当前选区的最终合成图（含标注，并按导出圆角输出透明四角）。
    ///
    /// - Parameter exportCornerRadius: 逻辑点半径；`nil` 表示读取当前视图值。
    ///   `0` 时零开销原样返回合成结果（与既有导出逐像素一致）。
    ///
    /// 显示侧缓存（`composedCache`）保存的是**未裁切**的选区原图：
    /// 它同时服务屏上绘制，不能提前裁角；圆角只在交给导出流程的这份副本上应用。
    func croppedImage(exportCornerRadius: Double? = nil) -> CGImage? {
        guard let editorState, let backdrop, let selection = effectiveSelection else {
            return nil
        }

        // 文字草稿必须在取标注之前提交：导出图不能少掉用户刚敲的字。
        SessionExporter.finishEditing(editorState, scaleFactor: backdropScale)

        let annotations = displayedAnnotations
        let composed: CGImage?
        if let cache = composedCache,
           cache.selection == selection,
           cache.annotations == annotations {
            composed = cache.image
        } else {
            // 先释放旧的整幅缓存，再让渲染器分配新画布 + 新 CGImage。
            composedCache = nil
            composed = pixelSelection(from: selection).flatMap {
                AnnotationRenderer.render(
                    backdrop: backdrop,
                    selection: $0,
                    annotations: annotations
                )
            }
        }

        guard let composed else { return nil }
        return SessionExporter.applyExportCornerRadius(
            composed,
            exportCornerRadius: exportCornerRadius ?? self.exportCornerRadius,
            pixelsPerPoint: pixelsPerPoint
        )
    }

    /// 导出前把进行中的选区手势落定到模型；返回是否可以继续导出。
    ///
    /// 三种情形：
    /// - **没有手势**：直接放行，这是绝大多数调用；
    /// - **手势已有足够大的选区**：按 `mouseUp` 的同一套收尾提交，放行；
    /// - **手势刚起步、选区还太小**：按误触收掉（与 `mouseUp` 一致地把
    ///   候选放回去），**并且拒绝导出**——导出一个与用户刚画的框无关的
    ///   旧选区，比明确拒绝更糟。
    ///
    /// 不做成 `private`：单元测试要直接驱动这条时序路径，
    /// 而在测试里造真实鼠标事件序列的代价远高于收益。
    @discardableResult
    func settleSelectionGestureForExport() -> Bool {
        flushPendingNudgeTransaction()
        guard isInteracting else { return true }

        let wasPendingRecreate: Bool = {
            if case .pendingRecreate = interaction { return true }
            return false
        }()
        let wasCreating = isCreating
        let previousConfirmedSelection = preCreatingSelectionRect
        preCreatingSelectionRect = nil
        let changedGeometry = selectionGestureChangedGeometry
        selectionGestureChangedGeometry = false
        interaction = .idle
        hoveredHandle = nil

        if wasPendingRecreate {
            return true
        }

        guard let selection = effectiveSelection,
              selection.width >= decoration.minimumSelectionSize,
              selection.height >= decoration.minimumSelectionSize else {
            if wasCreating {
                // 与 `mouseUp` 的失败分支同一套处理：越过阈值却没拖够时把候选
                // 或原确认选区放回去，新建失败则清掉那个零尺寸矩形（否则会留下一根看不见的
                // 细线选区）。
                if let candidate = pendingCandidate {
                    selectionRect = candidate.rect
                    currentDetectionTarget = candidate.target
                } else if let previousConfirmedSelection {
                    selectionRect = previousConfirmedSelection
                } else {
                    selectionRect = nil
                }
            }
            pendingCandidate = nil
            onSelectionChanged?(effectiveSelection)
            return false
        }

        // 用户自己拖出的矩形与任何识别目标都无关：留着旧身份会让「录制窗口 /
        // 应用」拿到一个与该矩形无关的窗口 ID。与 `mouseUp` 保持一致：
        // 只有确实改动了几何的手势才清身份，单纯按下未拖动仍保留目标。
        if changedGeometry {
            currentDetectionTarget = nil
        }
        pendingCandidate = nil
        onSelectionChanged?(selection)
        onSelectionCommitted?(selection)
        return true
    }

    func toggleColorPanel() {
        guard let editorState else { return }
        // 锚点优先取自定义取色器色环按钮中心，次选当前激活工具图标中心，退回左上角。
        let itemCenter = toolbar.itemCenter(.colorPicker)
            ?? toolbar.itemCenter(.tool(editorState.tool))
            ?? toolbar.itemCenter(.moreTools)
            ?? CGPoint(x: 24, y: 18)
        colorPicker.toggle(
            anchorInView: CGPoint(
                x: toolbarFrame.minX + itemCenter.x,
                y: toolbarFrame.minY + itemCenter.y
            ),
            toolbarFrame: toolbarFrame,
            selection: effectiveSelection,
            in: self,
            state: editorState
        )
        if let pickerView = colorPicker.pickerView,
           let selectedColor = editorState.selectedAnnotationColor {
            pickerView.color = selectedColor
        }
    }

    /// 收起取色器。会话结束必须调用。
    func dismissColorPanel() {
        colorPicker.dismiss()
    }

    /// 供控制器在「文字内容变化」时调用：只同步输入控件，不做全量重绘。
    func syncTextEditorFromState() {
        syncTextEditor()
    }

    /// 提交当前文字编辑，写进模型。
    func commitTextEditing() {
        guard let editorState, editorState.isEditingText else { return }
        let committed = editorState.commitTextDraft(scaleFactor: backdropScale)
        textEditorHost.remove(host: self)
        if committed {
            needsDisplay = true
        }
    }

    /// 放弃当前文字编辑，原有标注保持原内容。
    func cancelTextEditing() {
        guard let editorState, editorState.isEditingText else { return }
        editorState.cancelTextEditing()
        textEditorHost.remove(host: self)
    }

    /// 某个视图点是否落在输入控件上。
    func isPointInTextEditor(_ point: CGPoint) -> Bool {
        textEditorHost.frame?.contains(point) ?? false
    }

    /// 工具栏整体在本视图坐标系里的 frame。
    ///
    /// 供诊断把「祖先坐标系里的按钮位置」换算回工具栏内部坐标，
    /// 以便与布局常量这种独立预期比较。
    var toolbarFrame: CGRect {
        toolbar.isHidden ? .zero : toolbar.frame
    }

    func toolbarItemCenters() -> [AnnotationToolbarView.Kind: CGPoint] {
        guard !toolbar.isHidden else { return [:] }
        var result: [AnnotationToolbarView.Kind: CGPoint] = [:]
        for (kind, center) in toolbar.visibleItemCenters() {
            result[kind] = CGPoint(
                x: toolbar.frame.minX + center.x,
                y: toolbar.frame.minY + center.y
            )
        }
        return result
    }

    /// 点击是否落在工具栏实际可见区域（主栏胶囊或二级属性气泡）上；透明空气区返回 `false` 穿透回画布。
    func isPointInsideToolbar(_ point: CGPoint) -> Bool {
        guard !toolbar.isHidden else { return false }
        let local = CGPoint(x: point.x - toolbar.frame.minX, y: point.y - toolbar.frame.minY)
        return toolbar.containsInteractivePoint(local)
    }

    #if DEBUG
    /// 供单元测试校验覆盖层在工具栏上方的光标判定不会被十字准星覆盖。
    func updateCursorForTesting(at point: CGPoint) {
        updateCursor(at: point)
    }
    #endif

    /// 双击命中已有文字时进入重新编辑。命中返回 true。
    func beginEditingExistingText(at point: CGPoint) -> Bool {
        guard let editorState else { return false }
        let scale = Double(backdropScale)
        guard scale > 0 else { return false }

        // 从后往前找：数组顺序即 z 序，上层文字优先被命中。
        for annotation in editorState.annotations.reversed() {
            guard case let .text(origin, _, font, _, _, _) = annotation.kind else {
                continue
            }

            let box = annotation.hitBoundingRect
            let rect = CGRect(
                x: box.origin.x / scale,
                y: box.origin.y / scale,
                width: max(box.size.width / scale, 12),
                height: max(box.size.height / scale, 12)
            )
            let topLeft = PixelPoint(
                x: origin.x,
                y: origin.y - TextMetrics.ascent(for: font)
            )

            // 命中框略外扩，细字也好点中。
            if rect.insetBy(dx: -4, dy: -3).contains(point) {
                editorState.clearAnnotationSelection()
                editorState.beginTextEditing(
                    annotation: annotation,
                    topLeft: topLeft,
                    scaleFactor: backdropScale
                )
                syncTextEditor()
                return true
            }
        }
        return false
    }

    /// 双击命中已有编号标注时弹出轻量内联输入框直接修改数字。
    func beginEditingExistingNumbering(at point: CGPoint) -> Bool {
        guard let editorState else { return false }
        let sx = backdropScaleX
        let sy = backdropScaleY
        guard sx > 0, sy > 0 else { return false }
        let pixel = pixelPoint(from: point)
        let tolerance = Double(Self.annotationHitTolerance) * Double(sx)

        for annotation in editorState.annotations.reversed() {
            guard case let .numbering(center, radius, index, _, _, _) = annotation.kind,
                  annotation.hitTest(pixel, tolerance: tolerance) else {
                continue
            }
            commitNumberingEditing()
            editorState.selectAnnotation(id: annotation.id)
            let fieldWidth: CGFloat = 46
            let fieldHeight: CGFloat = 24
            let cx = CGFloat(center.x) / sx
            let cy = CGFloat(center.y) / sy
            let field = NSTextField(frame: CGRect(
                x: (cx - fieldWidth / 2).rounded(),
                y: (cy - fieldHeight / 2).rounded(),
                width: fieldWidth,
                height: fieldHeight
            ))
            field.stringValue = "\(index)"
            field.alignment = .center
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.target = self
            field.action = #selector(numberingEditorDidSubmit)
            addSubview(field)
            window?.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
            numberingEditorField = field
            editingNumberingAnnotationID = annotation.id
            _ = radius
            return true
        }
        return false
    }

    @objc func numberingEditorDidSubmit() {
        commitNumberingEditing()
    }

    /// 提交当前编号数字编辑。
    func commitNumberingEditing() {
        guard let field = numberingEditorField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let editingID = editingNumberingAnnotationID
        field.removeFromSuperview()
        numberingEditorField = nil
        editingNumberingAnnotationID = nil
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        if let editingID, let newValue = Int(text), newValue >= 1 {
            editorState?.selectAnnotation(id: editingID)
            _ = editorState?.updateSelectedNumberingIndex(newValue)
        }
    }

    /// 放弃当前编号数字编辑。
    func cancelNumberingEditing() {
        guard let field = numberingEditorField else { return }
        field.removeFromSuperview()
        numberingEditorField = nil
        editingNumberingAnnotationID = nil
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
    }

    /// 取消请求的触发来源（用于双按 `Esc` 防误关提示文案区分）。
    enum CancelTriggerSource {
        case escapeKey
        case rightClick
        case toolbar
    }

    /// 统一取消收口：若画有已提交标注且用户开启防误关保护，首次触发给轻量提醒，1.8 秒内再次触发才真正退出。
    func requestCancel(source: CancelTriggerSource) {
        if numberingEditorField != nil {
            cancelNumberingEditing()
            return
        }
        let hasAnnotations = !(editorState?.annotations.isEmpty ?? true)
        let shouldGuard = hasAnnotations && (appSettings?.confirmCancelWithAnnotations == true)
        if shouldGuard {
            let now = ContinuousClock.now
            if let last = lastCancelPromptTime, (now - last) < .milliseconds(1800) {
                lastCancelPromptTime = nil
                onCancel?()
                return
            }
            lastCancelPromptTime = now
            let hint: String
            switch source {
            case .escapeKey:
                hint = "再按一次 Esc 退出并放弃标注"
            case .rightClick:
                hint = "再点一次右键退出并放弃标注"
            case .toolbar:
                hint = "再点一次 ✕ 退出并放弃标注"
            }
            ToastPresenter.show(hint, on: window?.screen)
            return
        }
        lastCancelPromptTime = nil
        onCancel?()
    }

    // MARK: - 鼠标事件

    override func mouseDown(with event: NSEvent) {
        flushPendingNudgeTransaction()
        let point = convert(event.locationInWindow, from: nil)
        // 新手势从「没有改动几何」开始；真正改动发生在 `mouseDragged`。
        selectionGestureChangedGeometry = false
        pendingDrawingHitAnnotationID = nil
        pendingDrawingDownPoint = nil
        resizingInitialRect = nil
        preCreatingSelectionRect = nil
        // 暗区按下原点只对本次手势有效：每次按下都重新记录，
        // 防止上一次的起点让新一次轻点被误判成「拖拽重框」。
        lockedSelectionPressOrigin = nil

        // 选取模式下的按下不作决定：它是「点击锁定目标」的前半段，由 `mouseUp` 落实。
        if recordingPick.isActive {
            recordingPick.markGestureDown()
            _ = updateRecordingPick(at: point)
            return
        }

        // 准备阶段（面板已弹出）：区域模式下开放 8 边角缩放与整体平移二次微调；其余一律暂停截图交互。
        if isRecordSetupActive {
            if recordSetupScopeKind == .region, let selection = selectionRect {
                if let hit = handle(at: point, in: selection) {
                    resizingInitialRect = selection
                    interaction = .resizing(handle: hit)
                    SelectionCursor.cursor(for: hit).set()
                    return
                }
                if selection.contains(point) {
                    interaction = .moving(
                        grabOffset: CGPoint(x: point.x - selection.minX, y: point.y - selection.minY)
                    )
                    NSCursor.closedHand.set()
                    return
                }
            }
            return
        }

        // 独立窗体捕获模式：在鼠标抬起时提交窗口捕获，按下阶段仅刷新光标下候选。
        if isWindowPickerMode {
            updateWindowPicker(at: point, resetIndex: false)
            return
        }

        // 按下即取消挂起的后台 AX 控件查询，防止滞后结果覆写用户开始拖拽的选区。
        detectionSession?.cancelPendingControlLookup()

        // 点工具栏是设置操作，不应顺手把刚输入的文字提交掉。
        if isPointInsideToolbar(point) {
            return
        }

        // 点击画布时自动收起取色面板并归还焦点。
        if colorPicker.isPresented {
            dismissColorPanel()
        }

        // 左下角快捷微提示与 `?` 速查卡命中：优先处理，不穿透到画布。
        if let hudHit = OverlayShortcutHUD.hitTest(point, state: shortcutHUDState()) {
            switch hudHit {
            case .toggleCheatSheet:
                isShortcutCheatSheetVisible.toggle()
            case .toggleHintVisibility:
                let current = appSettings?.showOverlayShortcutHint ?? true
                appSettings?.setShowOverlayShortcutHint(!current)
                if current {
                    // 选择不再显示左下角提示后顺手收起速查卡并告知随时可按 ? 再次打开。
                    isShortcutCheatSheetVisible = false
                    ToastPresenter.show(
                        AnShotLocalization.isEnglish
                            ? "Hint hidden (press ? anytime for shortcuts)"
                            : "已隐藏底部提示（随时按 ? 查看快捷键）",
                        on: window?.screen
                    )
                } else {
                    needsDisplay = true
                }
            case .cheatSheetBody:
                break
            }
            updateCursor(at: point)
            return
        }

        // 速查卡展开时点击画布其余任意处先自动收起。
        if isShortcutCheatSheetVisible {
            isShortcutCheatSheetVisible = false
        }

        // 点击编号数字输入框外部时自动提交数字编辑。
        if let numField = numberingEditorField, !numField.frame.contains(point) {
            commitNumberingEditing()
        }

        // 点击输入控件之外时先结束编辑（与常见文本输入行为一致）。
        if editorState?.isEditingText == true, !isPointInTextEditor(point) {
            commitTextEditing()
        }

        // 静默首帧下双击空白处：快捷选中整屏并确认。
        if effectiveSelection == nil, !isSelectionConfirmed, event.clickCount >= 2,
           bounds.width >= decoration.minimumSelectionSize,
           bounds.height >= decoration.minimumSelectionSize {
            selectionRect = bounds
            onSelectionChanged?(bounds)
            onSelectionCommitted?(bounds)
            return
        }

        // 候选选区上的按下：先不做决定。
        if let selection = effectiveSelection,
           selection.contains(point),
           !isSelectionConfirmed {
            pendingCandidate = (selection, currentDetectionTarget)
            interaction = .pending(anchor: point)
            NSCursor.crosshair.set()
            return
        }

        // 确认态下按住 Space 拖动选区内部：随时平移整个选区（无论当前使用何种绘图工具）。
        if isSelectionConfirmed, isSpaceKeyPressed,
           let selection = effectiveSelection, selection.contains(point) {
            interaction = .moving(
                grabOffset: CGPoint(x: point.x - selection.minX, y: point.y - selection.minY)
            )
            NSCursor.closedHand.set()
            return
        }

        // 绘制优先 + 无缝直编（确认态全工具统一生效，判定顺序与 `updateCursor` 严格一致）：
        // 1) 命中当前选中标注的控制手柄（不受选区边界裁切，保证贴边控点 360° 可拖）；
        // 2) 选区内双击文字 / 编号直接就地编辑；
        // 3) 命中可直接拖动的标注（刚画好/已选中的标注含空心框内部、非背景型已有标注、或按住 ⌘/⌃）直接选中并平移；
        // 4) 命中截图选区 8 个边角缩放手柄（即使在绘图工具下也可顺手微调截图边界）；
        // 5) 选区内其余区域：绘图工具新建标注，指针工具拖动选区；
        // 6) 选区外暗区：已有标注时仅取消选中并保护原选区，尚无标注时进入 `.pendingRecreate` 防误点清空。
        if let selection = effectiveSelection, isSelectionConfirmed {
            // 尺寸胶囊右侧的圆角调节徽章：单击循环常用档位（0 → 8 → 12 → 16 → 24）。
            // 徽章位于选区外侧、与手柄/标注热区不重叠；先于尺寸胶囊拖动判定，
            // 否则点徽章会被当成平移选区的起手。不依赖 editorState，诊断视图同样可调。
            if let badgeRect = cornerBadgeRect(), badgeRect.contains(point) {
                isDraggingCornerBadge = true
                cycleExportCornerRadius()
                return
            }

            if let editorState {
                if let annoHandle = annotationControlHandle(at: point) {
                    editorState.beginEditTransaction()
                    interaction = .resizingAnnotation(handle: annoHandle)
                    return
                }

                let inSelection = selection.contains(point)
                if inSelection, event.clickCount >= 2 {
                    if beginEditingExistingText(at: point) { return }
                    if beginEditingExistingNumbering(at: point) { return }
                }

                let pixel = pixelPoint(from: point)
                let tolerance = Double(Self.annotationHitTolerance) * Double(backdropScale)
                let flags = event.modifierFlags
                let forceMove = flags.contains(.command) || flags.contains(.control)

                if inSelection || editorState.hasSelectedAnnotation,
                   let moveTarget = editorState.directMoveTarget(
                       at: pixel,
                       tolerance: tolerance,
                       forceMove: forceMove
                   ) {
                    editorState.selectAnnotation(id: moveTarget.id)
                    toolbar.expandPanelForInteraction()
                    editorState.beginEditTransaction()
                    interaction = .movingAnnotation(lastPixel: pixel)
                    NSCursor.closedHand.set()
                    return
                }

                // 选区 8 个调整手柄：未命中标注控点及可直接拖动标注时，绘图工具下也可直接缩放截图选区。
                if let hit = handle(at: point, in: selection) {
                    resizingInitialRect = selection
                    interaction = .resizing(handle: hit)
                    SelectionCursor.cursor(for: hit).set()
                    return
                }

                // 选区外侧「尺寸胶囊」平移把手（严格在选区边角缩放手柄之后，绝不抢占改选区大小）：
                // 任意标注工具下按住尺寸胶囊即可直接平移整个截图框，无需切回指针或按住 Space。
                if let labelRect = sizeLabelDragRect(), labelRect.contains(point) {
                    isDraggingSizeLabel = true
                    interaction = .moving(
                        grabOffset: CGPoint(x: point.x - selection.minX, y: point.y - selection.minY)
                    )
                    NSCursor.closedHand.set()
                    return
                }

                if inSelection {
                    if editorState.tool == .pointer {
                        editorState.clearAnnotationSelection()
                        // 指针态双击选区内空白直接复制完成。
                        if event.clickCount >= 2 {
                            performExport(.copy)
                            return
                        }
                        interaction = .moving(
                            grabOffset: CGPoint(x: point.x - selection.minX, y: point.y - selection.minY)
                        )
                        NSCursor.closedHand.set()
                        return
                    }

                    // 绘图工具下双击空白区域（未命中任何标注，且非文字/编号工具）直接复制完成。
                    let hitExisting = editorState.annotation(at: pixel, tolerance: tolerance)
                    if event.clickCount >= 2, hitExisting == nil, editorState.tool != .text, editorState.tool != .numbering {
                        performExport(.copy)
                        return
                    }

                    if editorState.tool == .text {
                        guard !editorState.isEditingText else { return }
                        toolbar.collapsePanelForDrawing()
                        editorState.clearAnnotationSelection()
                        editorState.beginTextEditing(at: pixel)
                        syncTextEditor()
                        return
                    }

                    if editorState.tool.isDraggable {
                        // 记录潜在点击选中目标：若松手位移 < 3pt 则不建空草稿而是选中已有标注。
                        if let hitExisting {
                            pendingDrawingHitAnnotationID = hitExisting.id
                            pendingDrawingDownPoint = point
                        }
                        editorState.beginDraft(at: pixel, scaleFactor: backdropScale)
                        return
                    }
                } else {
                    // 点击已确认选区外暗区：先取消标注选中；若已有标注则锁定选区防误清，无标注时允许拖动重框。
                    editorState.clearAnnotationSelection()
                    if !editorState.annotations.isEmpty {
                        // 记下暗区按下点：用户若继续拖动（超过 6pt），
                        // `mouseDragged` 会给一次「为什么拖不动」的温和提示。
                        // 选区本身保持不动——已有标注时重框必须先撤销，
                        // 否则一次误拖就会连标注带选区一起丢掉。
                        lockedSelectionPressOrigin = point
                        updateCursor(at: point)
                        return
                    }
                    interaction = .pendingRecreate(anchor: point, previousSelection: selection)
                    NSCursor.crosshair.set()
                    return
                }
            } else {
                // 无编辑器（如早期诊断视图）保留原有选区手柄/移动/重框路径。
                if let hit = handle(at: point, in: selection) {
                    resizingInitialRect = selection
                    interaction = .resizing(handle: hit)
                    SelectionCursor.cursor(for: hit).set()
                    return
                }
                if selection.contains(point) {
                    interaction = .moving(
                        grabOffset: CGPoint(x: point.x - selection.minX, y: point.y - selection.minY)
                    )
                    NSCursor.closedHand.set()
                    return
                }
            }
        }

        // 其余位置（无选区或未确认候选之外）开始新建选区。
        interaction = .creating(anchor: point)
        NSCursor.crosshair.set()
        selectionRect = CGRect(origin: point, size: .zero)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = SelectionGeometry.clamp(convert(event.locationInWindow, from: nil), to: bounds)

        if updateRecordingPick(at: point) { return }
        if isWindowPickerMode { return }
        if isRecordSetupActive {
            guard recordSetupScopeKind == .region else { return }
            let isShiftPressed = event.modifierFlags.contains(.shift)
            switch interaction {
            case .moving(let grabOffset):
                guard let current = selectionRect else { return }
                let moved = CGRect(
                    origin: CGPoint(x: point.x - grabOffset.x, y: point.y - grabOffset.y),
                    size: current.size
                )
                let clamped = SelectionGeometry.clamp(moved, to: bounds)
                selectionRect = clamped
                onRecordSetupRegionChanged?(clamped)
            case .resizing(let handle):
                guard let current = selectionRect else { return }
                var resized = SelectionGeometry.resizedRect(
                    current,
                    handle: handle,
                    to: point,
                    minimumSize: decoration.minimumSelectionSize
                )
                if isShiftPressed, SelectionHandleLayout.isCorner(handle),
                   let initial = resizingInitialRect, initial.height > 0 {
                    let aspect = initial.width / initial.height
                    resized = Self.aspectConstrainedResizedRect(
                        resized,
                        anchorRect: initial,
                        handle: handle,
                        aspect: aspect,
                        minimumSize: decoration.minimumSelectionSize,
                        in: bounds
                    )
                }
                selectionRect = resized
                onRecordSetupRegionChanged?(resized)
            default:
                break
            }
            return
        }

        // 已有标注时在选区外暗区按下并继续拖拽：选区保持锁定（不重框），
        // 但 6pt 之后给出一次解释性提示——用户拖不动时会以为覆盖层卡死了。
        // 阈值取 6pt 而不是手势阈值 4pt：把「按住时的轻微手抖」排除在外，
        // 只有明确拖拽意图才弹；`didShowLockedSelectionHint` 保证一次会话最多一条。
        if let origin = lockedSelectionPressOrigin,
           hypot(point.x - origin.x, point.y - origin.y) > 6,
           !didShowLockedSelectionHint {
            didShowLockedSelectionHint = true
            ToastPresenter.show(
                "已有标注：拖动手柄可微调选区，重框请先撤销标注",
                on: window?.screen
            )
        }

        let isShiftPressed = event.modifierFlags.contains(.shift)

        switch interaction {
        case .idle:
            // 绘制模式下的拖拽不改变选区，只更新未提交的草稿；将点夹在当前选区内，防止标注越界画进暗区。
            if editorState?.hasDraft == true {
                toolbar.collapsePanelForDrawing()
                let clampedPoint = effectiveSelection.map { SelectionGeometry.clamp(point, to: $0) } ?? point
                editorState?.updateDraft(to: pixelPoint(from: clampedPoint), isShiftPressed: isShiftPressed)
            }
            return

        case .movingAnnotation(let lastPixel):
            let current = pixelPoint(from: point)
            let delta = PixelPoint(x: current.x - lastPixel.x, y: current.y - lastPixel.y)
            guard delta != PixelPoint.zero else { return }
            toolbar.collapsePanelForDrawing()
            editorState?.moveSelected(by: delta)
            interaction = .movingAnnotation(lastPixel: current)
            return

        case .resizingAnnotation(let handle):
            toolbar.collapsePanelForDrawing()
            editorState?.updateSelectedControlHandle(
                handle,
                to: pixelPoint(from: point),
                isShiftPressed: isShiftPressed
            )
            return

        case .pending(let anchor):
            let dx = point.x - anchor.x
            let dy = point.y - anchor.y
            guard hypot(dx, dy) >= pendingDragThreshold else { return }
            interaction = .creating(anchor: anchor)
            let target = Self.constrainedSelectionPoint(point, from: anchor, in: bounds, isShiftPressed: isShiftPressed)
            selectionRect = SelectionGeometry.normalizedRect(from: anchor, to: target)
            selectionGestureChangedGeometry = true

        case .pendingRecreate(let anchor, let previousSelection):
            let dx = point.x - anchor.x
            let dy = point.y - anchor.y
            guard hypot(dx, dy) >= pendingDragThreshold else { return }
            preCreatingSelectionRect = previousSelection
            interaction = .creating(anchor: anchor)
            let target = Self.constrainedSelectionPoint(point, from: anchor, in: bounds, isShiftPressed: isShiftPressed)
            selectionRect = SelectionGeometry.normalizedRect(from: anchor, to: target)
            selectionGestureChangedGeometry = true

        case .creating(let anchor):
            let target = Self.constrainedSelectionPoint(point, from: anchor, in: bounds, isShiftPressed: isShiftPressed)
            selectionRect = SelectionGeometry.normalizedRect(from: anchor, to: target)
            selectionGestureChangedGeometry = true

        case .moving(let grabOffset):
            guard let current = selectionRect else { return }
            let moved = CGRect(
                origin: CGPoint(x: point.x - grabOffset.x, y: point.y - grabOffset.y),
                size: current.size
            )
            selectionRect = SelectionGeometry.clamp(moved, to: bounds)
            selectionGestureChangedGeometry = true

        case .resizing(let handle):
            guard let current = selectionRect else { return }
            var resized = SelectionGeometry.resizedRect(
                current,
                handle: handle,
                to: point,
                minimumSize: decoration.minimumSelectionSize
            )
            // Shift 等比缩放选区：拖动四角手柄时严格保持起始选区宽高比。
            if isShiftPressed, SelectionHandleLayout.isCorner(handle),
               let initial = resizingInitialRect, initial.height > 0 {
                let aspect = initial.width / initial.height
                resized = Self.aspectConstrainedResizedRect(
                    resized,
                    anchorRect: initial,
                    handle: handle,
                    aspect: aspect,
                    minimumSize: decoration.minimumSelectionSize,
                    in: bounds
                )
            }
            selectionRect = resized
            selectionGestureChangedGeometry = true
        }

        updateLoupe(at: point)

        if let selection = effectiveSelection {
            onSelectionChanged?(selection)
        }
    }

    /// 选区四角手柄按 `Shift` 等比缩放时的矩形约束（以对角锚点为固定基准）。
    static func aspectConstrainedResizedRect(
        _ proposed: CGRect,
        anchorRect: CGRect,
        handle: SelectionHandle,
        aspect: CGFloat,
        minimumSize: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        guard aspect > 0 else { return proposed }
        let anchorX = handle.movesLeftEdge ? anchorRect.maxX : anchorRect.minX
        let anchorY = handle.movesTopEdge ? anchorRect.maxY : anchorRect.minY

        let widthFromHeight = proposed.height * aspect
        var width: CGFloat
        var height: CGFloat
        if proposed.width >= widthFromHeight {
            width = max(minimumSize, proposed.width)
            height = max(minimumSize, width / aspect)
        } else {
            height = max(minimumSize, proposed.height)
            width = max(minimumSize, height * aspect)
        }

        let maxW = handle.movesLeftEdge ? (anchorX - bounds.minX) : (bounds.maxX - anchorX)
        let maxH = handle.movesTopEdge ? (anchorY - bounds.minY) : (bounds.maxY - anchorY)
        let scale = min(1, maxW / max(1, width), maxH / max(1, height))
        width = max(minimumSize, width * scale)
        height = max(minimumSize, height * scale)

        let originX = handle.movesLeftEdge ? (anchorX - width) : anchorX
        let originY = handle.movesTopEdge ? (anchorY - height) : anchorY
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    override func mouseUp(with event: NSEvent) {
        // 圆角徽章的按压结束：只清高亮，不进入选区/标注收尾逻辑（按下时已完成步进）。
        if isDraggingCornerBadge {
            isDraggingCornerBadge = false
            updateCursor(at: convert(event.locationInWindow, from: nil))
            return
        }

        if recordingPick.consumeGestureDown() {
            if recordingPick.isActive {
                let point = convert(event.locationInWindow, from: nil)
                let target: DetectionTarget?
                if recordingPick.kind == .window,
                   recordingPickWindowIndex < recordingPickWindowCandidates.count,
                   recordingPickWindowCandidates[recordingPickWindowIndex].rect.contains(point) {
                    // 保留用户按 Tab 穿透选中的底层窗口，避免 mouseUp 退回顶层窗口。
                    target = recordingPick.accept(recordingPickWindowCandidates[recordingPickWindowIndex])
                } else {
                    target = recordingPick.accept(hitTarget(at: point))
                }
                logger.notice("""
                    recording pick: click at \(NSStringFromPoint(point), privacy: .public) \
                    target=\(target?.title ?? "nil", privacy: .public)
                    """)
                if let target {
                    onRecordingPickCommit?(target)
                }
            }
            return
        }

        if isRecordSetupActive {
            if let editorState, editorState.hasDraft {
                editorState.discardDraft()
            }
            if case .moving = interaction {
                interaction = .idle
                resizingInitialRect = nil
                if let selection = selectionRect {
                    onRecordSetupRegionChanged?(selection)
                    onSelectionChanged?(selection)
                }
            } else if case .resizing = interaction {
                interaction = .idle
                resizingInitialRect = nil
                if let selection = selectionRect {
                    onRecordSetupRegionChanged?(selection)
                    onSelectionChanged?(selection)
                }
            }
            return
        }

        // 独立窗体模式：单击即捕获当前高亮窗口，按住 `⌥` 反转阴影设置。
        if isWindowPickerMode {
            let point = convert(event.locationInWindow, from: nil)
            if windowPickerCandidates.isEmpty {
                updateWindowPicker(at: point, resetIndex: true)
            }
            if windowPickerIndex < windowPickerCandidates.count {
                let target = windowPickerCandidates[windowPickerIndex]
                onWindowPickerCommit?(target, event.modifierFlags.contains(.option))
            } else {
                NSSound.beep()
            }
            return
        }

        // 拖动标注或控制手柄：松手时将整段连续改动合并提交为单条撤销记录。
        switch interaction {
        case .movingAnnotation, .resizingAnnotation:
            editorState?.commitEditTransaction()
            interaction = .idle
            updateCursor(at: convert(event.locationInWindow, from: nil))
            return
        default:
            break
        }

        let point = convert(event.locationInWindow, from: nil)

        // 绘制优先 + 无缝直编：绘图工具下单击位移 < 3pt 且按下时命中了已有标注 → 丢弃空草稿并选中该标注。
        if let editorState, editorState.hasDraft {
            if let hitID = pendingDrawingHitAnnotationID,
               let downPoint = pendingDrawingDownPoint,
               hypot(point.x - downPoint.x, point.y - downPoint.y) < 3 {
                pendingDrawingHitAnnotationID = nil
                pendingDrawingDownPoint = nil
                editorState.discardDraft()
                editorState.selectAnnotation(id: hitID)
                toolbar.expandPanelForInteraction()
                updateCursor(at: point)
                return
            }
            pendingDrawingHitAnnotationID = nil
            pendingDrawingDownPoint = nil

            if effectiveSelection == nil {
                editorState.discardDraft()
            } else if !editorState.commitDraft() {
                // 空白处轻点（未拖出有效新标注）：清除当前选中态，避免残留虚线框。
                editorState.clearAnnotationSelection()
            }
            updateCursor(at: point)
            return
        }

        let wasPending: Bool = {
            if case .pending = interaction { return true }
            return false
        }()
        let wasPendingRecreate: Bool = {
            if case .pendingRecreate = interaction { return true }
            return false
        }()
        let wasCreating = isCreating
        let previousConfirmedSelection = preCreatingSelectionRect
        preCreatingSelectionRect = nil
        resizingInitialRect = nil
        isDraggingSizeLabel = false
        lockedSelectionPressOrigin = nil
        interaction = .idle
        updateCursor(at: point)
        updateLoupe(at: point)

        if wasPendingRecreate {
            return
        }

        if wasPending {
            pendingCandidate = nil
            editorState?.confirmSelection()
            if let confirmed = effectiveSelection {
                onSelectionCommitted?(confirmed)
            }
            return
        }

        guard let selection = effectiveSelection,
              selection.width >= decoration.minimumSelectionSize,
              selection.height >= decoration.minimumSelectionSize else {
            if wasCreating {
                if let candidate = pendingCandidate {
                    selectionRect = candidate.rect
                    currentDetectionTarget = candidate.target
                    pendingCandidate = nil
                    onSelectionChanged?(candidate.rect)
                } else if let previousConfirmedSelection {
                    selectionRect = previousConfirmedSelection
                    onSelectionChanged?(previousConfirmedSelection)
                } else {
                    selectionRect = nil
                    onSelectionChanged?(nil)
                }
            }
            return
        }

        if selectionGestureChangedGeometry {
            // 用户亲手改过几何，识别身份随即失效；语义胶囊不能继续挂着旧标题。
            currentDetectionTarget = nil
            detectionTitle = nil
            detectionLayerName = nil
        }
        pendingCandidate = nil
        onSelectionChanged?(selection)
        onSelectionCommitted?(selection)
    }

    override func rightMouseDown(with event: NSEvent) {
        if recordingPick.isActive {
            endRecordingTargetPick()
            onRecordingPickCancel?()
            return
        }
        if isRecordSetupActive {
            onRecordSetupCancel?()
            return
        }

        // 无缝直编：任意工具下右击已有标注均弹出层级/复制/删除上下文菜单。
        let point = convert(event.locationInWindow, from: nil)
        if let editorState,
           isSelectionConfirmed,
           let selection = effectiveSelection,
           selection.contains(point) {
            let pixel = pixelPoint(from: point)
            let tolerance = Double(Self.annotationHitTolerance) * Double(backdropScale)
            if editorState.selectAnnotation(at: pixel, tolerance: tolerance) {
                presentAnnotationContextMenu(for: event)
                return
            }
        }

        requestCancel(source: .rightClick)
    }

    /// 精确滚动换挡冷却判定。
    ///
    /// 只有触控板/妙控鼠标这类连续设备才需要：它们一次轻扫会送出成串高频 delta，
    /// 累积阈值瞬间被反复越过。80ms 内只允许换一档，手感从「滑过头」
    /// 变成「一格一格推进」。外接鼠标滚轮的单个 discrete 事件不经过这里，
    /// 因此不会丢跟手感。
    func canStepWheelNow() -> Bool {
        let now = ContinuousClock.now
        if let last = lastWheelStepInstant, now - last < Self.scrollStepCooldown {
            return false
        }
        lastWheelStepInstant = now
        return true
    }

    /// 滚轮交互：
    /// - 未确认选区悬停时：沿层级链逐层放大/缩小吸附范围（如 按钮 ↔ 卡片 ↔ 面板 ↔ 窗口 ↔ 当前整屏）；
    /// - 已确认选区时：有选中标注调整其线宽/字号/模糊强度/压暗度/半径，无选中调整当前工具默认参数；
    /// - 独立图片/长截图滚动编辑窗内：普通滚轮交由 `NSScrollView` 浏览长图，按住 `⌥ + 滚轮` 调参。
    override func scrollWheel(with event: NSEvent) {
        if enclosingScrollView != nil, !event.modifierFlags.contains(.option) {
            // 滚动编辑窗里浏览长图的惯性滚动是用户想要的，照常交给 NSScrollView；
            // 只有「调参」路径需要过滤惯性事件（见下方入口闸门）。
            super.scrollWheel(with: event)
            return
        }

        // 触控板惯性阶段一律忽略：手指离开后的余波不是新手势，
        // 若照常响应，一次轻扫会连续跨过 控件 → 窗口 → 全屏，
        // 或把线宽/压暗度连推多档。
        guard !Self.shouldIgnoreScrollEvent(momentumPhase: event.momentumPhase) else { return }
        if event.phase == .ended || event.phase == .cancelled {
            wheelDeltaAccumulator = 0
            cornerBadgeWheelAccumulator = 0
        }

        // 圆角徽章滚轮微调：2pt 一档、范围 0...48。
        // 判定放在层级识别之前：徽章是选区级控件，指针落在它上面时滚轮意图明确，
        // 不应再触发「扩大吸附范围」或画布参数调整。
        if isSelectionConfirmed,
           !isInteracting,
           !isRecordSetupActive,
           !recordingPick.isActive,
           let badgeRect = cornerBadgeRect(),
           badgeRect.contains(convert(event.locationInWindow, from: nil)) {
            let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
            guard delta != 0 else { return }
            let direction: Double
            if event.hasPreciseScrollingDeltas {
                cornerBadgeWheelAccumulator += delta
                guard abs(cornerBadgeWheelAccumulator) >= 12 else { return }
                guard canStepWheelNow() else { return }
                direction = cornerBadgeWheelAccumulator > 0 ? 1 : -1
                cornerBadgeWheelAccumulator = 0
            } else {
                cornerBadgeWheelAccumulator = 0
                direction = delta > 0 ? 1 : -1
            }
            stepExportCornerRadius(by: direction)
            return
        }

        // 未确认候选态：滚轮在 AX 控件层级链上逐层扩大 / 缩小吸附范围。
        if !isSelectionConfirmed,
           !isInteracting,
           !isWindowPickerMode,
           !isRecordSetupActive,
           !recordingPick.isActive,
           let session = detectionSession,
           session.controlHierarchyCount > 1 {
            let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 10)
            guard abs(rawDelta) > 0.01 else { return }
            let stepDirection: Double?
            if event.hasPreciseScrollingDeltas {
                wheelDeltaAccumulator += rawDelta
                guard abs(wheelDeltaAccumulator) >= 14 else { return }
                // 攒够位移后仍要等冷却结束才换挡：高频 delta 在阈值附近反复越线，
                // 没有冷却就会一步跨过好几层。
                guard canStepWheelNow() else { return }
                stepDirection = wheelDeltaAccumulator > 0 ? 1.0 : -1.0
                wheelDeltaAccumulator = 0
            } else {
                stepDirection = rawDelta > 0 ? 1.0 : -1.0
            }
            if let dir = stepDirection,
               let nextTarget = session.stepControlHierarchy(expand: dir > 0) {
                applyDetectionTarget(nextTarget)
            }
            return
        }

        guard let editorState,
              isSelectionConfirmed,
              !isRecordSetupActive,
              !recordingPick.isActive,
              !editorState.isEditingText,
              numberingEditorField == nil else {
            super.scrollWheel(with: event)
            return
        }

        let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 10)
        guard abs(rawDelta) > 0.01 else { return }

        if event.hasPreciseScrollingDeltas {
            wheelDeltaAccumulator += rawDelta
            let threshold: CGFloat = 10
            guard abs(wheelDeltaAccumulator) >= threshold else { return }
            // 与层级切换共用同一份冷却：两处都是「一次手势只吃一档」。
            guard canStepWheelNow() else { return }
            let step = wheelDeltaAccumulator > 0 ? 1.0 : -1.0
            wheelDeltaAccumulator = 0
            _ = editorState.adjustParameterByScrollWheel(delta: step, scaleFactor: backdropScale)
        } else {
            let step = rawDelta > 0 ? 1.0 : -1.0
            _ = editorState.adjustParameterByScrollWheel(delta: step, scaleFactor: backdropScale)
        }
    }

    /// 弹出选中标注的层级与操作上下文菜单。
    func presentAnnotationContextMenu(for event: NSEvent) {
        let menu = NSMenu(title: "标注操作")
        let bringToFront = NSMenuItem(
            title: "置于顶层",
            action: #selector(contextBringToFront),
            keyEquivalent: ""
        )
        bringToFront.target = self
        let sendToBack = NSMenuItem(
            title: "置于底层",
            action: #selector(contextSendToBack),
            keyEquivalent: ""
        )
        sendToBack.target = self
        let duplicate = NSMenuItem(
            title: "复制标注",
            action: #selector(contextDuplicateAnnotation),
            keyEquivalent: "d"
        )
        duplicate.keyEquivalentModifierMask = [.command]
        duplicate.target = self
        let delete = NSMenuItem(
            title: "删除标注",
            action: #selector(contextDeleteAnnotation),
            keyEquivalent: ""
        )
        delete.target = self

        menu.addItem(bringToFront)
        menu.addItem(sendToBack)
        menu.addItem(.separator())
        menu.addItem(duplicate)
        menu.addItem(delete)
        // 若当前承载窗口为 `.screenSaver`（1000），弹菜单期间临时降至 `.popUpMenu - 1`（100，
        // 仍远高于菜单栏 24 与 Dock 20），确保右键菜单稳稳浮在覆盖层上方不被遮挡，关闭后立刻还原。
        let hostWindow = self.window
        let previousLevel = hostWindow?.level
        let popUpFloor = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        if let hostWindow, hostWindow.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
            hostWindow.level = popUpFloor
        }
        defer {
            if let hostWindow, let previousLevel {
                hostWindow.level = previousLevel
            }
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc func contextBringToFront() {
        _ = editorState?.bringSelectedToFront()
    }

    @objc func contextSendToBack() {
        _ = editorState?.sendSelectedToBack()
    }

    @objc func contextDuplicateAnnotation() {
        _ = editorState?.duplicateSelected()
    }

    @objc func contextDeleteAnnotation() {
        _ = editorState?.deleteSelected()
    }

    /// Shift 拖拽新建选区时的正方形约束，限制在视图边界内。
    static func constrainedSelectionPoint(
        _ point: CGPoint,
        from anchor: CGPoint,
        in bounds: CGRect,
        isShiftPressed: Bool
    ) -> CGPoint {
        guard isShiftPressed else { return point }
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        let rawSide = max(abs(dx), abs(dy))
        let maxWidth = dx >= 0 ? (bounds.maxX - anchor.x) : (anchor.x - bounds.minX)
        let maxHeight = dy >= 0 ? (bounds.maxY - anchor.y) : (anchor.y - bounds.minY)
        let side = min(rawSide, max(0, min(maxWidth, maxHeight)))
        return CGPoint(
            x: anchor.x + (dx >= 0 ? side : -side),
            y: anchor.y + (dy >= 0 ? side : -side)
        )
    }

    // MARK: - 键盘事件

    override func keyDown(with event: NSEvent) {
        // 选取目标与录制准备阶段的键盘归属。
        //
        // 截图语义里的回车是「拷贝并结束会话」，在面板开着时误按一下就会把
        // 整个会话截掉，所以这里要把输入接管过来：
        // - 选取中：只接受 ESC（取消选取），其余全部吞掉
        // - 准备中：ESC 取消准备；回车交由面板按其「可开始」状态处理
        if recordingPick.isActive {
            if event.keyCode == 53 {
                endRecordingTargetPick()
                onRecordingPickCancel?()
            } else if event.keyCode == 48, recordingPick.kind == .window {
                // Tab / ⇧Tab 穿透叠放窗口
                let step = event.modifierFlags.contains(.shift) ? -1 : 1
                cycleRecordingPickWindowCandidate(step: step)
            }
            return
        }
        if isRecordSetupActive {
            switch event.keyCode {
            case 53:
                onRecordSetupCancel?()
            case 36, 76:
                let flags = event.modifierFlags.intersection([.option, .shift, .command, .control])
                if flags == .option, let quickStart = onRecordSetupQuickStart {
                    quickStart(.quick, true)
                } else if flags == .shift, let quickStart = onRecordSetupQuickStart {
                    quickStart(.studio, false)
                } else {
                    onRecordSetupConfirm?()
                }
            default:
                break
            }
            return
        }

        // 文字编辑或编号数字编辑期间键盘归输入控件。
        if editorState?.isEditingText == true || numberingEditorField != nil {
            if event.keyCode == 53, numberingEditorField != nil {
                cancelNumberingEditing()
                return
            }
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags
        let hasCommandLike = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)

        // 49 = Space：
        // - 未确认选区态（非拖拽）：在「区域框选」与「独立窗体捕获」之间切换；
        // - 已确认选区态：按住空格进入临时抓手平移选区（不打断当前标注工具）。
        if event.keyCode == 49, !hasCommandLike, !event.isARepeat {
            if !isSelectionConfirmed, !isInteracting {
                let next = !isWindowPickerMode
                isWindowPickerMode = next
                onWindowPickerModeChanged?(next)
                if next, let window {
                    let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    updateWindowPicker(at: mousePoint, resetIndex: true)
                    NSCursor.pointingHand.set()
                } else {
                    clearPreviewCandidate()
                    if let window {
                        let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                        updateCursor(at: mousePoint)
                        updateDetection(at: mousePoint)
                        updateLoupe(at: mousePoint)
                    }
                }
                return
            }
            if isSelectionConfirmed {
                isSpaceKeyPressed = true
                if let window {
                    let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    updateCursor(at: mousePoint)
                }
                return
            }
        }

        // 48 = Tab：独立窗体模式下在光标下方全部叠放窗口间循环穿透（⇧Tab 反向）。
        if event.keyCode == 48, isWindowPickerMode, !hasCommandLike {
            _ = cycleWindowPickerCandidate(reverse: flags.contains(.shift))
            return
        }

        // 窗体模式下回车直接捕获当前高亮窗口。
        if isWindowPickerMode, (event.keyCode == 36 || event.keyCode == 76) {
            if windowPickerIndex < windowPickerCandidates.count {
                onWindowPickerCommit?(windowPickerCandidates[windowPickerIndex], flags.contains(.option))
            } else {
                NSSound.beep()
            }
            return
        }

        // 速查卡展开时按 Esc 优先收起速查卡，不误退出截图。
        if isShortcutCheatSheetVisible, event.keyCode == 53 {
            isShortcutCheatSheetVisible = false
            return
        }

        // `?`（含中文输入法下 `？`）切换完整快捷键速查卡。
        if !flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
           let chars = event.characters, chars == "?" || chars == "？" {
            // 窗体选择 / 录制准备 / 文本输入等场景确实抑制速查卡：
            // 直接忽略而不是翻转可见状态，避免退出该模式后速查卡延迟弹出。
            guard !isShortcutCheatSheetSuppressed else { return }
            isShortcutCheatSheetVisible.toggle()
            return
        }

        // Delete / Backspace 删除选中的标注（任意工具下只要有选中即生效）。
        if let editorState, editorState.hasSelectedAnnotation,
           event.keyCode == 51 || event.keyCode == 117 {
            editorState.deleteSelected()
            return
        }

        #if DEBUG
        let exportKeyCode = event.keyCode == 36 || event.keyCode == 76
        let isCommandS = flags.contains(.command)
            && event.charactersIgnoringModifiers?.lowercased() == "s"
        let isCommandC = flags.contains(.command)
            && event.charactersIgnoringModifiers?.lowercased() == "c"
        if exportKeyCode || isCommandS || isCommandC {
            logger.notice("""
                overlay keyDown: keyCode=\(event.keyCode, privacy: .public) \
                chars=\(event.charactersIgnoringModifiers ?? "-", privacy: .public) \
                editingText=\(self.editorState?.isEditingText == true, privacy: .public)
                """)
        }
        #endif

        // 专职取色键：C 复制 #HEX，⇧C 复制 RGB(r, g, b)（已解除与曲线箭头快捷键的冲突）。
        if !hasCommandLike,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyColorUnderPointer(asRGB: flags.contains(.shift))
            return
        }

        // 命令识别与执行分开：识别在 `OverlayKeyCommand`（纯查表，可独立断言），
        // 这里只做执行。上面几段已经决定了「键盘属于谁」，到这里仍是本视图的。
        guard let command = OverlayKeyCommand.parse(event) else {
            super.keyDown(with: event)
            return
        }
        guard command == .cancel || editorState != nil else {
            super.keyDown(with: event)
            return
        }
        performCommand(command)
    }

    override func resignFirstResponder() -> Bool {
        clearSpaceKeyState()
        return super.resignFirstResponder()
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49, isSpaceKeyPressed {
            isSpaceKeyPressed = false
            if let window {
                let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                updateCursor(at: mousePoint)
            }
            return
        }
        super.keyUp(with: event)
    }

    /// 取色复制使用的采样选择：只有在放大镜确实可见、且缓存样本的像素坐标
    /// 与当前指针换算出的像素一致时才复用缓存；其余情况一律按当前指针实时采样。
    ///
    /// 提到静态方法是为了让单元测试能直接锁住「过期缓存不得复用」这条规则，
    /// 不必驱动真实鼠标位置（`mouseLocationOutsideOfEventStream` 在测试里不可控）。
    static func copyColorSample(
        from backdrop: CGImage,
        at viewPoint: CGPoint,
        scaleFactor: CGFloat,
        isLoupeVisible: Bool,
        cachedSample: LoupeSample?
    ) -> LoupeSample? {
        if isLoupeVisible,
           let cachedSample,
           let coord = OverlayLoupeSampler.pixelCoordinate(
               for: viewPoint,
               scaleFactor: scaleFactor,
               backdropWidth: backdrop.width,
               backdropHeight: backdrop.height
           ),
           cachedSample.pixelX == coord.x,
           cachedSample.pixelY == coord.y {
            return cachedSample
        }
        return OverlayLoupeSampler.sample(
            from: backdrop,
            at: viewPoint,
            scaleFactor: scaleFactor
        )
    }

    /// 按给定视图坐标采样并返回可复制的色值文案（`C` / `⇧C` 与单元测试共用同一入口）。
    func colorTextUnderPointer(at viewPoint: CGPoint, asRGB: Bool) -> String? {
        guard let backdrop else { return nil }
        guard let sample = Self.copyColorSample(
            from: backdrop,
            at: viewPoint,
            scaleFactor: backdropScale,
            isLoupeVisible: isLoupeVisible,
            cachedSample: lastLoupeSample
        ) else {
            return nil
        }
        return asRGB ? sample.rgbText : sample.hexString
    }

    /// 候选态取色：复制当前光标下像素的 `#RRGGBB` 或 `RGB(r, g, b)` 色值到剪贴板并弹 Toast。
    func copyColorUnderPointer(asRGB: Bool = false) {
        guard let window else {
            NSSound.beep()
            return
        }
        // 指针位置取实时位置而非放大镜缓存：确认选区后放大镜已经隐藏，
        // 缓存停留在确认那一刻，直接复用会把过期色值复制出去。
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard let text = colorTextUnderPointer(at: point, asRGB: asRGB) else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.setString(text, forType: .string)
        if ok {
            ToastPresenter.show("已复制色值 \(text)", on: window.screen)
        } else {
            NSSound.beep()
        }
    }

    /// 执行一条按键命令。
    func performCommand(_ command: OverlayKeyCommand) {
        guard command == .cancel || editorState != nil else { return }
        // 非微调命令执行前先落盘挂起的键盘微调事务，保证撤销/导出/复制读取到一致历史。
        switch command {
        case .nudge, .resizeSelection:
            break
        default:
            flushPendingNudgeTransaction()
        }
        switch command {
        case .cancel:
            requestCancel(source: .escapeKey)
        case .save:
            performExport(.save)
        case .copy:
            performExport(.copy)
        case .pin:
            performExport(.pin)
        case .selectFullScreen:
            performSelectFullScreen()
        case .duplicate:
            if editorState?.duplicateSelected() != true {
                NSSound.beep()
            }
        case .nudge(let dx, let dy):
            performNudge(dx: dx, dy: dy)
        case .resizeSelection(let dw, let dh):
            performResizeSelection(dw: dw, dh: dh)
        case .undo:
            if let onUndoRequested {
                onUndoRequested()
            } else {
                editorState?.undo()
            }
        case .redo:
            if let onRedoRequested {
                onRedoRequested()
            } else {
                editorState?.redo()
            }
        case .selectTool(let tool):
            // 候选态按单键切工具时自动锁定当前候选选区，无需额外先点一次。
            if !isSelectionConfirmed, let selection = effectiveSelection {
                editorState?.confirmSelection()
                onSelectionCommitted?(selection)
            }
            editorState?.select(tool)
            if tool != .pointer || editorState?.hasSelectedAnnotation == true {
                toolbar.expandPanelForInteraction()
            }
            if colorPicker.isPresented,
               editorState?.style.color(for: tool) == nil {
                dismissColorPanel()
            }
            if let window {
                let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                updateCursor(at: mousePoint)
                updateLoupe(at: mousePoint)
            }
        }
    }

    /// `⌘A`：一键全选当前屏幕并锁定确认（无论当前处于静默首帧、吸附候选或已有局部选区）。
    func performSelectFullScreen() {
        guard !isWindowPickerMode,
              !isRecordSetupActive,
              !recordingPick.isActive,
              bounds.width >= decoration.minimumSelectionSize,
              bounds.height >= decoration.minimumSelectionSize else {
            NSSound.beep()
            return
        }
        commitNumberingEditing()
        detectionSession?.cancelPendingControlLookup()
        detectionSession?.clearControlHierarchy()
        if editorState?.hasDraft == true {
            editorState?.discardDraft()
        }
        interaction = .idle
        pendingCandidate = nil
        preCreatingSelectionRect = nil
        resizingInitialRect = nil
        isDraggingSizeLabel = false
        currentDetectionTarget = nil
        detectionTitle = nil
        detectionLayerName = nil
        lastDetectionDescription = nil

        selectionRect = bounds
        onSelectionChanged?(bounds)
        if let onSelectionCommitted {
            onSelectionCommitted(bounds)
        } else {
            let pixel = CoordinateConversion.pixelRect(fromLogical: bounds, scaleFactor: pixelsPerPoint)
            editorState?.commitSelection(pixel)
        }
        editorState?.confirmSelection()
        refreshToolbar()
        if let window {
            let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            updateCursor(at: mousePoint)
            updateLoupe(at: mousePoint)
        } else {
            loupeView.isHidden = true
            lastLoupeSample = nil
        }
    }

    /// 将键盘连续微调（方向键移动标注或微调选区）合并提交为单条撤销记录。
    func flushPendingNudgeTransaction() {
        nudgeCommitWorkItem?.cancel()
        nudgeCommitWorkItem = nil
        if editorState?.isInEditTransaction == true {
            editorState?.commitEditTransaction()
        }
        if let pendingRect = pendingSelectionNudgeRect {
            pendingSelectionNudgeRect = nil
            onSelectionCommitted?(pendingRect)
        }
    }

    func scheduleNudgeTransactionCommit() {
        nudgeCommitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.flushPendingNudgeTransaction()
        }
        nudgeCommitWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    /// 方向键微调选中标注或当前选区（单位：1px，Shift 为 10px；400ms 内连续按键合并为单条撤销记录）。
    func performNudge(dx: Int, dy: Int) {
        guard let editorState else { return }
        if editorState.hasSelectedAnnotation {
            if !editorState.isInEditTransaction {
                editorState.beginEditTransaction()
            }
            editorState.moveSelected(by: PixelPoint(x: Double(dx), y: Double(dy)))
            scheduleNudgeTransactionCommit()
            return
        }
        guard let selection = effectiveSelection else { return }
        if !isSelectionConfirmed {
            editorState.confirmSelection()
        }
        let scale = max(1, pixelsPerPoint)
        let moved = CGRect(
            x: selection.minX + CGFloat(dx) / scale,
            y: selection.minY + CGFloat(dy) / scale,
            width: selection.width,
            height: selection.height
        )
        let clamped = SelectionGeometry.clamp(moved, to: bounds)
        selectionRect = clamped
        pendingSelectionNudgeRect = clamped
        onSelectionChanged?(clamped)
        scheduleNudgeTransactionCommit()
    }

    /// `⌥ + 方向键`（配 `⇧` 为 5px）精准微调当前选区宽/高（连续按键合并为单条撤销记录）。
    func performResizeSelection(dw: Int, dh: Int) {
        guard let editorState, let selection = effectiveSelection else { return }
        if !isSelectionConfirmed {
            editorState.confirmSelection()
        }
        let scale = max(1, pixelsPerPoint)
        let minSize = decoration.minimumSelectionSize
        let maxW = max(minSize, bounds.maxX - selection.minX)
        let maxH = max(minSize, bounds.maxY - selection.minY)
        let nextWidth = min(max(minSize, selection.width + CGFloat(dw) / scale), maxW)
        let nextHeight = min(max(minSize, selection.height + CGFloat(dh) / scale), maxH)
        let resized = CGRect(
            x: selection.minX,
            y: selection.minY,
            width: nextWidth,
            height: nextHeight
        )
        selectionRect = resized
        pendingSelectionNudgeRect = resized
        onSelectionChanged?(resized)
        scheduleNudgeTransactionCommit()
    }
}
