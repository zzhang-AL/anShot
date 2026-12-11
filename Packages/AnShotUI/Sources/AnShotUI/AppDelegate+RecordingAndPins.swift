//
//  AppDelegate+RecordingAndPins.swift
//  AnShotUI
//
//  应用层编排：屏幕录制、录屏工作台导出与固定截图（Pin）管理。
//

import AppKit
import AnShotCapture
import AnShotCore
import AVFoundation
import ImageIO

private let logger = AnShotLog.lifecycle

@MainActor
extension AppDelegate {

    // MARK: - 录制

    /// 开始全屏录制。
    ///
    /// 当前只提供全屏：区域/窗口/应用范围需要一套「选区后直接进入录制」的交互，
    /// 与 M1 截图「选区后进入标注」的流程不同，属独立工作。
    /// 监听来自覆盖层的录制请求。
    func observeRecordingRequests() {
        NotificationCenter.default.addObserver(
            forName: .anShotStartRecording,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // 先把通知里的值取出来。
            //
            // 它们都是 Sendable 值类型，可安全跨隔离域；而 `Notification` 本身
            // 不是 Sendable，若在 `assumeIsolated` 里继续用它，会触发
            // `#SendingRisksDataRace`——那不是误报，而是在指出
            // 「不该把非 Sendable 的引用带进主线程域」。
            guard let scope = note.userInfo?[NotificationUserInfoKey.captureScope] as? CaptureScope else {
                return
            }
            let controlBarRect = note.userInfo?[NotificationUserInfoKey.recordingRect] as? CGRect
            // 音频设置由准备面板确认后随通知传入；缺省时与面板默认值一致（都勾选）。
            let audio = note.userInfo?[NotificationUserInfoKey.audioSettings] as? AudioSettings
                ?? AudioSettings(systemAudio: true, microphone: true)
            // 输出格式同样由面板确认；缺省为 MP4（与面板的初始选项一致）。
            let output = note.userInfo?[NotificationUserInfoKey.outputChoice] as? RecordingOutputChoice
                ?? .movie
            let launchOptions = note.userInfo?[NotificationUserInfoKey.launchOptions] as? RecordingLaunchOptions
                ?? RecordingLaunchOptions()
            let cameraBubble = note.userInfo?[NotificationUserInfoKey.cameraPreviewBubble] as? CameraPreviewBubbleController

            // `queue: .main` 保证闭包在主线程执行，但 `addObserver` 的闭包在类型上
            // 是 nonisolated（`@Sendable`），编译器无从得知这一点。
            //
            // `assumeIsolated` 把「已知在主线程」显式表达出来，并附**运行期断言**：
            // 若将来有人把 queue 改成非主队列，它会立刻崩在出错处，
            // 而不是静默地在后台线程上碰 AppKit（那类缺陷只在偶发时机暴露）。
            MainActor.assumeIsolated {
                guard let self else { return }
                self.startRecording(
                    scope: scope,
                    audio: audio,
                    output: output,
                    controlBarRect: controlBarRect,
                    countdownSeconds: launchOptions.countdownSeconds,
                    launchOptions: launchOptions,
                    cameraBubble: cameraBubble
                )
            }
        }
    }

    /// 菜单入口：全屏录制。
    ///
    /// **固定 MP4**，不给菜单加 GIF 入口：这条路径不经过准备面板，
    /// 若在这里就能一键录 GIF，用户既看不到时长上限、也无法选档位，
    /// 而到达上限会自动停录——参数必须在开始前可见（GIF 只能从面板发起）。
    @objc func startFullScreenRecording() {
        guard !recordingController.isActive else {
            ToastPresenter.show("正在录制中，请先停止当前录制")
            return
        }
        // 菜单栏「立即全屏录制」直录不串味读取准备面板的 3 秒倒计时偏好（Phase 5.3 修复）。
        startRecording(
            scope: .display(DisplayGeometry.mainDisplay()),
            output: .movie,
            countdownSeconds: 0
        )
    }


