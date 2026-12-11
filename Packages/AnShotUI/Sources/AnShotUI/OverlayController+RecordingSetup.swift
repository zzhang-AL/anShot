//
//  OverlayController+RecordingSetup.swift
//  AnShotUI
//
//  覆盖层会话控制器：录制准备面板、范围目标选取与计时辅助。
//

import AppKit
import AnShotCapture
import AnShotCore
import Foundation

private let logger = AnShotLog.overlay

@MainActor
extension OverlayController {

    // MARK: - 录制准备


    /// 诊断扩展读取的准备面板访问器。
    ///
    /// 生产路径一律走 `setupPanelStorage`：收尾时绝不能因为读一次访问器
    /// 又建出一个新窗口。保留非可选签名只为兼容既有诊断代码。
    var setupPanel: RecordingSetupPanel {
        ensureSetupPanel()
    }

    /// 诊断扩展读取的预览框访问器（同 `setupPanel`，按需创建）。
    var setupPreviewFrame: RecordingRegionFrame {
        ensureSetupPreviewFrame()
    }

    func ensureSetupPanel() -> RecordingSetupPanel {
        if let setupPanelStorage { return setupPanelStorage }
        let panel = RecordingSetupPanel()
        setupPanelStorage = panel
        return panel
    }

    func ensureSetupPreviewFrame() -> RecordingRegionFrame {
        if let setupPreviewFrameStorage { return setupPreviewFrameStorage }
        let frame = RecordingRegionFrame()
        setupPreviewFrameStorage = frame
        return frame
    }

    /// 丢弃录制准备浮层：解绑回调、摘除窗口，并安排空闲堆回收。
    ///
    /// 面板的「开始录制」按钮会同步走到 `dismiss()` → `teardown()`，
    /// 因此窗口销毁必须延迟到当前 action 调用栈退出之后。
    func discardRecordingSetupOverlays() {
        var released = false
        if let panel = setupPanelStorage {
            setupPanelStorage = nil
            released = true
            panel.close()
            Task { @MainActor in panel.discard() }
        }
        if let frame = setupPreviewFrameStorage {
            setupPreviewFrameStorage = nil
            released = true
            frame.hide()
            Task { @MainActor in frame.discard() }
        }
        if let bubble = setupCameraBubbleStorage {
            setupCameraBubbleStorage = nil
            released = true
            bubble.onUserClosed = nil
            bubble.dismissAndStopCamera()
        }
        if released {
            IdleMemoryReclaimer.shared.schedule()
        }
    }


