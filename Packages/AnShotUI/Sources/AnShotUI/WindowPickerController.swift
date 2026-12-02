//
//  WindowPickerController.swift
//  AnShotUI
//
//  按窗口挑选截图/录制目标的选择器。
//
//  ── 它只做「选」────────────────────────────────────────────
//
//  这里不截图、不构造捕获范围、不决定截完去哪：那些属于调用方的流程。
//  选择器只把「哪一个窗口」（windowID + 应用名 + 标题 + 全局 frame）
//  交出去，调用方拿着 windowID 走现有的捕获路径。
//
//  ── 为什么不用激活窗口的模态弹窗 ──────────────────────────
//
//  截图工具的窗口选择常常由热键唤起。如果这里调用 `NSApp.activate`，
//  用户当前正在操作的应用会失去前台状态，选完还要再切回去。
//  因此面板使用 `.nonactivatingPanel`：可以成为键盘焦点（搜索框要能输入），
//  但不激活本应用。
//
//  ── 枚举是异步的 ──────────────────────────────────────────
//
//  `SCShareableContent` 每次枚举要跨进程取窗口列表，耗时取决于窗口数量。
//  在 `show()` 里同步等待会让面板晚出现，用户会以为热键没生效。
//  所以先显示「正在读取窗口…」的空态，后台枚举完成后替换成列表。
//
//  ── 缩略图只枚举一次、并发有上限 ─────────────────────────
//
//  列表枚举成功后顺手缓存一份 `[CGWindowID: SCWindow]` 快照，行视图按需
//  从快照里取窗口抓图，不再每行各枚举一次系统窗口列表；同时最多只允许
//  `maxConcurrentThumbnails` 个捕获任务并行，避免一次打开 30 个窗口时
//  瞬间打满系统进程。面板一关就取消全部任务（含排队中的）。
//

import AnShotCapture
import AppKit
import CoreGraphics
import ScreenCaptureKit

@MainActor
final class WindowPickerController: NSObject, NSWindowDelegate {

    /// 用户选中的窗口。
    ///
    /// `frame` 是全局左上原点**点**坐标，与 `SCWindow.frame` / `DetectedWindow.frame`
    /// 同一坐标系；调用方直接拿它做覆盖层定位或捕获范围，不需要再翻转 Y。
    struct Choice {
        var windowID: CGWindowID
        var appName: String
        var title: String
        var frame: CGRect
    }

    /// 用户确认选择。
    private let onChoose: (Choice) -> Void
    /// 用户取消（按钮、Esc 或关闭窗口）。
    private let onCancel: () -> Void

    /// 列表中的一行（保留系统 Z-order 顺序并携带进程 ID 与 App 图标）。
    private struct Row {
        let windowID: CGWindowID
        let processID: pid_t
        let appName: String
        let title: String
        let frame: CGRect

        func matches(_ query: String) -> Bool {
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            return appName.range(of: query, options: options) != nil
                || title.range(of: query, options: options) != nil
        }
    }

    /// 携带 `SCWindow` 的可发送快照盒子。
    ///
    /// ScreenCaptureKit 的 ObjC 类型没有 Sendable 标注，但 `SCWindow` 在缩略图
    /// 链路里只被读取（windowID / 尺寸 / 交给内容过滤器），不会跨线程修改。
    /// 用显式的 `@unchecked Sendable` 盒子把这条「只读快照」约定写清楚，
    /// 而不是让整个枚举过程被迫留在主线程。
    private struct SnapshotWindow: @unchecked Sendable {
        let window: SCWindow
    }

    /// 面板当前处于哪种状态。列表为空时要区分「还在读」「没权限」
    /// 「读取失败」「真的没有窗口」——这四种情况的后续操作完全不同。
    private enum Phase {
        case loading
        case loaded
        case permissionDenied
        case failed(String)
    }

    private let panel: NSPanel
    private let searchField = NSSearchField()
    private let refreshButton = SettingsPushButton(title: "刷新", target: nil, action: nil)
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let countLabel = NSTextField(labelWithString: "")
    private let chooseButton = SettingsPushButton(title: "选择", emphasis: .primary, target: nil, action: nil)
    private let cancelButton = SettingsPushButton(title: "取消", target: nil, action: nil)

