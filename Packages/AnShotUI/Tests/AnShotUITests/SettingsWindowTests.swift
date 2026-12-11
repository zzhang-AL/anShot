import AnShotCore
import AppKit
import Testing

@testable import AnShotUI

@Suite("设置窗口 · 页面初始化")
@MainActor
struct SettingsWindowTests {
    @Test("首次构建所有页面及关闭后重建均能完成")
    func constructsAllPagesAndReopens() throws {
        _ = NSApplication.shared
        let suiteName = "com.anshot.test.settings-window.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(store: store)
        let host = SettingsShortcutHost()

        for _ in 0..<2 {
            // 构造会加载全部设置页；遗漏任何初始化都会在这里重现打开即崩溃。
            let controller = SettingsWindowController(settings: settings, shortcutHost: host)
            let window = try #require(controller.window)
            #expect(controller.currentPageForDiagnostics == .general)
            for page in SettingsPage.allCases {
                controller.showPageForDiagnostics(page)
                #expect(controller.currentPageForDiagnostics == page)
            }
            controller.reloadFromSettings()
            controller.showPageForDiagnostics(.shelf)
            #expect(controller.currentPageForDiagnostics == .shelf)
            controller.applySearchForTesting("保留时长")
            #expect(controller.visibleSidebarPagesForTesting.contains(.shelf))
            controller.applySearchForTesting("直接输入")
            #expect(controller.visibleSidebarPagesForTesting.contains(.shelf))
            controller.applySearchForTesting("")
            controller.showPageForDiagnostics(.translation)
            #expect(window.contentView != nil)
            #expect(window.title == "anShot 设置")
            window.close()
        }
    }

    @Test("诊断启动参数判定统一入口与主菜单编辑通道校验")
    func diagnosticLaunchAndMainMenu() {
        _ = NSApplication.shared
        #expect(AppDelegate.isDiagnosticLaunch(arguments: ["anShot", "-checkUpdates"]))
        #expect(AppDelegate.isDiagnosticLaunch(arguments: ["anShot", "-showSettings"]))
        #expect(!AppDelegate.isDiagnosticLaunch(arguments: ["anShot"]))

        let menu = SettingsMainMenu.make()
        let editMenu = menu.item(withTitle: "编辑")?.submenu
        #expect(editMenu != nil)
        #expect(editMenu?.items.contains { $0.keyEquivalent == "c" } == true)
        #expect(editMenu?.items.contains { $0.keyEquivalent == "v" } == true)
        #expect(editMenu?.items.contains { $0.keyEquivalent == "a" } == true)

        let windowMenu = menu.item(withTitle: "窗口")?.submenu
        #expect(windowMenu != nil, "主菜单必须包含窗口菜单以提供全局 ⌘W 关闭通道")
        #expect(windowMenu?.items.contains { $0.keyEquivalent == "w" } == true)

        for page in SettingsPage.allCases {
            #expect(!page.subtitle.contains("改动立即生效"), "设置页副标题不应机械复读")
        }
    }

    @Test("前台窗口激活策略协调器多窗口计数不提前退回 accessory")
    func foregroundPolicyCoordinatorReferenceCounting() {
        _ = NSApplication.shared
        ForegroundPolicyCoordinator.resetForTesting()
        defer { ForegroundPolicyCoordinator.resetForTesting() }

        ForegroundPolicyCoordinator.acquire("settings")
        #expect(ForegroundPolicyCoordinator.activeCount == 1)
        #expect(NSApp.activationPolicy() == .regular)

        ForegroundPolicyCoordinator.acquire("welcome")
        #expect(ForegroundPolicyCoordinator.activeCount == 2)

        ForegroundPolicyCoordinator.release("settings")
        #expect(ForegroundPolicyCoordinator.activeCount == 1)
        #expect(NSApp.activationPolicy() == .regular)

        ForegroundPolicyCoordinator.release("welcome")
        #expect(ForegroundPolicyCoordinator.activeCount == 0)
        #expect(NSApp.activationPolicy() == .accessory)
    }

