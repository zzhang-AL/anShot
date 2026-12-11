//
//  TopDockShelfController+TrackingAndKeyboard.swift
//  AnShotUI
//
//  灵动暂存坞悬停防误触、事件驱动指针追踪、内存回收、窗口装配与纯键盘快贴流。
//

import AnShotCore
import AppKit
import ApplicationServices
import QuartzCore

@MainActor
extension TopDockShelfController {

    // MARK: 悬停与防误触修饰键

    /// 检查当前修饰键是否满足防误触要求（未开启防误触时恒为 true）。
    func satisfiesAntiAccidentalModifier(_ flags: NSEvent.ModifierFlags? = nil) -> Bool {
        guard preferences.antiAccidentalTouch else { return true }
        let current = flags ?? modifierFlagsProvider()
        return current.contains(preferences.antiAccidentalModifier.eventFlag)
    }

    func triggerEntered() {
        guard !isMouseInsideTrigger else { return }
        isMouseInsideTrigger = true
        (triggerWindow?.contentView as? ShelfTriggerView)?.setHovered(true)
        guard preferences.isEnabled, preferences.autoHoverExpand, preferences.placement.supportsEdgeHover else { return }

        // 若正在播自动收起动画中途光标重入刘海且满足配合键，直接无缝打断收起、保留速度反弹展开。
        if !isShelfVisible,
            allowsMorphHoverReopen,
            rootView?.isMorphOrCollapseAnimating == true,
            satisfiesAntiAccidentalModifier(),
            NSApp.modalWindow == nil
        {
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
            stopModifierMonitors()
            showShelf()
            return
        }

        if preferences.antiAccidentalTouch {
            let satisfied = satisfiesAntiAccidentalModifier()
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = !satisfied
            if satisfied {
                // 已主动按住配合键移入刘海：意图 100% 明确，0ms 瞬时破出刘海，零拖沓感。
                hoverExpandTimer?.invalidate()
                hoverExpandTimer = nil
                if !isShelfVisible, NSApp.modalWindow == nil {
                    showShelf()
                }
            } else {
                // 未按配合键：绝不误弹，按需挂起轻量修饰键监听器等待用户补按键。
                hoverExpandTimer?.invalidate()
                hoverExpandTimer = nil
                startModifierMonitors()
            }
            return
        }

        (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
        if hoverExpandDelay <= 0 {
            hoverExpandTimer?.invalidate()
            hoverExpandTimer = nil
            if !isShelfVisible, NSApp.modalWindow == nil {
                showShelf()
            }
        } else {
            scheduleHoverExpand(delay: hoverExpandDelay)
        }
    }

    func scheduleHoverExpand(delay: TimeInterval) {
        hoverExpandTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverExpandTimer = nil
                guard self.preferences.isEnabled,
                    self.preferences.autoHoverExpand,
                    self.preferences.placement.supportsEdgeHover,
                    self.isMouseInsideTrigger,
                    !self.isShelfVisible,
                    self.satisfiesAntiAccidentalModifier(),
                    NSApp.modalWindow == nil
                else { return }
                self.showShelf()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverExpandTimer = timer
    }

    func triggerExited() {
        guard isMouseInsideTrigger else { return }
        isMouseInsideTrigger = false
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        stopModifierMonitors()
        (triggerWindow?.contentView as? ShelfTriggerView)?.setHovered(false)
        (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
        guard isShelfVisible,
            preferences.placement.supportsEdgeHover,
            !openedByExplicitAction,
            !isMouseInsidePanel,
            !isPinnedOpen,
            interactionLockCount == 0
        else { return }
        scheduleCollapse()
    }

    /// 仅在鼠标停于刘海且防误触待命时挂载的轻量修饰键监听，移出刘海立刻移除（空闲 0 监听）。
    func startModifierMonitors() {
        guard globalFlagsMonitor == nil, localFlagsMonitor == nil else { return }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleModifierFlagsChanged(flags)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleModifierFlagsChanged(flags)
            }
            return event
        }
    }