    /// 行内缩略图的像素尺寸（与 56×34 点的展示框一致，@2x）。
    ///
    /// 用 `nonisolated` 声明：降采样在后台任务里执行，不能为了读两个常量再回主线程。
    private nonisolated static let thumbnailPixelWidth = 112
    private nonisolated static let thumbnailPixelHeight = 68

    /// 同时进行的缩略图捕获上限：30 个窗口同屏时也只放 3 个任务去要系统。
    private static let maxConcurrentThumbnails = 3

    private var thumbnailCache: [CGWindowID: NSImage] = [:]
    private var appIconCache: [pid_t: NSImage] = [:]
    private var thumbnailTasks: [CGWindowID: Task<Void, Never>] = [:]

    /// 缩略图并发闸门；每次换一批窗口时重建，关窗后置空。
    private var thumbnailGate: ThumbnailConcurrencyGate?

    /// 本次枚举拿到的可共享窗口快照：缩略图按需从这里取 `SCWindow`，
    /// 不再让每一行各自枚举一遍系统窗口列表。
    private var shareableWindowSnapshot: [CGWindowID: SnapshotWindow] = [:]

    private let emptyStack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptyDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let openSettingsButton = NSButton(title: "打开系统设置", target: nil, action: nil)
    private let retryButton = NSButton(title: "重新读取", target: nil, action: nil)

    private var phase: Phase = .loading
    private var allWindows: [Row] = []
    private var visibleWindows: [Row] = []
    private var loadTask: Task<Void, Never>?

    /// 结束标记：选择和取消只能有一个生效。
    ///
    /// 关闭按钮与「取消」按钮走的是两条路径（`windowWillClose` / 按钮回调），
    /// 没有这个标记就会回调两次；对调用方而言，第二次「取消」可能把刚建立的
    /// 截图会话又拆掉。
    private var didFinish = false