    func startRecording(
        scope: CaptureScope,
        audio: AudioSettings = AudioSettings(systemAudio: true, microphone: true),
        output: RecordingOutputChoice,
        controlBarRect: CGRect? = nil,
        countdownSeconds explicitCountdown: Int? = nil,
        launchOptions: RecordingLaunchOptions = RecordingLaunchOptions(),
        cameraBubble: CameraPreviewBubbleController? = nil
    ) {
        guard !recordingController.isActive else {
            cameraBubble?.dismissAndStopCamera()
            ToastPresenter.show("正在录制中，请先停止当前录制")
            return
        }
        // 收起上一轮可能尚未关闭的非阻塞失败卡片
        if let oldFailure = recordingFailurePanelStorage {
            recordingFailurePanelStorage = nil
            oldFailure.dismiss()
        }
        // 演播室模式的原始录屏、摄像头轨与工程 JSON 集中收纳进 `StudioProjectLibrary`，
        // 避免把一堆散装中间文件甩在用户桌面；快速直出模式则直接落到用户保存目录。
        let isStudioSession = (launchOptions.mode == .studio)
        let outputURL: URL = isStudioSession
            ? StudioProjectLibrary.makeNewProjectSourceURL()
            : RecordingController.defaultOutputURL(for: settings, output: output)
        logger.notice("开始录制：\(outputURL.path, privacy: .public)")

        // 录制界面**此刻才创建**：应用其余时间（包括菜单栏常驻）不持有这两个窗口。
        let showFrame = settings.recordingShowRegionFrame
        let bar = ensureRecordingBar()
        let frame: RecordingRegionFrame? = showFrame ? ensureRecordingFrame() : nil

        recordingController.onUpdate = { [weak self] state, elapsed in
            self?.recordingBarStorage?.update(state: state, elapsed: elapsed)
            if showFrame {
                self?.recordingFrameStorage?.update(appearance: state == .paused ? .paused : .recording)
            }
            self?.refreshMenuTitle()
        }
        recordingController.onCountdownTick = { [weak self] remaining in
            self?.recordingBarStorage?.updateCountdown(remaining)
        }
        recordingController.onExportProgress = { [weak self] value in
            self?.exportProgress = value
            self?.recordingBarStorage?.updateExportProgress(value)
        }
        recordingController.onFinish = { [weak self] outcome in
            // 会话结束即销毁控制条与范围框，并断开本轮所有闭包。
            self?.releaseRecordingUI()
            self?.refreshMenuTitle()
            if case .cancelled = outcome, isStudioSession {
                StudioProjectLibrary.removeEmptyProjectFolderIfNeeded(forSourceURL: outputURL)
            }
            self?.reportRecordingOutcome(outcome)
        }

        bar.onTogglePause = { [weak self] in
            guard let self else { return }
            Task { await self.recordingController.togglePause() }
        }
        bar.onStop = { [weak self] in
            guard let self else { return }
            Task { await self.recordingController.stop() }
        }
        bar.onCancel = { [weak self] in
            guard let self else { return }
            Task { await self.recordingController.cancel() }
        }
        bar.onToggleLiveAnnotation = { [weak self] in
            self?.toggleRecordingLiveAnnotation(rect: controlBarRect, screen: Self.screen(for: scope, rect: controlBarRect))
        }
        bar.onToggleCameraSpotlight = { [weak self] in
            self?.activeCameraBubbleStorage?.toggleSpotlight()
        }

        let countdownSeconds = explicitCountdown ?? RecordingSetupPanel.preferredCountdownSeconds
        bar.update(state: .preparing, elapsed: 0)
        if countdownSeconds > 0 {
            bar.updateCountdown(countdownSeconds)
        }
        let gifLimit: TimeInterval?
        if case .gif(let gifSettings) = output {
            gifLimit = gifSettings.maximumDuration
        } else {
            gifLimit = nil
        }
        let targetScreen = Self.screen(for: scope, rect: controlBarRect)
        bar.show(near: controlBarRect, on: targetScreen, gifLimit: gifLimit)
        if let frame {
            frame.show(
                rect: controlBarRect ?? targetScreen?.frame ?? .zero,
                appearance: .recording
            )
            startWindowFollowing(scope: scope)
        }

        // 接管或启动实时悬浮摄像头预览气泡，保证开启摄像头后在录制全程始终能看到自己。
        let isStudio = (launchOptions.mode == .studio)
        let effectiveIsGIF = (!isStudio && output.isGIF)
        let wantsCamera = launchOptions.capturesCamera && !effectiveIsGIF
        if wantsCamera {
            let bubble: CameraPreviewBubbleController?
            if let handedOff = cameraBubble {
                bubble = handedOff
            } else if CameraPermission.hasAvailableCamera {
                let created = CameraPreviewBubbleController(persistsPreferences: true)
                bubble = created
            } else {
                bubble = nil
            }
            if let bubble {
                // 演播室模式：把实时气泡排除在主屏画面外，旁路写入无损独立轨道，避免重影；
                // 快速 MP4 模式：保留气泡在画面内，所见即所得直接录成带自拍气泡的成片。
                bubble.excludedFromScreenCapture = isStudio
                bubble.onUserClosed = { [weak self] in
                    self?.activeCameraBubbleStorage = nil
                    self?.recordingBarStorage?.setCameraSpotlightControlsVisible(false)
                }
                bubble.onSpotlightChanged = { [weak self] active in
                    self?.recordingBarStorage?.setCameraSpotlightActive(active)
                    self?.recordingController.recordCameraSpotlight(isSpotlight: active)
                }
                activeCameraBubbleStorage = bubble
                let bubbleHostRect = controlBarRect ?? targetScreen?.frame
                if !bubble.isVisible {
                    bubble.show(near: bubbleHostRect)
                }
                // 进入录制态：自动启用光标靠近缩小穿透避让 + 全局 ⌃⌥C 主讲放大快捷键，并在控制条展示聚焦按钮
                bubble.setRecordingModeActive(true, referenceRect: bubbleHostRect)
                bar.setCameraSpotlightControlsVisible(true, active: bubble.isSpotlightActive)
            } else {
                bar.setCameraSpotlightControlsVisible(false)
            }
        } else {
            bar.setCameraSpotlightControlsVisible(false)
            cameraBubble?.dismissAndStopCamera()
        }

        // 把本应用自己的录制 UI 排除在画面之外。不能只靠窗口层级或
        // nonactivatingPanel——那些都不影响 SCStream 是否采集该窗口。
        var excludedWindowIDs = [bar.windowID, frame?.windowID]
            .compactMap { $0 }
        if isStudio, let bubbleWindowID = activeCameraBubbleStorage?.windowID {
            excludedWindowIDs.append(bubbleWindowID)
        }
        logger.notice("排除录制 UI 窗口：\(excludedWindowIDs.map(String.init).joined(separator: ","), privacy: .public)")

        recordingController.start(
            scope: scope,
            audio: audio,
            output: output,
            excludedWindowIDs: excludedWindowIDs,
            outputURL: outputURL,
            countdownSeconds: countdownSeconds,
            options: launchOptions,
            sharedCameraCapturer: isStudio ? activeCameraBubbleStorage?.capturer : nil,
            initialCameraOverlayStyle: isStudio ? activeCameraBubbleStorage?.currentStudioOverlayStyle : nil
        )
        // 若用户在开始录制前已在准备态切入主讲居中态，立即同步一条起始遥测事件让演播室从 t=0 平滑衔接
        if isStudio, activeCameraBubbleStorage?.isSpotlightActive == true {
            recordingController.recordCameraSpotlight(isSpotlight: true)
        }
        // 菜单在 `menuWillOpen` 时自动重建，此处无需手动刷新
    }