    /// 处理「以当前选区开始录制」。
    ///
    /// 覆盖层先弹出准备面板确认范围与音频，**确认后**才收起覆盖层并发出录制请求：
    /// 覆盖层是全屏的非激活面板并覆盖所有显示器，若留着不走，
    /// 录出来的第一帧就是覆盖层自己。
    ///
    /// 但**取消时不关闭覆盖层**：用户的截图与标注状态原样保留，可以继续编辑。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func handleRecordRequest(
        _ rect: CGRect?,
        detected: DetectionTarget?,
        displayID: CGDirectDisplayID,
        overlayWindow: OverlayWindow
    ) {
        // 坐标转换交给覆盖层窗口：它铺满目标显示器，知道自己的原点与高度。
        // 自己按主屏高度翻转在多显示器上会把矩形算到屏幕外。
        func screenRect(_ local: CGRect) -> CGRect {
            overlayWindow.appKitScreenRect(forLocalRect: local)
        }

        // 全屏范围就是覆盖层覆盖的整块显示器
        let fullScreenRect = overlayWindow.frame

        // 每次弹出都是一次全新的准备：上一轮锁定的目标与待选状态一律作废。
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        setupPickKind = nil
        setupSelectionDisplayID = displayID
        if let rect, rect.width >= 1, rect.height >= 1 {
            setupSelectionRect = rect
            setupSelectionScreenRect = screenRect(rect)
        } else {
            setupSelectionRect = nil
            setupSelectionScreenRect = nil
        }

        // 打开面板那一刻正好悬停在某个窗口/应用上时，**不**把它当作已选定。
        //
        // 悬停只是「指针恰好在那」，不是「用户要录它」。要预填就要求截图选区已经是
        // 用户明确确认过的（对话候选的单击、或手动框选），此时识别身份才代表一次选择。
        let selectionIsConfirmed = editorState?.isSelectionConfirmed ?? false
        if selectionIsConfirmed, let detected {
            switch detected.layer {
            case .window where detected.windowID != nil:
                setupTargets[.window] = SetupTarget(
                    target: detected,
                    screenRect: RecordingScopeComposer.captureScreenRect(for: detected) {
                        overlayWindow.appKitScreenRect(forLocalRect: $0)
                    }
                )
            case .application where detected.processID != nil:
                setupTargets[.application] = SetupTarget(
                    target: detected,
                    screenRect: RecordingScopeComposer.captureScreenRect(for: detected) {
                        overlayWindow.appKitScreenRect(forLocalRect: $0)
                    }
                )
            default:
                break
            }
        }

        // 区域要有选区，其余三个始终可选。
        var options: [RecordingSetupPanel.ScopeOption] = []
        if setupSelectionRect != nil {
            options.append(.init(kind: .region, title: "区域"))
        }
        options.append(.init(kind: .window, title: "窗口"))
        options.append(.init(kind: .application, title: "应用"))
        options.append(.init(kind: .display, title: "全屏"))

        // 面板跳转到选区附近；无选区时退回全屏区域
        let panelRect = setupSelectionScreenRect
            ?? setupTargets[.window]?.screenRect
            ?? fullScreenRect

        logger.notice("""
            录制准备：范围选项=\(options.count, privacy: .public) \
            识别层级=\(detected?.layer.rawValue ?? "无", privacy: .public)
            """)

        // 切换范围时预览框必须跟着变——否则用户点「全屏」却仍看到区域框，
        // 无从判断最终会不会录整屏。窗口/应用还要顺带进入目标选取。
        let panel = ensureSetupPanel()
        panel.onKindChanged = { [weak self] kind in
            self?.recordingScopeKindChanged(to: kind)
        }
        panel.onPickRequested = { [weak self] kind in
            self?.beginRecordingTargetPick(for: kind)
        }
        panel.onTargetPickedFromList = { [weak self] kind, targetID in
            self?.commitRecordingTargetFromList(kind: kind, targetID: targetID)
        }
        panel.onStart = { [weak self] outcome in
            self?.startRecordingRequested(
                kind: outcome.kind,
                audio: outcome.audio,
                output: outcome.output,
                launchOptions: outcome.launchOptions
            )
        }
        panel.onCancel = { [weak self] in
            self?.cancelRecordingSetup()
        }
        panel.onCameraPreviewChanged = { [weak self] enabled in
            self?.setSetupCameraPreview(enabled: enabled, referenceRect: panelRect)
        }

        // 默认选中：有选区就选「区域」，否则选「全屏」。
        // 不能图省事取第 0 项——没有选区时第 0 项是「窗口」，
        // 一开面板就进入目标选取是一件让人莫名其妙的事。
        let preferredKind: RecordingScopeKind = setupSelectionRect != nil ? .region : .display
        let preferredIndex = options.firstIndex { $0.kind == preferredKind } ?? 0
        panel.show(near: panelRect, options: options, preferredIndex: preferredIndex)

        // 面板自己会在 `show` 里清空所有目标状态（每次弹出都是全新的准备），
        // 因此预填的目标与可选窗口/应用列表必须**在 show 之后**同步回去。
        populateAvailableRecordingTargets(into: panel)
        for (kind, picked) in setupTargets {
            let tid = Self.targetIdentifier(for: picked.target, kind: kind)
            panel.setTarget(kind: kind, title: picked.target.title ?? kind.displayName, targetID: tid)
        }

        // 接管输入：准备阶段的截图侧交互全部暂停（详见 `isRecordSetupActive`）。
        beginRecordSetupInput()
        // `show` 后才有选中项：预览框与选取状态要按它初始化。
        recordingScopeKindChanged(to: panel.selectedKind ?? .display)
    }

    /// 把输入交给准备面板：截图识别、框选、标注、快捷键全部暂停。
    func beginRecordSetupInput() {
        // 取色器是独立的高层窗口，准备期间它还能收点击——先收起来。
        windows.first?.overlayView.dismissColorPanel()
        for window in windows {
            window.overlayView.isRecordSetupActive = true
            window.overlayView.onRecordSetupCancel = { [weak self] in
                // ESC：优先取消正在进行的选取，否则取消整个准备。
                if self?.setupPickKind != nil {
                    self?.cancelRecordingTargetPick()
                } else {
                    self?.cancelRecordingSetupFromPanel()
                }
            }
            window.overlayView.onRecordSetupConfirm = { [weak self] in
                // 可用性只在面板一处判定，不在这里自行判断后绕过。
                self?.setupPanelStorage?.activateStart()
            }
            window.overlayView.onRecordSetupQuickStart = { [weak self] mode, isGIF in
                self?.setupPanelStorage?.activateQuickStart(mode: mode, isGIF: isGIF)
            }
            window.overlayView.onRecordSetupRegionChanged = { [weak self, weak window] localRect in
                guard let self, let window else { return }
                self.setupSelectionDisplayID = window.displayID
                self.setupSelectionRect = localRect
                self.setupSelectionScreenRect = window.appKitScreenRect(forLocalRect: localRect)
                self.updateSetupPreview()
            }
        }
    }

    /// 交回输入（准备结束：开始录制 / 取消 / 会话收尾）。
    func endRecordSetupInput() {
        for window in windows {
            window.overlayView.isRecordSetupActive = false
            window.overlayView.recordSetupScopeKind = nil
            window.overlayView.onRecordSetupCancel = nil
            window.overlayView.onRecordSetupConfirm = nil
            window.overlayView.onRecordSetupQuickStart = nil
            window.overlayView.onRecordSetupRegionChanged = nil
        }
    }

    /// 取消整个录制准备（键盘 ESC 与面板取消按钮走同一条路）。
    func cancelRecordingSetupFromPanel() {
        setupPanelStorage?.close()
        cancelRecordingSetup()
    }

    /// 用户切换了录制范围。
    func recordingScopeKindChanged(to kind: RecordingScopeKind) {
        // 换范围即退出上一次的选取：候选与它所属的层级已经不同了。
        endRecordingTargetPick()

        if kind.requiresTarget, setupTargets[kind] == nil {
            // 没有已锁定的目标就直接进选取，少一次点击。
            beginRecordingTargetPick(for: kind)
        } else {
            updateSetupPreview()
        }
    }

    /// 进入录制目标选取（窗口 / 应用）。
    ///
    /// 重新选取（已有锁定目标）也走这里：**旧目标保留**，只是暂时不能用它开始，
    /// 用户按 ESC 就能退回去——这比先清空再让他重选安全。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func beginRecordingTargetPick(for kind: RecordingScopeKind) {
        guard kind.requiresTarget else { return }
        endRecordingTargetPick()
        setupPickKind = kind
        setupPanelStorage?.setPicking(true)
        // 进入选取后先重算预览框：此时该显示的是「已锁定的目标」或「什么都不显示」，
        // 而不是上一个范围留下的那个矩形。**必须在 refresh 之前**：
        // refresh 会带来候选，而候选应当覆盖这个回退值。
        updateSetupPreview()
        for window in windows {
            // 录制选取窗口/应用时必须关闭最大化窗口抑制，否则铺满屏幕的主应用窗口无法点中！
            window.overlayView.detectionSession?.suppressesMaximizedWindow = false
            window.overlayView.beginRecordingTargetPick(kind)
            // 鼠标所在的那块屏才需要立刻算一次候选：用户按下「窗口」时指针通常
            // 已经停在目标上，而他不动鼠标就不会有 `mouseMoved`。
            // 每屏都算会让别的屏也留下一个候选，跨屏时会多出一块框。
            if window.frame.contains(NSEvent.mouseLocation) || windows.count == 1 {
                window.overlayView.refreshRecordingTargetPick()
            }
        }
    }

    /// 退出录制目标选取（不论正常结束、取消还是会话收尾）。
    func endRecordingTargetPick() {
        setupPickKind = nil
        // 用 storage 可选链：会话收尾时准备面板可能已经被销毁，
        // 不能因为一次清理又把窗口建出来。
        setupPanelStorage?.setPicking(false)
        setupPanelStorage?.setCandidateTitle(nil)
        for window in windows {
            window.overlayView.endRecordingTargetPick()
            window.overlayView.detectionSession?.suppressesMaximizedWindow = !window.overlayView.isWindowPickerMode
        }
    }

    /// 汇总各显示器上所有可见窗口与运行中应用，送入准备面板供「列表直选」。
    func populateAvailableRecordingTargets(into panel: RecordingSetupPanel) {
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]

        var windowItems: [RecordingSetupPanel.PickableTarget] = []
        var appItems: [RecordingSetupPanel.PickableTarget] = []
        var seenWindowIDs: Set<CGWindowID> = []
        var seenAppKeys: Set<String> = []

        for win in windows {
            guard let session = win.overlayView.detectionSession else { continue }
            for target in session.allVisibleWindowTargets() {
                guard let wid = target.windowID, seenWindowIDs.insert(wid).inserted else { continue }
                let id = Self.targetIdentifier(for: target, kind: .window)
                setupAvailableWindowTargets[id] = (target, win)

                let appName = target.applicationName ?? ""
                let rawTitle = target.title ?? appName
                let title = rawTitle.isEmpty ? "未命名窗口" : rawTitle
                let rect = target.globalRect ?? target.rect
                let sizeText = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
                let subtitle = (!appName.isEmpty && appName != title) ? "\(appName) · \(sizeText)" : sizeText
                let icon = target.processID.flatMap { NSRunningApplication(processIdentifier: $0)?.icon }
                windowItems.append(.init(id: id, kind: .window, title: title, subtitle: subtitle, appIcon: icon))
            }

            for entry in session.allVisibleApplicationTargets() {
                let target = entry.target
                guard let pid = target.processID else { continue }
                let id = Self.targetIdentifier(for: target, kind: .application)
                guard seenAppKeys.insert(id).inserted else { continue }
                setupAvailableAppTargets[id] = (target, win)

                let title = target.title ?? target.applicationName ?? "应用"
                let subtitle = entry.windowCount > 1
                    ? "\(entry.windowCount) 个窗口 · 仅录此应用（屏蔽其他）"
                    : "仅录此应用窗口（屏蔽其他应用）"
                let icon = NSRunningApplication(processIdentifier: pid)?.icon
                appItems.append(.init(id: id, kind: .application, title: title, subtitle: subtitle, appIcon: icon))
            }
        }
        panel.setAvailableTargets(windows: windowItems, applications: appItems)
    }

    static func targetIdentifier(for target: DetectionTarget, kind: RecordingScopeKind) -> String {
        switch kind {
        case .window:
            return "win:\(target.windowID ?? 0)"
        case .application:
            return "app:\(target.processID ?? 0):\(target.displayID)"
        default:
            return kind.rawValue
        }
    }

    /// 用户在准备岛的可见窗口/应用列表中直接选定某一目标（无需在屏幕上盲找）。
    func commitRecordingTargetFromList(kind: RecordingScopeKind, targetID: String) {
        let entry: (target: DetectionTarget, window: OverlayWindow)?
        switch kind {
        case .window:
            entry = setupAvailableWindowTargets[targetID]
        case .application:
            entry = setupAvailableAppTargets[targetID]
        default:
            entry = nil
        }
        guard let (target, win) = entry else { return }
        let screenRect = RecordingScopeComposer.captureScreenRect(for: target) {
            win.appKitScreenRect(forLocalRect: $0)
        }
        setupTargets[kind] = SetupTarget(target: target, screenRect: screenRect)
        endRecordingTargetPick()
        setupPanelStorage?.setTarget(kind: kind, title: target.title ?? kind.displayName, targetID: targetID)
        updateSetupPreview()
    }

    /// 选取过程中鼠标移到了某个目标上（或移开了）。
    func recordingPickHovered(_ target: DetectionTarget?, in window: OverlayWindow) {
        guard setupPickKind != nil else { return }
        setupPanelStorage?.setCandidateTitle(target?.title)

        guard let target else {
            // 指针到了没有目标的区域：退回「已锁定目标」或干脆收起预览框，
            // 而不是留在上一个候选上——那会让人以为鼠标下面就是它。
            updateSetupPreview()
            return
        }
        // 候选框画的是**指针下的那个对象**（应用层就是该应用的窗口范围），
        // 而锁定后画的是**实际录制范围**（应用层是整块显示器）。
        // 两者必须分开：用候选框当录制边界，用户会以为只录了那一小块。
        setupPreviewFrameStorage?.show(
            rect: window.appKitScreenRect(forLocalRect: target.rect),
            appearance: .candidate
        )
    }

    /// 用户单击锁定了录制目标。
    func recordingPickCommitted(_ target: DetectionTarget, in window: OverlayWindow) {
        guard let kind = setupPickKind, kind.requiresTarget else { return }
        let screenRect = RecordingScopeComposer.captureScreenRect(for: target) {
            window.appKitScreenRect(forLocalRect: $0)
        }
        setupTargets[kind] = SetupTarget(target: target, screenRect: screenRect)
        endRecordingTargetPick()
        let tid = Self.targetIdentifier(for: target, kind: kind)
        setupPanelStorage?.setTarget(kind: kind, title: target.title ?? kind.displayName, targetID: tid)
        updateSetupPreview()
        logger.notice("""
            录制目标已选定：\(kind.rawValue, privacy: .public) \
            标题=\(target.title ?? "-", privacy: .public) \
            windowID=\(target.windowID.map(String.init) ?? "-", privacy: .public) \
            processID=\(target.processID.map(String.init) ?? "-", privacy: .public) \
            捕获矩形=\(NSStringFromRect(screenRect), privacy: .public)
            """)
    }

    /// 用户按 ESC 放弃了选取。
    func cancelRecordingTargetPick() {
        endRecordingTargetPick()
        updateSetupPreview()
        logger.notice("录制目标选取已取消")
    }

    /// 范围组装与预览决策的输入（逻辑见 `RecordingScopeComposer`）。
    var setupComposerState: RecordingScopeComposer.State {
        var state = RecordingScopeComposer.State()
        // 面板不存在（从未进入准备 / 已完成收尾）时等价于「没有选择任何范围」。
        if let panel = setupPanelStorage, panel.isVisible {
            state.kind = panel.selectedKind
        } else {
            state.kind = nil
        }
        state.targets = setupTargets
        state.selectionRect = setupSelectionRect
        state.selectionDisplayID = setupSelectionDisplayID
        state.selectionScreenRect = setupSelectionScreenRect
        state.displayScreenRect = fullScreenRectForSetup()
        return state
    }

    /// 按当前状态刷新预览范围框（决策点见 `RecordingScopeComposer.previewRect`）。
    func updateSetupPreview() {
        let activeKind = (setupPanelStorage?.isVisible == true) ? setupPanelStorage?.selectedKind : nil
        for window in windows {
            window.overlayView.recordSetupScopeKind = activeKind
        }
        guard let rect = RecordingScopeComposer.previewRect(setupComposerState) else {
            setupPreviewFrameStorage?.hide()
            setupPanelStorage?.updatePreviewRect(nil)
            return
        }
        ensureSetupPreviewFrame().show(rect: rect, appearance: .preview)
        setupPanelStorage?.updatePreviewRect(rect)
    }

    /// 准备阶段开关摄像头实时预览气泡。
    func setSetupCameraPreview(enabled: Bool, referenceRect: CGRect?) {
        if enabled {
            let bubble: CameraPreviewBubbleController
            if let existing = setupCameraBubbleStorage {
                bubble = existing
            } else {
                let created = CameraPreviewBubbleController(persistsPreferences: true)
                created.onUserClosed = { [weak self] in
                    self?.setupCameraBubbleStorage = nil
                    self?.setupPanelStorage?.syncCameraToggleFromBubble(enabled: false)
                }
                setupCameraBubbleStorage = created
                bubble = created
            }
            let targetRect = RecordingScopeComposer.previewRect(setupComposerState) ?? referenceRect
            bubble.show(near: targetRect)
        } else {
            if let bubble = setupCameraBubbleStorage {
                setupCameraBubbleStorage = nil
                bubble.onUserClosed = nil
                bubble.dismissAndStopCamera()
            }
        }
    }

    /// 准备阶段所属显示器的整屏矩形（AppKit 屏幕坐标）。
    func fullScreenRectForSetup() -> CGRect? {
        if let displayID = setupSelectionDisplayID,
           let window = windows.first(where: { $0.displayID == displayID }) {
            return window.frame
        }
        return windows.first?.frame
    }

    /// 组装录制范围与它的屏幕矩形（**范围与矩形同源**，见 `RecordingScopeComposer`）。
    ///
    /// 传入的 `kind` 覆盖面板当前选择：诊断会用它验证「切到某范围后的最终请求」，
    /// 而不必真的去点面板。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func composeRecordingScope(
        kind: RecordingScopeKind
    ) -> (scope: CaptureScope, screenRect: CGRect)? {
        var state = setupComposerState
        state.kind = kind
        return RecordingScopeComposer.compose(state)
    }

    /// 用户确认开始录制。
    func startRecordingRequested(
        kind: RecordingScopeKind,
        audio: AudioSettings,
        output: RecordingOutputChoice,
        launchOptions: RecordingLaunchOptions = RecordingLaunchOptions()
    ) {
        guard let composed = composeRecordingScope(kind: kind) else {
            // 范围不成立（例如目标只有矩形没有身份）：不发出请求，
            // 也不收起会话——用户的截图与标注还在。
            logger.error("录制范围不可用，忽略开始请求：\(kind.rawValue, privacy: .public)")
            NSSound.beep()
            return
        }
        logger.notice(
            "开始录制：\(composed.scope.displayName, privacy: .public) 模式=\(launchOptions.mode.rawValue, privacy: .public)"
        )
        // 在 `dismiss()` 释放准备浮层之前摘出实时摄像头气泡：
        // 若本次需要摄像头且非 GIF，零闪断移交给 AppDelegate 贯穿录制全程；否则立即关闭熄灯。
        let handedOffBubble = setupCameraBubbleStorage
        setupCameraBubbleStorage = nil
        handedOffBubble?.onUserClosed = nil
        let effectiveIsGIF = (launchOptions.mode == .quick && output.isGIF)
        let bubbleForRecording: CameraPreviewBubbleController?
        if launchOptions.capturesCamera && !effectiveIsGIF {
            bubbleForRecording = handedOffBubble
        } else {
            handedOffBubble?.dismissAndStopCamera()
            bubbleForRecording = nil
        }

        // 交给 AppDelegate 显示正式的录制范围框（红色），预览框先撤
        setupPreviewFrameStorage?.hide()
        endRecordingTargetPick()
        // 交回输入：会话即将结束，面板回调与键盘接管都要拆掉，
        // 否则 `dismiss` 之后还留着一套指向已释放视图的闭包。
        endRecordSetupInput()
        dismiss()
        // 用通知而不是直接持有录制控制器：覆盖层只负责「捕获意图」，
        // 谁来执行属于装配层（AppDelegate）的决定，两者不应相互依赖。
        var userInfo: [AnyHashable: Any] = [
            NotificationUserInfoKey.captureScope: composed.scope,
            NotificationUserInfoKey.recordingRect: composed.screenRect as Any,
            NotificationUserInfoKey.audioSettings: audio,
            NotificationUserInfoKey.outputChoice: output,
            NotificationUserInfoKey.launchOptions: launchOptions
        ]
        if let bubbleForRecording {
            userInfo[NotificationUserInfoKey.cameraPreviewBubble] = bubbleForRecording
        }
        NotificationCenter.default.post(
            name: .anShotStartRecording,
            object: nil,
            userInfo: userInfo
        )
    }

    /// 用户取消了录制准备。
    func cancelRecordingSetup() {
        // 只关面板与预览框：覆盖层与标注状态保持原样，用户继续截图编辑。
        endRecordingTargetPick()
        setupPreviewFrameStorage?.hide()
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        // 交回输入：截图识别、框选、标注、快捷键全部恢复。
        endRecordSetupInput()
        // 准备已经结束：把两个浮窗彻底释放，空闲期不保留任何隐藏窗口。
        // 下次打开准备面板会重新创建，音频/输出偏好由 `RecordingPreferencesStore` 恢复。
        discardRecordingSetupOverlays()
        logger.notice("取消录制准备，返回截图编辑")
    }

    func presentSaveFailure(_ reason: String, image: CGImage, in window: NSWindow?) {
        // 「好」只是关掉提示——如果失败原因是「固定文件夹已失效」，
        // 用户关掉后再试一次还是同样的失败，他会陷入循环。
        // 所以把「另存为…」摆在第一颗按钮：它绕开坏掉的设置直接走保存面板，
        // 无论配置成什么都能把图存下来。
        NSSound.beep()
        // 告警框可能因宿主窗口已关闭而无法展示；Toast 保证失败原因至少被看见一次。
        ToastPresenter.show("保存失败：\(reason)", tone: .error)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存失败"
        alert.informativeText = reason + "\n\n截图仍保留在当前会话中。"
        alert.addButton(withTitle: "另存为…")
        alert.addButton(withTitle: "好")

        // 优先挂在发起导出的窗口：多显示器时错误提示应当出现在
        // 用户正在操作的那一块屏上。
        let host = window ?? windows.first
        guard let host else { return }

        alert.beginSheetModal(for: host) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                self?.saveWithPanelKeepingSession(image)
            }
        }
    }

    /// 走系统保存面板。取消则保留会话，成功则结束会话。
    func saveWithPanelKeepingSession(_ image: CGImage) {
        let backingScale = exportBackingScale(in: windows.first)
        let suspended = suspendFullScreenOverlaysForModal()
        let outcome = SessionExporter.saveWithPanel(
            image,
            suggestedName: Exporter.defaultFileName(),
            backingScale: backingScale,
            initialFormat: settings.exportFormat,
            initialQuality: settings.exportQuality,
            enablePNGOptimization: settings.pngLosslessOptimize
        )
        switch outcome {
        case .saved(let url):
            logger.notice("export save (panel): \(url.path, privacy: .public)")
            onArtifact?(CaptureArtifact(
                kind: .screenshot,
                source: currentSource(mode: "region"),
                image: image,
                fileURL: url,
                delivery: .saved
            ))
            dismiss()
        case .cancelled:
            restoreFullScreenOverlaysAfterModal(suspended)
            logger.notice("export save (panel): cancelled by user")
        case .failed(let reason):
            restoreFullScreenOverlaysAfterModal(suspended)
            logger.error("export save (panel) failed: \(reason, privacy: .public)")
            NSSound.beep()
        }
    }

    /// 关闭全部窗口并释放底图。不做任何延迟回收。
    func teardown() {
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }

        // 导出仍在后台进行时用户直接取消会话：收掉可能滞留的「正在导出」提示。
        // 正常成功路径会先 `finishExport` 再 `dismiss`，不会误伤成功 Toast。
        if isExporting {
            endExport()
            didShowExportBusyToast = false
            ToastPresenter.dismissImmediately()
        }

        sessionID = nil
        sessionImageHasEmbeddedShadow = false
        // 若处于贴图原地补画态且用户取消/关闭窗口，无损恢复原贴图显示。
        if let editingPin = inlineEditingPin {
            inlineEditingPin = nil
            editingPin.showPin()
        }
        // OCR 浮窗与覆盖层生命周期解耦：覆盖层退出不关闭独立 OCR 面板，仅终止长截图会话。
        scrollshot?.cancel()
        scrollshot = nil
        // 准备面板与预览框：用户完全可能在正在选取录制目标时直接按 ESC
        // 退出会话，那时它们还开着。会话结束就不再需要——连同窗口一起销毁，
        // 而不是留着一个隐藏面板等下一次录制（下一次会按需重建）。
        endRecordingTargetPick()
        // 滚动截图的选区框与浮层同理：会话可能以任何方式终止
        //（ESC、切屏、切回应用），结束时它们必须离开屏幕并释放。
        discardScrollshotOverlays()
        discardRecordingSetupOverlays()
        endRecordSetupInput()
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        setupSelectionRect = nil
        setupSelectionScreenRect = nil
        setupSelectionDisplayID = nil

        // 取色器是共享窗口：会话结束必须收起并还原它的层级，
        // 否则本会话为了压住覆盖层提到的最高层会一直留在系统里。
        // 面板全局只有一个，收起一次即可。
        windows.first?.overlayView.dismissColorPanel()

        for window in windows {
            window.onWindowWillClose = nil
            // 显式释放底图，不依赖 ARC 的释放时机。
            window.overlayView.releaseBackdropMemory()
            window.overlayView.editorState = nil
            window.overlayView.onCancel = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        selection = nil
        onSelectionChanged?(nil)
        // 样式在会话结束落盘：不在 `style.didSet` 里写，是因为拖动
        // 线宽滑块会在一秒内产生几十次变更，每次都写 UserDefaults
        // 既慢又没有必要。用户真正在意的是「下一次还是这个样式」。
        if let editorState {
            EditorStyleStore.shared.save(editorState.style)
        }
        editorState = nil
        pendingIntent = .capture
        documentSource = nil
        sessionBackingScale = nil
        isPresenting = false
        // 覆盖层的 crosshair / 对角光标不是系统光标，
        // 窗口关闭后系统不会自动恢复。
        NSCursor.arrow.set()
        onSessionStateChanged?()
        // 一次会话释放了底图、合成缓存与若干浮窗：等当前事件栈清空后
        // 统一把这些空闲堆页归还给系统，空闲态内存才能真正回落。
        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: - 辅助

    /// 键盘输入的目标窗口：鼠标所在显示器的窗口，回退到主显示器。
    /// 默认选区所属的显示器。
    static func defaultSelectionDisplayID(in targets: [ScreenTarget]) -> CGDirectDisplayID? {
        defaultSelectionTarget(in: targets)?.displayID
    }

    /// 鼠标所在显示器的整屏像素矩形；取不到时返回 `nil`（即无默认选区）。
    static func defaultSelectionPixelRect(in targets: [ScreenTarget]) -> PixelRect? {
        guard let target = defaultSelectionTarget(in: targets) else { return nil }

        let scale = DisplayGeometry.scaleFactor(for: target.displayID)
        let bounds = DisplayGeometry.bounds(for: target.displayID)
        // `bounds` 是**全局**显示坐标（原点在主屏左上），而编辑器与视图的
        // 像素坐标是**本显示器局部**的。副屏直接拿全局原点乘 scale，会把
        // 整屏选区整体平移到本屏之外：右侧副屏导出宽度为 0（只剩一声响），
        // 左侧副屏则只截到残缺一角。
        //
        // 与 `DetectionSession.displayTarget` 一致，先把全局矩形平移成本屏
        // 局部坐标再换像素。`CGDisplayBounds` 与视图坐标同为左上原点、y 向下，
        // 因此只需平移，不需要 AppKit 的上下翻转。
        let local = DetectionGeometry.localRect(fromGlobal: bounds, displayBounds: bounds)
        let pixel = CoordinateConversion.pixelRect(fromLogical: local, scaleFactor: scale)
        return pixel.isNonEmpty ? pixel : nil
    }

    /// 默认选区落在哪块显示器：鼠标所在的那块，退到主屏，再退到第一块。
    static func defaultSelectionTarget(in targets: [ScreenTarget]) -> ScreenTarget? {
        let mouseLocation = NSEvent.mouseLocation
        return targets.first { $0.screen.frame.contains(mouseLocation) }
            ?? targets.first { $0.displayID == DisplayGeometry.mainDisplay() }
            ?? targets.first
    }

    /// 把键盘焦点交给某块显示器的覆盖层窗口。
    ///
    /// 会话开始时只让鼠标所在屏成为 key；之后选区归属会随识别悬停、
    /// 选区提交、撤销/重做切到另一块屏。不跟着切换的话，回车 / ⌘C 仍由
    /// 旧窗口处理，而 `performExport` 用的是**旧窗口的底图**去裁**新屏的
    /// 像素矩形**——用户得到的是另一块屏的画面。这是多显示器键盘导出的根因。
    func focusOverlayWindow(for displayID: CGDirectDisplayID) {
        guard let window = windows.first(where: { $0.displayID == displayID }) else { return }
        // 已经是 key 就不打扰：文字编辑期间 firstResponder 是输入控件，
        // 无条件 makeFirstResponder 会把输入焦点抢走。
        guard !window.isKeyWindow else { return }
        window.makeKey()
        _ = window.makeFirstResponder(window.overlayView)
    }

    func keyWindowCandidate(in candidates: [OverlayWindow]) -> OverlayWindow? {
        let mouseLocation = NSEvent.mouseLocation
        if let underPointer = Self.screenTargets().first(where: { $0.screen.frame.contains(mouseLocation) }),
           let match = candidates.first(where: { $0.displayID == underPointer.displayID }) {
            return match
        }
        let mainDisplayID = DisplayGeometry.mainDisplay()
        return candidates.first { $0.displayID == mainDisplayID } ?? candidates.first
    }

    struct ScreenTarget {
        let screen: NSScreen
        let displayID: CGDirectDisplayID
    }

    /// 当前连接的全部显示器。
    ///
    /// 以 `NSScreen.screens` 为准而非 `DisplayGeometry.activeDisplays()`：
    /// 建窗需要 `NSScreen`（提供 frame），两处数据源混用会产生对不上的风险。
    static func screenTargets() -> [ScreenTarget] {
        NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else {
                logger.error("screen without NSScreenNumber ignored; frame=\(NSStringFromRect(screen.frame), privacy: .public)")
                return nil
            }
            return ScreenTarget(screen: screen, displayID: displayID)
        }
    }

    /// 底图总字节数（BGRA8 估算），用于核对内存预算。
    static func backdropBytes(_ backdrops: [CGDirectDisplayID: CGImage]) -> Int {
        backdrops.values.reduce(0) { total, image in
            total + image.bytesPerRow * image.height
        }
    }

    /// 单调时钟的时间差，单位毫秒。
    ///
    /// 标记 `nonisolated`：会在 `withTaskGroup` 的 Sendable 子任务里调用，
    /// 那里不在主 actor 上，而本方法不访问任何隔离状态。
    nonisolated static func milliseconds(
        _ from: ContinuousClock.Instant,
        _ to: ContinuousClock.Instant
    ) -> String {
        let duration = from.duration(to: to)
        let components = duration.components
        let value = Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }
}