    /// 调用方必须持有本控制器：`NSPanel.delegate` 是 weak 引用，
    /// 控制器被释放后面板的回调就再也不会到达。
    init(onChoose: @escaping (Choice) -> Void, onCancel: @escaping () -> Void) {
        self.onChoose = onChoose
        self.onCancel = onCancel
        panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 480),
            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        super.init()
        configureWindow()
        panel.contentView = makeContentView()
    }

    /// 显示选择器。
    ///
    /// 重复调用不会再建一个面板：已经有窗口在屏幕上时，把它提到前面即可，
    /// 否则用户按两次热键会看到两个互相独立的列表。
    func show() {
        if panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(searchField)
            return
        }

        didFinish = false
        searchField.stringValue = ""
        allWindows = []
        visibleWindows = []
        tableView.reloadData()
        phase = .loading
        updateFooter()
        updateEmptyState()

        positionOnMouseScreen()
        // 只让面板成为 key，不调用 `NSApp.activate`：搜索框需要键盘输入，
        // 但用户原来的前台应用不应因为一次选择而失去焦点。
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)

        loadWindows()
    }

    // MARK: - 窗口配置

    private func configureWindow() {
        panel.title = "选择窗口"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isMovableByWindowBackground = false
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.delegate = self
        // 这个面板只有「选一个窗口」一个用途，最小化/缩放没有意义。
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
    }

    // MARK: - 视图

    private func makeContentView() -> NSView {
        let content = ThemedSurfaceView(kind: .windowBackground, frame: CGRect(x: 0, y: 0, width: 620, height: 500))
        panel.backgroundColor = AnShotTheme.windowBackground

        searchField.placeholderString = "搜索应用或窗口名称"
        searchField.delegate = self
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel("搜索窗口")

        refreshButton.target = self
        refreshButton.action = #selector(retryTapped)
        refreshButton.toolTip = "刷新当前屏幕窗口列表"

        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 44
        tableView.intercellSpacing = NSSize(width: 8, height: 4)
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        tableView.setAccessibilityLabel("窗口列表")

        let thumbColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("thumb"))
        thumbColumn.title = "预览"
        thumbColumn.width = 64
        thumbColumn.minWidth = 64
        thumbColumn.maxWidth = 64
        let appColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        appColumn.title = "应用"
        appColumn.width = 165
        appColumn.minWidth = 120
        let titleColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
        titleColumn.title = "窗口"
        titleColumn.width = 310
        titleColumn.minWidth = 180
        tableView.addTableColumn(thumbColumn)
        tableView.addTableColumn(appColumn)
        tableView.addTableColumn(titleColumn)

        let listCard = ThemedSurfaceView(kind: .card, cornerRadius: AnShotTheme.surfaceRadius)
        listCard.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        listCard.addSubview(scrollView)

        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor

        chooseButton.target = self
        chooseButton.action = #selector(chooseTapped)
        chooseButton.keyEquivalent = "\r"
        chooseButton.isEnabled = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.keyEquivalent = "\u{1b}"

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        emptyTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        emptyTitleLabel.alignment = .center
        emptyDetailLabel.font = .systemFont(ofSize: 11)
        emptyDetailLabel.textColor = .secondaryLabelColor
        emptyDetailLabel.alignment = .center
        emptyDetailLabel.maximumNumberOfLines = 3
        emptyDetailLabel.preferredMaxLayoutWidth = 480

        openSettingsButton.bezelStyle = .rounded
        openSettingsButton.target = self
        openSettingsButton.action = #selector(openScreenRecordingSettings)
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retryTapped)

        let emptyButtons = NSStackView(views: [openSettingsButton, retryButton])
        emptyButtons.orientation = .horizontal
        emptyButtons.spacing = 8

        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        for view in [spinner, emptyTitleLabel, emptyDetailLabel, emptyButtons] {
            emptyStack.addArrangedSubview(view)
        }

        let footer = NSView()

        for view in [searchField, refreshButton, listCard, emptyStack, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        for view in [countLabel, cancelButton, chooseButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(view)
        }

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            searchField.trailingAnchor.constraint(equalTo: refreshButton.leadingAnchor, constant: -8),

            refreshButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            refreshButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            refreshButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),

            listCard.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            listCard.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            listCard.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            listCard.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),

            scrollView.topAnchor.constraint(equalTo: listCard.topAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: -4),
            scrollView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor, constant: -4),

            emptyStack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: listCard.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),

            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 48),

            countLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),

            chooseButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            chooseButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            chooseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),

            cancelButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: chooseButton.leadingAnchor, constant: -8),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
        ])

        updateEmptyState()
        return content
    }

    // MARK: - 载入

    private func loadWindows() {
        loadTask?.cancel()
        // 换一批窗口之前先把上一批的缩略图任务（含排队中的）全部取消。
        cancelAllThumbnailTasks()
        allWindows = []
        visibleWindows = []
        tableView.reloadData()
        phase = .loading
        applyFilter()

        // NSScreen 只能在主线程读；先把标识取出来，再进入异步枚举。
        let displayIDs = Self.currentDisplayIDs()

        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }

            // 先 preflight 而不是直接调用 ScreenCaptureKit：
            // 没有权限时 SCShareableContent 只会抛一个笼统的错误，用户看到的
            // 是「读取失败」；这里能明确告诉他是权限问题以及去哪儿开。
            // 刻意不调用 `CGRequestScreenCaptureAccess()`：那会弹系统对话框，
            // 在用户只是打开选择器、还没决定要不要授权时过于打扰。
            guard CGPreflightScreenCaptureAccess() else {
                self.phase = .permissionDenied
                self.applyFilter()
                return
            }

            guard !displayIDs.isEmpty else {
                self.phase = .failed("找不到可用的显示器")
                self.applyFilter()
                return
            }

            let detector = SystemElementDetector()
            var collected: [DetectedWindow] = []
            var seen = Set<CGWindowID>()
            var firstError: Error?

            for displayID in displayIDs {
                if Task.isCancelled { return }
                do {
                    let windows = try await detector.windows(onDisplay: displayID)
                    if Task.isCancelled { return }
                    // 跨屏窗口会在多个显示器上各出现一次，按 windowID 去重；
                    // 保留第一次出现的顺序，后续再统一排序。
                    for window in windows where seen.insert(window.windowID).inserted {
                        collected.append(window)
                    }
                } catch {
                    if firstError == nil {
                        firstError = error
                    }
                }
            }

            if Task.isCancelled { return }

            // 只要有一块屏幕枚举成功，就展示那部分结果；
            // 只有一块窗口都拿不到时才把错误抛给用户。
            if collected.isEmpty, let firstError {
                self.handle(loadFailure: firstError)
                return
            }

            // 整个列表只向系统要一次「可共享窗口」快照：后面几十行缩略图
            // 都从这张表里取 `SCWindow`，不必每行各枚举一次。
            let snapshot = await Self.fetchShareableWindowSnapshot()
            if Task.isCancelled { return }
            self.apply(windows: collected, shareableSnapshot: snapshot)
        }
    }

    private func apply(windows: [DetectedWindow], shareableSnapshot: [CGWindowID: SnapshotWindow]) {
        guard !Task.isCancelled else { return }
        // 换一批窗口就换一套调度：旧任务全部取消，再按新快照重建闸门。
        cancelAllThumbnailTasks()
        thumbnailGate = ThumbnailConcurrencyGate(maxConcurrency: Self.maxConcurrentThumbnails)
        shareableWindowSnapshot = shareableSnapshot
        thumbnailCache.removeAll()

        // 保留系统天然 Z-order（最前台活跃窗口排在最前，更贴合高频取用直觉）。
        allWindows = windows.map { window in
            Row(
                windowID: window.windowID,
                processID: window.processID,
                appName: window.applicationName ?? "未知应用",
                title: window.title ?? "",
                frame: window.frame
            )
        }

        phase = .loaded
        applyFilter()
    }

    private func handle(loadFailure error: Error) {
        if let detection = error as? DetectionError {
            switch detection {
            case .shareableContentUnavailable:
                phase = .permissionDenied
            case .displayUnavailable:
                phase = .failed(detection.localizedDescription)
            }
        } else {
            phase = .failed(error.localizedDescription)
        }
        applyFilter()
    }

    private static func ascending(_ lhs: Row, _ rhs: Row) -> Bool {
        let appOrder = lhs.appName.localizedStandardCompare(rhs.appName)
        if appOrder != .orderedSame {
            return appOrder == .orderedAscending
        }
        let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
        if titleOrder != .orderedSame {
            return titleOrder == .orderedAscending
        }
        return lhs.windowID < rhs.windowID
    }

    /// 当前所有显示器的 `CGDirectDisplayID`。
    ///
    /// AppKit 不直接暴露这个标识，只能从 `deviceDescription` 取；
    /// 取不到标识的屏幕跳过——没有它就无法调用 `windows(onDisplay:)`。
    private static func currentDisplayIDs() -> [CGDirectDisplayID] {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[key] as? NSNumber).map {
                CGDirectDisplayID($0.uint32Value)
            }
        }
    }

    /// 取一次「可共享窗口」快照，按 `CGWindowID` 建表。
    ///
    /// 这是列表与缩略图唯一一次窗口枚举：所有可见行的缩略图都从这份快照里
    /// 取 `SCWindow`，不再让每行各自向系统枚举一遍。
    ///
    /// `onScreenWindowsOnly` 取 `true`：列表本身只列屏上窗口（与
    /// `SystemElementDetector` 的枚举参数一致），而 `false` 会把最小化与离屏
    /// 窗口一并枚举，本仓库实测耗时差两个数量级（约 1895ms vs 8.5ms）。
    ///
    /// 失败时返回空表——选择流程不受影响，缩略图退化为应用图标 / 兼容捕获路径。
    ///
    /// 声明为 `nonisolated`：枚举在调用方的异步上下文里完成，只把可发送的
    /// 快照盒子交回主线程，避免让不可发送的 ScreenCaptureKit 对象跨隔离边界。
    private nonisolated static func fetchShareableWindowSnapshot() async -> [CGWindowID: SnapshotWindow] {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            var snapshot: [CGWindowID: SnapshotWindow] = [:]
            snapshot.reserveCapacity(content.windows.count)
            for window in content.windows {
                snapshot[window.windowID] = SnapshotWindow(window: window)
            }
            return snapshot
        } catch {
            return [:]
        }
    }

    // MARK: - 过滤与状态

    private func applyFilter() {
        let previousID: CGWindowID? = {
            let index = tableView.selectedRow
            guard index >= 0, index < visibleWindows.count else { return nil }
            return visibleWindows[index].windowID
        }()

        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            visibleWindows = allWindows
        } else {
            visibleWindows = allWindows.filter { $0.matches(query) }
        }

        tableView.reloadData()
        if let previousID,
           let index = visibleWindows.firstIndex(where: { $0.windowID == previousID }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if tableView.selectedRow >= 0 {
            tableView.deselectAll(nil)
        }

        updateFooter()
        updateEmptyState()
    }

    private func updateFooter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        switch phase {
        case .loading:
            countLabel.stringValue = "正在读取…"
        case .permissionDenied, .failed:
            countLabel.stringValue = "无法读取"
        case .loaded:
            if allWindows.isEmpty {
                countLabel.stringValue = "共 0 个窗口"
            } else if query.isEmpty {
                countLabel.stringValue = "共 \(allWindows.count) 个窗口"
            } else {
                countLabel.stringValue = "匹配 \(visibleWindows.count) / \(allWindows.count) 个窗口"
            }
        }

        let hasSelection = tableView.selectedRow >= 0
            && tableView.selectedRow < visibleWindows.count
        chooseButton.isEnabled = hasSelection && isLoaded
    }

    private var isLoaded: Bool {
        if case .loaded = phase { return true }
        return false
    }

    private func updateEmptyState() {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        openSettingsButton.isHidden = true
        retryButton.isHidden = true

        var showsOverlay = true
        switch phase {
        case .loading:
            spinner.isHidden = false
            spinner.startAnimation(nil)
            emptyTitleLabel.stringValue = "正在读取窗口…"
            emptyDetailLabel.stringValue = "正在枚举屏幕上的窗口"

        case .permissionDenied:
            emptyTitleLabel.stringValue = "无法读取窗口列表"
            emptyDetailLabel.stringValue = """
                窗口枚举需要「屏幕录制」权限。请在系统设置中允许 anShot，\
                然后重新打开本面板（必要时重新启动 anShot）。
                """
            openSettingsButton.isHidden = false
            retryButton.isHidden = false

        case let .failed(message):
            emptyTitleLabel.stringValue = "无法读取窗口列表"
            emptyDetailLabel.stringValue = message
            retryButton.isHidden = false

        case .loaded:
            if allWindows.isEmpty {
                emptyTitleLabel.stringValue = "没有找到可选择的窗口"
                emptyDetailLabel.stringValue = "请先打开需要选择的窗口，或切换到对应的桌面再试。"
            } else if visibleWindows.isEmpty {
                emptyTitleLabel.stringValue = "没有匹配的窗口"
                emptyDetailLabel.stringValue = "换个关键词试试，或清空搜索框。"
            } else {
                showsOverlay = false
            }
        }

        scrollView.isHidden = showsOverlay
        emptyStack.isHidden = !showsOverlay
    }

    // MARK: - 定位

    private func positionOnMouseScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: {
            NSMouseInRect(mouse, $0.frame, false)
        }) ?? NSScreen.main else {
            return
        }

        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(CGPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2).rounded()
        ))
    }

    // MARK: - 结束

    /// 取消所有缩略图任务（含排队中的），并清空调度状态。
    ///
    /// 面板一旦关闭 / 换批，后台继续抓图就是纯粹的浪费：既占系统捕获进程，
    /// 也可能在用户已经离开这个界面之后再弹权限提示。
    private func cancelAllThumbnailTasks() {
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        thumbnailGate?.cancelAll()
        thumbnailGate = nil
        shareableWindowSnapshot.removeAll()
    }

    private func finish(with row: Row) {
        guard !didFinish else { return }
        didFinish = true
        loadTask?.cancel()
        cancelAllThumbnailTasks()
        panel.orderOut(nil)
        onChoose(Choice(
            windowID: row.windowID,
            appName: row.appName,
            title: row.title,
            frame: row.frame
        ))
    }

    private func finishCancel() {
        guard !didFinish else { return }
        didFinish = true
        loadTask?.cancel()
        cancelAllThumbnailTasks()
        panel.orderOut(nil)
        onCancel()
    }

    private func chooseSelectedOrFirst() {
        guard !visibleWindows.isEmpty else { return }
        let index = tableView.selectedRow >= 0
            && tableView.selectedRow < visibleWindows.count
            ? tableView.selectedRow
            : 0
        finish(with: visibleWindows[index])
    }

    @objc private func chooseTapped() {
        chooseSelectedOrFirst()
    }

    @objc private func cancelTapped() {
        finishCancel()
    }

    @objc private func retryTapped() {
        loadWindows()
    }

    @objc private func openScreenRecordingSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func handleDoubleClick() {
        let index = tableView.clickedRow
        guard index >= 0, index < visibleWindows.count else { return }
        finish(with: visibleWindows[index])
    }
}