    @Test("自定义控件焦点环与内部热键互撞检测")
    func focusRingAndShortcutInternalConflict() throws {
        _ = NSApplication.shared
        let push = SettingsPushButton(title: "测试", target: nil, action: nil)
        push.frame = NSRect(x: 0, y: 0, width: 80, height: 32)
        #expect(push.focusRingMaskBounds == push.bounds)

        let sidebarItem = SettingsSidebarItem(page: .general, target: nil, action: nil)
        sidebarItem.frame = NSRect(x: 0, y: 0, width: 160, height: 32)
        #expect(sidebarItem.focusRingMaskBounds == sidebarItem.bounds)

        let suiteName = "com.anshot.test.conflict.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }
        let isolatedSettings = AppSettings(store: store)
        let delegate = AppDelegate(settings: isolatedSettings)

        // 新装 v3 下 .ocr 默认绑定 ⌃⇧O，作为 .capture 候选时必须检出内部互撞
        let conflict = delegate.internalConflictMessage(
            for: AppSettings.defaultOCRShortcut,
            excluding: .capture
        )
        #expect(conflict?.contains("识别文字") == true)
        // 未绑定的默认项（如 v3 下的 .pinToggle）不得误报冲突
        #expect(delegate.internalConflictMessage(
            for: AppSettings.v2PinToggleShortcut,
            excluding: .capture
        ) == nil)
        #expect(delegate.internalConflictMessage(
            for: AppSettings.defaultCaptureShortcut,
            excluding: .capture
        ) == nil)
    }

    @Test("设置窗口黄金比例、一体化顶栏与短页双列胶囊高度不拉伸")
    func settingsWindowGoldenProportionAndCapsuleStability() throws {
        _ = NSApplication.shared
        let suiteName = "com.anshot.test.settings-proportion.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        #expect(SettingsTheme.sidebarWidth == 184)
        #expect(SettingsTheme.windowWidth == 860)
        #expect(SettingsTheme.windowHeight == 680)
        #expect(SettingsTheme.windowMinSize == NSSize(width: 740, height: 560))

        let controller = SettingsWindowController(
            settings: AppSettings(store: store),
            shortcutHost: SettingsShortcutHost()
        )
        let window = try #require(controller.window)
        defer { window.close() }

        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.isMovableByWindowBackground)

        window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: SettingsTheme.windowHeight))
        controller.showPageForDiagnostics(.capture)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        func findTwoColumnGrids(in view: NSView) -> [SettingsTwoColumnGrid] {
            var result: [SettingsTwoColumnGrid] = []
            if let grid = view as? SettingsTwoColumnGrid {
                result.append(grid)
            }
            for child in view.subviews {
                result.append(contentsOf: findTwoColumnGrids(in: child))
            }
            return result
        }

        let grids = findTwoColumnGrids(in: contentView)
        #expect(!grids.isEmpty, "截图与标注页应存在双列胶囊网格")
        for grid in grids {
            for cell in grid.subviews {
                #expect(cell.frame.height >= 43 && cell.frame.height <= 56, "短页中的双列胶囊绝不得被垂直拉伸成大方块，实际高=\(cell.frame.height)")
            }
        }
    }

    @Test("状态栏快捷面板「更多」菜单精简瘦身：无冗长括弧且中低频工具与排障整齐收纳")
    func statusBarMenuSimplifiedStructure() throws {
        _ = NSApplication.shared
        let suiteName = "com.anshot.test.status-menu.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let delegate = AppDelegate(settings: AppSettings(store: store))
        let menu = delegate.makePopoverMoreMenuForTesting()
        let topTitles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)

        #expect(!topTitles.isEmpty)
        #expect(!topTitles.contains { $0.contains("晾衣架") || $0.contains("拼图 / PDF") }, "菜单不得包含冗长括弧文案")
        #expect(topTitles.contains("从窗口列表截图…"))
        #expect(topTitles.contains("打开图片编辑…"))
        #expect(topTitles.contains("检查更新…"))
        #expect(topTitles.contains("重启 anShot"))

        let diagItem = try #require(menu.items.first { $0.title == "诊断与日志" })
        let diagSub = try #require(diagItem.submenu)
        let diagTitles = diagSub.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(diagTitles.contains { $0.contains("长截图日志") })
        #expect(diagTitles.contains { $0.contains("崩溃日志") })
    }

    @Test("状态栏液态玻璃快捷面板：紧贴状态栏下沿 5pt 定位、防溢屏、第一屏全功能直达且关闭零残留")
    func statusBarPopoverAnchoredDirectlyBelowMenuBarAndShowsAllNewFeatures() {
        _ = NSApplication.shared

        // 1. 真实 MacBook Pro 刘海屏几何：1470×956，状态栏底沿 visibleFrame.maxY = 923
        let screen = NSRect(x: 0, y: 0, width: 1470, height: 956)
        let visible = NSRect(x: 0, y: 0, width: 1470, height: 923)
        let panelSize = NSSize(width: StatusBarMenuPopoverController.panelWidth, height: 344)

        let normalFrame = StatusBarMenuPopoverController.computePanelFrame(
            anchorRectOnScreen: NSRect(x: 929, y: 927.5, width: 35, height: 24),
            fallbackAnchorX: 946,
            screenFrame: screen,
            visibleFrame: visible,
            panelSize: panelSize
        )
        #expect(
            abs(normalFrame.maxY - (visible.maxY - StatusBarMenuPopoverController.gapBelowMenuBar)) < 0.01,
            "面板顶缘必须严格紧贴状态栏底沿下方 5pt，实际 maxY=\(normalFrame.maxY)"
        )
        #expect(abs(normalFrame.midX - 946.5) <= 1, "面板应水平居中对齐状态栏图标")

        // 2. 靠屏幕最右边缘时自动夹紧，不得裁出屏幕外
        let rightEdgeFrame = StatusBarMenuPopoverController.computePanelFrame(
            anchorRectOnScreen: NSRect(x: 1430, y: 927.5, width: 30, height: 24),
            fallbackAnchorX: 1445,
            screenFrame: screen,
            visibleFrame: visible,
            panelSize: panelSize
        )
        #expect(rightEdgeFrame.maxX <= screen.maxX - StatusBarMenuPopoverController.screenEdgeMargin + 0.01)

        // 3. 验证第一屏直接包含全部核心捕获与新增工作台功能，不再藏进二级更多
        let controller = StatusBarMenuPopoverController()
        let snapshot = StatusBarMenuSnapshot(
            permission: .granted,
            isRecording: false,
            isRecordingPaused: false,
            recordingElapsedText: "00:00",
            exportProgressPercent: nil,
            clickThroughPinCount: 0,
            pinCount: 0,
            pinLimit: 12,
            historyCount: 6,
            isTopDockShelfEnabled: true,
            isSelectionTranslateFloatingEnabled: false,
            captureShortcut: "⌃1",
            windowCaptureShortcut: "⌥A",
            longScreenshotShortcut: "⌥W",
            ocrShortcut: "⌥O",
            ocrTranslateShortcut: "⌥S",
            selectionTranslateShortcut: "⌥D",
            recordingShortcut: "⌥R"
        )
        let actions = StatusBarMenuActions(
            onRequestPermission: {}, onOpenScreenRecordingSettings: {},
            onDisableClickThrough: {}, onStopRecording: {},
            onToggleRecordingPause: {}, onCancelRecording: {},
            onCapture: {}, onWindowCapture: {}, onLongScreenshot: {},
            onRecording: {}, onFullScreenRecording: {}, onOCR: {},
            onOCRTranslate: {}, onSelectionTranslate: {},
            onToggleSelectionTranslateFloating: {}, onToggleTopDockShelf: {},
            onOpenImageStudio: {}, onStartDemoWhiteboard: {}, onOpenHistory: {},
            makePinSubmenu: { NSMenu() }, makeMoreMenu: { NSMenu() },
            onOpenSettings: {}, onQuit: {}
        )

        let auditView = controller.makeAuditViewForTesting(snapshot: snapshot, actions: actions)
        func collectLabels(in view: NSView) -> [String] {
            var texts: [String] = []
            if let tf = view as? NSTextField { texts.append(tf.stringValue) }
            for child in view.subviews { texts.append(contentsOf: collectLabels(in: child)) }
            return texts
        }
        let labels = Set(collectLabels(in: auditView))
        for expected in ["区域截图", "窗体截图", "滚动长截图", "录制屏幕", "识别文字", "识图翻译", "灵动暂存坞", "图片工作室", "演示白板", "历史记录"] {
            #expect(labels.contains(expected), "状态栏第一屏快捷面板应直达「\(expected)」")
        }

        // 4. 展开与关闭生命周期：关闭后严格零窗口、零全局监听残留
        controller.present(relativeTo: nil, snapshot: snapshot, actions: actions)
        #expect(controller.isShown)
        #expect(controller.hasActiveMonitorsForTesting)
        controller.dismiss(animated: false)
        #expect(!controller.isShown)
        #expect(!controller.hasActiveMonitorsForTesting)
        #expect(controller.panelFrameForTesting == nil)
    }

    @Test("设置窗悬浮反馈气泡：展示超长测试译文绝不撑宽窗口，切页与关窗即时收起")
    func settingsFeedbackBubbleNeverStretchesWindowAndCleansUp() throws {
        _ = NSApplication.shared
        let suiteName = "com.anshot.test.settings-bubble.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let controller = SettingsWindowController(
            settings: AppSettings(store: store),
            shortcutHost: SettingsShortcutHost()
        )
        let window = try #require(controller.window)
        defer { window.close() }

        window.setContentSize(NSSize(width: SettingsTheme.windowWidth, height: SettingsTheme.windowHeight))
        controller.showPageForDiagnostics(.translation)
        let contentView = try #require(window.contentView)
        contentView.layoutSubtreeIfNeeded()
        let initialWidth = window.frame.width

        // 模拟原先会横向撑爆窗口的 130+ 字符测试译文与 URL
        let longPayload = "连接正常：This is a Chinese explanation text used to test the translation service. / Please visit https://api.example.com/v1/chat to view the interface document"
        controller.showFeedbackBubbleForTesting(longPayload, style: .success)
        contentView.layoutSubtreeIfNeeded()

        #expect(controller.isFeedbackBubblePresentedForTesting)
        #expect(controller.feedbackBubbleMessageForTesting == longPayload)
        #expect(
            abs(window.frame.width - initialWidth) <= 1,
            "弹出长文案反馈气泡绝不得撑大设置窗口（初始=\(initialWidth)，实际=\(window.frame.width)）"
        )

        // 切页后气泡必须立即收起，不跨页残留
        controller.showPageForDiagnostics(.recognition)
        #expect(!controller.isFeedbackBubblePresentedForTesting)

        // 再次展示后关闭窗口，气泡同步收起释放
        controller.showFeedbackBubbleForTesting("连接失败：网络超时", style: .error)
        #expect(controller.isFeedbackBubblePresentedForTesting)
        window.close()
        #expect(!controller.isFeedbackBubblePresentedForTesting)

        // 精简清洗器：压平换行并截断超长底层报错
        let noisy = "第一行错误说明\n\n   第二行非常长的底层网络堆栈详情用于验证精简截断逻辑是否严格控制在紧凑范围内"
        let concise = SettingsFeedbackBubbleView.conciseDetail(noisy, maxCharacters: 28)
        #expect(!concise.contains("\n"))
        #expect(concise.count == 28)
        #expect(concise.hasSuffix("…"))
    }

    @Test("统一通知设置页：搜索直达、持久化、场景静默策略、四方位坐标与三档停留时长")
    func unifiedNotificationsPageAndToastPolicy() throws {
        _ = NSApplication.shared
        let savedConfig = ToastPresenter.configuration
        defer {
            ToastPresenter.dismissImmediately()
            ToastPresenter.configuration = savedConfig
        }

        let suiteName = "com.anshot.test.notifications-page.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(store: store)
        let controller = SettingsWindowController(settings: settings, shortcutHost: SettingsShortcutHost())
        let window = try #require(controller.window)
        defer { window.close() }

        // 1. 搜索「气泡」「通知」「录屏范围框」直达「通知」页
        for keyword in ["气泡", "通知", "toast", "录屏范围框"] {
            controller.applySearchForTesting(keyword)
            #expect(
                controller.visibleSidebarPagesForTesting.contains(.notifications),
                "搜索「\(keyword)」应命中统一通知设置页"
            )
        }
        controller.applySearchForTesting("")
        controller.showPageForDiagnostics(.notifications)
        #expect(controller.currentPageForTesting == .notifications)

        // 2. 持久化写入与重读一致性
        settings.setShowCompletionToast(false)
        settings.setToastPosition(.topRight)
        settings.setToastDurationPreset(.extended)
        settings.setToastPauseOnHover(false)
        settings.setToastAlwaysShowWarningsAndErrors(false)
        settings.setToastAlwaysShowActionable(true)
        settings.setToastCategory(.recordingAndStudio, enabled: false)
        settings.setToastCategory(.shelfAndSync, enabled: false)

        let reloaded = AppSettings(store: store)
        #expect(reloaded.showCompletionToast == false)
        #expect(reloaded.toastPosition == .topRight)
        #expect(reloaded.toastDurationPreset == .extended)
        #expect(reloaded.toastPauseOnHover == false)
        #expect(reloaded.toastAlwaysShowWarningsAndErrors == false)
        #expect(reloaded.toastAlwaysShowActionable == true)
        #expect(reloaded.toastRecordingAndStudioEnabled == false)
        #expect(reloaded.toastShelfAndSyncEnabled == false)
        #expect(reloaded.toastCaptureAndEditEnabled == true)
        #expect(ToastPresenter.configuration == reloaded.notificationConfiguration)

        // 3. 策略判定：关闭总开关时拦普通提示与告警（告警例外已关），但放行错误、带按钮与强制预览
        let quietCfg = reloaded.notificationConfiguration
        #expect(!ToastPresenter.shouldPresent(tone: .success, category: .captureAndEdit, hasAction: false, force: false, configuration: quietCfg))
        #expect(!ToastPresenter.shouldPresent(tone: .warning, category: .captureAndEdit, hasAction: false, force: false, configuration: quietCfg))
        #expect(ToastPresenter.shouldPresent(tone: .error, category: .captureAndEdit, hasAction: false, force: false, configuration: quietCfg))
        #expect(ToastPresenter.shouldPresent(tone: .info, category: .updatesAndSystem, hasAction: true, force: false, configuration: quietCfg))
        #expect(ToastPresenter.shouldPresent(tone: .success, category: .general, hasAction: false, force: true, configuration: quietCfg))

        // 开启总开关后，仅关闭单个分类时精准拦截该分类，不影响其他分类
        settings.setShowCompletionToast(true)
        let partialCfg = settings.notificationConfiguration
        #expect(ToastPresenter.shouldPresent(tone: .success, category: .captureAndEdit, hasAction: false, force: false, configuration: partialCfg))
        #expect(!ToastPresenter.shouldPresent(tone: .success, category: .recordingAndStudio, hasAction: false, force: false, configuration: partialCfg))
        #expect(!ToastPresenter.shouldPresent(tone: .info, category: .shelfAndSync, hasAction: false, force: false, configuration: partialCfg))

        // 4. 预览气泡即使总开关关闭也能强制弹窗并遵循当前位置，随后可干净销毁
        settings.setShowCompletionToast(false)
        controller.triggerNotificationPreviewForTesting()
        #expect(ToastPresenter.isVisibleForTesting)
        ToastPresenter.dismissImmediately()
        #expect(!ToastPresenter.isVisibleForTesting)

        // 5. 四方位坐标几何与防越界 + 三档停留时长
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 240, height: 38)
        let bottomCenter = ToastPresenter.resolvedOrigin(capsuleSize: size, screenFrame: screen, position: .bottomCenter)
        let topCenter = ToastPresenter.resolvedOrigin(capsuleSize: size, screenFrame: screen, position: .topCenter)
        let topRight = ToastPresenter.resolvedOrigin(capsuleSize: size, screenFrame: screen, position: .topRight)
        let bottomRight = ToastPresenter.resolvedOrigin(capsuleSize: size, screenFrame: screen, position: .bottomRight)
        #expect(topCenter.y > bottomCenter.y)
        #expect(topRight.x > topCenter.x && topRight.y == topCenter.y)
        #expect(bottomRight.x == topRight.x && bottomRight.y < topRight.y)
        for origin in [bottomCenter, topCenter, topRight, bottomRight] {
            let rect = CGRect(origin: origin, size: size)
            #expect(screen.contains(rect))
        }
        #expect(ToastPresenter.resolvedDuration(message: "已复制", hasAction: false, explicitDuration: nil, preset: .brief) == 1.5)
        #expect(ToastPresenter.resolvedDuration(message: "已复制", hasAction: false, explicitDuration: nil, preset: .standard) == 2.0)
        #expect(ToastPresenter.resolvedDuration(message: "已复制", hasAction: false, explicitDuration: nil, preset: .extended) == 3.0)

        // 6. 恢复默认一键复位全部通知配置
        settings.resetNotificationSettingsToDefaults()
        #expect(settings.showCompletionToast == true)
        #expect(settings.toastPosition == .bottomCenter)
        #expect(settings.toastDurationPreset == .standard)
        #expect(settings.toastPauseOnHover == true)
        #expect(settings.toastRecordingAndStudioEnabled == true)
        #expect(settings.toastShelfAndSyncEnabled == true)
    }
}

/// 只提供界面依赖，测试不注册或改动系统全局快捷键。
@MainActor
private final class SettingsShortcutHost: ShortcutHosting {
    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendCaptureShortcut() -> Bool { true }
    func resumeCaptureShortcut() -> String? { nil }
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendPinToggleShortcut() -> Bool { true }
    func resumePinToggleShortcut() -> String? { nil }
}
