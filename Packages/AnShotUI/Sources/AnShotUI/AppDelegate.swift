//
//  AppDelegate.swift
//  AnShotUI
//
//  应用装配入口。App target 保持极薄，只做装配（plan.md §4）。
//
//  当前职责：菜单栏常驻、屏幕录制权限的观测/请求/引导、全局热键注册、
//  覆盖层会话的触发。
//  后续阶段在此挂载：标注工具条（P6）、导出入口（P7）。
//

import AppKit
import AnShotCapture
import AnShotCore
import AVFoundation
import ImageIO

/// 结构化日志。subsystem 固定为 bundle ID，便于用 log show 过滤：
///     log show --predicate 'subsystem == "com.anshot.app"' --last 5m
private let logger = AnShotLog.lifecycle
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem?
    /// 紧贴状态栏底沿的现代原生液态玻璃快捷面板（按需创建，关闭即释放，严守空闲零窗口）。
    private var statusPopoverController: StatusBarMenuPopoverController?
    /// 最近一次写入状态栏菜单的轻量状态指纹（兼容测试菜单构建路径）。
    private var lastStatusMenuSignature: String?

    /// 历史记录（M3-6）：本机索引 + 缩略图，只记路径不存位图。
    private let historyStore = HistoryStore(directory: HistoryStore.defaultDirectory())

    /// 最近一次长截图缓存入账的代次与条目 ID，用于在结果窗口点击「保存」时原地升级历史条目。
    private var longScreenshotArtifactGeneration = 0
    private var latestLongScreenshotEntry: (generation: Int, entryID: UUID)?
    private var pendingLongScreenshotSave: (generation: Int, url: URL)?

    /// 长截图日志窗口。**只有用户真的打开过才存在**，关闭/收起后释放引用。
    ///
    /// 它看的是 `ScrollshotLogStore` 里**跨会话**保留的最近逐帧结论。
    /// 放在菜单栏而非会话内浮层，是因为断层总是**事后**才被发现的：
    /// 会话结束时用户还不知道要不要排查，等看到了错图，浮层早就不在了。
    ///
    /// 日志窗口自带 920×540 的窗口与整块 `NSTextView`，空闲期不该常驻，
    /// 所以不用 `lazy var` 永久持有，而是像历史面板一样按需创建、关闭即丢弃。
    private var scrollshotLogWindowStorage: ScrollshotLogWindowController?

    private var scrollshotLogWindow: ScrollshotLogWindowController {
        if let scrollshotLogWindowStorage { return scrollshotLogWindowStorage }
        let controller = ScrollshotLogWindowController()
        controller.onClose = { [weak self, weak controller] in
            // 关闭回调发生在窗口自己的关闭/收起栈里：延迟一拍再销毁，
            // 并确认用户没有在同一轮里把窗口又打开。
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.scrollshotLogWindowStorage === controller,
                      !controller.isVisible else { return }
                self.scrollshotLogWindowStorage = nil
                controller.discard()
                IdleMemoryReclaimer.shared.schedule()
            }
        }
        scrollshotLogWindowStorage = controller
        return controller
    }

    /// 历史面板实例。**只有用户真的打开过才存在**。
    ///
    /// 不能直接在产物回调里读 `historyPanel`：`lazy` 会在第一次截图时
    /// 顺便把整个面板建出来（含窗口与列表），违反「空闲期零窗口」的约束。
    /// 所以刷新的入口只看 storage，真正需要展示时才走下面的 computed 属性。
    private var historyPanelStorage: HistoryPanel?

    private var historyPanel: HistoryPanel {
        if let historyPanelStorage { return historyPanelStorage }
        let panel = makeHistoryPanel()
        historyPanelStorage = panel
        return panel
    }

    private func makeHistoryPanel() -> HistoryPanel {
        let panel = HistoryPanel(store: historyStore)
        panel.onReveal = { entry in
            NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL])
        }
        panel.onClear = { [weak self] in
            self?.historyStore.clear()
            self?.historyPanel.refresh(self?.historyStore.entries ?? [])
        }
        // 「从历史重新钉一张」——历史只存路径，位图要重新读盘（见 `pinFromHistory`）。
        panel.onPin = { [weak self] entry in
            self?.pinFromHistory(entry)
        }
        panel.onCopy = { [weak self] entry in
            self?.copyHistoryEntry(entry)
        }
        panel.onEdit = { [weak self] entry in
            self?.editHistoryEntry(entry)
        }
        panel.onDelete = { [weak self] entry in
            guard let self else { return }
            self.historyStore.remove(entry.id)
            self.refreshHistoryPanel()
        }
        panel.onFavorite = { [weak self] entry, isFavorite in
            self?.historyStore.setFavorite(entry.id, isFavorite: isFavorite)
        }
        // 「清理失效」：只移除索引里已经打不开的条目，用户保存的文件一律不动。
        panel.onCleanupMissingFiles = { [weak self] in
            guard let self else { return }
            let removed = self.historyStore.removeMissingFiles()
            self.refreshHistoryPanel()
            ToastPresenter.show("已清理 \(removed) 条失效记录", category: .updatesAndSystem)
        }
        // 右键「识别文字」：把历史条目重新读盘后交给独立的 OCR 结果浮窗。
        panel.onOCR = { [weak self] entry in
            guard let self, entry.kind != .recording else { return }
            guard entry.isFilePresent, let image = ImageSourceLauncher.loadImage(at: entry.fileURL) else {
                ToastPresenter.show("源文件已不在原位置")
                return
            }
            self.overlayController.presentOCR(for: image)
        }
        // 窗口关闭（红点 / ⌘W / ESC）后释放面板引用：下一次打开会重建。
        // 延迟一拍执行，避免在 AppKit 自己的关闭调用栈里销毁窗口。
        panel.onClose = { [weak self, weak panel] in
            Task { @MainActor [weak self] in
                guard let self, let panel, !panel.isVisible else { return }
                self.releaseHistoryPanel(ifMatching: panel)
            }
        }
        return panel
    }

    /// 丢弃历史面板（关闭后由 `onClose` 走这里）。
    private func releaseHistoryPanel(ifMatching panel: HistoryPanel) {
        guard historyPanelStorage === panel else { return }
        historyPanelStorage = nil
        panel.discard()
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 从历史复制一张图（或一个录屏文件）。
    private func copyHistoryEntry(_ entry: HistoryEntry) {
        switch entry.kind {
        case .recording:
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let ok = pasteboard.writeObjects([entry.fileURL as NSURL])
            ToastPresenter.show(ok ? "录屏文件已复制" : "复制失败", category: .recordingAndStudio)
        case .screenshot, .longScreenshot:
            guard entry.isFilePresent, let image = ImageSourceLauncher.loadImage(at: entry.fileURL) else {
                ToastPresenter.show("源文件已不在原位置")
                return
            }
            let scale = Self.imageBackingScale(at: entry.fileURL)
            let ok = SessionExporter.copyToPasteboard(image, backingScale: scale)
            ToastPresenter.show(ok ? "已复制到剪贴板" : "复制失败")
        }
    }

    /// 读取图片文件中记录的物理缩放系数（`DPI / 72`），缺失时回退当前主屏缩放系数。
    private static func imageBackingScale(at url: URL) -> CGFloat {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let dpi = props[kCGImagePropertyDPIWidth] as? CGFloat,
           dpi >= 72 {
            return max(1, (dpi / 72.0).rounded())
        }
        return max(1, NSScreen.main?.backingScaleFactor ?? 1)
    }

    /// 从历史重新打开编辑器。录屏没有可编辑的位图，交给系统默认应用。
    private func editHistoryEntry(_ entry: HistoryEntry) {
        switch entry.kind {
        case .recording:
            if entry.fileURL.pathExtension.lowercased() == "mp4" || entry.fileURL.pathExtension.lowercased() == "mov" {
                openRecordingStudio(forVideoURL: entry.fileURL)
            } else {
                NSWorkspace.shared.open(entry.fileURL)
            }
        case .screenshot, .longScreenshot:
            guard entry.isFilePresent, let image = ImageSourceLauncher.loadImage(at: entry.fileURL) else {
                ToastPresenter.show("源文件已不在原位置")
                return
            }
            overlayController.present(image: image, sourceURL: entry.fileURL)
        }
    }

    private let permissionService = ScreenCapturePermissionService()

    /// 应用设置。导出流程与设置窗口共用同一个实例，
    /// 否则会出现「设置里改了保存位置，实际导出还在读旧值」。
    private let settings: AppSettings

    /// 覆盖层会话控制器。构造时即创建捕获器，不在会话中重复建。
    private lazy var overlayController = OverlayController(settings: settings)

    /// 全局热键。持有引用是必须的：
    /// 释放即会在 deinit 中注销热键。
    private var globalHotKey: GlobalHotKey?

    /// 「隐藏/显示全部固定截图」的全局热键。
    ///
    /// 与截图热键**分开持有**：两个键位的注册状态是两个独立的可用性事实，
    /// 一个失败不应让另一个也失效。
    private var pinToggleHotKey: GlobalHotKey?

    /// Pin 热键注册失败的原因。与 `globalHotKeyError` 分开记。
    private var pinToggleHotKeyError: String?

    /// 录制 / 长截图 / OCR 的直达热键。
    ///
    /// 与截图、Pin 热键分开持有：五个键位的注册状态是五个独立的可用性事实，
    /// 一个被占用不该让其它四个一起静默失效。
    private var intentHotKeys: [GlobalShortcutAction: GlobalHotKey] = [:]
    private var intentHotKeyErrors: [GlobalShortcutAction: String] = [:]

    /// 因在设置里录制新组合而临时让出的直达热键。
    private var suspendedIntentShortcuts: [GlobalShortcutAction: Shortcut] = [:]

    /// 固定截图的非模态提示门面。它本身不持有窗口（真正展示由 `ToastPresenter` 负责），
    /// 仍然按需创建、展示后立即释放引用，保持「空闲期不残留任何界面对象」的纪律。
    private var pinNoticeStorage: PinNotice?

    private func showPinNotice(_ text: String) {
        let notice = pinNoticeStorage ?? PinNotice()
        pinNoticeStorage = notice
        notice.show(text)
        // 门面无状态，提示已经交给 ToastPresenter；这里立刻切断引用。
        pinNoticeStorage = nil
    }

    /// 划词翻译（`⌥D`）与可选悬浮「译」小按钮控制器。
    private lazy var selectionTranslationController = SelectionTranslationController(
        settings: settings,
        onTranslateText: { [weak self] text, anchorRect in
            self?.overlayController.presentTextTranslation(text, near: anchorRect)
        },
        onRequestAccessibilityPermission: { [weak self] in
            self?.openAccessibilitySettings()
        }
    )

    /// 因录制而临时让出的快捷键。非 nil 表示热键当前处于「已让出」状态。
    ///
    /// 必须先记下来才能恢复：`GlobalHotKey.invalidate()` 会拆掉系统级注册，
    /// 之后对象本身不再持有任何可复原的信息。
    private var suspendedShortcut: Shortcut?

    /// 因**在设置里录制新组合**而临时让出的 Pin 切换热键。
    ///
    /// 与上面那个分开记：两者让出的时机不同、恢复的时机也不同，
    /// 共用一个槽位会让「录制截图热键」把 Pin 热键的状态盖掉。
    private var suspendedPinToggleShortcut: Shortcut?

    /// 设置窗口。懒创建，**关闭即释放**（见 `onClose`）。
    private var settingsWindowController: SettingsWindowController?

    /// 首启引导窗口。只在首次启动或用户从菜单主动打开时存在。
    private var welcomeWindowController: WelcomeWindowController?

    /// 窗口选择器。选择期间持有；回调后释放。
    private var windowPicker: WindowPickerController?

    /// 轻量图片工作室（拼图 / 合并 PDF）。按需懒建、关闭即释放。
    private var imageStudioWindowStorage: ImageStudioWindowController?
    private var recordingStudioWindowStorage: RecordingStudioWindowController?

    /// 边录边标注与全屏演示白板控制器（按需懒建、退出即销毁）。
    private var liveAnnotationControllerStorage: LiveAnnotationOverlayController?

    /// 顶边灵动暂存坞偏好与控制器（默认关闭时零窗口、零剪贴板轮询）。
    private let topDockShelfPreferences = TopDockShelfPreferences()
    private var topDockShelfControllerStorage: TopDockShelfController?
    private var topDockShelfObserver: NSObjectProtocol?

    /// 多端实时加密同步偏好与按需懒建服务（默认关闭时零连接、零后台内存占用）。
    private let shelfSyncPreferences = ShelfSyncPreferences()
    private var shelfSyncServiceStorage: ShelfSyncService?
    /// 当用户仅开启多端同步而未开启顶边暂存坞 UI 时，按需复用的无窗口剪贴板存储。
    private var standaloneSyncStoreStorage: ClipboardHistoryStore?
    private var shelfSyncObserver: NSObjectProtocol?

    private func ensureTopDockShelfController() -> TopDockShelfController {
        let desiredDirectory = topDockShelfPreferences.resolvedStorageDirectory.standardizedFileURL
        if let existing = topDockShelfControllerStorage {
            if existing.store.directory.standardizedFileURL == desiredDirectory {
                return existing
            }
            existing.discard()
            topDockShelfControllerStorage = nil
        }
        let store = ClipboardHistoryStore(
            directory: desiredDirectory,
            policy: topDockShelfPreferences.retentionPolicy,
            blacklistKeywords: topDockShelfPreferences.blacklistKeywords,
            automaticallyStartsMonitoring: false
        )
        // 启动时静默清理历史上因旧版本双写/同步回环残留的重复卡片与孤儿图片。
        _ = store.deduplicateExistingItems()
        let controller = TopDockShelfController(
            store: store,
            preferences: topDockShelfPreferences
        )
        controller.onPinImage = { [weak self] image, url in
            guard let self else { return }
            let scale = url.map(Self.imageBackingScale(at:))
                ?? max(1, NSScreen.main?.backingScaleFactor ?? 1)
            let result = self.overlayController.pinManager.pin(
                image: image,
                screenScale: scale,
                topLeft: nil
            )
            if case .limitReached(let limit) = result {
                self.showPinLimitNotice(limit: limit)
            }
        }
        controller.onOpenSettings = { [weak self] in
            self?.openSettings(initialPage: .shelf)
        }
        controller.onPlacementChanged = { _ in
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
        controller.onThemeChanged = { _ in
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
        controller.onShareToLANTransfer = { [weak self] item in
            self?.shareShelfItemToLANTransfer(item)
        }
        controller.onSendViaLocalSend = { [weak self] item in
            self?.sendShelfItemViaLocalSend(item)
        }
        topDockShelfControllerStorage = controller
        return controller
    }

    private func syncTopDockShelfState(reloadStore: Bool = false) {
        if topDockShelfPreferences.isEnabled {
            let controller = ensureTopDockShelfController()
            if reloadStore {
                controller.store.reloadFromDisk()
            }
            controller.syncWithPreferences()
        } else if let existing = topDockShelfControllerStorage {
            topDockShelfControllerStorage = nil
            existing.discard()
        }
        // 若多端同步已开启，随之对齐绑定到当前活跃的存储实例。
        if shelfSyncPreferences.isEnabled {
            syncShelfSyncState()
        }
    }

    /// 按偏好启停多端加密同步引擎：关闭时彻底释放网络会话与无窗口存储，保持零后台占用。
    private func syncShelfSyncState(forceRestart: Bool = false, seedPeerURL: String? = nil) {
        guard shelfSyncPreferences.isEnabled else {
            shelfSyncServiceStorage?.stop()
            shelfSyncServiceStorage = nil
            standaloneSyncStoreStorage?.stopMonitoring()
            standaloneSyncStoreStorage = nil
            NotificationCenter.default.post(name: Self.shelfSyncStateDidChangeNotification, object: nil)
            return
        }

        let activeStore: ClipboardHistoryStore
        if let shelfStore = topDockShelfControllerStorage?.store {
            standaloneSyncStoreStorage?.stopMonitoring()
            standaloneSyncStoreStorage = nil
            activeStore = shelfStore
        } else {
            let desiredDir = topDockShelfPreferences.resolvedStorageDirectory.standardizedFileURL
            if let existing = standaloneSyncStoreStorage,
               existing.directory.standardizedFileURL == desiredDir
            {
                existing.updatePolicy(topDockShelfPreferences.retentionPolicy)
                existing.blacklistMatcher = ClipboardBlacklistMatcher(customKeywords: topDockShelfPreferences.blacklistKeywords)
                activeStore = existing
            } else {
                standaloneSyncStoreStorage?.stopMonitoring()
                let created = ClipboardHistoryStore(
                    directory: desiredDir,
                    policy: topDockShelfPreferences.retentionPolicy,
                    blacklistKeywords: topDockShelfPreferences.blacklistKeywords,
                    automaticallyStartsMonitoring: true
                )
                standaloneSyncStoreStorage = created
                activeStore = created
            }
        }

        let service: ShelfSyncService
        if let existing = shelfSyncServiceStorage, existing.store === activeStore {
            service = existing
        } else {
            shelfSyncServiceStorage?.stop()
            let created = ShelfSyncService(preferences: shelfSyncPreferences, store: activeStore)
            created.onStateChange = { _ in
                NotificationCenter.default.post(name: Self.shelfSyncStateDidChangeNotification, object: nil)
            }
            created.onLastSyncChange = { _ in
                NotificationCenter.default.post(name: Self.shelfSyncStateDidChangeNotification, object: nil)
            }
            created.onNetworkInterfacesChange = {
                NotificationCenter.default.post(name: Self.shelfSyncStateDidChangeNotification, object: nil)
            }
            shelfSyncServiceStorage = created
            service = created
        }

        if let seedPeerURL, !seedPeerURL.isEmpty {
            service.addLANSeedPeerURL(seedPeerURL)
        }
        if forceRestart {
            service.restart()
        } else {
            service.applyPreferences()
        }
        if let seedPeerURL, !seedPeerURL.isEmpty {
            service.addLANSeedPeerURL(seedPeerURL)
        }
        NotificationCenter.default.post(name: Self.shelfSyncStateDidChangeNotification, object: nil)
    }

    /// 将暂存坞中的本地文件、文件夹或原图一键登记到局域网零内存流式直传列表。
    private func shareShelfItemToLANTransfer(_ item: ShelfClipboardItem) {
        guard shelfSyncPreferences.isEnabled,
              shelfSyncPreferences.mode.usesLANRelay,
              let svc = shelfSyncServiceStorage,
              svc.activeLANPort > 0
        else {
            showPinNotice("请先在「设置 → 多端同步」开启局域网直连")
            openSettings(initialPage: .sync)
            return
        }
        var sharedCount = 0
        if item.kind == .file {
            for path in item.fileURLs {
                if svc.shareFileForLANTransfer(URL(fileURLWithPath: path)) != nil {
                    sharedCount += 1
                }
            }
        } else if item.kind == .image, let path = item.imagePath {
            if svc.shareFileForLANTransfer(URL(fileURLWithPath: path)) != nil {
                sharedCount += 1
            }
        }
        if sharedCount > 0 {
            showPinNotice("已加入局域网直传（\(sharedCount) 项），手机扫码网页即可高速下载")
        } else {
            showPinNotice("未找到可直传的本地文件")
        }
    }

    /// 按需瞬时扫描附近 LocalSend 设备并发送选中的暂存坞文本、原图或文件（绝不常驻监听）。
    private func sendShelfItemViaLocalSend(_ item: ShelfClipboardItem) {
        let alias = shelfSyncPreferences.deviceName
        showPinNotice("正在搜索附近 LocalSend 设备…")
        Task { @MainActor [weak self] in
            let client = LocalSendClient(deviceAlias: alias)
            let peers = await client.discoverPeers(timeoutSeconds: 2.4)
            guard let self else { return }
            guard !peers.isEmpty else {
                self.showPinNotice("未在当前局域网发现运行中的 LocalSend 设备")
                return
            }

            let targetPeer: LocalSendPeer?
            if peers.count == 1 {
                targetPeer = peers[0]
            } else {
                let alert = NSAlert()
                alert.messageText = "选择要发送到的 LocalSend 设备"
                alert.informativeText = "已发现 \(peers.count) 台局域网设备，请选择接收目标："
                let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
                for p in peers {
                    popUp.addItem(withTitle: p.displayTitle)
                }
                alert.accessoryView = popUp
                alert.addButton(withTitle: "发送")
                alert.addButton(withTitle: "取消")
                if alert.runModal() == .alertFirstButtonReturn {
                    let idx = popUp.indexOfSelectedItem
                    targetPeer = peers.indices.contains(idx) ? peers[idx] : nil
                } else {
                    targetPeer = nil
                }
            }

            guard let chosen = targetPeer else { return }
            self.showPinNotice("正在发送到 \(chosen.alias)…")
            do {
                if item.kind == .file, !item.fileURLs.isEmpty {
                    let urls = item.fileURLs.map { URL(fileURLWithPath: $0) }
                    try await client.sendFiles(urls, to: chosen)
                } else if item.kind == .image, let path = item.imagePath {
                    try await client.sendFiles([URL(fileURLWithPath: path)], to: chosen)
                } else {
                    let text = item.textContent ?? item.title
                    try await client.sendText(text, to: chosen)
                }
                self.showPinNotice("已成功发送至 \(chosen.alias)")
            } catch {
                self.showPinNotice("LocalSend 发送失败：\(error.localizedDescription)")
            }
        }
    }

    /// 录制会话的界面层控制器（长生命周期，负责状态机）。
    private let recordingController = RecordingController()

    /// 录制控制条。**只有录制真正开始时才创建**，结束/取消即隐藏并销毁窗口。
    ///
    /// 它内部是一个 42pt 浮动 `NSPanel` 与整套按钮视图；应用空闲时用户
    /// 可能几小时都不录屏，没有理由让这个窗口从启动起就常驻。
    private var recordingBarStorage: RecordingControlBar?

    /// 录制范围框（按需创建，与录制会话同生共死）。
    private var recordingFrameStorage: RecordingRegionFrame?

    private func ensureRecordingBar() -> RecordingControlBar {
        if let recordingBarStorage { return recordingBarStorage }
        let bar = RecordingControlBar()
        recordingBarStorage = bar
        return bar
    }

    private func ensureRecordingFrame() -> RecordingRegionFrame {
        if let recordingFrameStorage { return recordingFrameStorage }
        // 默认设置 `excludedFromCapture: true` 防止被第三方会议软件拍进。
        let frame = RecordingRegionFrame(excludedFromCapture: !isDiagnosticRun)
        recordingFrameStorage = frame
        return frame
    }

    /// 录制结束/取消后释放全部录制界面。
    ///
    /// 控制条与范围框按需创建的，会话结束必须一起销毁；同时断开录制控制器
    /// 上归属于**本轮会话**的闭包，避免长生命周期的控制器继续握着旧界面。
    private func releaseRecordingUI() {
        stopWindowFollowing()
        recordingController.onUpdate = nil
        recordingController.onCountdownTick = nil
        recordingController.onExportProgress = nil
        recordingController.onFinish = nil
        exportProgress = nil
        if let bar = recordingBarStorage {
            recordingBarStorage = nil
            bar.hide()
            // 延迟一拍销毁：本方法可能正从控制条的某个按钮动作栈里进来。
            Task { @MainActor in bar.discard() }
        }
        if let frame = recordingFrameStorage {
            recordingFrameStorage = nil
            frame.hide()
            Task { @MainActor in frame.discard() }
        }
        if let bubble = activeCameraBubbleStorage {
            activeCameraBubbleStorage = nil
            bubble.onUserClosed = nil
            bubble.onSpotlightChanged = nil
            bubble.setRecordingModeActive(false)
            bubble.dismissAndStopCamera()
        }
        releaseLiveAnnotationOverlay()
        IdleMemoryReclaimer.shared.schedule()
    }

    /// GIF 导出进度（0…1）。nil 表示不在导出阶段。
    ///
    /// 菜单是 `menuWillOpen` 时现建的，没有可跟随的回调，因此这里缓存一份。
    private var exportProgress: Double?

    /// 热键注册失败的原因。非 nil 时菜单显示不可用提示，而非静默失效。
    private var globalHotKeyError: String?

    /// 本次启动时观测到的权限状态。
    ///
    /// 仅用于启动日志与「启动后状态发生变化」的对比，不作为任何行为的依据——
    /// 尤其是**不**用它判断「需要重启」。观测到 `.granted` 本身即说明
    /// 当前进程能与 TCC 正常通信，此时再声明「必须重启」是没有依据的断言。
    private var permissionAtLaunch: ScreenCapturePermission = .notRequested

    public override init() {
        self.settings = AppSettings()
        super.init()
    }

    internal init(settings: AppSettings) {
        self.settings = settings
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 收紧进程默认 URLCache：菜单栏常驻应用无需 CFNetwork 磁盘 SQLite 缓存页与大内存响应缓存。
        URLCache.shared = URLCache(memoryCapacity: 1 * 1024 * 1024, diskCapacity: 0, directory: nil)

        // 启动即应用用户持久化的全域外观（浅/深/跟随）、界面双语与统一通知偏好。
        AnShotTheme.apply(appearanceMode: settings.appearanceMode)
        AnShotLocalization.apply(settings.appLanguage)
        settings.applyNotificationSettingsToPresenter()

        // 所有交付都先登记产物，再决定怎么提示。
        //
        // 旧实现只在「保存成功」时写历史，于是复制、钉住、长截图都不留痕：
        // 剪贴板一被覆盖，那张图就永久丢了。现在复制/钉住会缓存一份副本，
        // 保存仍引用用户文件，录屏也走同一本账。
        overlayController.onArtifact = { [weak self] artifact in
            self?.handleArtifact(artifact)
        }
        overlayController.onPromoteLongScreenshotHistory = { [weak self] url in
            self?.promoteLatestLongScreenshotHistory(to: url)
        }
        overlayController.onOpenScrollshotLog = { [weak self] in
            self?.openScrollshotLog()
        }

        // 固定截图达到上限时的提示。不走模态框：用户此刻要么在继续标注，
        // 要么正要去关掉几张再回来钉——两种情形都不该被一个对话框截断。
        overlayController.onPinLimitReached = { [weak self] limit in
            self?.showPinLimitNotice(limit: limit)
        }

        // 一块屏幕都没截到：覆盖层已放弃展示，这里负责告诉用户原因与出路。
        overlayController.onBackdropUnavailable = { [weak self] in
            self?.handleBackdropUnavailable()
        }

        // OCR 结果面板里的「识别设置」入口：直达设置的「文字识别」分页，
        // 不必让用户自己打开设置再从侧边栏找。
        overlayController.onOpenOCRSettings = { [weak self] in
            self?.openSettings(initialPage: .recognition)
        }

        // 顶边灵动暂存坞仅在用户启用时启动，默认关闭保持零窗口零轮询。
        if topDockShelfPreferences.isEnabled {
            syncTopDockShelfState()
        }
        // 多端加密同步同样严格遵循「关闭即零连接零内存」。
        if shelfSyncPreferences.isEnabled {
            syncShelfSyncState()
        }
        topDockShelfObserver = NotificationCenter.default.addObserver(
            forName: Self.topDockShelfDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let shouldExpand = (note.userInfo?["expand"] as? Bool) ?? false
            let shouldReloadStore = (note.userInfo?["reloadStore"] as? Bool) ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncTopDockShelfState(reloadStore: shouldReloadStore)
                if shouldExpand, self.topDockShelfPreferences.isEnabled {
                    self.ensureTopDockShelfController().expandShelf()
                }
            }
        }
        shelfSyncObserver = NotificationCenter.default.addObserver(
            forName: Self.shelfSyncDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let forceRestart = (note.userInfo?["restart"] as? Bool) ?? false
            let seedPeerURL = note.userInfo?["seedPeerURL"] as? String
            Task { @MainActor [weak self] in
                self?.syncShelfSyncState(forceRestart: forceRestart, seedPeerURL: seedPeerURL)
            }
        }

        // 启动时即注册 macOS 15.0+ 本机翻译极薄 SwiftUI 桥接，使所有入口统一具备离线翻译能力。
        AppleTranslationBridgeBootstrap.installIfSupported()

        // 贴图右键/快捷键「原地补画编辑」与「识别文字 (OCR)」接线。
        overlayController.pinManager.onInlineEditPin = { [weak self] pin in
            self?.overlayController.presentInlinePinEdit(pin)
        }
        overlayController.pinManager.onEditPin = { [weak self] image in
            guard let self else { return }
            guard !self.overlayController.isPresenting else {
                ToastPresenter.show("请先完成或关闭当前标注窗口")
                return
            }
            self.overlayController.present(image: image)
        }
        overlayController.pinManager.onOCRPin = { [weak self] image, rect in
            self?.overlayController.presentOCR(for: image, near: rect)
        }

        settings.onSelectionTranslateFloatingButtonChanged = { [weak self] _ in
            guard let self else { return }
            self.selectionTranslationController.refreshFloatingMonitor(isDiagnosticRun: self.isDiagnosticRun)
        }
        selectionTranslationController.refreshFloatingMonitor(isDiagnosticRun: isDiagnosticRun)

        // 全局常驻安装标准 Edit 主菜单，确保 7 个独立窗口与输入框均可使用 ⌘C/⌘V/⌘X/⌘A。
        SettingsMainMenu.install()

        // 覆盖层的录制请求经由通知送达（见 observeRecordingRequests）
        #if DEBUG
        // 流程诊断只验证「通知被正确发出并携带了正确的 scope/矩形/音频」。
        // 若这里照常去录，它会写文件、开麦克风、还与诊断抢捕获资源，
        // 而诊断本身并不验证成片质量（那是 `-diagnoseRecording` 的事）。
        if CaptureDiagnostics.shouldSkipRecordingRequests() {
            logger.notice("recording requests ignored: diagnoseRecordFlow 模式")
        } else {
            observeRecordingRequests()
        }
        #else
        observeRecordingRequests()
        #endif
        permissionAtLaunch = permissionService.current()
        logger.notice("launched; screenCapturePermission=\(String(describing: self.permissionAtLaunch), privacy: .public)")
        installStatusItem()
        showWelcomeIfNeeded()
        // 诊断运行**绝不注册全局热键**。
        //
        // 全局热键是**进程级独占**的系统资源：同 bundle 的第二个进程（诊断实例）同样
        // 能“注册成功”，但按键只会交给其中一个，而“哪一个”不由我们决定。
        // 实测证据：日志里一串短命实例（16:14/16:15/16:18…，每次诊断一个）
        // 都在注册 ⌃1/⌃2；而用户的正式实例在那之后报「快捷键失灵」。
        // 诊断根本不需要热键：它自己直接调入口函数。
        if isDiagnosticRun {
            logger.notice("global hotkeys skipped: diagnostic run")
        } else {
            installGlobalHotKey()
        }
        // OCR 模型改为首次识别时按需懒加载：避免常驻闲置进程提前加载 Apple Vision
        // 神经网络权重占用 ~40MB 常驻物理内存与 ~168MB 启动峰值。
        scheduleHistoryMaintenance()

        // 自动检查更新：诊断/验收进程不联网，避免测试环境产生副作用。
        if !isDiagnosticRun {
            UpdateCoordinator.shared.startAutomaticChecks()
        }

        #if DEBUG
        // `-showSettings` 只打开设置窗口并保持，供截图与人工评估使用。
        // 与其它诊断入口存在的理由相同：菜单项无法脚本化点击。
        if CommandLine.arguments.contains("-showSettings") {
            openSettings(initialPage: nil)
        } else if CommandLine.arguments.contains("-showWelcome") {
            openWelcome()
        } else if CommandLine.arguments.contains("-showHistory") {
            openHistory()
        } else if CommandLine.arguments.contains("-showCrashLogs") {
            CrashLogWindowController.shared.show()
        } else if CommandLine.arguments.contains("-showAbout") {
            openSettings(initialPage: .about)
        } else if CommandLine.arguments.contains("-checkUpdates") {
            Task { await UpdateCoordinator.shared.check(manual: true) }
        } else if let imagePath = Self.editImageArgument(),
                  let image = ImageSourceLauncher.loadImage(at: URL(fileURLWithPath: imagePath)) {
            overlayController.present(image: image, sourceURL: URL(fileURLWithPath: imagePath))
        } else {
            CaptureDiagnostics.handleCommandLineArguments()
        }
        #endif
    }

    // MARK: - 后台维护

    /// 启动后在后台巡检并按需清理历史缓存与缩略图孤儿文件（跳过诊断进程）。
    private func scheduleHistoryMaintenance() {
        guard !isDiagnosticRun else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            let historyDir = HistoryStore.defaultDirectory()
            let validIDs = Set(self.historyStore.entries.map(\.id))
            let ownedCachedPaths = Set(
                self.historyStore.entries
                    .filter(\.isCached)
                    .map { $0.fileURL.standardizedFileURL.path }
            )
            let hasOrphans = await Task.detached(priority: .utility) {
                HistoryStore.hasOrphanedFiles(
                    in: historyDir,
                    validEntryIDs: validIDs,
                    ownedCachedPaths: ownedCachedPaths
                )
            }.value
            if hasOrphans, !Task.isCancelled {
                let removed = self.historyStore.pruneOrphanedFiles()
                if removed > 0 {
                    logger.notice("启动后台历史孤儿文件清理完成：移除 \(removed, privacy: .public) 个文件")
                    self.refreshHistoryPanel()
                }
            }
            // 启动阶段解码历史/剪贴板索引、构建图标会产生一次性堆碎片，在后台维护后统一归还系统。
            guard !Task.isCancelled else { return }
            IdleMemoryReclaimer.shared.schedule(after: 1.5)
        }
    }

    // MARK: - 产物账本

    /// 交付产物：先记账，再提示。
    ///
    /// 两个动作刻意分开：
    /// - 历史是**事实**，必须覆盖所有交付方式，即使写盘失败也要留日志；
    /// - toast 是**反馈**，不能等缩略图/缓存写盘完成才出现，
    ///   否则用户会先看到会话关闭、过一会儿才看到提示。
    private func handleArtifact(_ artifact: CaptureArtifact) {
        switch artifact.delivery {
        case .saved:
            if let url = artifact.fileURL {
                recordSavedArtifact(
                    url: url,
                    image: artifact.image,
                    kind: artifact.kind,
                    source: artifact.source
                )
                ToastPresenter.show(
                    "已保存：\(url.lastPathComponent)",
                    actionTitle: "在访达中显示"
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }

        case .copied:
            cacheArtifact(artifact)
            ToastPresenter.show("已复制到剪贴板")

        case .pinned:
            // 固定截图浮窗已即时浮现在屏幕上，无需再补全局气泡。
            cacheArtifact(artifact)

        case .longShot:
            // 长截图由结果窗口承担复制/保存/钉住的后续反馈；
            // 这里只负责把它登记进历史，保证窗口关掉也不会丢。
            longScreenshotArtifactGeneration += 1
            latestLongScreenshotEntry = nil
            pendingLongScreenshotSave = nil
            cacheArtifact(artifact, longShotGeneration: longScreenshotArtifactGeneration)
        }
    }

    /// 长截图结果窗口另存为后，将对应缓存历史条目原地升级为永久文件并回收 cache 副本。
    private func promoteLatestLongScreenshotHistory(to savedURL: URL) {
        let generation = longScreenshotArtifactGeneration
        if let latest = latestLongScreenshotEntry, latest.generation == generation {
            if historyStore.promoteCachedEntry(id: latest.entryID, toSavedURL: savedURL) {
                latestLongScreenshotEntry = nil
                refreshHistoryPanel()
                logger.notice("长截图历史条目已升级为永久路径：\(latest.entryID.uuidString, privacy: .public)")
            }
        } else {
            pendingLongScreenshotSave = (generation, savedURL)
        }
    }

    /// 保存类产物：引用用户文件，不复制第二份。
    private func recordSavedArtifact(
        url: URL,
        image: CGImage?,
        kind: HistoryEntryKind,
        source: HistorySource?
    ) {
        guard let image else { return }
        Task { @MainActor [weak self] in
            let thumbnail = await Task.detached(priority: .utility) {
                HistoryThumbnail.makePNG(from: image)
            }.value
            guard let self else { return }
            self.historyStore.add(
                fileURL: url,
                thumbnailPNG: thumbnail,
                pixelWidth: image.width,
                pixelHeight: image.height,
                kind: kind,
                source: source,
                cached: false
            )
            self.refreshHistoryPanel()
            if self.topDockShelfPreferences.isEnabled, self.topDockShelfPreferences.autoAddScreenshots {
                let sourceApp = Self.resolveScreenshotSourceAppName(from: source)
                let readableTitle = "图片 \(image.width)×\(image.height)"
                self.ensureTopDockShelfController().pushScreenshot(
                    fileURL: url,
                    title: readableTitle,
                    sourceAppName: sourceApp
                )
            }
        }
    }

    /// 复制 / 钉住 / 长截图：把位图复制进历史缓存。
    ///
    /// 这些交付没有用户文件可引用，不缓存就等于「关了会话即丢」。
    private func cacheArtifact(_ artifact: CaptureArtifact, longShotGeneration: Int? = nil) {
        guard let image = artifact.image else { return }
        let kind = artifact.kind
        let source = artifact.source
        let isLongShot = artifact.delivery == .longShot
        // 复制/长截图的交付路径已经编码过 PNG：直接复用，避免同一张图
        // 在这里再全量编码一次。只取需要的字段，不把整个产物带进后台任务。
        let preEncodedPNG = artifact.pngData

        Task { @MainActor [weak self] in
            let payload = await Task.detached(priority: .utility) {
                (
                    preEncodedPNG ?? Exporter.pngData(from: image),
                    HistoryThumbnail.makePNG(from: image)
                )
            }.value
            guard let self else { return }
            guard let png = payload.0 else {
                logger.error("artifact cache failed: PNG encode returned nil")
                ToastPresenter.show("这张图没能存入历史")
                return
            }
            guard let entry = self.historyStore.addCachedImage(
                pngData: png,
                thumbnailPNG: payload.1,
                pixelWidth: image.width,
                pixelHeight: image.height,
                kind: kind,
                source: source
            ) else {
                logger.error("artifact cache failed: \(self.historyStore.lastError ?? "unknown", privacy: .public)")
                ToastPresenter.show("这张图没能存入历史")
                return
            }
            if isLongShot, let longShotGeneration, longShotGeneration == self.longScreenshotArtifactGeneration {
                if let pending = self.pendingLongScreenshotSave, pending.generation == longShotGeneration {
                    self.pendingLongScreenshotSave = nil
                    _ = self.historyStore.promoteCachedEntry(id: entry.id, toSavedURL: pending.url)
                } else {
                    self.latestLongScreenshotEntry = (longShotGeneration, entry.id)
                }
            }
            logger.notice("artifact cached; id=\(entry.id.uuidString, privacy: .public) kind=\(kind.rawValue, privacy: .public)")
            self.refreshHistoryPanel()
            if self.topDockShelfPreferences.isEnabled, self.topDockShelfPreferences.autoAddScreenshots {
                let sourceApp = Self.resolveScreenshotSourceAppName(from: source)
                let readableTitle = "图片 \(image.width)×\(image.height)"
                self.ensureTopDockShelfController().pushScreenshot(
                    fileURL: entry.fileURL,
                    title: readableTitle,
                    sourceAppName: sourceApp
                )
            }
        }
    }

    /// 优先使用截图识别到的目标窗口应用名，缺失时回退到当前外部前台应用名（排除 anShot 自身）。
    private static func resolveScreenshotSourceAppName(from source: HistorySource?) -> String? {
        if let appName = source?.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            return appName
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let localized = front.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty
        {
            return localized
        }
        return nil
    }

    private func refreshHistoryPanel() {
        guard let panel = historyPanelStorage, panel.isVisible else { return }
        panel.refresh(historyStore.entries)
    }

    // MARK: - 菜单栏

    /// 安装菜单栏图标。本应用以 `.accessory` 激活策略运行（无 Dock 图标），
    /// 菜单栏图标是唯一的常驻界面。
    private func installStatusItem() {
        // 使用 variableLength：常规仅显示紧凑图标，录屏计时文字出现时自然撑宽不挤偏。
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let icon = AnShotBrandIcon.makeMenuBarIcon()
            button.image = icon
            button.imagePosition = .imageLeading
            button.toolTip = "anShot"
            // 点击直接弹出紧贴状态栏底沿（5pt 呼吸间隙）的现代原生液态玻璃双列工作台，
            // 彻底规避 macOS 26/27 及菜单栏收纳工具环境下系统 NSMenu 偏下漂移的问题。
            button.target = self
            button.action = #selector(statusItemButtonClicked(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        statusItem = item
    }

    @objc private func statusItemButtonClicked(_ sender: NSStatusBarButton) {
        if let existing = statusPopoverController {
            if existing.isShown {
                existing.dismiss(animated: true)
                return
            }
            if existing.hasPanel {
                // 若正在 105ms 退场中途再次点击状态栏图标，立刻同步拆净旧窗口，绝不覆写导致僵尸窗残留。
                existing.dismiss(animated: false)
                statusPopoverController = nil
                return
            }
        }
        let popover = StatusBarMenuPopoverController()
        popover.onDismiss = { [weak self, weak popover] in
            guard let self, let popover, self.statusPopoverController === popover else { return }
            self.statusPopoverController = nil
        }
        statusPopoverController = popover
        popover.present(
            relativeTo: sender,
            snapshot: makeStatusMenuSnapshot(),
            actions: makeStatusMenuActions()
        )
    }

    /// 构造状态栏快捷面板实时快照（同时供单元测试与离线渲染审计使用）。
    func makeStatusMenuSnapshot() -> StatusBarMenuSnapshot {
        let elapsed = recordingController.isActive
            ? RecordingControlBar.format(recordingController.elapsed)
            : "00:00"
        let exportPct = exportProgress.map { Int(($0 * 100).rounded()) }
        return StatusBarMenuSnapshot(
            permission: permissionService.current(),
            isRecording: recordingController.isActive,
            isRecordingPaused: recordingController.state == .paused,
            recordingElapsedText: elapsed,
            exportProgressPercent: exportPct,
            clickThroughPinCount: overlayController.pinManager.clickThroughCount,
            pinCount: overlayController.pinManager.pins.count,
            pinLimit: overlayController.pinManager.maximumPins,
            historyCount: historyStore.entries.count,
            isTopDockShelfEnabled: topDockShelfPreferences.isEnabled,
            isTopDockShelfVisible: topDockShelfControllerStorage?.isShelfVisible ?? false,
            shelfItemCount: topDockShelfControllerStorage?.store.items.count ?? 0,
            shelfPlacement: topDockShelfPreferences.placement,
            isSelectionTranslateFloatingEnabled: settings.selectionTranslateFloatingButton,
            captureShortcut: settings.optionalShortcut(for: .capture)?.displayName,
            windowCaptureShortcut: settings.optionalShortcut(for: .windowCapture)?.displayName,
            longScreenshotShortcut: settings.optionalShortcut(for: .longScreenshot)?.displayName,
            ocrShortcut: settings.optionalShortcut(for: .ocr)?.displayName,
            ocrTranslateShortcut: settings.optionalShortcut(for: .ocrAutoTranslate)?.displayName,
            selectionTranslateShortcut: settings.optionalShortcut(for: .selectionTranslate)?.displayName,
            recordingShortcut: settings.optionalShortcut(for: .recording)?.displayName,
            toggleShelfShortcut: settings.optionalShortcut(for: .toggleShelf)?.displayName
        )
    }

    private func makeStatusMenuActions() -> StatusBarMenuActions {
        StatusBarMenuActions(
            onRequestPermission: { [weak self] in self?.requestPermission() },
            onOpenScreenRecordingSettings: { [weak self] in self?.openScreenRecordingSettings() },
            onDisableClickThrough: { [weak self] in self?.disableAllPinClickThrough() },
            onStopRecording: { [weak self] in self?.stopRecording() },
            onToggleRecordingPause: { [weak self] in self?.toggleRecordingPause() },
            onCancelRecording: { [weak self] in self?.cancelRecording() },
            onCapture: { [weak self] in self?.startCapture() },
            onWindowCapture: { [weak self] in self?.startWindowCaptureFlow() },
            onLongScreenshot: { [weak self] in self?.startLongScreenshotFlow() },
            onRecording: { [weak self] in self?.startRecordingFlow() },
            onFullScreenRecording: { [weak self] in self?.startFullScreenRecording() },
            onReopenLatestStudio: { [weak self] in self?.reopenLatestStudioProject() },
            onImportVideoToStudio: { [weak self] in self?.importVideoIntoRecordingStudio() },
            makeStudioRecentSubmenu: { [weak self] in
                self?.makeStudioRecentProjectsMenu() ?? NSMenu()
            },
            onOCR: { [weak self] in self?.startOCRCaptureFlow() },
            onOCRTranslate: { [weak self] in self?.startOCRAutoTranslateFlow() },
            onSelectionTranslate: { [weak self] in self?.triggerSelectionTranslateFromMenu() },
            onToggleSelectionTranslateFloating: { [weak self] in self?.toggleSelectionTranslateFloatingButton() },
            onToggleTopDockShelf: { [weak self] in self?.toggleTopDockShelfFromMenu() },
            onSetTopDockShelfEnabled: { [weak self] enabled in self?.setTopDockShelfEnabledFromMenu(enabled) },
            onSelectTopDockShelfPlacement: { [weak self] placement in self?.selectTopDockShelfPlacement(placement) },
            onOpenShelfSettings: { [weak self] in self?.openSettings(initialPage: .shelf) },
            onOpenImageStudio: { [weak self] in self?.openImageStudio() },
            onStartDemoWhiteboard: { [weak self] in self?.startDemoWhiteboardFlow() },
            onOpenHistory: { [weak self] in self?.openHistory() },
            makePinSubmenu: { [weak self] in
                self?.makePinMenuItem().submenu ?? NSMenu()
            },
            makeMoreMenu: { [weak self] in
                self?.makePopoverMoreMenu() ?? NSMenu()
            },
            onOpenSettings: { [weak self] in self?.openSettings() },
            onQuit: { NSApp.terminate(nil) }
        )
    }

    /// 快捷面板底栏「更多」弹出菜单：与传统下拉菜单保持同构（演播室归录屏子菜单，引导与主页提离诊断子菜单）。
    private func makePopoverMoreMenu() -> NSMenu {
        let sub = NSMenu()
        sub.addItem(makeAction(L("menu.chooseWindow", fallback: "从窗口列表截图…"), #selector(chooseWindow), symbol: "macwindow.on.rectangle"))
        sub.addItem(makeAction(L("menu.openImage", fallback: "打开图片编辑…"), #selector(openImageFile), symbol: "photo.on.rectangle"))
        sub.addItem(makeAction(L("menu.pinFromClipboard", fallback: "从剪贴板固定截图"), #selector(pinFromPasteboard), symbol: "pin.circle"))
        sub.addItem(makeAction(L("menu.ocrFromClipboard", fallback: "识别剪贴板文字"), #selector(ocrFromPasteboard), symbol: "doc.on.clipboard"))
        sub.addItem(makeAction(L("menu.ocrFromFile", fallback: "识别图片文件文字…"), #selector(ocrFromImageFile), symbol: "doc.text.viewfinder"))
        sub.addItem(.separator())

        sub.addItem(makeAction(L("menu.welcome", fallback: "欢迎与权限引导…"), #selector(openWelcome), symbol: "hand.wave"))
        if !SystemElementDetector().hasAccessibilityPermission {
            sub.addItem(makeAction("授权辅助功能…", #selector(openAccessibilitySettings), symbol: "accessibility"))
        }
        sub.addItem(makeAction(L("menu.github", fallback: "项目主页（GitHub）"), #selector(openProjectPage), symbol: "safari"))
        sub.addItem(.separator())

        let diagRoot = NSMenuItem(title: "诊断与日志", action: nil, keyEquivalent: "")
        diagRoot.image = menuSymbol("wrench.and.screwdriver")
        let diagMenu = NSMenu()
        let problems = ScrollshotLogStore.shared.entries.filter(\.isProblem).count
        let scrollLogTitle = problems > 0
            ? "长截图日志（\(problems) 条异常）…"
            : L("menu.scrollshotLog", fallback: "长截图日志…")
        diagMenu.addItem(makeAction(scrollLogTitle, #selector(openScrollshotLog), symbol: "doc.plaintext"))
        diagMenu.addItem(makeAction(L("menu.crashLog", fallback: "崩溃日志…"), #selector(openCrashLogs), symbol: "exclamationmark.triangle"))
        diagRoot.submenu = diagMenu
        sub.addItem(diagRoot)

        sub.addItem(makeAction(L("menu.checkUpdate", fallback: "检查更新…"), #selector(checkForUpdates), symbol: "arrow.triangle.2.circlepath"))
        sub.addItem(makeAction(L("menu.relaunch", fallback: "重启 anShot"), #selector(relaunch), symbol: "arrow.clockwise"))
        return sub
    }

    /// 计算状态栏菜单的轻量指纹：任何影响菜单项文案、数量或勾选态的状态变更都会触发刷新。
    private func statusMenuSignature() -> String {
        let permission = permissionService.current()
        let clickThroughCount = overlayController.pinManager.clickThroughCount
        let pinCount = overlayController.pinManager.pins.count
        let recActive = recordingController.isActive
        let recState = String(describing: recordingController.state)
        let recElapsed = recActive ? RecordingControlBar.format(recordingController.elapsed) : ""
        let exportPct = exportProgress.map { Int(($0 * 100).rounded()) } ?? -1
        let shortcutSummary = GlobalShortcutAction.allCases
            .map { settings.optionalShortcut(for: $0)?.displayName ?? "-" }
            .joined(separator: ",")
        let errorSummary = (globalHotKeyError ?? "") + "|" + intentHotKeyErrors.keys.map(\.rawValue).sorted().joined(separator: ",")
        let scrollProblems = ScrollshotLogStore.shared.entries.filter(\.isProblem).count
        let hasAccessibility = SystemElementDetector().hasAccessibilityPermission
        return [
            String(describing: permission),
            "\(clickThroughCount):\(pinCount):\(historyStore.entries.count)",
            "\(recActive):\(recState):\(recElapsed):\(exportPct)",
            "\(topDockShelfPreferences.isEnabled):\(topDockShelfPreferences.placement.rawValue):\(settings.selectionTranslateFloatingButton):\(hasAccessibility)",
            "\(scrollProblems)",
            shortcutSummary,
            errorSummary,
        ].joined(separator: "#")
    }

    /// 重建菜单内容。菜单在打开前由 `menuNeedsUpdate` 同步，保证状态实时且定位精准。
    /// 暴露给单元测试核对菜单栏瘦身结构、SF Symbol 与隐藏规则。
    func buildStatusMenuForTesting() -> NSMenu {
        let menu = NSMenu()
        rebuildMenu(menu)
        return menu
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        // 1. 存在任意点击穿透贴图时，在菜单栏最顶部动态置顶一键恢复入口（契约 §5.2）。
        if overlayController.pinManager.hasClickThroughPins {
            let count = overlayController.pinManager.clickThroughCount
            let restoreItem = makeAction(
                "\(L("menu.disableClickThrough", fallback: "取消贴图穿透"))（\(count)）",
                #selector(disableAllPinClickThrough),
                symbol: "cursorarrow.click.badge.clock"
            )
            append([restoreItem, .separator()], to: menu)
        }

        let permission = permissionService.current()

        // 2. 权限状态：已授权时隐藏多余状态行；未授权时突出展示引导。
        if permission != .granted {
            append(makeStatusSection(permission), to: menu)
            append(makePermissionGuideSection(permission), to: menu)
        } else {
            // 3. 极简高频捕获区（5 项核心入口 + 原生右对齐快捷键）
            append(makeCaptureSection(), to: menu)
            append([.separator()], to: menu)
        }

        // 4. 录制中直接展开顶层控制，未录时已在高频区的「录制屏幕」子菜单合并
        if recordingController.isActive {
            append(makeRecordingSection() + [.separator()], to: menu)
        }

        // 5. 精简工作台区：历史记录 + 灵动暂存坞（清晰子菜单区分展开与开关）+ 动态固定截图 + 更多工具
        let shelfRoot = NSMenuItem(
            title: L("menu.topDockShelf", fallback: "灵动暂存坞"),
            action: #selector(toggleTopDockShelfFromMenu),
            keyEquivalent: ""
        )
        shelfRoot.target = self
        shelfRoot.image = menuSymbol(topDockShelfPreferences.placement.symbolName)
        let shelfSub = NSMenu()
        let shelfOpenTitle = topDockShelfPreferences.isEnabled ? "展开 / 收起暂存坞" : "开启并展开暂存坞"
        shelfSub.addItem(makeAction(
            shelfOpenTitle,
            #selector(toggleTopDockShelfFromMenu),
            symbol: topDockShelfPreferences.placement.symbolName,
            shortcutAction: .toggleShelf
        ))
        let placementMenuRoot = NSMenuItem(
            title: "显示位置（\(topDockShelfPreferences.placement.displayName)）",
            action: nil,
            keyEquivalent: ""
        )
        placementMenuRoot.image = menuSymbol(topDockShelfPreferences.placement.symbolName)
        let placementSub = NSMenu()
        for option in TopDockShelfPlacement.allCases {
            let item = makeAction(
                option.displayName,
                #selector(selectTopDockShelfPlacementFromMenu(_:)),
                symbol: option.symbolName
            )
            item.representedObject = option.rawValue
            item.state = (option == topDockShelfPreferences.placement) ? .on : .off
            placementSub.addItem(item)
        }
        placementMenuRoot.submenu = placementSub
        shelfSub.addItem(placementMenuRoot)
        let shelfToggleTitle = topDockShelfPreferences.isEnabled ? "停用灵动暂存坞" : "启用灵动暂存坞"
        shelfSub.addItem(makeAction(
            shelfToggleTitle,
            #selector(toggleTopDockShelfEnabledFromMenu),
            symbol: topDockShelfPreferences.isEnabled ? "eye.slash" : "checkmark.circle"
        ))
        shelfSub.addItem(.separator())
        shelfSub.addItem(makeAction("暂存坞设置…", #selector(openShelfSettingsFromMenu), symbol: "slider.horizontal.3"))
        shelfRoot.submenu = shelfSub

        var utilityItems: [NSMenuItem] = [
            makeHistoryMenuItem(),
            shelfRoot,
        ]
        if !overlayController.pinManager.pins.isEmpty {
            utilityItems.append(makePinMenuItem())
        }
        utilityItems.append(makeMoreAndDiagnosticsSubmenu())
        append(utilityItems + [.separator()], to: menu)

        // 6. 设置与退出（标准 HIG 尾部）
        let settingsItem = makeAction(
            L("menu.settings", fallback: "设置…"),
            #selector(openSettings),
            key: ",",
            symbol: "gearshape"
        )
        let quitItem = NSMenuItem(
            title: L("menu.quit", fallback: "退出 anShot"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.image = menuSymbol("power")
        append([settingsItem, quitItem], to: menu)
    }

    @objc private func checkForUpdates() {
        Task { await UpdateCoordinator.shared.check(manual: true) }
    }

    @objc private func openCrashLogs() {
        CrashLogWindowController.shared.show()
    }

    @objc private func openProjectPage() {
        guard let url = URL(string: "https://github.com/zzhang-AL/anShot") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 菜单区块

    private func append(_ items: [NSMenuItem], to menu: NSMenu) {
        for item in items {
            menu.addItem(item)
        }
    }

    private func menuSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    /// 构造可点击的菜单项（支持 SF Symbol 图标与原生右对齐快捷键）。
    private func makeAction(
        _ title: String,
        _ action: Selector,
        key: String = "",
        symbol: String? = nil,
        shortcutAction: GlobalShortcutAction? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let symbol {
            item.image = menuSymbol(symbol)
        }
        if let shortcutAction, let shortcut = settings.optionalShortcut(for: shortcutAction) {
            let eq = shortcut.menuKeyEquivalent
            if !eq.key.isEmpty {
                item.keyEquivalent = eq.key
                item.keyEquivalentModifierMask = eq.modifiers
            }
        }
        return item
    }

    private func makeStatus(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func makeStatusSection(_ permission: ScreenCapturePermission) -> [NSMenuItem] {
        let title: String
        switch permission {
        case .granted:
            title = "屏幕录制权限：已授权"
        case .notRequested:
            title = "屏幕录制权限：尚未授权"
        case .notGranted:
            title = "屏幕录制权限：尚未授权（此前请求过）"
        }
        return [makeStatus(title)]
    }

    private func makeHistoryMenuItem() -> NSMenuItem {
        let baseTitle = L("menu.history", fallback: "历史记录")
            .replacingOccurrences(of: "…", with: "")
        let title = historyStore.entries.isEmpty
            ? baseTitle
            : "\(baseTitle)（\(historyStore.entries.count)）"
        return makeAction(title, #selector(openHistory), symbol: "clock.arrow.circlepath")
    }

    /// 二级「更多工具」子菜单：收纳中低频创作工具、剪贴板快捷动作与排障诊断，保持顶层极致精简。
    private func makeMoreAndDiagnosticsSubmenu() -> NSMenuItem {
        let container = NSMenuItem(
            title: L("menu.moreTools", fallback: "更多工具"),
            action: nil,
            keyEquivalent: ""
        )
        container.image = menuSymbol("ellipsis.circle")

        let sub = NSMenu()
        // 创意与进阶工具（与快捷面板术语统一；演播室已收归顶层「录制屏幕」子菜单）
        sub.addItem(makeAction(
            L("menu.windowCapture", fallback: "窗体截图"),
            #selector(startWindowCaptureFlow),
            symbol: "macwindow",
            shortcutAction: .windowCapture
        ))
        sub.addItem(makeAction(
            L("menu.chooseWindow", fallback: "从窗口列表截图…"),
            #selector(chooseWindow),
            symbol: "macwindow.on.rectangle"
        ))
        sub.addItem(.separator())

        sub.addItem(makeAction(
            L("menu.demoWhiteboard", fallback: "演示白板"),
            #selector(startDemoWhiteboardFlow),
            symbol: "pencil.tip.crop.circle"
        ))
        sub.addItem(makeAction(
            L("menu.imageStudio", fallback: "图片工作室…"),
            #selector(openImageStudio),
            symbol: "square.grid.2x2"
        ))
        sub.addItem(.separator())

        // 文件与剪贴板快捷动作
        sub.addItem(makeAction(L("menu.openImage", fallback: "打开图片编辑…"), #selector(openImageFile), symbol: "photo.on.rectangle"))
        sub.addItem(makeAction(L("menu.pinFromClipboard", fallback: "从剪贴板固定截图"), #selector(pinFromPasteboard), symbol: "pin.circle"))
        sub.addItem(makeAction(L("menu.ocrFromClipboard", fallback: "识别剪贴板文字"), #selector(ocrFromPasteboard), symbol: "doc.on.clipboard"))
        sub.addItem(makeAction(L("menu.ocrFromFile", fallback: "识别图片文件文字…"), #selector(ocrFromImageFile), symbol: "doc.text.viewfinder"))
        sub.addItem(.separator())

        // 诊断与日志（仅保留真实排障与日志工具）
        let diagRoot = NSMenuItem(title: "诊断与日志", action: nil, keyEquivalent: "")
        diagRoot.image = menuSymbol("wrench.and.screwdriver")
        let diagMenu = NSMenu()
        let problems = ScrollshotLogStore.shared.entries.filter(\.isProblem).count
        let scrollLogTitle = problems > 0
            ? "长截图日志（\(problems) 条异常）…"
            : L("menu.scrollshotLog", fallback: "长截图日志…")
        diagMenu.addItem(makeAction(scrollLogTitle, #selector(openScrollshotLog), symbol: "doc.plaintext"))
        diagMenu.addItem(makeAction(L("menu.crashLog", fallback: "崩溃日志…"), #selector(openCrashLogs), symbol: "exclamationmark.triangle"))
        #if DEBUG
        diagMenu.addItem(.separator())
        diagMenu.addItem(makeAction("诊断：抓取全屏为 PNG", #selector(diagnoseCapture), symbol: "stethoscope"))
        #endif
        diagRoot.submenu = diagMenu
        sub.addItem(diagRoot)

        // 引导、权限与维护（提升出三级菜单，更易发现）
        sub.addItem(makeAction(L("menu.welcome", fallback: "欢迎与权限引导…"), #selector(openWelcome), symbol: "hand.wave"))
        if !SystemElementDetector().hasAccessibilityPermission {
            sub.addItem(makeAction("授权辅助功能…", #selector(openAccessibilitySettings), symbol: "accessibility"))
        }
        sub.addItem(makeAction(L("menu.github", fallback: "项目主页（GitHub）"), #selector(openProjectPage), symbol: "safari"))
        sub.addItem(.separator())
        sub.addItem(makeAction(L("menu.checkUpdate", fallback: "检查更新…"), #selector(checkForUpdates), symbol: "arrow.triangle.2.circlepath"))
        sub.addItem(makeAction(L("menu.relaunch", fallback: "重启 anShot"), #selector(relaunch), symbol: "arrow.clockwise"))

        container.submenu = sub
        return container
    }

    private func makePermissionGuideSection(
        _ permission: ScreenCapturePermission
    ) -> [NSMenuItem] {
        switch permission {
        case .notRequested:
            return [makeAction("请求屏幕录制权限…", #selector(requestPermission), symbol: "checkmark.shield"), .separator()]
        case .notGranted:
            return [makeAction("打开系统设置检查权限…", #selector(openScreenRecordingSettings), symbol: "lock.shield"), .separator()]
        case .granted:
            return makeCaptureSection()
        }
    }

    /// 极简高频核心捕获区（仅保留最高频 5 项：截图 / 滚动长截图 / 识别文字 / 翻译 / 录制屏幕）。
    private func makeCaptureSection() -> [NSMenuItem] {
        // 「识图翻译」二级子菜单收敛框选翻译与划词翻译（与快捷面板名称统一）
        let translateRoot = NSMenuItem(title: "识图翻译", action: nil, keyEquivalent: "")
        translateRoot.image = menuSymbol("translate")
        let translateMenu = NSMenu()
        translateMenu.addItem(makeAction(
            L("menu.ocrTranslate", fallback: "框选翻译"),
            #selector(startOCRAutoTranslateFlow),
            symbol: "rectangle.and.text.magnifyingglass",
            shortcutAction: .ocrAutoTranslate
        ))
        translateMenu.addItem(makeAction(
            L("menu.selectionTranslate", fallback: "划词翻译"),
            #selector(triggerSelectionTranslateFromMenu),
            symbol: "character.book.closed",
            shortcutAction: .selectionTranslate
        ))
        translateMenu.addItem(.separator())
        let floatingItem = makeAction(
            L("menu.selectionTranslateFloating", fallback: "划词悬浮按钮"),
            #selector(toggleSelectionTranslateFloatingButton),
            symbol: "sparkles.rectangle.stack"
        )
        floatingItem.state = settings.selectionTranslateFloatingButton ? .on : .off
        translateMenu.addItem(floatingItem)
        translateRoot.submenu = translateMenu

        // 「录制屏幕」统一收纳区域/全屏录制与演播室入口（与快捷面板结构一致）
        let recordRoot = NSMenuItem(
            title: L("menu.recording", fallback: "录制屏幕"),
            action: #selector(startRecordingFlow),
            keyEquivalent: ""
        )
        recordRoot.target = self
        recordRoot.image = menuSymbol("record.circle")
        if let recShortcut = settings.optionalShortcut(for: .recording) {
            let eq = recShortcut.menuKeyEquivalent
            if !eq.key.isEmpty {
                recordRoot.keyEquivalent = eq.key
                recordRoot.keyEquivalentModifierMask = eq.modifiers
            }
        }
        let recordSub = NSMenu()
        recordSub.addItem(makeAction(
            "区域 / 窗口 / GIF 录制…",
            #selector(startRecordingFlow),
            symbol: "rectangle.dashed.badge.record",
            shortcutAction: .recording
        ))
        recordSub.addItem(makeAction(
            L("menu.recordingFullScreen", fallback: "立即全屏录制（MP4）"),
            #selector(startFullScreenRecording),
            symbol: "display"
        ))
        recordSub.addItem(.separator())
        let reopenStudioItem = makeAction("继续上次演播室编辑", #selector(reopenLatestStudioProject), symbol: "film.stack")
        reopenStudioItem.isEnabled = StudioProjectLibrary.latestProject() != nil
        recordSub.addItem(reopenStudioItem)
        recordSub.addItem(makeAction("导入视频进入演播室…", #selector(importVideoIntoRecordingStudio), symbol: "plus.rectangle.on.folder"))
        let recentStudioRoot = NSMenuItem(title: "最近演播室工程", action: nil, keyEquivalent: "")
        recentStudioRoot.image = menuSymbol("clock.arrow.circlepath")
        recentStudioRoot.submenu = makeStudioRecentProjectsMenu()
        recordSub.addItem(recentStudioRoot)
        recordRoot.submenu = recordSub

        var items: [NSMenuItem] = [
            makeAction(L("menu.capture", fallback: "区域截图"), #selector(startCapture), symbol: "viewfinder", shortcutAction: .capture),
            makeAction(L("menu.longScreenshot", fallback: "滚动长截图"), #selector(startLongScreenshotFlow), symbol: "arrow.up.and.down.text.horizontal", shortcutAction: .longScreenshot),
            makeAction(L("menu.ocr", fallback: "识别文字"), #selector(startOCRCaptureFlow), symbol: "text.viewfinder", shortcutAction: .ocr),
            translateRoot,
            recordRoot,
        ]

        if let globalHotKeyError {
            items.append(makeStatus("截图快捷键不可用：\(globalHotKeyError)"))
        }
        for action in [
            GlobalShortcutAction.windowCapture,
            .recording,
            .longScreenshot,
            .ocr,
            .ocrAutoTranslate,
            .selectionTranslate,
            .toggleShelf,
        ] {
            if let error = intentHotKeyErrors[action] {
                items.append(makeStatus("\(action.displayName)快捷键不可用：\(error)"))
            }
        }
        return items
    }

    /// 录制区块：录制中给「停止 / 暂停」，否则给「开始（全屏）」。
    ///
    /// 录制期间菜单项切换为「停止录制」并显示计时：控制条可能被用户移到
    /// 看不见的位置，菜单必须始终是一个可用的入口。
    private func makeRecordingSection() -> [NSMenuItem] {
        guard recordingController.isActive else {
            // 主入口是上面的「开始录制…」：它经过覆盖层与准备面板，
            // 能选区域/窗口/应用。这里只保留全屏快捷入口，
            // 方便「马上录整个屏幕」的场景少两步。
            return [makeAction("开始录制（全屏）", #selector(startFullScreenRecording))]
        }

        // 导出期间不可能停、不可能暂停：流已停、转码不可中断。
        // 留着可点的「停止录制」会与控制条（那两个按钮已置灰）自相矛盾。
        if let progress = exportProgress {
            let percent = Int((progress * 100).rounded())
            return [makeStatus("正在生成 GIF…（\(percent)%）")]
        }

        let elapsed = RecordingControlBar.format(recordingController.elapsed)
        let pauseTitle = recordingController.state == .paused ? "继续录制" : "暂停录制"
        return [
            makeAction("停止录制（\(elapsed)）", #selector(stopRecording)),
            makeAction(pauseTitle, #selector(toggleRecordingPause)),
            makeAction("取消并丢弃录制", #selector(cancelRecording)),
        ]
    }

    #if DEBUG
    private func makeDiagnosticSection() -> [NSMenuItem] {
        [makeAction("诊断：抓取全屏为 PNG", #selector(diagnoseCapture), symbol: "stethoscope"), .separator()]
    }
    #endif


    // MARK: - 权限动作

    /// 请求屏幕录制权限。
    ///
    /// 不额外弹模态框：`CGRequestScreenCaptureAccess()` 自身会弹出系统授权对话框
    /// 并引导用户，再弹一个只会让一次操作出现两个对话框。
    @objc private func requestPermission() {
        let observed = permissionService.requestAccess()
        logger.notice("permission requested; observed=\(String(describing: observed), privacy: .public)")

        // 系统对话框返回时用户通常尚未完成授权（授权是异步的）。
        // 菜单下次展开时会重新计算状态，无需在此预判。
        // 若系统未弹窗（该权限此前已处理过），菜单项会变为「打开系统设置检查权限…」。
    }

    /// 截图会话因拿不到任何屏幕画面而放弃时的引导。
    ///
    /// 按权限状态分三路：从未请求过 → 直接触发系统授权对话框；
    /// 请求过但未授权 → 引导到系统设置（系统不会再弹窗）；
    /// 已授权却仍失败 → 多半是 TCC / ScreenCaptureKit 连接状态异常，给出重启入口。
    private func handleBackdropUnavailable() {
        let permission = permissionService.current()
        logger.error("capture unavailable; permission=\(String(describing: permission), privacy: .public)")

        if permission == .notRequested {
            requestPermission()
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法截图"
        if permission == .granted {
            alert.informativeText = "未能获取屏幕画面。屏幕录制服务的连接状态可能异常，重启 anShot 通常可以恢复。"
            alert.addButton(withTitle: "重启 anShot")
        } else {
            alert.informativeText = "anShot 没有屏幕录制权限。请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许 anShot，然后重新截图。"
            alert.addButton(withTitle: "打开系统设置")
        }
        alert.addButton(withTitle: "取消")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if permission == .granted {
            relaunch()
        } else {
            openScreenRecordingSettings()
        }
    }

    // MARK: - 截图会话

    /// 注册全局热键。键位来自设置，默认 `⌃1`。
    ///
    /// 注册失败不阻止应用运行：菜单栏仍提供入口，且失败原因会显示在菜单中。
    private func installGlobalHotKey() {
        if let captureShortcut = settings.optionalShortcut(for: .capture) {
            do {
                globalHotKey = try makeHotKey(for: captureShortcut)
                globalHotKeyError = nil
            } catch {
                let message = error.localizedDescription
                globalHotKeyError = message
                logger.error("global hotkey unavailable: \(message, privacy: .public)")
            }
        } else {
            globalHotKey?.invalidate()
            globalHotKey = nil
            globalHotKeyError = nil
        }

        if let pinShortcut = settings.optionalShortcut(for: .pinToggle) {
            installPinToggleHotKey(for: pinShortcut)
        } else {
            pinToggleHotKey?.invalidate()
            pinToggleHotKey = nil
            pinToggleHotKeyError = nil
        }

        installIntentHotKey(.windowCapture, role: .windowCapture)
        installIntentHotKey(.recording, role: .recording)
        installIntentHotKey(.longScreenshot, role: .longScreenshot)
        installIntentHotKey(.ocr, role: .ocr)
        installIntentHotKey(.ocrAutoTranslate, role: .ocrAutoTranslate)
        installIntentHotKey(.selectionTranslate, role: .selectionTranslate)
        installIntentHotKey(.toggleShelf, role: .toggleShelf)
    }

    /// 安装一个「直达动作」热键（若该动作已解绑则静默跳过注册）。
    private func installIntentHotKey(_ action: GlobalShortcutAction, role: GlobalHotKey.Role) {
        guard let shortcut = settings.optionalShortcut(for: action) else {
            intentHotKeys[action]?.invalidate()
            intentHotKeys[action] = nil
            intentHotKeyErrors[action] = nil
            return
        }
        do {
            intentHotKeys[action] = try makeIntentHotKey(
                action: action,
                role: role,
                shortcut: shortcut
            )
            intentHotKeyErrors[action] = nil
        } catch {
            let message = error.localizedDescription
            intentHotKeyErrors[action] = message
            logger.error("""
                intent hotkey unavailable; action=\(action.rawValue, privacy: .public) \
                error=\(message, privacy: .public)
                """)
        }
    }

    /// 构造直达动作热键。构造成功即完成系统级注册。
    private func makeIntentHotKey(
        action: GlobalShortcutAction,
        role: GlobalHotKey.Role,
        shortcut: Shortcut
    ) throws -> GlobalHotKey {
        try GlobalHotKey(
            role: role,
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers
        ) { [weak self] in
            guard let self else { return }
            switch action {
            case .windowCapture:
                self.overlayController.present(intent: .windowCapture)
            case .recording:
                guard !self.recordingController.isActive else {
                    ToastPresenter.show("正在录制中，请先停止当前录制")
                    return
                }
                self.overlayController.present(intent: .recording)
            case .longScreenshot:
                self.overlayController.present(intent: .longScreenshot)
            case .ocr:
                self.overlayController.present(intent: .ocr)
            case .ocrAutoTranslate:
                self.overlayController.present(intent: .ocrAutoTranslate)
            case .selectionTranslate:
                self.selectionTranslationController.triggerSelectionTranslate()
            case .toggleShelf:
                self.toggleTopDockShelfFromMenu()
            case .capture, .pinToggle:
                break
            }
        }
    }

    /// 注册「隐藏/显示全部固定截图」热键。
    ///
    /// 失败只记状态，**不**影响截图主流程：这是一项便利功能，
    /// 缺了它截图、标注、Pin 本身全都照常。
    private func installPinToggleHotKey(for shortcut: Shortcut) {
        do {
            pinToggleHotKey = try makePinToggleHotKey(for: shortcut)
            pinToggleHotKeyError = nil
        } catch {
            let message = error.localizedDescription
            pinToggleHotKeyError = message
            logger.error("pin toggle hotkey unavailable: \(message, privacy: .public)")
        }
    }

    /// 统一判定本次启动是否为诊断或人工验收模式（仅供 `#if DEBUG` 生效，Release 恒为 `false`）。
    ///
    /// 提供给 `AppDelegate` 自身及 `App/Sources/main.swift` 的单实例锁共同调用，
    /// 确保诊断标记判定只维护一份单一事实来源。
    public static func isDiagnosticLaunch(arguments: [String] = CommandLine.arguments) -> Bool {
        #if DEBUG
        let diagnosticArguments: Set<String> = [
            "-diagnoseCapture",
            "-diagnoseRegion",
            "-diagnoseBoth",
            "-diagnoseBenchmark",
            "-diagnoseOverlay",
            "-diagnoseSelection",
            "-diagnoseSelectionPhase",
            "-diagnoseAnnotation",
            "-diagnoseAnnotationInput",
            "-diagnoseColorPanel",
            "-diagnoseExport",
            "-diagnoseMemory",
            "-diagnoseWindows",
            "-diagnoseDetection",
            "-diagnoseSettings",
            "-diagnoseSettingsWindow",
            "-diagnoseRecording",
            "-diagnoseGIF",
            "-requestMicrophoneAccess",
            "-diagnoseRecordingUI",
            "-diagnoseRecordingFrame",
            "-diagnoseRecordFlow",
            "-diagnoseWindowFollow",
            "-diagnoseScrollshot",
            "-diagnoseScrollshotLive",
            "-diagnoseScrollshotEntry",
            "-diagnoseScrollshotOverlay",
            "-diagnoseScrollshotPanel",
            "-diagnoseOCR",
            "-diagnoseOCRProvider",
            "-diagnoseM3Annotation",
            "-diagnosePin",
            "-diagnoseHistory",
            "-diagnoseTranslation",
            "-diagnoseLaunchAtLogin",
            "-showSettings",
            "-showWelcome",
            "-editImage",
            "-showHistory",
            "-showCrashLogs",
            "-checkUpdates",
            "-showAbout",
        ]
        if arguments.contains(where: { diagnosticArguments.contains($0) }) {
            return true
        }
        return arguments == CommandLine.arguments && CaptureDiagnostics.hasDiagnosticRequest()
        #else
        return false
        #endif
    }

    /// 本次启动是不是诊断（或仅用于人工验收的）运行。
    ///
    /// 用途只有一个：这些进程不得注册全局热键（见 `applicationDidFinishLaunching`）。
    private var isDiagnosticRun: Bool {
        Self.isDiagnosticLaunch()
    }

    /// 按给定组合构造 Pin 切换热键。构造成功即已完成系统级注册。
    private func makePinToggleHotKey(for shortcut: Shortcut) throws -> GlobalHotKey {
        try GlobalHotKey(
            role: .pinToggle,
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers
        ) { [weak self] in
            self?.toggleAllPins()
        }
    }

    /// 按给定组合构造一个热键对象。构造成功即已完成系统级注册。
    private func makeHotKey(for shortcut: Shortcut) throws -> GlobalHotKey {
        try GlobalHotKey(
            role: .capture,
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers
        ) { [weak self] in
            self?.overlayController.present()
        }
    }

    /// `-editImage <path>`：调试入口，验证「编辑已有图片」而不依赖菜单点击。
    private static func editImageArgument() -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "-editImage"),
              index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    // MARK: - 首启引导

    /// 首次启动展示权限检查表；之后只在菜单里主动打开。
    ///
    /// 不在「未授权」时每次启动都弹：菜单栏应用最烦人的行为之一就是
    /// 每次登录都被一个窗口拦住。真正需要时（截图失败）已有独立引导。
    private func showWelcomeIfNeeded() {
        guard !isDiagnosticRun else { return }
        let key = "welcome.shown"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        openWelcome()
    }

    /// 打开欢迎与权限窗口。
    @objc private func openWelcome() {
        if let existing = welcomeWindowController {
            existing.show()
            return
        }
        let controller = WelcomeWindowController(
            permission: permissionService,
            settings: settings,
            onOpenSettings: { [weak self] in self?.openSettings(initialPage: nil) },
            onOpenShortcuts: { [weak self] in self?.openSettings(initialPage: .shortcuts) },
            onRelaunch: { [weak self] in self?.relaunch() },
            onTryCapture: { [weak self] in
                // 欢迎窗口关闭动画需留出收起缓冲，避免将正在消失的窗口残影拍入底图。
                self?.overlayController.present(delayNanoseconds: 180_000_000)
            }
        )
        controller.onClose = { [weak self] in
            self?.welcomeWindowController = nil
        }
        welcomeWindowController = controller
        controller.show()
    }

    // MARK: - 设置

    /// 菜单栏入口与 `#selector(openSettings)` 的兼容方法。
    @objc private func openSettings() {
        openSettings(initialPage: nil)
    }

    /// 打开设置窗口，并可指定首次呈现的分页。
    ///
    /// 供欢迎页「修改快捷键」、OCR 结果面板「识别设置」等入口直达对应分页；
    /// 窗口已存在时只切页并前置，绝不创建第二个设置窗口。
    func openSettings(initialPage: SettingsPage? = nil) {
        if let existing = settingsWindowController {
            existing.present(page: initialPage)
            return
        }
        let controller = SettingsWindowController(
            settings: settings,
            shortcutHost: self,
            // 设置窗口用它做「已有数量超过新上限」的提示。
            // 传闭包而不是管理器：设置窗口只需要一个数字。
            pinCountProvider: { [weak self] in self?.overlayController.pinManager.pins.count ?? 0 },
            shelfStoreProvider: { [weak self] in
                self?.topDockShelfControllerStorage?.store ?? self?.standaloneSyncStoreStorage
            },
            shelfSyncServiceProvider: { [weak self] in
                self?.shelfSyncServiceStorage
            }
        )
        // 关闭后释放控制器与窗口，同时保留全局常驻主菜单，不影响其他独立窗口快捷键。
        controller.onClose = { [weak self] in
            self?.settingsWindowController = nil
        }
        // 「重置 TCC 自愈」成功后选择「打开系统设置并重启」时，
        // 必须走与菜单「重启 anShot」完全相同的单实例安全重启路径。
        controller.onRelaunch = { [weak self] in self?.relaunch() }
        settingsWindowController = controller
        controller.present(page: initialPage)
    }

    /// 菜单栏的截图入口，与热键走同一条路径。
    // MARK: - 录制

    /// 开始全屏录制。
    ///
    /// 当前只提供全屏：区域/窗口/应用范围需要一套「选区后直接进入录制」的交互，
    /// 与 M1 截图「选区后进入标注」的流程不同，属独立工作。
    /// 监听来自覆盖层的录制请求。
    private func observeRecordingRequests() {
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
    @objc private func startFullScreenRecording() {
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

    /// 窗口录制时的范围框跟随器（其它范围不需要）。
    private var windowFollower: WindowFrameFollower?
    /// 录制进行中持续展示的实时悬浮摄像头预览气泡（按需持有，会话结束立即熄灯释放）。
    private var activeCameraBubbleStorage: CameraPreviewBubbleController?
    /// 录制失败时的非阻塞浮动告警卡片（按需持有，替代易锁死桌面的 `NSAlert.runModal()`）。
    private var recordingFailurePanelStorage: RecordingFailurePanel?

    private func startRecording(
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
    private static func screen(for scope: CaptureScope, rect: CGRect?) -> NSScreen? {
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
    private func startWindowFollowing(scope: CaptureScope) {
        stopWindowFollowing()
        guard case .window(let windowID) = scope else { return }
        let follower = WindowFrameFollower(windowID: windowID) { [weak self] rect in
            // 跟随同时会重算贴屏幕角的圆角（`RecordingRegionFrame.update` 内部处理）。
            self?.recordingFrameStorage?.update(rect: rect)
        }
        follower.start()
        windowFollower = follower
    }

    private func stopWindowFollowing() {
        windowFollower?.stop()
        windowFollower = nil
    }

    @objc private func stopRecording() {
        Task { await recordingController.stop() }
    }

    @objc private func toggleRecordingPause() {
        Task { await recordingController.togglePause() }
    }

    @objc private func cancelRecording() {
        Task { await recordingController.cancel() }
    }

    /// 会话结束后的反馈。
    ///
    /// 失败时必须让用户看到原因（磁盘满、流中断、权限不足），
    /// 静默结束会让用户以为录到了东西。
    private func reportRecordingOutcome(_ outcome: RecordingController.Outcome) {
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
    private func openPrivacySettings(for permission: RecordingController.MissingPermission) {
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
    private func refreshMenuTitle() {
        guard let button = statusItem?.button else { return }
        if recordingController.isActive {
            button.title = " ● " + RecordingControlBar.format(recordingController.elapsed)
        } else {
            button.title = ""
        }
    }

    /// 菜单点击触发截图时的下拉菜单淡出等待时长（150ms），避免菜单残影被拍入冻结底图。
    private static let menuDismissDelayNanoseconds: UInt64 = 150_000_000

    @objc private func startCapture() {
        overlayController.present(delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 顶边暂存坞偏好变更通知（供设置页与菜单栏同步）。
    static let topDockShelfDidChangeNotification = Notification.Name("AnShotTopDockShelfPreferencesDidChange")

    /// 多端同步配置变更通知（设置页修改配置后触发主程序启停或重连）。
    static let shelfSyncDidChangeNotification = Notification.Name("AnShotShelfSyncPreferencesDidChange")

    /// 多端同步实时连接状态变化通知（同步引擎状态或延迟更新后通知设置页刷新）。
    static let shelfSyncStateDidChangeNotification = Notification.Name("AnShotShelfSyncStateDidChange")

    /// 菜单入口：直接开启或关闭顶边灵动暂存坞并通知设置页同步状态。
    private func setTopDockShelfEnabledFromMenu(_ enabled: Bool) {
        topDockShelfPreferences.isEnabled = enabled
        syncTopDockShelfState()
        NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
    }

    /// 菜单 / 快捷键入口：开启或切换灵动暂存坞（若未启用将自动开启并立即展开）。
    @objc private func toggleTopDockShelfFromMenu() {
        if !topDockShelfPreferences.isEnabled {
            topDockShelfPreferences.isEnabled = true
            syncTopDockShelfState()
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
        ensureTopDockShelfController().toggleShelf()
    }

    private func selectTopDockShelfPlacement(_ placement: TopDockShelfPlacement) {
        if let controller = topDockShelfControllerStorage {
            controller.selectPlacement(placement)
        } else {
            topDockShelfPreferences.placement = placement
            NotificationCenter.default.post(name: Self.topDockShelfDidChangeNotification, object: nil)
        }
    }

    @objc private func selectTopDockShelfPlacementFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let placement = TopDockShelfPlacement(rawValue: raw)
        else { return }
        selectTopDockShelfPlacement(placement)
    }

    @objc private func toggleTopDockShelfEnabledFromMenu() {
        setTopDockShelfEnabledFromMenu(!topDockShelfPreferences.isEnabled)
    }

    @objc private func openShelfSettingsFromMenu() {
        openSettings(initialPage: .shelf)
    }

    /// 菜单入口：启动全屏演示白板 / 实时桌面标注模式。
    @objc private func startDemoWhiteboardFlow() {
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
    private func toggleRecordingLiveAnnotation(rect: CGRect?, screen: NSScreen?) {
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
    private func releaseLiveAnnotationOverlay() {
        guard let controller = liveAnnotationControllerStorage else { return }
        liveAnnotationControllerStorage = nil
        controller.onClose = nil
        recordingBarStorage?.setLiveAnnotationActive(false)
        Task { @MainActor in controller.discard() }
    }

    /// 打开录屏演播室窗口（支持自动跟镜、背景美化、光标精修、粗剪与硬件导出；关闭即释放）。
    private func openRecordingStudio(project: RecordingStudioProject, sidecarURL: URL? = nil) {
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

    private func resolvedUserExportDirectory() -> URL {
        switch settings.saveDestination {
        case .folder(let url):
            return url
        case .ask:
            return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
    }

    /// 一键恢复最近一次演播室编辑工程（防误关）。
    @objc private func reopenLatestStudioProject() {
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

    private func openRecordingStudio(projectEntry entry: StudioProjectLibraryEntry) {
        guard let project = try? RecordingStudioProject.load(from: entry.projectFileURL) else {
            ToastPresenter.show("无法加载该演播室工程，源文件可能已移动", category: .recordingAndStudio)
            return
        }
        openRecordingStudio(project: project, sidecarURL: entry.projectFileURL)
    }

    /// 手动导入本地视频（MP4 / MOV）或 `.anshotstudio.json` 工程进入演播室二次生成。
    @objc private func importVideoIntoRecordingStudio() {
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
    private func openRecordingStudio(forInputURL url: URL) {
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
    private func makeStudioRecentProjectsMenu() -> NSMenu {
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

    @objc private func openStudioProjectFromMenu(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? StudioProjectLibraryEntry else { return }
        openRecordingStudio(projectEntry: entry)
    }

    @objc private func revealStudioProjectsFolder() {
        let root = StudioProjectLibrary.defaultRootDirectoryURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    @objc private func pruneOldStudioProjects() {
        let result = StudioProjectLibrary.pruneOldProjects(keepingLatest: 3)
        if result.removedCount > 0 {
            let freed = ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)
            ToastPresenter.show("已清理 \(result.removedCount) 个旧演播室工程，释放 \(freed)", category: .recordingAndStudio)
        } else {
            ToastPresenter.show("当前没有需要清理的旧工程", category: .recordingAndStudio)
        }
    }

    /// 按磁盘视频路径打开演播室：若存在同目录 `.anshotstudio.json` 自动还原无损工程，否则为普通视频创建轻量演播室工程。
    private func openRecordingStudio(forVideoURL url: URL) {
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
    private func recordVideoIntoHistory(at url: URL) {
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
    @objc private func openImageStudio() {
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
    @objc private func openImageFile() {
        guard let choice = ImageSourceLauncher.chooseImage() else { return }
        overlayController.present(image: choice.image, sourceURL: choice.url)
    }

    /// 菜单入口：直接进入覆盖层独立窗体捕获模式（支持 Tab 穿透叠放窗口与 ⌥ 切换无阴影）。
    @objc private func startWindowCaptureFlow() {
        overlayController.present(intent: .windowCapture, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：从窗口列表选一个窗口截图（含被遮挡/其它桌面）。
    @objc private func chooseWindow() {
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
    @objc private func startLongScreenshotFlow() {
        overlayController.present(intent: .longScreenshot, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：直接进入 OCR，选区确定即识别。
    @objc private func startOCRCaptureFlow() {
        overlayController.present(intent: .ocr, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：框选文字识别并自动翻译（对应 `⌥S`）。
    @objc private func startOCRAutoTranslateFlow() {
        overlayController.present(intent: .ocrAutoTranslate, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：划词翻译当前选中文本（对应 `⌥D`）。
    @objc private func triggerSelectionTranslateFromMenu() {
        selectionTranslationController.triggerSelectionTranslate()
    }

    /// 菜单快捷开关：开启/关闭「划词时显示悬浮翻译按钮」，仅在缺少辅助功能权限时主动引导授权。
    @objc private func toggleSelectionTranslateFloatingButton() {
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
    @objc private func ocrFromPasteboard() {
        guard let image = ImageSourceLauncher.imageFromPasteboard() else {
            NSSound.beep()
            ToastPresenter.show("剪贴板中没有可识别的图片")
            return
        }
        overlayController.presentOCR(for: image)
    }

    /// 菜单入口：选取本地图片文件执行 OCR 并打开独立浮窗。
    @objc private func ocrFromImageFile() {
        guard let choice = ImageSourceLauncher.chooseImage() else { return }
        overlayController.presentOCR(for: choice.image)
    }

    /// 菜单入口：一键取消全部贴图的鼠标点击穿透。
    @objc private func disableAllPinClickThrough() {
        overlayController.pinManager.disableAllClickThrough()
    }

    /// 菜单入口：直接进入录制准备，选区确定即弹面板（录制进行中则前置拦截提示）。
    @objc private func startRecordingFlow() {
        guard !recordingController.isActive else {
            ToastPresenter.show("正在录制中，请先停止当前录制")
            return
        }
        overlayController.present(intent: .recording, delayNanoseconds: Self.menuDismissDelayNanoseconds)
    }

    /// 菜单入口：从剪贴板贴图（支持图片位图及纯文本生成便签图）。
    @objc private func pinFromPasteboard() {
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
    private nonisolated static func extractRecordingThumbnailAndSize(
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

    private nonisolated static func videoNaturalPixelSize(at url: URL) async -> (width: Int, height: Int)? {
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
    private func makePinMenuItem() -> NSMenuItem {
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

    private func makePinBulkItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// 单个 Pin 的显示/隐藏切换。
    @objc private func togglePinFromMenu(_ sender: NSMenuItem) {
        guard let pin = sender.representedObject as? PinWindow else { return }
        overlayController.pinManager.toggleVisibility(of: pin)
        logger.notice("""
            pin toggled from menu: \(pin.descriptor, privacy: .public) \
            hidden=\(pin.isUserHidden, privacy: .public)
            """)
    }

    @objc private func showAllPins() {
        overlayController.pinManager.showAll()
    }

    @objc private func hideAllPins() {
        overlayController.pinManager.hideAll()
    }

    @objc private func closeAllPins() {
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
    private func toggleAllPins() {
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
    private func showPinLimitNotice(limit: Int) {
        showPinNotice("固定截图已达上限（\(limit) 张）：请关闭几张贴图，或使用菜单栏「全部关闭」")
    }

    /// 从历史记录重新钉一张。
    ///
    /// 历史条目**只存路径**（M3-6 存储契约），所以这里必须重新读盘。
    /// 读失败不静默：用户刚点了按钮，没反应会让他以为应用坏了。
    private func pinFromHistory(_ entry: HistoryEntry) {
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
    private static func loadImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 打开系统设置的「屏幕与系统音频录制」面板。
    /// 打开系统设置的辅助功能面板。
    ///
    /// 这是用户**主动点击菜单项**的路径，所以允许先经系统提示把应用登记进
    /// 辅助功能列表，再跳转面板——否则从未请求过权限时，列表里根本没有
    /// anShot 条目可勾选。静默检查路径绝不调用这个方法。
    @objc private func openAccessibilitySettings() {
        SystemElementDetector.requestAccessibilityPermissionAndOpenSettings()
    }

    @objc private func openScreenRecordingSettings() {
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
    @objc private func relaunch() {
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
    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 诊断（仅 Debug 构建）

    #if DEBUG
    /// 从菜单触发的诊断入口（命令行入口见 CaptureDiagnostics）。
    @objc private func diagnoseCapture() {
        CaptureDiagnostics.runFromMenu()
    }
    #endif
}

#if DEBUG
/// 诊断入口：验证接线存在（单测看不到这层）。
///
/// 整个扩展必须在 `#if DEBUG` 内：它引用的访问器只存在于 DEBUG 里，
/// 放出去会让 Release 构建直接失败（实测）。
extension AppDelegate {

    var overlayControllerForDiagnosticsHasSavedHandler: Bool {
        overlayController.debugHasSavedHandlerForDiagnostics
    }

    var historyStoreForDiagnostics: HistoryStore { historyStore }
}
#endif

/// 打开历史记录面板。
extension AppDelegate {

    /// 每次打开都重读磁盘：用户可能在访达里删过文件，
    /// 而「文件已丢失」正是列表要如实反映的状态。
    @objc func openHistory() {
        historyStore.reload()
        historyPanel.show(historyStore.entries)
    }

    /// 打开长截图日志。`show()` 自己会先 `refresh()`，所以这里不预读。
    @objc func openScrollshotLog() {
        scrollshotLogWindow.show()
    }
}

// MARK: - NSMenuDelegate

extension AppDelegate: NSMenuDelegate {
    /// 在系统计算下拉菜单弹出坐标与尺寸**之前**同步菜单内容。
    ///
    /// 绝不在 `menuWillOpen` 里清空重建：macOS 14/15 在 `menuWillOpen` 之前就已经算好了弹窗锚点，
    /// 事后增删菜单项会导致状态栏下拉菜单明显偏离图标。这里配合指纹比对：状态不变时零改动、状态变化时提前更新并测量。
    public func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        let signature = statusMenuSignature()
        if menu.items.isEmpty || signature != lastStatusMenuSignature {
            rebuildMenu(menu)
            lastStatusMenuSignature = signature
        }
    }
}

// MARK: - ShortcutHosting

/// 快捷键变更的**事务性**执行者。
///
/// 这里每个方法的顺序都是有意的，不是可以随意重排的实现细节：
/// 全局热键的注册与注销都是系统级副作用，一旦顺序搞反，
/// 用户会以「快捷键突然没了」的形式受到伤害，而这正是最难归因的故障类型。
extension AppDelegate: ShortcutHosting {

    /// 检测候选组合键是否与本应用其余已绑定全局热键槽位发生内部互撞。
    func internalConflictMessage(
        for candidate: Shortcut,
        excluding currentAction: GlobalShortcutAction
    ) -> String? {
        for other in GlobalShortcutAction.allCases where other != currentAction {
            if settings.optionalShortcut(for: other) == candidate {
                return "与本应用「\(other.displayName)」快捷键冲突"
            }
        }
        return nil
    }

    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? {
        if let conflict = internalConflictMessage(for: shortcut, excluding: .capture) {
            return conflict
        }
        // 组合没变**且该注册确实处于活跃状态** → 无需重新注册。
        //（Carbon 对同一组合的二次注册返回 -9878）
        //
        // `globalHotKey != nil` 这个条件不能省：启动期注册失败时它是 nil，
        // 此时用户「改成」同一个值必须真的去注册，
        // 否则会得到一个成功假象（设置里一直是 ⌃1，而 ⌃1 根本没生效）。
        if shortcut == settings.optionalShortcut(for: .capture), globalHotKey != nil {
            return nil
        }

        // 先注册新的。（旧的可能仍在注册状态，也可能已被录制让出。）
        do {
            let hotKey = try makeHotKey(for: shortcut)
            globalHotKey = hotKey
            globalHotKeyError = nil
            settings.setCaptureShortcut(shortcut)

            // 提交成功就不再需要恢复了。不清掉的话，录制结束时
            // resume 会把热键改回旧值，把用户刚设的覆盖掉。
            suspendedShortcut = nil

            logger.notice("capture shortcut changed to \(shortcut.displayName, privacy: .public)")
            return nil
        } catch {
            let message = error.localizedDescription
            // 只在**确定没有活跃热键**时才记入菜单状态。
            // 录制期间旧注册已被让出、即将在 resume 时装回；
            // 非录制期间旧注册仍然活跃——两种情况下报
            //「快捷键不可用」都是假的。
            if globalHotKey == nil, suspendedShortcut == nil {
                globalHotKeyError = message
            }
            logger.error("shortcut change rejected: \(message, privacy: .public)")
            return message
        }
    }

    func suspendCaptureShortcut() -> Bool {
        // 已经让出过就不重复处理。
        guard suspendedShortcut == nil else { return true }

        guard let hotKey = globalHotKey else {
            // 启动时就没注册成功（组合被占用等）。此时没有热键可让出，
            // 但设置功能**必须**仍然可用——否则一次启动期冲突
            // 会把用户永久锁在旧快捷键上，连改都改不了。
            logger.notice("suspend requested but no hotkey is active; recording allowed")
            return true
        }

        // 先记下当前值再拆注册：`invalidate()` 之后对象不再持有可复原的信息。
        suspendedShortcut = settings.optionalShortcut(for: .capture)
        hotKey.invalidate()
        globalHotKey = nil
        logger.notice("capture shortcut suspended for recording")
        return true
    }

    func resumeCaptureShortcut() -> String? {
        guard let shortcut = suspendedShortcut else { return nil }
        suspendedShortcut = nil

        if let reason = applyCaptureShortcut(shortcut) {
            // 恢复失败意味着用户的热键消失了。不自吞：
            // 调用方（设置窗口）会把它显示出来。
            logger.error("failed to restore hotkey after recording: \(reason, privacy: .public)")
            return reason
        }
        logger.notice("capture shortcut restored after recording")
        return nil
    }

    /// 更换 Pin 切换热键。
    ///
    /// **不参与录制的让出/恢复**：录制期间按它隐藏/显示 Pin 是有用的行为
    /// （Pin 是浮窗，会被录进画面），而没有哪条录制交互在抢这个组合。
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? {
        if let conflict = internalConflictMessage(for: shortcut, excluding: .pinToggle) {
            return conflict
        }
        // 组合未变且注册确实活跃 → 无需重新注册（Carbon 二次注册返回 -9878）。
        if shortcut == settings.optionalShortcut(for: .pinToggle), pinToggleHotKey != nil {
            return nil
        }
        do {
            pinToggleHotKey = try makePinToggleHotKey(for: shortcut)
            pinToggleHotKeyError = nil
            settings.setPinToggleShortcut(shortcut)
            // 提交成功就不再需要恢复了。不清掉的话，录制结束时
            // resume 会把热键改回旧值，把用户刚设的覆盖掉。
            suspendedPinToggleShortcut = nil
            logger.notice("pin toggle shortcut changed to \(shortcut.displayName, privacy: .public)")
            return nil
        } catch {
            let message = error.localizedDescription
            // 只在确定没有活跃热键时才记入菜单状态，否则会报出假故障。
            if pinToggleHotKey == nil, suspendedPinToggleShortcut == nil {
                pinToggleHotKeyError = message
            }
            logger.error("pin toggle shortcut change rejected: \(message, privacy: .public)")
            return message
        }
    }

    func suspendPinToggleShortcut() -> Bool {
        guard suspendedPinToggleShortcut == nil else { return true }
        guard let hotKey = pinToggleHotKey else {
            // 启动时就没注册成功（组合被占用）。此时没有热键可让出，
            // 但设置功能**必须**仍然可用，否则用户永远改不了它。
            logger.notice("pin toggle suspend requested but no hotkey is active")
            return true
        }
        suspendedPinToggleShortcut = settings.optionalShortcut(for: .pinToggle)
        hotKey.invalidate()
        pinToggleHotKey = nil
        logger.notice("pin toggle shortcut suspended for recording")
        return true
    }

    func resumePinToggleShortcut() -> String? {
        guard let shortcut = suspendedPinToggleShortcut else { return nil }
        suspendedPinToggleShortcut = nil
        if let reason = applyPinToggleShortcut(shortcut) {
            logger.error("failed to restore pin toggle hotkey: \(reason, privacy: .public)")
            return reason
        }
        logger.notice("pin toggle shortcut restored after recording")
        return nil
    }

    // MARK: 直达动作热键

    /// 五个动作的统一入口。截图 / Pin 仍走既有方法，直达动作走新表。
    func applyGlobalShortcut(_ shortcut: Shortcut, for action: GlobalShortcutAction) -> String? {
        switch action {
        case .capture:
            return applyCaptureShortcut(shortcut)
        case .pinToggle:
            return applyPinToggleShortcut(shortcut)
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            if let conflict = internalConflictMessage(for: shortcut, excluding: action) {
                return conflict
            }
            // 组合未变且注册活跃：Carbon 二次注册返回 -9878，不能重试。
            if shortcut == settings.optionalShortcut(for: action), intentHotKeys[action] != nil {
                return nil
            }
            do {
                let hotKey = try makeIntentHotKey(
                    action: action,
                    role: role(for: action),
                    shortcut: shortcut
                )
                intentHotKeys[action] = hotKey
                intentHotKeyErrors[action] = nil
                settings.setShortcut(shortcut, for: action)
                suspendedIntentShortcuts[action] = nil
                logger.notice("""
                    intent shortcut changed; action=\(action.rawValue, privacy: .public) \
                    shortcut=\(shortcut.displayName, privacy: .public)
                    """)
                return nil
            } catch {
                let message = error.localizedDescription
                if intentHotKeys[action] == nil, suspendedIntentShortcuts[action] == nil {
                    intentHotKeyErrors[action] = message
                }
                logger.error("""
                    intent shortcut change rejected; action=\(action.rawValue, privacy: .public) \
                    error=\(message, privacy: .public)
                    """)
                return message
            }
        }
    }

    func suspendGlobalShortcut(for action: GlobalShortcutAction) -> Bool {
        switch action {
        case .capture:
            return suspendCaptureShortcut()
        case .pinToggle:
            return suspendPinToggleShortcut()
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            guard suspendedIntentShortcuts[action] == nil else { return true }
            guard let hotKey = intentHotKeys[action] else {
                logger.notice(
                    "intent suspend requested but no hotkey is active; action=\(action.rawValue, privacy: .public)"
                )
                return true
            }
            suspendedIntentShortcuts[action] = settings.optionalShortcut(for: action)
            hotKey.invalidate()
            intentHotKeys[action] = nil
            logger.notice("intent shortcut suspended; action=\(action.rawValue, privacy: .public)")
            return true
        }
    }

    func resumeGlobalShortcut(for action: GlobalShortcutAction) -> String? {
        switch action {
        case .capture:
            return resumeCaptureShortcut()
        case .pinToggle:
            return resumePinToggleShortcut()
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            guard let shortcut = suspendedIntentShortcuts[action] else { return nil }
            suspendedIntentShortcuts[action] = nil
            if let reason = applyGlobalShortcut(shortcut, for: action) {
                logger.error("""
                    failed to restore intent hotkey; action=\(action.rawValue, privacy: .public) \
                    error=\(reason, privacy: .public)
                    """)
                return reason
            }
            logger.notice("intent shortcut restored; action=\(action.rawValue, privacy: .public)")
            return nil
        }
    }

    func clearGlobalShortcut(for action: GlobalShortcutAction) {
        switch action {
        case .capture:
            globalHotKey?.invalidate()
            globalHotKey = nil
            globalHotKeyError = nil
            suspendedShortcut = nil
        case .pinToggle:
            pinToggleHotKey?.invalidate()
            pinToggleHotKey = nil
            pinToggleHotKeyError = nil
            suspendedPinToggleShortcut = nil
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            intentHotKeys[action]?.invalidate()
            intentHotKeys[action] = nil
            intentHotKeyErrors[action] = nil
            suspendedIntentShortcuts[action] = nil
        }
        settings.clearShortcut(for: action)
    }

    private func role(for action: GlobalShortcutAction) -> GlobalHotKey.Role {
        switch action {
        case .windowCapture: return .windowCapture
        case .recording: return .recording
        case .longScreenshot: return .longScreenshot
        case .ocr: return .ocr
        case .ocrAutoTranslate: return .ocrAutoTranslate
        case .selectionTranslate: return .selectionTranslate
        case .toggleShelf: return .toggleShelf
        case .capture: return .capture
        case .pinToggle: return .pinToggle
        }
    }
}