// MARK: - NSWindowDelegate

extension WindowPickerController {
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPanel, closed === panel else { return }
        // 即便 didFinish 已经置位（例如刚选完窗口），关窗也要兜底取消缩略图任务：
        // 杜绝面板消失后后台继续抓图。
        cancelAllThumbnailTasks()
        // 关闭按钮走的是这条路径；和「取消」共用同一个收尾，避免重复回调。
        finishCancel()
    }
}

// MARK: - 缩略图并发闸门

/// 缩略图捕获的轻量并发闸门。
///
/// 解决的问题：窗口选择器一次列出几十个窗口时，如果每个可见行都立刻发起
/// 一次跨进程截屏，会瞬间打满系统捕获进程，列表滚动反而变卡。这里用
/// 「最多 N 个并发槽位 + FIFO 排队」把并发压到固定上限。
///
/// 取消语义：`cancelAll()` 之后不再调度任何排队任务，所有排队者立即以
/// `false` 返回并退出；正在执行的任务由调用方通过 `Task.cancel()` 收尾。
@MainActor
final class ThumbnailConcurrencyGate {

    /// 同时可用的槽位数。
    let maxConcurrency: Int

    private var activeSlotCount = 0
    private var pendingContinuations: [CheckedContinuation<Bool, Never>] = []
    private var isCancelled = false