    /// 录制范围所在的屏幕。
    ///
    /// 显示器 / 区域 / 应用范围自带 displayID，直接按它找；窗口范围没有，
    /// 用录制矩形的重叠面积判断；都取不到时退回主屏（`screens.first` 即菜单栏所在屏，
    /// 与 `CGMainDisplayID()` 一致）。
    static func screen(for scope: CaptureScope, rect: CGRect?) -> NSScreen? {
        let displayID: CGDirectDisplayID?
        switch scope {
        case .display(let id), .region(let id, _), .application(_, let id):
            displayID = id
        default:
            displayID = nil
        }
        if let displayID, let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) {
            return screen
        }
        return rect.flatMap(RecordingControlBar.screen(overlapping:)) ?? NSScreen.screens.first
    }

    /// 窗口范围时启动范围框跟随；其它范围不启（全屏/区域/应用的范围不随窗口变）。
    func startWindowFollowing(scope: CaptureScope) {
        stopWindowFollowing()
        guard case .window(let windowID) = scope else { return }
        let follower = WindowFrameFollower(windowID: windowID) { [weak self] rect in
            // 跟随同时会重算贴屏幕角的圆角（`RecordingRegionFrame.update` 内部处理）。
            self?.recordingFrameStorage?.update(rect: rect)
        }
        follower.start()
        windowFollower = follower
    }

    func stopWindowFollowing() {
        windowFollower?.stop()
        windowFollower = nil
    }

    @objc func stopRecording() {
        Task { await recordingController.stop() }
    }

    @objc func toggleRecordingPause() {
        Task { await recordingController.togglePause() }
    }

    @objc func cancelRecording() {
        Task { await recordingController.cancel() }
    }

    /// 会话结束后的反馈。
    ///
    /// 失败时必须让用户看到原因（磁盘满、流中断、权限不足），
    /// 静默结束会让用户以为录到了东西。
    func reportRecordingOutcome(_ outcome: RecordingController.Outcome) {
        switch outcome {
        case .finished(let url, let duration, let reachedLimit, let studioProjectURL):
            logger.notice("录制完成：\(url.path, privacy: .public) 时长=\(duration, privacy: .public)s")
            // 异步提取首帧缩略图与真实像素宽高并写回历史记录，避免在历史列表全显 0 × 0 空白图标。
            recordVideoIntoHistory(at: url)

            // 演播室模式录制完成后自动打开录屏演播室窗口，开箱即享自动跟随缩放与精修工作台（窗口本身已呈现，无需再弹气泡）。
            if let studioProjectURL,
               let project = try? RecordingStudioProject.load(from: studioProjectURL) {
                openRecordingStudio(project: project, sidecarURL: studioProjectURL)
            } else {
                // 非阻塞提示：录制结束后用户往往马上要回到刚才的应用，
                // 一个模态弹窗会把焦点和节奏一起打断。
                let message = reachedLimit
                    ? "录制完成（已达 GIF 上限）：\(url.lastPathComponent)"
                    : "录制完成：\(url.lastPathComponent)"
                ToastPresenter.show(message, actionTitle: "在访达中显示", category: .recordingAndStudio) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            logger.notice("recording duration=\(duration, privacy: .public)s")
        case .cancelled:
            // 用户自己取消的会话：没有产物，也没有失败，不需要再弹一个
            // 「录制失败」去通知他刚刚做了什么。界面已由 onFinish 的
            // 收尾逻辑收起，这里只留一条日志便于排查。
            logger.notice("录制已取消")
        case .failed(let message, let kept, let missingPermission):
            logger.error("录制失败：\(message, privacy: .public) 保留产物=\(kept?.url.path ?? "无", privacy: .public)")
            // 使用非阻塞液态玻璃浮层替代 `NSAlert.runModal()`：
            // `LSUIElement` 应用调用模态弹窗会冻结主线程并导致 macOS 下按钮失灵无法点击。
            if let previous = recordingFailurePanelStorage {
                recordingFailurePanelStorage = nil
                previous.dismiss()
            }
            let failurePanel = RecordingFailurePanel(
                title: "录制失败",
                message: message,
                kept: kept,
                showsSettingsButton: missingPermission != nil,
                onReveal: { url in
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                },
                onOpenSettings: missingPermission.map { perm in
                    { [weak self] in self?.openPrivacySettings(for: perm) }
                },
                onClose: { [weak self] in
                    self?.recordingFailurePanelStorage = nil
                    IdleMemoryReclaimer.shared.schedule()
                }
            )
            recordingFailurePanelStorage = failurePanel
            failurePanel.show()
        }
    }

    /// 打开系统设置里对应权限的隐私面板。
    ///
    /// 用户被弹窗告知「缺少麦克风权限」后，要自己在系统设置里找到那一行；
    /// 直接把他送到对应面板，是这条链路里唯一能省掉的一步。
    func openPrivacySettings(for permission: RecordingController.MissingPermission) {
        let pane: String
        switch permission {
        case .screenRecording:
            pane = "Privacy_ScreenCapture"
        case .microphone:
            pane = "Privacy_Microphone"
        case .camera:
            pane = "Privacy_Camera"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else {
            logger.error("无法构造隐私设置链接：\(pane, privacy: .public)")
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// 刷新菜单栏图标的计时显示。
    func refreshMenuTitle() {
        guard let button = statusItem?.button else { return }
        if recordingController.isActive {
            button.title = " ● " + RecordingControlBar.format(recordingController.elapsed)
        } else {
            button.title = ""
        }
    }

    /// 菜单点击触发截图时的下拉菜单淡出等待时长（150ms），避免菜单残影被拍入冻结底图。
    static let menuDismissDelayNanoseconds: UInt64 = 150_000_000

    @objc func startCapture() {
        overlayController.present(delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 顶边暂存坞偏好变更通知（供设置页与菜单栏同步）。
    static let topDockShelfDidChangeNotification = Notification.Name("AnShotTopDockShelfPreferencesDidChange")

    /// 多端同步配置变更通知（设置页修改配置后触发主程序启停或重连）。
    static let shelfSyncDidChangeNotification = Notification.Name("AnShotShelfSyncPreferencesDidChange")

    /// 多端同步实时连接状态变化通知（同步引擎状态或延迟更新后通知设置页刷新）。
    static let shelfSyncStateDidChangeNotification = Notification.Name("AnShotShelfSyncStateDidChange")

    /// 菜单入口：直接开启或关闭顶边灵动暂存坞并通知设置页同步状态。
    func setTopDockShelfEnabledFromMenu(_ enabled: Bool) {
        topDockShelfPreferences.isEnabled = enabled
        syncTopDockShelfState()
        NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
    }

    /// 菜单 / 快捷键入口：开启或切换灵动暂存坞（若未启用将自动开启并立即展开）。
    @objc func toggleTopDockShelfFromMenu() {
        if !topDockShelfPreferences.isEnabled {
            topDockShelfPreferences.isEnabled = true
            syncTopDockShelfState()
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
        ensureTopDockShelfController().toggleShelf()
    }

    func selectTopDockShelfPlacement(_ placement: TopDockShelfPlacement) {
        if let controller = topDockShelfControllerStorage {
            controller.selectPlacement(placement)
        } else {
            topDockShelfPreferences.placement = placement
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
    }

    /// 菜单入口：启动全屏演示白板 / 实时桌面标注模式。
    @objc func startDemoWhiteboardFlow() {
        if let existing = liveAnnotationControllerStorage, existing.isPresenting {
            releaseLiveAnnotationOverlay()
            return
        }
        let controller = LiveAnnotationOverlayController()
        controller.onClose = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.liveAnnotationControllerStorage === controller else { return }
                self.liveAnnotationControllerStorage = nil
                self.recordingBarStorage?.setLiveAnnotationActive(false)
            }
        }
        controller.onToggleRecordingRequested = { [weak self] in
            guard let self else { return }
            if self.recordingController.isActive {
                Task { await self.recordingController.stop() }
            } else {
                self.startFullScreenRecording()
            }
        }
        liveAnnotationControllerStorage = controller
        controller.start(mode: .demoWhiteboard)
    }

    /// 录屏控制条入口：一键开关透明边录边标注画布（画布随录像进入成片，控制条排除捕获）。
    func toggleRecordingLiveAnnotation(rect: CGRect?, screen: NSScreen?) {
        if let existing = liveAnnotationControllerStorage, existing.isPresenting {
            releaseLiveAnnotationOverlay()
            return
        }
        let controller = LiveAnnotationOverlayController()
        controller.onClose = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.liveAnnotationControllerStorage === controller else { return }
                self.liveAnnotationControllerStorage = nil
                self.recordingBarStorage?.setLiveAnnotationActive(false)
            }
        }
        liveAnnotationControllerStorage = controller
        controller.start(mode: .recordingOverlay(rect: rect, screen: screen))
        recordingBarStorage?.setLiveAnnotationActive(true)
    }

    /// 关闭并销毁当前实时标注 / 演示白板窗口。
    func releaseLiveAnnotationOverlay() {
        guard let controller = liveAnnotationControllerStorage else { return }
        liveAnnotationControllerStorage = nil
        controller.onClose = nil
        recordingBarStorage?.setLiveAnnotationActive(false)
        Task { @MainActor in controller.discard() }
    }

    /// 打开录屏演播室窗口（支持自动跟镜、背景美化、光标精修、粗剪与硬件导出；关闭即释放）。
    func openRecordingStudio(project: RecordingStudioProject, sidecarURL: URL? = nil) {
        if let existing = recordingStudioWindowStorage {
            existing.discard()
            recordingStudioWindowStorage = nil
        }
        let controller = RecordingStudioWindowController(project: project, sidecarURL: sidecarURL)
        controller.defaultExportDirectoryProvider = { [weak self] in
            self?.resolvedUserExportDirectory()
                ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
        controller.onClose = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.recordingStudioWindowStorage === controller else { return }
                self.recordingStudioWindowStorage = nil
                controller.discard()
            }
        }
        controller.onExportedFile = { [weak self] exportedURL in
            self?.recordVideoIntoHistory(at: exportedURL)
        }
        controller.onOpenExternalFileRequested = { [weak self] url in
            self?.openRecordingStudio(forInputURL: url)
        }
        controller.onOpenRecentProjectRequested = { [weak self] entry in
            self?.openRecordingStudio(projectEntry: entry)
        }
        controller.onDeleteCurrentProjectRequested = { folderURL in
            if StudioProjectLibrary.deleteProject(folderURL: folderURL) {
                ToastPresenter.show("已清理演播室工程源素材", category: .recordingAndStudio)
            }
        }
        controller.onClosedWithoutExport = { [weak self] savedSidecarURL in
            guard let self else { return }
            ToastPresenter.show(
                "演播室工程已自动保存，误关可随时恢复",
                actionTitle: "重新打开",
                category: .recordingAndStudio
            ) { [weak self] in
                if let savedSidecarURL,
                   let restored = try? RecordingStudioProject.load(from: savedSidecarURL) {
                    self?.openRecordingStudio(project: restored, sidecarURL: savedSidecarURL)
                } else {
                    self?.reopenLatestStudioProject()
                }
            }
        }
        recordingStudioWindowStorage = controller
        controller.show()
    }

    func resolvedUserExportDirectory() -> URL {
        switch settings.saveDestination {
        case .folder(let url):
            return url
        case .ask:
            return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
    }

    /// 一键恢复最近一次演播室编辑工程（防误关）。
    @objc func reopenLatestStudioProject() {
        if let existing = recordingStudioWindowStorage {
            existing.show()
            return
        }
        guard let latest = StudioProjectLibrary.latestProject() else {
            ToastPresenter.show("暂无已保存的演播室工程，可先录制或导入本地视频", category: .recordingAndStudio)
            return
        }
        openRecordingStudio(projectEntry: latest)
    }

    func openRecordingStudio(projectEntry entry: StudioProjectLibraryEntry) {
        guard let project = try? RecordingStudioProject.load(from: entry.projectFileURL) else {
            ToastPresenter.show("无法加载该演播室工程，源文件可能已移动", category: .recordingAndStudio)
            return
        }
        openRecordingStudio(project: project, sidecarURL: entry.projectFileURL)
    }

    /// 手动导入本地视频（MP4 / MOV）或 `.anshotstudio.json` 工程进入演播室二次生成。
    @objc func importVideoIntoRecordingStudio() {
        let openPanel = NSOpenPanel()
        openPanel.title = "导入视频或演播室工程"
        openPanel.prompt = "进入演播室"
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        openPanel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .json]
        NSApp.activate(ignoringOtherApps: true)
        guard openPanel.runModal() == .OK, let url = openPanel.url else { return }
        openRecordingStudio(forInputURL: url)
    }

    /// 统一处理视频文件或 `.anshotstudio.json` 工程文件导入。
    func openRecordingStudio(forInputURL url: URL) {
        if url.lastPathComponent.hasSuffix(RecordingStudioProject.sidecarSuffix) {
            if let project = try? RecordingStudioProject.load(from: url) {
                openRecordingStudio(project: project, sidecarURL: url)
            } else {
                ToastPresenter.show("工程文件解析失败或已损坏", category: .recordingAndStudio)
            }
            return
        }
        openRecordingStudio(forVideoURL: url)
    }

    /// 构建「最近演播室工程」子菜单（含时长、体积统计、目录管理与一键瘦身清理）。
    func makeStudioRecentProjectsMenu() -> NSMenu {
        let menu = NSMenu()
        let entries = StudioProjectLibrary.listProjects(limit: 8)
        let byteFmt = ByteCountFormatter()
        byteFmt.countStyle = .file

        if entries.isEmpty {
            let empty = NSMenuItem(title: "暂无已保存的演播室工程", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for entry in entries {
                let dur = RecordingControlBar.format(entry.duration)
                let size = byteFmt.string(fromByteCount: entry.totalBytes)
                let item = NSMenuItem(
                    title: "\(entry.displayName)  ·  \(dur)  (\(size))",
                    action: #selector(openStudioProjectFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry
                item.image = menuSymbol(entry.hasCamera ? "video.badge.checkmark" : "film")
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let totalBytes = StudioProjectLibrary.totalStorageBytes()
        let openFolder = makeAction(
            "打开演播室工程目录…（共 \(byteFmt.string(fromByteCount: totalBytes))）",
            #selector(revealStudioProjectsFolder),
            symbol: "folder"
        )
        menu.addItem(openFolder)

        if entries.count > 3 {
            let prune = makeAction(
                "清理较旧工程（仅保留最近 3 个）",
                #selector(pruneOldStudioProjects),
                symbol: "trash"
            )
            menu.addItem(prune)
        }
        return menu
    }

    @objc func openStudioProjectFromMenu(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? StudioProjectLibraryEntry else { return }
        openRecordingStudio(projectEntry: entry)
    }

    @objc func revealStudioProjectsFolder() {
        let root = StudioProjectLibrary.defaultRootDirectoryURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    @objc func pruneOldStudioProjects() {
        let result = StudioProjectLibrary.pruneOldProjects(keepingLatest: 3)
        if result.removedCount > 0 {
            let freed = ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)
            ToastPresenter.show("已清理 \(result.removedCount) 个旧演播室工程，释放 \(freed)", category: .recordingAndStudio)
        } else {
            ToastPresenter.show("当前没有需要清理的旧工程", category: .recordingAndStudio)
        }
    }

    /// 按磁盘视频路径打开演播室：若存在同目录 `.anshotstudio.json` 自动还原无损工程，否则为普通视频创建轻量演播室工程。
    func openRecordingStudio(forVideoURL url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            ToastPresenter.show("录屏文件已不在原位置", category: .recordingAndStudio)
            return
        }
        if let existing = RecordingStudioProject.loadSidecarIfPresent(forVideoURL: url) {
            openRecordingStudio(project: existing)
            return
        }
        Task { @MainActor [weak self] in
            let meta = await Task.detached(priority: .utility) { () -> (duration: TimeInterval, width: Int, height: Int, hasAudio: Bool) in
                let asset = AVURLAsset(url: url)
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                let vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                let aTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                var w = 1920
                var h = 1080
                if let vt = vTracks.first,
                   let nat = try? await vt.load(.naturalSize),
                   let tf = try? await vt.load(.preferredTransform) {
                    let s = nat.applying(tf)
                    w = max(2, Int(abs(s.width).rounded()))
                    h = max(2, Int(abs(s.height).rounded()))
                }
                return (max(0.5, dur.isFinite ? dur : 0.5), w, h, !aTracks.isEmpty)
            }.value
            guard let self else { return }
            let telemetry = RecordingTelemetry(
                duration: meta.duration,
                frameWidth: meta.width,
                frameHeight: meta.height,
                frameRate: 60,
                scaleFactor: 2.0,
                cursorHiddenInSourceVideo: false,
                hasSystemAudio: meta.hasAudio,
                hasMicrophone: false
            )
            let project = RecordingStudioProject(
                sourceVideoPath: url.path,
                telemetry: telemetry
            )
            self.openRecordingStudio(project: project)
        }
    }

    /// 异步提取录屏或演播室导出视频的缩略图与尺寸并写入历史记录。
    func recordVideoIntoHistory(at url: URL) {
        Task { @MainActor [weak self] in
            let metadata = await Task.detached(priority: .utility) {
                await Self.extractRecordingThumbnailAndSize(at: url)
            }.value
            guard let self else { return }
            self.historyStore.add(
                fileURL: url,
                thumbnailPNG: metadata.thumbnailPNG,
                pixelWidth: metadata.width,
                pixelHeight: metadata.height,
                kind: .recording,
                source: HistorySource(mode: "recording"),
                cached: false
            )
            self.refreshHistoryPanel()
        }
    }

    /// 菜单入口：打开轻量图片工作室（支持多图拼图与合并 PDF，关闭即销毁不常驻）。
    @objc func openImageStudio() {
        if let existing = imageStudioWindowStorage {
            existing.show()
            return
        }
        let controller = ImageStudioWindowController(initialMode: .collage)
        controller.onClose = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.imageStudioWindowStorage === controller else { return }
                self.imageStudioWindowStorage = nil
                controller.discard()
            }
        }
        imageStudioWindowStorage = controller
        controller.show()
    }

    /// 菜单入口：编辑磁盘上已有的图片。
    ///
    /// 不经过截图：用户已经有图时，再截一次屏只会得到一张画质更差的副本。
    @objc func openImageFile() {
        guard let choice = ImageSourceLauncher.chooseImage() else { return }
        overlayController.present(image: choice.image, sourceURL: choice.url)
    }

    /// 菜单入口：直接进入覆盖层独立窗体捕获模式（支持 Tab 穿透叠放窗口与 ⌥ 切换无阴影）。
    @objc func startWindowCaptureFlow() {
        overlayController.present(intent: .windowCapture, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：从窗口列表选一个窗口截图（含被遮挡/其它桌面）。
    @objc func chooseWindow() {
        windowPicker?.show()
        guard windowPicker == nil else { return }
        let picker = WindowPickerController(
            onChoose: { [weak self] choice in
                guard let self else { return }
                self.windowPicker = nil
                self.overlayController.present(
                    windowID: choice.windowID,
                    appName: choice.appName,
                    windowTitle: choice.title
                )
            },
            onCancel: { [weak self] in
                self?.windowPicker = nil
            }
        )
        windowPicker = picker
        picker.show()
    }

    /// 菜单入口：直接进入长截图，选区确定即开始滚动。
    @objc func startLongScreenshotFlow() {
        overlayController.present(intent: .longScreenshot, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：直接进入 OCR，选区确定即识别。
    @objc func startOCRCaptureFlow() {
        overlayController.present(intent: .ocr, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：框选文字识别并自动翻译（对应 `⌥S`）。
    @objc func startOCRAutoTranslateFlow() {
        overlayController.present(intent: .ocrAutoTranslate, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：划词翻译当前选中文本（对应 `⌥D`）。
    @objc func triggerSelectionTranslateFromMenu() {
        selectionTranslationController.triggerSelectionTranslate()
    }

    /// 菜单快捷开关：开启/关闭「划词时显示悬浮翻译按钮」，仅在缺少辅助功能权限时主动引导授权。
    @objc func toggleSelectionTranslateFloatingButton() {
        let next = !settings.selectionTranslateFloatingButton
        settings.setSelectionTranslateFloatingButton(next)
        if next, !SystemElementDetector().hasAccessibilityPermission {
            ToastPresenter.show(
                "划词悬浮按钮需要辅助功能权限",
                actionTitle: "去授权"
            ) { [weak self] in
                self?.openAccessibilitySettings()
            }
        }
    }

    /// 菜单入口：从剪贴板识别图片文字并打开独立 OCR 浮窗。
    @objc func ocrFromPasteboard() {
        guard let image = ImageSourceLauncher.imageFromPasteboard() else {
            NSSound.beep()
            ToastPresenter.show("剪贴板中没有可识别的图片")
            return
        }
        overlayController.presentOCR(for: image)
    }

    /// 菜单入口：选取本地图片文件执行 OCR 并打开独立浮窗。
    @objc func ocrFromImageFile() {
        guard let choice = ImageSourceLauncher.chooseImage() else { return }
        overlayController.presentOCR(for: choice.image)
    }

    /// 菜单入口：一键取消全部贴图的鼠标点击穿透。
    @objc func disableAllPinClickThrough() {
        overlayController.pinManager.disableAllClickThrough()
    }

    /// 菜单入口：直接进入录制准备，选区确定即弹面板（录制进行中则前置拦截提示）。
    @objc func startRecordingFlow() {
        guard !recordingController.isActive else {
            ToastPresenter.show("正在录制中，请先停止当前录制")
            return
        }
        overlayController.present(intent: .recording, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：从剪贴板贴图（支持图片位图及纯文本生成便签图）。
    @objc func pinFromPasteboard() {
        let scale = DisplayGeometry.scaleFactor(for: DisplayGeometry.mainDisplay())
        guard let item = ImageSourceLauncher.pasteboardImageOrTextNote(scale: scale) else {
            NSSound.beep()
            ToastPresenter.show("剪贴板中没有可贴图的图片或文字")
            return
        }
        switch overlayController.pinManager.pin(image: item.image, screenScale: scale) {
        case .created:
            // 贴图/便签窗口已直接显示在屏幕上，无需冗余气泡。
            break
        case .limitReached(let limit):
            NSSound.beep()
            showPinLimitNotice(limit: limit)
        }
    }

    /// 后台提取录屏/GIF 文件的首帧缩略图与真实像素宽高。
    nonisolated static func extractRecordingThumbnailAndSize(
        at url: URL
    ) async -> (thumbnailPNG: Data?, width: Int, height: Int) {
        if url.pathExtension.lowercased() == "gif" {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return (nil, 0, 0)
            }
            return (HistoryThumbnail.makePNG(from: image), image.width, image.height)
        }

        // 独立查询视频轨道尺寸与首帧图像，避免非 Sendable 的 AVAsset 在两个 async 步骤间共享。
        let trackSize = await Self.videoNaturalPixelSize(at: url)
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        if let cgImage = try? await generator.image(at: .zero).image {
            // 优先使用视频轨道的真实像素宽高（经 transform 校正），防止 maximumSize 缩小时记错像素。
            let width = trackSize?.width ?? cgImage.width
            let height = trackSize?.height ?? cgImage.height
            return (HistoryThumbnail.makePNG(from: cgImage), width, height)
        }
        return (nil, trackSize?.width ?? 0, trackSize?.height ?? 0)
    }

    nonisolated static func videoNaturalPixelSize(at url: URL) async -> (width: Int, height: Int)? {
        let asset = AVURLAsset(url: url)
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
              let (naturalSize, preferredTransform) = try? await track.load(.naturalSize, .preferredTransform) else {
            return nil
        }
        let transformed = naturalSize.applying(preferredTransform)
        let width = Int(abs(transformed.width).rounded())
        let height = Int(abs(transformed.height).rounded())
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    // MARK: - 固定截图

    /// 构造菜单栏的「固定截图」子菜单。
    ///
    /// 用勾选态而不是「点击定位」：用户来这里最常见的两个目的是
    /// 「把挡着的那张收起来」与「把刚才藏起来的拿回来」，
    /// 勾选态 + 点击切换是这两件事的最短路径。
    func makePinMenuItem() -> NSMenuItem {
        let manager = overlayController.pinManager
        let count = manager.pins.count
        let limit = manager.maximumPins
        let baseTitle = L("menu.pin", fallback: "固定截图")
        let parent = NSMenuItem(
            title: count == 0 ? baseTitle : "\(baseTitle)（\(count)/\(limit)）",
            action: nil,
            keyEquivalent: ""
        )
        parent.image = menuSymbol("pin")
        let submenu = NSMenu()

        if manager.isAtLimit {
            // 与截图被拒时报的必须是同一件事的两个说法：这里说清去哪解决。
            // 而且必须指向**真正腾出名额**的动作：取消固定后再关闭（或菜单栏「全部关闭」）。
            // 「隐藏」不算——隐藏中的 Pin 仍计入上限（契约 §6），按旧文案用户会白试一轮。
            let tip = NSMenuItem(
                title: "已达上限（\(count)/\(limit)）：请关闭几张贴图，或「全部关闭」",
                action: nil,
                keyEquivalent: ""
            )
            tip.isEnabled = false
            submenu.addItem(tip)
            submenu.addItem(.separator())
        }

        if let error = pinToggleHotKeyError {
            let failed = NSMenuItem(
                title: "切换快捷键不可用：\(error)",
                action: nil,
                keyEquivalent: ""
            )
            failed.isEnabled = false
            submenu.addItem(failed)
            submenu.addItem(.separator())
        }

        if manager.pins.isEmpty {
            let empty = NSMenuItem(title: "暂无固定截图", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for pin in manager.pins {
                let item = NSMenuItem(
                    title: pin.descriptor,
                    action: #selector(togglePinFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                // ✔ = 正在屏幕上显示；无勾 = 已隐藏但位图还在（可恢复）。
                item.state = pin.isUserHidden ? .off : .on
                item.image = pin.menuThumbnail()
                item.representedObject = pin
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            submenu.addItem(makePinBulkItem(title: "显示全部", action: #selector(showAllPins)))
            submenu.addItem(makePinBulkItem(title: "隐藏全部", action: #selector(hideAllPins)))
            submenu.addItem(makePinBulkItem(title: "全部关闭", action: #selector(closeAllPins)))
        }

        parent.submenu = submenu
        return parent
    }

    func makePinBulkItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// 单个 Pin 的显示/隐藏切换。
    @objc func togglePinFromMenu(_ sender: NSMenuItem) {
        guard let pin = sender.representedObject as? PinWindow else { return }
        overlayController.pinManager.toggleVisibility(of: pin)
        logger.notice("""
            pin toggled from menu: \(pin.descriptor, privacy: .public) \
            hidden=\(pin.isUserHidden, privacy: .public)
            """)
    }

    @objc func showAllPins() {
        overlayController.pinManager.showAll()
    }

    @objc func hideAllPins() {
        overlayController.pinManager.hideAll()
    }

    @objc func closeAllPins() {
        let manager = overlayController.pinManager
        let count = manager.pins.count
        guard count > 0 else { return }
        // 「全部关闭」会**释放全部位图**且不可撤销，因此必须确认。
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "关闭全部固定截图？"
        alert.informativeText = "共 \(count) 张。关闭会释放它们占用的内存，此操作不可撤销。"
        alert.addButton(withTitle: "全部关闭")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        manager.closeAll()
        logger.notice("closed all pins: \(count, privacy: .public) 张")
    }

    /// 一键隐藏/显示全部固定截图（全局热键）。
    func toggleAllPins() {
        let manager = overlayController.pinManager
        guard !manager.pins.isEmpty else {
            NSSound.beep()
            showPinNotice("当前没有固定截图")
            return
        }
        let hiding = manager.hasVisiblePin
        let count = hiding ? manager.visibleCount : manager.hiddenCount
        manager.toggleAllVisibility()
        // 隐藏时必须带上「怎么恢复」：这个热键一按，屏幕上可能什么都不剩，
        // 没有这句话用户会以为 Pin 被弄丢了。
        if hiding {
            if let shortcut = settings.optionalShortcut(for: .pinToggle) {
                showPinNotice("已隐藏 \(count) 张固定截图（按 \(shortcut.displayName) 可恢复）")
            } else {
                showPinNotice("已隐藏 \(count) 张固定截图（可在菜单栏「固定截图」中恢复）")
            }
        } else {
            showPinNotice("已显示 \(count) 张固定截图")
        }
        logger.notice("""
            pin toggled by hotkey: hiding=\(hiding, privacy: .public) count=\(count, privacy: .public)
            """)
    }

    /// 达上限的统一提示。两条入口（截图钉住、历史记录重钉）必须说同一句话。
    ///
    /// 文案必须指向**真正腾出名额**的动作：「取消固定后再关闭」。按旧文案去菜单栏
    /// 「关闭」只会隐藏，名额一个也不会腾出（契约 §6：隐藏中的 Pin 仍计入上限）。
    func showPinLimitNotice(limit: Int) {
        showPinNotice("固定截图已达上限（\(limit) 张）：请关闭几张贴图，或使用菜单栏「全部关闭」")
    }

    /// 从历史记录重新钉一张。
    ///
    /// 历史条目**只存路径**（M3-6 存储契约），所以这里必须重新读盘。
    /// 读失败不静默：用户刚点了按钮，没反应会让他以为应用坏了。
    func pinFromHistory(_ entry: HistoryEntry) {
        // 录屏没有可钉的静态位图；直接打开，而不是报「文件已丢失」。
        guard entry.kind != .recording else {
            NSWorkspace.shared.open(entry.fileURL)
            return
        }
        guard let image = Self.loadImage(at: entry.fileURL) else {
            logger.error("history pin failed: \(entry.filePath, privacy: .public)")
            NSSound.beep()
            showPinNotice("这张截图的文件已不在原位置，无法钉住")
            return
        }
        // 历史记录不带「原屏幕」，用主屏缩放换算：图像像素与文件一致，
        // 只有多屏缩放不一致时初始显示大小才可能不同。
        let scale = DisplayGeometry.scaleFactor(for: DisplayGeometry.mainDisplay())
        switch overlayController.pinManager.pin(image: image, screenScale: scale) {
        case .created(let pin):
            logger.notice("""
                history pin: \(entry.filePath, privacy: .public) → \(pin.descriptor, privacy: .public)
                """)
        case .limitReached(let limit):
            NSSound.beep()
            showPinLimitNotice(limit: limit)
        }
    }

    /// 从磁盘读回全尺寸位图。
    ///
    /// 用 ImageIO 而不是 `NSImage(contentsOf:)`：后者会按当前显示环境做
    /// 色彩转换与尺寸拟合，钉出来的像素可能与原文件不再逐位相同。
    static func loadImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 打开系统设置的「屏幕与系统音频录制」面板。
    /// 打开系统设置的辅助功能面板。
    ///
    /// 这是用户**主动点击菜单项**的路径，所以允许先经系统提示把应用登记进
    /// 辅助功能列表，再跳转面板——否则从未请求过权限时，列表里根本没有
    /// anShot 条目可勾选。静默检查路径绝不调用这个方法。
    @objc func openAccessibilitySettings() {
        SystemElementDetector.requestAccessibilityPermissionAndOpenSettings()
    }

    @objc func openScreenRecordingSettings() {
        let urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 重启应用。排障手段：用于 TCC 或 ScreenCaptureKit 的连接状态异常时。
    ///
    /// ── 为什么不能让新旧实例重叠（实测教训）─────────────────
    ///
    /// 早期实现是「先 `open -n` 起新实例，再 `NSApp.terminate`」。两者会重叠
    /// 约 0.4 秒，而重叠期间新实例注册的全局热键会失效：新实例的日志里
    /// 写着「hotkey registered」（`RegisterEventHotKey` 确实返回了 noErr），
    /// 但按键不再触发任何回调——它握着 `hotKeyRef`，系统却已不把它当成持有者。
    /// 外部表现就是「点了重启，快捷键就没反应了」，而重开一次又可能好了。
    ///
    /// 修法：**先退出自己，再由一个独立的 shell 延迟启动新实例**，
    /// 保证任何时刻只有一个 anShot 参与热键注册。
    @objc func relaunch() {
        let bundlePath = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 延迟 1.5 秒：留出本进程退出（含 Carbon 资源清理）的时间。
        // `-n` 仍然保留：万一本进程尚未完全退出，也必须由新实例接管，
        // 而不是去唤醒一个正在死去的进程。
        task.arguments = ["-c", "sleep 1.5; /usr/bin/open -n \(Self.shellQuoted(bundlePath))"]
        do {
            try task.run()
        } catch {
            logger.error("relaunch failed: \(String(describing: error), privacy: .public)")
            return
        }
        NSApp.terminate(nil)
    }

    /// 给 shell 用的单引号包裹（bundle 路径可能含空格）。
    static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