    func stopModifierMonitors() {
        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = localFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            localFlagsMonitor = nil
        }
    }

    /// 悬停于刘海期间按下指定配合键 → 立刻从刘海生长展开！
    func handleModifierFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        guard preferences.isEnabled,
            preferences.autoHoverExpand,
            preferences.placement.supportsEdgeHover,
            preferences.antiAccidentalTouch,
            isMouseInsideTrigger,
            !isShelfVisible,
            NSApp.modalWindow == nil
        else { return }
        if satisfiesAntiAccidentalModifier(flags) {
            (triggerWindow?.contentView as? ShelfTriggerView)?.isWaitingForModifier = false
            stopModifierMonitors()
            showShelf()
        }
    }

    func panelEntered() {
        isMouseInsidePanel = true
        openedByExplicitAction = false
        collapseTimer?.invalidate()
        collapseTimer = nil
        // 自动收回动画途中用户反悔把光标移回壳体：立刻无缝打断收起，保留当前瞬时位置与物理速度丝滑弹回。
        if !isShelfVisible,
            allowsMorphHoverReopen,
            rootView?.isMorphOrCollapseAnimating == true,
            preferences.isEnabled,
            !isDiscarded
        {
            showShelf()
        }
    }

    func panelExited() {
        isMouseInsidePanel = false
        rootView?.clearCardHoverStates()
        guard isShelfVisible,
            preferences.placement.supportsEdgeHover,
            !openedByExplicitAction,
            !isPinnedOpen,
            interactionLockCount == 0
        else { return }
        scheduleCollapse()
    }

    // MARK: 零延迟事件驱动指针追踪（静止期 0 唤醒 0 CPU）

    func startMouseMoveMonitors() {
        guard globalMouseMoveMonitor == nil, localMouseMoveMonitor == nil else { return }
        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self else { return }
                // 极速早退：未展开、不在触发区且不在收起形变中途时，鼠标位于其余 95% 办公区直接 1 次矩形判定跳过。
                if !self.isShelfVisible
                    && !self.isMouseInsideTrigger
                    && !(self.allowsMorphHoverReopen && self.rootView?.isMorphOrCollapseAnimating == true)
                    && !self.cachedTriggerHotRect.contains(location)
                {
                    return
                }
                self.handlePointerMoved(to: location)
            }
        }
        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isShelfVisible
                    && !self.isMouseInsideTrigger
                    && !(self.allowsMorphHoverReopen && self.rootView?.isMorphOrCollapseAnimating == true)
                    && !self.cachedTriggerHotRect.contains(location)
                {
                    return
                }
                self.handlePointerMoved(to: location)
            }
            return event
        }
    }

    func stopMouseMoveMonitors() {
        if let monitor = globalMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMoveMonitor = nil
        }
        if let monitor = localMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMoveMonitor = nil
        }
    }

    /// 面板展开时监听外部点击：点向任意外部窗口/桌面立刻 0ms 干脆收回刘海。
    func startExternalClickMonitor() {
        guard globalExternalClickMonitor == nil else { return }
        globalExternalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                self?.handleExternalClick(at: location)
            }
        }
    }

    func stopExternalClickMonitor() {
        if let monitor = globalExternalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalExternalClickMonitor = nil
        }
    }

    /// 面板展开期若已授权辅助功能，按需监听全局 `Esc`（不抢底层输入框焦点即可一键关闭暂存坞；收起立刻销毁，静止期 0 监听）。
    func startGlobalEscapeMonitorIfTrusted() {
        guard globalEscapeKeyMonitor == nil, accessibilityTrustProvider() else { return }
        globalEscapeKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated {
                self?.handleEscapeKey()
            }
        }
    }

    func stopGlobalEscapeMonitor() {
        if let monitor = globalEscapeKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalEscapeKeyMonitor = nil
        }
    }

    func handleExternalClick(at screenPoint: NSPoint) {
        guard isShelfVisible else { return }
        // 若快速预览浮层正展开：点在预览窗之外时优先立即关闭预览；若同时点在暂存坞之外则顺手收起非钉住暂存坞。
        if quickPreviewController.isVisible {
            if let previewFrame = quickPreviewController.windowFrameOnScreen,
               previewFrame.contains(screenPoint)
            {
                return
            }
            dismissQuickPreview(restorePanelKey: false)
            if isPinnedOpen || interactionLockCount > 0 {
                return
            }
            let placement = preferences.placement
            if let hitRect = visiblePanelHitRect(),
               Self.rectContainsInclusiveEdge(hitRect, point: screenPoint, placement: placement)
            {
                return
            }
            hideShelf(allowHoverReopen: false)
            return
        }
        guard !isPinnedOpen, interactionLockCount == 0 else { return }
        let placement = preferences.placement
        if let hitRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveEdge(hitRect, point: screenPoint, placement: placement)
        {
            return
        }
        hideShelf(allowHoverReopen: false)
    }

    /// 精准事件驱动悬停判定：剔除透明阴影留白、修复四条屏幕物理边缘盲区，并支持果断移出瞬收与中途反悔打断。
    func handlePointerMoved(to screenPoint: NSPoint) {
        guard preferences.isEnabled, !isDiscarded else { return }

        let placement = preferences.placement
        let triggerRect = placement.supportsEdgeHover ? activeTriggerHitRect() : .zero
        let inTrigger = placement.supportsEdgeHover
            && triggerRect.width > 1
            && triggerRect.height > 1
            && Self.rectContainsInclusiveEdge(triggerRect, point: screenPoint, placement: placement)

        if isShelfVisible {
            let panelRect = visiblePanelHitRect()
            let inPanel = panelRect.map {
                Self.rectContainsInclusiveEdge($0, point: screenPoint, placement: placement)
            } ?? false
            isMouseInsideTrigger = inTrigger

            if inPanel || inTrigger {
                if !isMouseInsidePanel || collapseTimer != nil {
                    panelEntered()
                }
                return
            }

            // 非刘海形态（底部托盘 / 居中浮窗 / 左右抽屉）仅通过快捷键或菜单栏呼出，不因鼠标位于外部而自动误收；
            // 顶部刘海由快捷键刚呼出且光标尚未进入面板时同理保护。
            guard placement.supportsEdgeHover, !openedByExplicitAction else {
                isMouseInsidePanel = false
                return
            }

            // 光标已明确离开真实可见壳体（不含透明阴影留白）
            isMouseInsidePanel = false
            guard !isPinnedOpen, interactionLockCount == 0 else { return }
            let outsideDistance = panelRect.map {
                Self.distanceOutsideInclusiveEdge($0, point: screenPoint, placement: placement)
            } ?? Self.quickCollapseDistance
            if outsideDistance >= Self.quickCollapseDistance {
                // 果断甩出面板区 > 28pt：零延迟立刻干脆收回。
                hideShelf()
            } else if collapseTimer == nil {
                // 仅微离壳体边缘 1~28pt：走短缓冲防擦边误收。
                scheduleCollapse()
            }
            return
        }

        // 自动收回动画途中光标重新回到可见壳体：立刻无缝打断收起反转弹回！
        if allowsMorphHoverReopen,
            placement.supportsEdgeHover,
            rootView?.isMorphOrCollapseAnimating == true,
            let panelRect = visiblePanelHitRect(),
            Self.rectContainsInclusiveEdge(panelRect, point: screenPoint, placement: placement)
        {
            panelEntered()
            return
        }

        // 面板未展开：精准驱动触发条进/出状态（双保险弥补后台非激活 NSTrackingArea 滞后）。
        guard preferences.autoHoverExpand, placement.supportsEdgeHover else { return }
        if inTrigger {
            if !isMouseInsideTrigger {
                triggerEntered()
            }
        } else if isMouseInsideTrigger {
            triggerExited()
        }
    }

    /// 真实可见壳体的屏幕命中区（剥离透明阴影留白，仅保留 4pt 边缘容错）。
    func visiblePanelHitRect() -> NSRect? {
        guard let window = panelWindow else { return nil }
        if let rootView {
            let stageInWindow = rootView.convert(rootView.visibleStageFrame, to: nil)
            let stageOnScreen = window.convertToScreen(stageInWindow)
            let g = Self.panelHitEdgeGrace
            switch preferences.placement {
            case .topNotch:
                return NSRect(
                    x: stageOnScreen.minX - g,
                    y: stageOnScreen.minY - g,
                    width: stageOnScreen.width + g * 2,
                    height: stageOnScreen.height + g
                )
            case .bottomDock, .floatingCenter:
                return NSRect(
                    x: stageOnScreen.minX - g,
                    y: stageOnScreen.minY - g,
                    width: stageOnScreen.width + g * 2,
                    height: stageOnScreen.height + g * 2
                )
            case .leftEdge:
                return NSRect(
                    x: stageOnScreen.minX,
                    y: stageOnScreen.minY - g,
                    width: stageOnScreen.width + g,
                    height: stageOnScreen.height + g * 2
                )
            case .rightEdge:
                return NSRect(
                    x: stageOnScreen.minX - g,
                    y: stageOnScreen.minY - g,
                    width: stageOnScreen.width + g,
                    height: stageOnScreen.height + g * 2
                )
            }
        }
        return window.frame
    }

    func activeTriggerHitRect() -> NSRect {
        if let frame = triggerWindow?.frame, frame.width > 1, frame.height > 1 {
            return frame
        }
        return triggerFrame()
    }

    /// 顶部包容命中判定：修复 macOS 鼠标死顶屏幕最上沿（`y == screenFrame.maxY`）时 `CGRect.contains` 因开区间返回 false 的经典盲区。
    static func rectContainsInclusiveTop(_ rect: NSRect, point: NSPoint) -> Bool {
        rectContainsInclusiveEdge(rect, point: point, placement: .topNotch)
    }

    static func distanceOutsideInclusiveTop(_ rect: NSRect, point: NSPoint) -> CGFloat {
        distanceOutsideInclusiveEdge(rect, point: point, placement: .topNotch)
    }

    /// 四边物理沿包容命中判定（消除顶/底/左/右死顶屏幕边界时的开区间盲区）。
    static func rectContainsInclusiveEdge(
        _ rect: NSRect,
        point: NSPoint,
        placement: TopDockShelfPlacement
    ) -> Bool {
        let minXPad: CGFloat = placement == .leftEdge ? 2 : 0
        let maxXPad: CGFloat = placement == .rightEdge ? 2 : 0
        let minYPad: CGFloat = placement == .bottomDock ? 2 : 0
        let maxYPad: CGFloat = placement == .topNotch ? 2 : 0
        return point.x >= rect.minX - minXPad
            && point.x <= rect.maxX + maxXPad
            && point.y >= rect.minY - minYPad
            && point.y <= rect.maxY + maxYPad
    }

    static func distanceOutsideInclusiveEdge(
        _ rect: NSRect,
        point: NSPoint,
        placement: TopDockShelfPlacement
    ) -> CGFloat {
        let minXPad: CGFloat = placement == .leftEdge ? 2 : 0
        let maxXPad: CGFloat = placement == .rightEdge ? 2 : 0
        let minYPad: CGFloat = placement == .bottomDock ? 2 : 0
        let maxYPad: CGFloat = placement == .topNotch ? 2 : 0
        let clampedX = min(max(point.x, rect.minX - minXPad), rect.maxX + maxXPad)
        let clampedY = min(max(point.y, rect.minY - minYPad), rect.maxY + maxYPad)
        return hypot(point.x - clampedX, point.y - clampedY)
    }

    func scheduleCollapse(delay: TimeInterval? = nil) {
        collapseTimer?.invalidate()
        let interval = max(0, delay ?? hoverCollapseDelay)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.collapseTimer = nil
                guard self.isShelfVisible,
                    self.preferences.placement.supportsEdgeHover,
                    !self.openedByExplicitAction,
                    !self.isPinnedOpen,
                    self.interactionLockCount == 0,
                    !self.isMouseInsidePanel
                else { return }
                self.hideShelf()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        collapseTimer = timer
    }

    /// 右键菜单 / 便签输入期间压制自动收起。
    func pushInteractionLock() {
        interactionLockCount += 1
        collapseTimer?.invalidate()
        collapseTimer = nil
    }

    func popInteractionLock() {
        interactionLockCount = max(0, interactionLockCount - 1)
        guard interactionLockCount == 0,
            isShelfVisible,
            preferences.placement.supportsEdgeHover,
            !openedByExplicitAction,
            !isPinnedOpen
        else { return }
        let placement = preferences.placement
        let mouseInside = visiblePanelHitRect().map {
            Self.rectContainsInclusiveEdge($0, point: NSEvent.mouseLocation, placement: placement)
        } ?? false
        if !mouseInside {
            scheduleCollapse()
        }
    }

    // MARK: 收尾与内存

    /// 面板收起后启动 15s 防抖深度休眠：清空缩略图缓存、销毁空闲面板窗口释放毛玻璃 IOSurface 与离屏光栅层，并归还堆页。
    func scheduleThumbnailPurge() {
        guard !isDiscarded else { return }
        purgeTimer?.invalidate()
        let timer = Timer(timeInterval: thumbnailPurgeDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.purgeTimer = nil
                self.cancelAllThumbnailRequests()
                self.thumbnailCache.removeAllObjects()
                self.cachedThumbnailKeySet.removeAll()
                self.thumbnailCacheCount = 0
                self.purgeCount += 1

                // 若面板已彻底收起且未处于锁定/交互/动画期，销毁空闲面板窗口彻底释放 IOSurface、CoreAnimation 与卡片视图树。
                if !self.isShelfVisible,
                   !self.isPinnedOpen,
                   self.interactionLockCount == 0,
                   self.rootView?.isMorphOrCollapseAnimating != true,
                   let panel = self.panelWindow
                {
                    self.closeCollectionEditorPopover()
                    self.rootView?.stopMorphDriver()
                    self.rootView?.releaseCardSurfacesForIdle()
                    panel.orderOut(nil)
                    panel.contentView = nil
                    panel.close()
                    self.panelWindow = nil
                    self.rootView = nil
                }

                IdleMemoryReclaimer.shared.schedule(after: 0.4)
                self.didRequestIdleReclaim = true
            }
        }
        timer.tolerance = min(1.0, thumbnailPurgeDelay * 0.15)
        RunLoop.main.add(timer, forMode: .common)
        purgeTimer = timer
    }

    /// 销毁全部窗口与 Timer（关闭总开关 / `discard()`）。
    func teardownWindowsAndTimers() {
        hoverExpandTimer?.invalidate()
        hoverExpandTimer = nil
        collapseTimer?.invalidate()
        collapseTimer = nil
        purgeTimer?.invalidate()
        purgeTimer = nil
        stopModifierMonitors()
        stopMouseMoveMonitors()
        stopExternalClickMonitor()
        stopGlobalEscapeMonitor()
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }

        cancelAllThumbnailRequests()
        thumbnailCache.removeAllObjects()
        cachedThumbnailKeySet.removeAll()
        thumbnailCacheCount = 0

        isShelfVisible = false
        isPinnedOpen = false
        isMouseInsidePanel = false
        isMouseInsideTrigger = false
        openedByExplicitAction = false
        allowsMorphHoverReopen = false
        interactionLockCount = 0
        cachedTriggerHotRect = .null

        if let panel = panelWindow {
            dismissQuickPreview(restorePanelKey: false)
            quickPreviewController.discard()
            closeCollectionEditorPopover()
            rootView?.stopMorphDriver()
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panelWindow = nil
        rootView = nil

        if let trigger = triggerWindow {
            trigger.orderOut(nil)
            trigger.contentView = nil
            trigger.close()
        }
        triggerWindow = nil

        store.stopMonitoring()
        IdleMemoryReclaimer.shared.schedule()
    }

    func handleStoreChange() {
        guard isShelfVisible else { return }
        rootView?.reloadContent()
    }

    func presentToast(_ message: String, tone: ToastPresenter.Tone) {
        guard !suppressesToast else { return }
        ToastPresenter.show(message, tone: tone, category: .shelfAndSync)
    }

    static func estimatedCost(of image: NSImage) -> Int {
        if let rep = image.representations.first {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        return 1
    }

    // MARK: 窗口装配

    func syncTriggerWindow() {
        guard preferences.autoHoverExpand, preferences.placement.supportsEdgeHover else {
            destroyTriggerWindow()
            return
        }
        if triggerWindow == nil {
            createTriggerWindow()
        } else {
            positionTriggerWindow()
        }
        startMouseMoveMonitors()
    }

    func createTriggerWindow() {
        let frame = triggerFrame()
        let window = ShelfTriggerWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = Self.shelfLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let view = ShelfTriggerView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        view.onEnter = { [weak self] in self?.triggerEntered() }
        view.onExit = { [weak self] in self?.triggerExited() }
        window.contentView = view

        triggerWindow = window
        cachedTriggerHotRect = frame.insetBy(dx: -12, dy: -12)
        window.orderFrontRegardless()
    }

    func destroyTriggerWindow() {
        stopModifierMonitors()
        stopMouseMoveMonitors()
        isMouseInsideTrigger = false
        cachedTriggerHotRect = .null
        triggerWindow?.orderOut(nil)
        triggerWindow?.contentView = nil
        triggerWindow?.close()
        triggerWindow = nil
    }

    func positionTriggerWindow() {
        guard preferences.placement.supportsEdgeHover else {
            destroyTriggerWindow()
            return
        }
        let frame = triggerFrame()
        cachedTriggerHotRect = frame.insetBy(dx: -12, dy: -12)
        triggerWindow?.setFrame(frame, display: false)
    }

    /// 按当前停靠形态计算边缘触发热区：仅顶部刘海拥有悬停触发区，其余四种形态返回 `.zero`（零边缘干扰）。
    func triggerFrame(for placement: TopDockShelfPlacement? = nil, geometry overrideGeometry: TopDockNotchGeometry? = nil) -> NSRect {
        let resolvedPlacement = placement ?? preferences.placement
        guard resolvedPlacement == .topNotch else {
            return .zero
        }
        let geometry = overrideGeometry ?? TopDockNotchGeometry.resolve(for: Self.triggerTargetScreen(for: resolvedPlacement))
        if geometry.hasNotch {
            let expandX: CGFloat = 14
            return NSRect(
                x: geometry.notchRect.minX - expandX,
                y: geometry.notchRect.minY,
                width: geometry.notchRect.width + expandX * 2,
                height: geometry.notchRect.height
            )
        }
        return NSRect(
            x: geometry.screenFrame.midX - Self.fallbackTriggerSize.width / 2,
            y: geometry.screenFrame.maxY - Self.fallbackTriggerSize.height,
            width: Self.fallbackTriggerSize.width,
            height: Self.fallbackTriggerSize.height
        )
    }

    func makePanelWindowIfNeeded() -> ShelfPanelWindow {
        if let panelWindow {
            return panelWindow
        }

        let placement = preferences.placement
        let initialSize = Self.panelWindowSize(for: activeNotchGeometry, placement: placement)
        let window = ShelfPanelWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 关键：仅在用户点击搜索框/便签输入框时才按需成为 keyWindow；点击卡片时绝不抢夺焦点或自动聚焦搜索框！
        window.becomesKeyOnlyIfNeeded = true
        window.level = Self.shelfLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        // 阴影由跟随 GPU 变形的 `stageShadowView.layer.shadowPath` 实时绘制，
        // 关闭静态窗口盒阴影，避免 120Hz 生长/收回动画时外围出现矩形残影框。
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.onEscape = { [weak self] in
            self?.handleEscapeKey()
        }
        window.onKeyAction = { [weak self] action in
            self?.handleKeyboardAction(action) ?? false
        }
        window.onKeyboardScrollStep = { [weak self] step in
            self?.rootView?.scrollCardsByKeyboard(step: step)
        }

        let root = ShelfRootView(theme: preferences.theme, placement: placement)
        root.autoresizingMask = [.width, .height]
        root.onHoverChanged = { [weak self] inside in
            if inside {
                self?.panelEntered()
            } else {
                self?.panelExited()
            }
        }
        window.contentView = root

        panelWindow = window
        rootView = root
        root.bind(controller: self)
        return window
    }

    static func panelWindowSize(
        for geometry: TopDockNotchGeometry,
        placement: TopDockShelfPlacement = .topNotch
    ) -> NSSize {
        let shadow = ShelfShadowInsets.forPlacement(placement)
        let stageW: CGFloat
        let stageH: CGFloat
        switch placement {
        case .topNotch:
            stageW = panelContentSize.width + ShelfRootView.earRadius * 2
            // 刘海屏时：顶部眉区承载标题与操作按钮，筛选栏 + 分组收藏栏紧贴刘海下沿，保持 5 张卡片完整舒展！
            stageH = geometry.hasNotch
                ? (geometry.notchSafeTopInset + 246)
                : panelContentSize.height

        case .bottomDock, .floatingCenter:
            let maxW = max(420, geometry.visibleFrame.width - 48)
            stageW = min(panelContentSize.width, maxW)
            stageH = panelContentSize.height

        case .leftEdge, .rightEdge:
            stageW = drawerContentWidth
            let maxH = max(440, floor(geometry.visibleFrame.height - 64))
            stageH = min(680, maxH)
        }
        return NSSize(
            width: stageW + shadow.left + shadow.right,
            height: stageH + shadow.top + shadow.bottom
        )
    }

    /// 计算不同停靠形态下的目标窗口坐标（供真实定位与单元测试共用）。
    static func panelFrame(
        for geometry: TopDockNotchGeometry,
        placement: TopDockShelfPlacement
    ) -> NSRect {
        let size = panelWindowSize(for: geometry, placement: placement)
        let shadow = ShelfShadowInsets.forPlacement(placement)
        switch placement {
        case .topNotch:
            let centerX = geometry.hasNotch ? geometry.notchRect.midX : geometry.screenFrame.midX
            let x = min(
                max(geometry.screenFrame.minX, (centerX - size.width / 2).rounded()),
                geometry.screenFrame.maxX - size.width
            )
            return NSRect(
                x: x,
                y: geometry.screenFrame.maxY - size.height,
                width: size.width,
                height: size.height
            )

        case .bottomDock:
            let centerX = geometry.visibleFrame.midX
            let x = min(
                max(geometry.screenFrame.minX, (centerX - size.width / 2).rounded()),
                geometry.screenFrame.maxX - size.width
            )
            let stageBottomY = max(
                geometry.screenFrame.minY + bottomDockLiftMargin,
                geometry.visibleFrame.minY + bottomDockLiftMargin
            )
            let y = max(geometry.screenFrame.minY, (stageBottomY - shadow.bottom).rounded())
            return NSRect(x: x, y: y, width: size.width, height: size.height)

        case .floatingCenter:
            let x = (geometry.visibleFrame.midX - size.width / 2).rounded()
            let y = (geometry.visibleFrame.minY + (geometry.visibleFrame.height - size.height) * 0.54).rounded()
            return NSRect(x: x, y: y, width: size.width, height: size.height)

        case .leftEdge:
            let x = geometry.screenFrame.minX
            let y = (geometry.visibleFrame.midY - size.height / 2).rounded()
            return NSRect(x: x, y: y, width: size.width, height: size.height)

        case .rightEdge:
            let x = geometry.screenFrame.maxX - size.width
            let y = (geometry.visibleFrame.midY - size.height / 2).rounded()
            return NSRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    func positionPanel(
        _ window: NSWindow,
        geometry: TopDockNotchGeometry,
        placement: TopDockShelfPlacement = .topNotch
    ) {
        let frame = Self.panelFrame(for: geometry, placement: placement)
        window.setFrame(frame, display: false)
    }

    /// 居中浮窗拖拽位置钳制：保证壳体始终落在目标屏幕可见工作区内，绝不拖出屏外丢失。
    func clampedFloatingOrigin(for proposed: NSPoint, windowSize: NSSize) -> NSPoint {
        let screen = panelWindow?.screen ?? Self.targetScreen()
        let visible = screen?.visibleFrame ?? activeNotchGeometry.visibleFrame
        let shadow = ShelfShadowInsets.forPlacement(.floatingCenter)
        let minX = visible.minX - shadow.left + 8
        let maxX = visible.maxX - windowSize.width + shadow.right - 8
        let minY = visible.minY - shadow.bottom + 8
        let maxY = visible.maxY - windowSize.height + shadow.top - 8
        let clampedX = (maxX >= minX) ? min(max(minX, proposed.x), maxX) : proposed.x
        let clampedY = (maxY >= minY) ? min(max(minY, proposed.y), maxY) : proposed.y
        return NSPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    /// 双击居中浮窗空白顶栏：平滑还原至屏幕舒适居中位。
    func resetFloatingCenterPosition() {
        guard preferences.placement == .floatingCenter, let panel = panelWindow else { return }
        let geometry = TopDockNotchGeometry.resolve(for: panel.screen ?? Self.targetScreen())
        activeNotchGeometry = geometry
        let targetFrame = Self.panelFrame(for: geometry, placement: .floatingCenter)
        if AnShotMotion.prefersReducedMotion || shelfAnimationDuration <= 0 {
            panel.setFrame(targetFrame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = AnShotMotion.snappyEaseOut
                panel.animator().setFrame(targetFrame, display: true)
            }
        }
    }

    // MARK: 纯键盘秒贴流与空格快速预览

    /// 统一处理暂存坞键盘指令（方向键选卡 / Enter 粘贴 / ⌘1~9 秒贴 / Space 预览 / ⌘F 或直接打字搜索 / Esc 分层关闭）。
    @discardableResult
    func handleKeyboardAction(_ action: ShelfKeyboardAction) -> Bool {
        guard isShelfVisible else { return false }
        switch action {
        case .escape:
            handleEscapeKey()
            return true
        case .moveSelection(let dx, let dy):
            if quickPreviewController.isVisible {
                dismissQuickPreview(restorePanelKey: true)
            }
            return rootView?.moveKeyboardSelection(dx: dx, dy: dy) != nil
        case .activateSelected(let forceCopyOnly):
            return activateSelectedOrFirstCard(forceCopyOnly: forceCopyOnly)
        case .quickActivate(let slot, let forceCopyOnly):
            return activateCardAtSlot(slot, forceCopyOnly: forceCopyOnly)
        case .toggleQuickPreview:
            return toggleQuickPreviewForActiveCard()
        case .focusSearch(let initialText):
            if quickPreviewController.isVisible {
                dismissQuickPreview(restorePanelKey: false)
            }
            rootView?.focusSearchField(initialText: initialText)
            return true
        }
    }

    /// 激活当前键盘选中的卡片（未选中时默认命中当前筛选列表首条）。
    @discardableResult
    func activateSelectedOrFirstCard(forceCopyOnly: Bool = false) -> Bool {
        guard let item = rootView?.resolvedSelectedItem(fallbackToFirst: true) else {
            return false
        }
        dismissQuickPreview(restorePanelKey: false)
        let outcome = activateCardWithOutcome(item, forceCopyOnly: forceCopyOnly)
        if outcome != .failed {
            rootView?.showCardFeedbackBadge(
                for: item.id,
                text: outcome == .pastedDirectly ? "已输入" : "已复制"
            )
            return true
        }
        return false
    }

    /// 通过 `⌘1` ~ `⌘9` 一键秒贴当前列表的第 `slot` 张卡片（1-based）。
    @discardableResult
    func activateCardAtSlot(_ slot: Int, forceCopyOnly: Bool = false) -> Bool {
        let index = slot - 1
        let items = filteredItemsForDisplay()
        guard index >= 0 && index < items.count else { return false }
        let item = items[index]
        dismissQuickPreview(restorePanelKey: false)
        let outcome = activateCardWithOutcome(item, forceCopyOnly: forceCopyOnly)
        if outcome != .failed {
            rootView?.showCardFeedbackBadge(
                for: item.id,
                text: outcome == .pastedDirectly ? "已输入" : "已复制"
            )
            return true
        }
        return false
    }

    /// 针对当前活跃卡片（键盘选中 > 鼠标悬停 > 列表首卡）切换快速预览浮层。
    @discardableResult
    func toggleQuickPreviewForActiveCard() -> Bool {
        guard isShelfVisible else { return false }
        if quickPreviewController.isVisible {
            dismissQuickPreview(restorePanelKey: true)
            return true
        }
        guard let target = rootView?.resolvedPreviewTarget() else { return false }
        presentQuickPreview(for: target.item, anchorScreenRect: target.anchorScreenRect)
        return true
    }

    /// 针对指定卡片（右键「快速预览」）切换快速预览浮层。
    func toggleQuickPreview(for item: ShelfClipboardItem, anchorCard: NSView) {
        guard isShelfVisible else { return }
        if quickPreviewController.isVisible, quickPreviewController.currentItemID == item.id {
            dismissQuickPreview(restorePanelKey: true)
            return
        }
        let anchorScreenRect: NSRect
        if let window = anchorCard.window {
            let inWindow = anchorCard.convert(anchorCard.bounds, to: nil)
            anchorScreenRect = window.convertToScreen(inWindow)
        } else {
            anchorScreenRect = panelWindow?.frame ?? .zero
        }
        presentQuickPreview(for: item, anchorScreenRect: anchorScreenRect)
    }

    func presentQuickPreview(for item: ShelfClipboardItem, anchorScreenRect: NSRect) {
        if !hasQuickPreviewLock {
            pushInteractionLock()
            hasQuickPreviewLock = true
        }
        let previewLevel = NSWindow.Level(rawValue: Self.shelfLevel.rawValue + 1)
        let screen = panelWindow?.screen ?? Self.targetScreen()
        let pinHandler: ((ShelfClipboardItem) -> Void)? = (item.kind == .image && item.imagePath != nil)
            ? { [weak self] target in self?.pinImageOnScreen(target) }
            : nil
        quickPreviewController.present(
            item: item,
            anchorScreenRect: anchorScreenRect,
            placement: preferences.placement,
            theme: preferences.theme,
            screen: screen,
            level: previewLevel,
            actions: ShelfQuickPreviewActions(
                onPaste: { [weak self] target in
                    _ = self?.activateCardWithOutcome(target, forceCopyOnly: false)
                },
                onCopy: { [weak self] target in
                    _ = self?.activateCardWithOutcome(target, forceCopyOnly: true)
                },
                onPinImage: pinHandler,
                onClose: { [weak self] in
                    guard let self else { return }
                    if self.hasQuickPreviewLock {
                        self.hasQuickPreviewLock = false
                        self.popInteractionLock()
                    }
                    if self.isShelfVisible, let panel = self.panelWindow {
                        panel.makeKey()
                        self.rootView?.focusKeyboardNavigationHost()
                    }
                }
            )
        )
    }

    func dismissQuickPreview(restorePanelKey: Bool) {
        let wasVisible = quickPreviewController.isVisible
        if wasVisible {
            quickPreviewController.dismiss(notifyOwner: false)
        }
        if hasQuickPreviewLock {
            hasQuickPreviewLock = false
            popInteractionLock()
        }
        if restorePanelKey, isShelfVisible, let panel = panelWindow {
            panel.makeKey()
            rootView?.focusKeyboardNavigationHost()
        }
    }

    func handleEscapeKey() {
        if quickPreviewController.isVisible {
            dismissQuickPreview(restorePanelKey: true)
        } else if rootView?.isNoteComposerVisible == true {
            cancelNoteComposition()
        } else if !searchQuery.isEmpty {
            // 双段 Esc（Spotlight 手感）：先清空当前搜索关键词恢复全量列表，再按一次收起暂存坞。
            rootView?.clearSearchField()
            updateSearchQuery("")
        } else if isShelfVisible {
            hideShelf(allowHoverReopen: false)
        }
    }

    /// 优先定位到鼠标当前所在的显示器（多屏场景精准呼出）；若未命中则优先带刘海主屏。
    static func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return underMouse
        }
        return NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.screens.first
            ?? NSScreen.main
    }

    /// 边缘触发条锚定屏幕：顶部刘海优先带物理刘海屏幕，其余边默认锚定系统主屏。
    static func triggerTargetScreen(for placement: TopDockShelfPlacement) -> NSScreen? {
        if placement == .topNotch {
            return NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
                ?? NSScreen.screens.first
                ?? NSScreen.main
        }
        return NSScreen.screens.first ?? NSScreen.main
    }

    // MARK: 测试观测

    #if DEBUG
    var currentPlacementForTesting: TopDockShelfPlacement? { rootView?.placement }

    var windowCountForTesting: Int {
        (triggerWindow != nil ? 1 : 0) + (panelWindow != nil ? 1 : 0)
    }

    var hasActiveTimersForTesting: Bool {
        hoverExpandTimer != nil || collapseTimer != nil || purgeTimer != nil || store.isMonitoring
    }

    var hasPendingThumbnailPurgeForTesting: Bool { purgeTimer != nil }

    var hasActiveModifierMonitorsForTesting: Bool {
        globalFlagsMonitor != nil || localFlagsMonitor != nil
    }

    var triggerWindowForTesting: NSWindow? { triggerWindow }

    var panelWindowForTesting: NSWindow? { panelWindow }

    var currentThemeForTesting: TopDockShelfTheme? { rootView?.theme }

    var selectedCardIndexForTesting: Int? { rootView?.selectedCardIndex }

    var isQuickPreviewVisibleForTesting: Bool { quickPreviewController.isVisible }

    @discardableResult
    func simulateKeyboardActionForTesting(_ action: ShelfKeyboardAction) -> Bool {
        handleKeyboardAction(action)
    }

    var thumbnailCacheForTesting: NSCache<NSString, NSImage> { thumbnailCache }

    var thumbnailCacheCountForTesting: Int { thumbnailCacheCount }

    var thumbnailQueueMaxConcurrentForTesting: Int { thumbnailOperationQueue.maxConcurrentOperationCount }

    var purgeCountForTesting: Int { purgeCount }

    var didRequestIdleReclaimForTesting: Bool { didRequestIdleReclaim }

    /// 测试注入：把缓存计数拉起来，验证 15s 清理确实发生。
    func primeThumbnailCacheForTesting(count: Int = 3) {
        guard count > 0 else { return }
        for index in 0..<count {
            let key = "prime-\(index)" as NSString
            thumbnailCache.setObject(NSImage(size: NSSize(width: 8, height: 8)), forKey: key)
        }
        thumbnailCacheCount += count
    }

    /// 测试辅助：走与真实鼠标进入触发条完全一致的路径。
    func simulateTriggerHoverForTesting(_ inside: Bool) {
        if inside {
            triggerEntered()
        } else {
            triggerExited()
        }
    }

    /// 测试辅助：走与真实鼠标进出面板完全一致的路径。
    func simulatePanelHoverForTesting(_ inside: Bool) {
        if inside {
            panelEntered()
        } else {
            panelExited()
        }
    }

    /// 测试辅助：走与真实鼠标移动完全一致的精准几何追踪路径。
    func simulatePointerMoveForTesting(to screenPoint: NSPoint) {
        handlePointerMoved(to: screenPoint)
    }

    /// 测试辅助：模拟外部窗口/桌面点击。
    func simulateExternalClickForTesting(at screenPoint: NSPoint) {
        handleExternalClick(at: screenPoint)
    }
    #endif
}

/// 轻量 `NSPopoverDelegate` 代理：气泡关闭时通知控制器释放交互锁。
@MainActor
final class ShelfPopoverCloseProxy: NSObject, NSPopoverDelegate {
    private let onDidClose: @MainActor () -> Void

    init(onDidClose: @escaping @MainActor () -> Void) {
        self.onDidClose = onDidClose
    }

    func popoverDidClose(_ notification: Notification) {
        onDidClose()
    }
}