    init(maxConcurrency: Int = 3) {
        self.maxConcurrency = max(1, maxConcurrency)
    }

    /// 当前占用的槽位数（测试与诊断用）。
    var debugActiveSlotCount: Int { activeSlotCount }

    /// 当前排队等待槽位的任务数（测试与诊断用）。
    var debugWaitingCount: Int { pendingContinuations.count }

    /// 申请一个并发槽位。
    ///
    /// - Returns: `true` 表示拿到槽位、可以开始捕获；`false` 表示闸门已取消，
    ///   调用方必须直接放弃，不能再抓图。
    func acquireSlot() async -> Bool {
        guard !isCancelled else { return false }
        if activeSlotCount < maxConcurrency {
            activeSlotCount += 1
            return true
        }
        // 槽位满：挂起当前任务，按 FIFO 排队，等 `releaseSlot` 移交槽位。
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pendingContinuations.append(continuation)
        }
    }

    /// 归还槽位并唤醒下一个排队任务。
    func releaseSlot() {
        guard !isCancelled else { return }
        activeSlotCount = max(0, activeSlotCount - 1)
        startNextWaiterIfNeeded()
    }

    /// 取消闸门：清空排队队列、放行所有排队者（以 `false` 返回），此后不再调度新任务。
    func cancelAll() {
        guard !isCancelled else { return }
        isCancelled = true
        activeSlotCount = 0
        let pending = pendingContinuations
        pendingContinuations.removeAll()
        // 先整体摘出再逐个放行：保证每个 continuation 只会被 resume 一次。
        for continuation in pending {
            continuation.resume(returning: false)
        }
    }

    private func startNextWaiterIfNeeded() {
        while !isCancelled, activeSlotCount < maxConcurrency, !pendingContinuations.isEmpty {
            activeSlotCount += 1
            pendingContinuations.removeFirst().resume(returning: true)
        }
    }
}

