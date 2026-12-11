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

    var statusItem: NSStatusItem?
    /// 紧贴状态栏底沿的现代原生液态玻璃快捷面板（按需创建，关闭即释放，严守空闲零窗口）。
    var statusPopoverController: StatusBarMenuPopoverController?

    /// 历史记录（M3-6）：本机索引 + 缩略图，只记路径不存位图。
    let historyStore = HistoryStore(directory: HistoryStore.defaultDirectory())

    /// 最近一次长截图缓存入账的代次与条目 ID，用于在结果窗口点击「保存」时原地升级历史条目。
    var longScreenshotArtifactGeneration = 0
    var latestLongScreenshotEntry: (generation: Int, entryID: UUID)?
    var pendingLongScreenshotSave: (generation: Int, url: URL)?

    /// 长截图日志窗口。**只有用户真的打开过才存在**，关闭/收起后释放引用。
    ///
    /// 它看的是 `ScrollshotLogStore` 里**跨会话**保留的最近逐帧结论。
    /// 放在菜单栏而非会话内浮层，是因为断层总是**事后**才被发现的：
    /// 会话结束时用户还不知道要不要排查，等看到了错图，浮层早就不在了。
    ///
    /// 日志窗口自带 920×540 的窗口与整块 `NSTextView`，空闲期不该常驻，
    /// 所以不用 `lazy var` 永久持有，而是像历史面板一样按需创建、关闭即丢弃。
    var scrollshotLogWindowStorage: ScrollshotLogWindowController?

    var scrollshotLogWindow: ScrollshotLogWindowController {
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
    var historyPanelStorage: HistoryPanel?

    var historyPanel: HistoryPanel {
        if let historyPanelStorage { return historyPanelStorage }
        let panel = makeHistoryPanel()
        historyPanelStorage = panel
        return panel
    }

    func makeHistoryPanel() -> HistoryPanel {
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
    func releaseHistoryPanel(ifMatching panel: HistoryPanel) {
        guard historyPanelStorage === panel else { return }
        historyPanelStorage = nil
        panel.discard()
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 从历史复制一张图（或一个录屏文件）。
    func copyHistoryEntry(_ entry: HistoryEntry) {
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
    static func imageBackingScale(at url: URL) -> CGFloat {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let dpi = props[kCGImagePropertyDPIWidth] as? CGFloat,
           dpi >= 72 {
            return max(1, (dpi / 72.0).rounded())
        }
        return max(1, NSScreen.main?.backingScaleFactor ?? 1)
    }

    /// 从历史重新打开编辑器。录屏没有可编辑的位图，交给系统默认应用。
    func editHistoryEntry(_ entry: HistoryEntry) {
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

    let permissionService = ScreenCapturePermissionService()

    /// 应用设置。导出流程与设置窗口共用同一个实例，
    /// 否则会出现「设置里改了保存位置，实际导出还在读旧值」。
    let settings: AppSettings

    /// 覆盖层会话控制器。构造时即创建捕获器，不在会话中重复建。
    lazy var overlayController = OverlayController(settings: settings)

    /// 全局热键。持有引用是必须的：
    /// 释放即会在 deinit 中注销热键。
    var globalHotKey: GlobalHotKey?

    /// 「隐藏/显示全部固定截图」的全局热键。
    ///
    /// 与截图热键**分开持有**：两个键位的注册状态是两个独立的可用性事实，
    /// 一个失败不应让另一个也失效。
    var pinToggleHotKey: GlobalHotKey?

    /// Pin 热键注册失败的原因。与 `globalHotKeyError` 分开记。
    var pinToggleHotKeyError: String?

    /// 录制 / 长截图 / OCR 的直达热键。
    ///
    /// 与截图、Pin 热键分开持有：五个键位的注册状态是五个独立的可用性事实，
    /// 一个被占用不该让其它四个一起静默失效。
    var intentHotKeys: [GlobalShortcutAction: GlobalHotKey] = [:]
    var intentHotKeyErrors: [GlobalShortcutAction: String] = [:]

    /// 因在设置里录制新组合而临时让出的直达热键。
    var suspendedIntentShortcuts: [GlobalShortcutAction: Shortcut] = [:]

    func showPinNotice(_ text: String) {
        ToastPresenter.show(text, duration: 2.6)
    }

    /// 划词翻译（`⌥D`）与可选悬浮「译」小按钮控制器。
    lazy var selectionTranslationController = SelectionTranslationController(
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
    var suspendedShortcut: Shortcut?

    /// 因**在设置里录制新组合**而临时让出的 Pin 切换热键。
    ///
    /// 与上面那个分开记：两者让出的时机不同、恢复的时机也不同，
    /// 共用一个槽位会让「录制截图热键」把 Pin 热键的状态盖掉。
    var suspendedPinToggleShortcut: Shortcut?

    /// 设置窗口。懒创建，**关闭即释放**（见 `onClose`）。
    var settingsWindowController: SettingsWindowController?

    /// 首启引导窗口。只在首次启动或用户从菜单主动打开时存在。
    var welcomeWindowController: WelcomeWindowController?

    /// 窗口选择器。选择期间持有；回调后释放。
    var windowPicker: WindowPickerController?

    /// 轻量图片工作室（拼图 / 合并 PDF）。按需懒建、关闭即释放。
    var imageStudioWindowStorage: ImageStudioWindowController?
    var recordingStudioWindowStorage: RecordingStudioWindowController?

    /// 边录边标注与全屏演示白板控制器（按需懒建、退出即销毁）。
    var liveAnnotationControllerStorage: LiveAnnotationOverlayController?

    /// 顶边灵动暂存坞偏好与控制器（默认关闭时零窗口、零剪贴板轮询）。
    let topDockShelfPreferences = TopDockShelfPreferences()
    var topDockShelfControllerStorage: TopDockShelfController?
    var topDockShelfObserver: NSObjectProtocol?

    /// 多端实时加密同步偏好与按需懒建服务（默认关闭时零连接、零后台内存占用）。
    let shelfSyncPreferences = ShelfSyncPreferences()
    var shelfSyncServiceStorage: ShelfSyncService?
    /// 当用户仅开启多端同步而未开启顶边暂存坞 UI 时，按需复用的无窗口剪贴板存储。
    var standaloneSyncStoreStorage: ClipboardHistoryStore?
    var shelfSyncObserver: NSObjectProtocol?

    func ensureTopDockShelfController() -> TopDockShelfController {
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

    func syncTopDockShelfState(reloadStore: Bool = false) {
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
    func syncShelfSyncState(forceRestart: Bool = false, seedPeerURL: String? = nil) {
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
    func shareShelfItemToLANTransfer(_ item: ShelfClipboardItem) {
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
    func sendShelfItemViaLocalSend(_ item: ShelfClipboardItem) {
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
    let recordingController = RecordingController()

    /// 录制控制条。**只有录制真正开始时才创建**，结束/取消即隐藏并销毁窗口。
    ///
    /// 它内部是一个 42pt 浮动 `NSPanel` 与整套按钮视图；应用空闲时用户
    /// 可能几小时都不录屏，没有理由让这个窗口从启动起就常驻。
    var recordingBarStorage: RecordingControlBar?

    /// 录制范围框（按需创建，与录制会话同生共死）。
    var recordingFrameStorage: RecordingRegionFrame?

    func ensureRecordingBar() -> RecordingControlBar {
        if let recordingBarStorage { return recordingBarStorage }
        let bar = RecordingControlBar()
        recordingBarStorage = bar
        return bar
    }

    func ensureRecordingFrame() -> RecordingRegionFrame {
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
    func releaseRecordingUI() {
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
    var exportProgress: Double?

    /// 热键注册失败的原因。非 nil 时菜单显示不可用提示，而非静默失效。
    var globalHotKeyError: String?

    /// 本次启动时观测到的权限状态。
    ///
    /// 仅用于启动日志与「启动后状态发生变化」的对比，不作为任何行为的依据——
    /// 尤其是**不**用它判断「需要重启」。观测到 `.granted` 本身即说明
    /// 当前进程能与 TCC 正常通信，此时再声明「必须重启」是没有依据的断言。
    var permissionAtLaunch: ScreenCapturePermission = .notRequested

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
        observeRecordingRequests()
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
        }
        #endif
    }

    // MARK: - 后台维护

    /// 启动后在后台巡检并按需清理历史缓存与缩略图孤儿文件（跳过诊断进程）。
    func scheduleHistoryMaintenance() {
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
    func handleArtifact(_ artifact: CaptureArtifact) {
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
    func promoteLatestLongScreenshotHistory(to savedURL: URL) {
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
    func recordSavedArtifact(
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
    func cacheArtifact(_ artifact: CaptureArtifact, longShotGeneration: Int? = nil) {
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
    static func resolveScreenshotSourceAppName(from source: HistorySource?) -> String? {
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

    func refreshHistoryPanel() {
        guard let panel = historyPanelStorage, panel.isVisible else { return }
        panel.refresh(historyStore.entries)
    }

    // MARK: - 菜单栏

    /// 安装菜单栏图标。本应用以 `.accessory` 激活策略运行（无 Dock 图标），
    /// 菜单栏图标是唯一的常驻界面。
    func installStatusItem() {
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

    @objc func statusItemButtonClicked(_ sender: NSStatusBarButton) {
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

    func makeStatusMenuActions() -> StatusBarMenuActions {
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
    func makePopoverMoreMenu() -> NSMenu {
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

    #if DEBUG
    /// 暴露给单元测试核对快捷面板「更多」菜单结构、SF Symbol 与子菜单分组。
    func makePopoverMoreMenuForTesting() -> NSMenu {
        makePopoverMoreMenu()
    }
    #endif

    @objc func checkForUpdates() {
        Task { await UpdateCoordinator.shared.check(manual: true) }
    }

    @objc func openCrashLogs() {
        CrashLogWindowController.shared.show()
    }

    @objc func openProjectPage() {
        guard let url = URL(string: "https://github.com/zzhang-AL/anShot") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 菜单辅助

    func menuSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    /// 构造可点击的菜单项（支持 SF Symbol 图标与原生右对齐快捷键）。
    func makeAction(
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

    // MARK: - 权限动作

    /// 请求屏幕录制权限。
    ///
    /// 不额外弹模态框：`CGRequestScreenCaptureAccess()` 自身会弹出系统授权对话框
    /// 并引导用户，再弹一个只会让一次操作出现两个对话框。
    @objc func requestPermission() {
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
    func handleBackdropUnavailable() {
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
    func installGlobalHotKey() {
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
    func installIntentHotKey(_ action: GlobalShortcutAction, role: GlobalHotKey.Role) {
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
    func makeIntentHotKey(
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
    func installPinToggleHotKey(for shortcut: Shortcut) {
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
            "-showSettings",
            "-showWelcome",
            "-editImage",
            "-showHistory",
            "-showCrashLogs",
            "-checkUpdates",
            "-showAbout",
        ]
        return arguments.contains(where: { diagnosticArguments.contains($0) })
        #else
        return false
        #endif
    }

    /// 本次启动是不是诊断（或仅用于人工验收的）运行。
    ///
    /// 用途只有一个：这些进程不得注册全局热键（见 `applicationDidFinishLaunching`）。
    var isDiagnosticRun: Bool {
        Self.isDiagnosticLaunch()
    }

    /// 按给定组合构造 Pin 切换热键。构造成功即已完成系统级注册。
    func makePinToggleHotKey(for shortcut: Shortcut) throws -> GlobalHotKey {
        try GlobalHotKey(
            role: .pinToggle,
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers
        ) { [weak self] in
            self?.toggleAllPins()
        }
    }

    /// 按给定组合构造一个热键对象。构造成功即已完成系统级注册。
    func makeHotKey(for shortcut: Shortcut) throws -> GlobalHotKey {
        try GlobalHotKey(
            role: .capture,
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers
        ) { [weak self] in
            self?.overlayController.present()
        }
    }

    /// `-editImage <path>`：调试入口，验证「编辑已有图片」而不依赖菜单点击。
    static func editImageArgument() -> String? {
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
    func showWelcomeIfNeeded() {
        guard !isDiagnosticRun else { return }
        let key = "welcome.shown"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        openWelcome()
    }

    /// 打开欢迎与权限窗口。
    @objc func openWelcome() {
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
    @objc func openSettings() {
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

    // MARK: - 录制会话暂存状态

    /// 窗口录制时的范围框跟随器（其它范围不需要）。
    var windowFollower: WindowFrameFollower?
    /// 录制进行中持续展示的实时悬浮摄像头预览气泡（按需持有，会话结束立即熄灯释放）。
    var activeCameraBubbleStorage: CameraPreviewBubbleController?
    /// 录制失败时的非阻塞浮动告警卡片（按需持有，替代易锁死桌面的 `NSAlert.runModal()`）。
    var recordingFailurePanelStorage: RecordingFailurePanel?

}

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