// MARK: - 列表数据

extension WindowPickerController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        visibleWindows.count
    }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard let tableColumn, row >= 0, row < visibleWindows.count else {
            return nil
        }

        let window = visibleWindows[row]
        switch tableColumn.identifier.rawValue {
        case "thumb":
            let cell = reusableThumbnailCell(identifier: tableColumn.identifier)
            if let cached = thumbnailCache[window.windowID] {
                cell.imageView?.image = cached
            } else {
                cell.imageView?.image = icon(for: window.processID)
                requestThumbnailIfNeeded(for: window)
            }
            return cell

        case "app":
            let cell = reusableAppCell(identifier: tableColumn.identifier)
            cell.imageView?.image = icon(for: window.processID)
            cell.textField?.stringValue = window.appName
            cell.textField?.textColor = .labelColor
            return cell

        default:
            let cell = reusableCell(identifier: tableColumn.identifier)
            let dims = "\(Int(window.frame.width.rounded()))×\(Int(window.frame.height.rounded()))"
            let titleText = window.title.isEmpty ? "（无标题）" : window.title
            cell.textField?.stringValue = "\(titleText)  ·  \(dims)"
            cell.textField?.textColor = .secondaryLabelColor
            return cell
        }
    }

    private func icon(for pid: pid_t) -> NSImage {
        if let cached = appIconCache[pid] { return cached }
        let icon = NSRunningApplication(processIdentifier: pid)?.icon
            ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
            ?? NSImage()
        appIconCache[pid] = icon
        return icon
    }

    /// 异步采集窗口轻量缩略图。
    ///
    /// 任务先去并发闸门排队（最多 3 个同时抓），抓到后直接按缩略尺寸出图，
    /// 不再保留全尺寸大图；面板关闭 / 换一批窗口时由 `cancelAllThumbnailTasks`
    /// 统一取消，排队中的任务也不会再被执行。
    private func requestThumbnailIfNeeded(for window: Row) {
        let wid = window.windowID
        guard thumbnailCache[wid] == nil, thumbnailTasks[wid] == nil,
              let gate = thumbnailGate else { return }

        // 14+ 直接用本次枚举留下的 `SCWindow` 快照；快照里没有（窗口刚出现
        // 或已经消失）时走兼容捕获路径，按 windowID 抓首帧再降采样。
        let snapshotWindow = shareableWindowSnapshot[wid]

        thumbnailTasks[wid] = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await gate.acquireSlot()
            guard granted else { return }
            defer {
                gate.releaseSlot()
                // 只清理自己这条记录：换批之后新任务可能已经占用了同一个 key。
                if self.thumbnailGate === gate {
                    self.thumbnailTasks.removeValue(forKey: wid)
                }
            }
            guard !Task.isCancelled else { return }

            let thumbnail: CGImage?
            if let snapshotWindow {
                thumbnail = await Self.captureSnapshotThumbnail(for: snapshotWindow)
            } else {
                thumbnail = await Self.captureFallbackThumbnail(windowID: wid)
            }

            // 面板已关闭或已换批：迟到的结果直接丢弃，不再写缓存与刷新界面。
            guard !Task.isCancelled, self.thumbnailGate === gate else { return }
            guard let thumbnail else { return }

            self.thumbnailCache[wid] = NSImage(cgImage: thumbnail, size: NSSize(width: 56, height: 34))
            if let index = self.visibleWindows.firstIndex(where: { $0.windowID == wid }) {
                self.tableView.reloadData(
                    forRowIndexes: IndexSet(integer: index),
                    columnIndexes: IndexSet(integer: 0)
                )
            }
        }
    }

    /// 从枚举快照里的 `SCWindow` 抓一张缩略尺寸的图。
    ///
    /// 声明为 `nonisolated`：过滤器与截图配置构造全程在后台协作线程执行，不占用主线程。
    /// macOS 14+ 走 `SCScreenshotManager`：直接在配置里把目标尺寸定成缩略图
    /// 大小，系统侧就按目标出图，既不用先抓全尺寸大图，也不产生逐行枚举。
    private nonisolated static func captureSnapshotThumbnail(for snapshotWindow: SnapshotWindow) async -> CGImage? {
        let window = snapshotWindow.window
        if #available(macOS 14.0, *) {
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let pointSize = filter.contentRect.size
            let pixelScale = max(1, filter.pointPixelScale)
            let pixelWidth = pointSize.width * CGFloat(pixelScale)
            let pixelHeight = pointSize.height * CGFloat(pixelScale)
            guard pixelWidth > 0, pixelHeight > 0 else { return nil }

            let scale = min(
                CGFloat(thumbnailPixelWidth) / pixelWidth,
                CGFloat(thumbnailPixelHeight) / pixelHeight,
                1
            )
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            configuration.scalesToFit = true
            configuration.width = max(1, Int((pixelWidth * scale).rounded()))
            configuration.height = max(1, Int((pixelHeight * scale).rounded()))
            return try? await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        }

        // macOS 13 没有 `SCScreenshotManager`：回退到既有捕获器按窗口抓首帧。
        return await captureFallbackThumbnail(windowID: window.windowID)
    }

    /// 兼容路径：用现有捕获器按 windowID 抓首帧，再在后台降采样到缩略尺寸。
    private nonisolated static func captureFallbackThumbnail(windowID: CGWindowID) async -> CGImage? {
        let capturer = CapturerFactory.makeDefault()
        guard let frame = try? await capturer.captureFrame(scope: .window(windowID)) else {
            return nil
        }
        let image = frame.image
        return await Task.detached(priority: .utility) {
            Self.downsampleThumbnail(
                image,
                maxPixelWidth: thumbnailPixelWidth,
                maxPixelHeight: thumbnailPixelHeight
            )
        }.value
    }

    private nonisolated static func downsampleThumbnail(
        _ image: CGImage,
        maxPixelWidth: Int,
        maxPixelHeight: Int
    ) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let scale = min(
            Double(maxPixelWidth) / Double(image.width),
            Double(maxPixelHeight) / Double(image.height),
            1.0
        )
        let targetW = max(1, Int((Double(image.width) * scale).rounded()))
        let targetH = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    private func reusableThumbnailCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return reused
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 4
        iv.layer?.masksToBounds = true
        iv.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(iv)
        cell.imageView = iv
        NSLayoutConstraint.activate([
            iv.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 56),
            iv.heightAnchor.constraint(equalToConstant: 34),
        ])
        return cell
    }

    private func reusableAppCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return reused
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        let field = NSTextField(labelWithString: "")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .systemFont(ofSize: 12, weight: .medium)
        field.lineBreakMode = .byTruncatingTail
        cell.addSubview(iv)
        cell.addSubview(field)
        cell.imageView = iv
        cell.textField = field
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 18),
            iv.heightAnchor.constraint(equalToConstant: 18),
            field.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateFooter()
    }

    /// 复用或新建一个只有单行文字的单元格。
    ///
    /// 两个列各有自己的 identifier，因此字体/颜色不会在复用中串到另一列。
    private func reusableCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self)
            as? NSTableCellView {
            return reused
        }

        let cell = NSTableCellView()
        cell.identifier = identifier
        let field = NSTextField(labelWithString: "")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

// MARK: - 搜索

extension WindowPickerController: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField, field === searchField else {
            return
        }
        applyFilter()
    }

    /// 在搜索框里按 ↓ 把焦点交给列表，按回车直接确认当前/第一条结果。
    ///
    /// 不实现这两个键的话，用户搜完必须伸手去拿鼠标：搜索框会吃掉方向键，
    /// 而默认按钮在搜索框有焦点时也不会响应回车。
    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === searchField else { return false }

        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard !visibleWindows.isEmpty else { return true }
            panel.makeFirstResponder(tableView)
            let target = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
            tableView.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
            tableView.scrollRowToVisible(target)
            return true
        }

        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // 空搜索框、无选中时回车不做任何事：面板刚打开时按回车的意图
            // 通常是「确认搜索」，而不是「抓第一个窗口」。
            let hasSelection = tableView.selectedRow >= 0
                && tableView.selectedRow < visibleWindows.count
            let query = searchField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if hasSelection || !query.isEmpty {
                chooseSelectedOrFirst()
            }
            return true
        }

        return false
    }
}
