//
//  SettingsViewController+CaptureAndShelf.swift
//  AnShotUI
//
//  设置窗口分页：固定截图、截图与标注、长截图与暂存坞设置。
//

import AppKit
import ApplicationServices
import AnShotCapture
import AnShotCore
import UniformTypeIdentifiers

@MainActor
extension SettingsViewController {

    // MARK: 固定截图卡片

    /// 「显示与行为」卡片：保留上限 + 高对比边框 + 收起/展开快捷键 + 操作速查。
    func makePinCard() -> SettingsCardView {
        // 三个区块各自组装，本方法只负责拼装与统一约束。
        let borderRow = SettingsToggleRow(title: "新建固定截图默认显示高对比边框")
        borderRow.isOn = settings.pinShowBorder
        borderRow.toggle.target = self
        borderRow.toggle.action = #selector(pinShowBorderChanged(_:))
        pinShowBorderRow = borderRow

        let limitViews = makePinLimitViews()
        let toggleViews = makePinToggleViews()

        let limitBlock = NSStackView(views: limitViews)
        limitBlock.orientation = .vertical
        limitBlock.alignment = .leading
        limitBlock.spacing = 6
        for v in limitViews {
            v.widthAnchor.constraint(equalTo: limitBlock.widthAnchor).isActive = true
        }

        let toggleBlock = NSStackView(views: toggleViews)
        toggleBlock.orientation = .vertical
        toggleBlock.alignment = .leading
        toggleBlock.spacing = 6
        for v in toggleViews {
            v.widthAnchor.constraint(equalTo: toggleBlock.widthAnchor).isActive = true
        }

        let quickTip = NSTextField(wrappingLabelWithString: "交互速查：滚轮缩放尺寸 · 双击关闭 · 按 B 切换边框 · 右键菜单支持鼠标穿透")
        quickTip.font = .systemFont(ofSize: 11.5)
        quickTip.textColor = .tertiaryLabelColor

        refreshShortcutRowButtonStates()
        return SettingsCardView(
            symbolName: "pin.fill",
            title: "显示与行为",
            accentColor: SettingsPage.pin.badgeColor,
            rows: [limitBlock, borderRow, toggleBlock, quickTip]
        )
    }

    /// 「同时保留」上限区块：步进器 + 说明文字。
    ///
    /// 用步进器而不是文本框：这是一个有明确上下界的整数（1…100），
    /// 步进器天然表达「可以加减、不会输错」；文本框要额外处理
    /// 非法输入、失焦提交与「输了个 0 怎么办」，收益为负。
    ///
    /// - Returns: 按加入顺序排列的视图（上限行、说明）。
    func makePinLimitViews() -> [NSView] {
        // 用步进器而不是文本框：这是一个有明确上下界的整数（1…100），
        // 步进器天然表达「可以加减、不会输错」；文本框要额外处理
        // 非法输入、失焦提交与「输了个 0 怎么办」，收益为负。
        let valueLabel = NSTextField(labelWithString: Self.pinLimitText(settings.pinMaximumCount))
        valueLabel.font = .systemFont(ofSize: 13, weight: .medium)
        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        // 给最小宽度：数字从 3 位变到 2 位时标签宽度变化会把步进器推来推去。
        valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true

        let stepper = NSStepper()
        stepper.minValue = Double(AppSettings.pinLimitRange.lowerBound)
        stepper.maxValue = Double(AppSettings.pinLimitRange.upperBound)
        stepper.increment = 1
        stepper.integerValue = settings.pinMaximumCount
        // 不环绕：从 100 再加一下跳回 1 会让人以为控件坏了。
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(pinLimitChanged(_:))
        stepper.translatesAutoresizingMaskIntoConstraints = false

        pinLimitStepper = stepper
        pinLimitValueLabel = valueLabel

        let stepperGroup = NSStackView(views: [valueLabel, stepper])
        stepperGroup.orientation = .horizontal
        stepperGroup.alignment = .centerY
        stepperGroup.spacing = 8

        let limitRow = SettingsControlRow(
            label: "同时保留上限",
            control: stepperGroup
        )

        return [limitRow]
    }

    /// 「收起 / 展开全部固定截图」热键区块。
    ///
    /// - Returns: 按加入顺序排列的视图（快捷键行、错误提示）。
    func makePinToggleViews() -> [NSView] {
        let recorder = ShortcutRecorderView(shortcut: settings.optionalShortcut(for: .pinToggle))
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorder.willBeginRecording = { [weak self] in
            guard let self else { return false }
            // 录制前让出：不让出的话，用户按当前组合会被 Carbon 系统级截获
            // 并真的收起一次固定截图，录制控件一个事件都收不到。
            return self.shortcutHost?.suspendPinToggleShortcut() ?? false
        }
        recorder.didEndRecording = { [weak self] in
            guard let self else { return }
            // 恢复失败必须让用户看到：那意味着他的这个热键已经不存在了。
            if let reason = self.shortcutHost?.resumePinToggleShortcut() {
                self.setPinMessage("原快捷键恢复失败：\(reason)")
            }
            self.refreshShortcutRowButtonStates()
        }
        recorder.commitHandler = { [weak self] candidate in
            guard let self else { return "设置窗口已关闭，请重新打开。" }
            let error = self.shortcutHost?.applyPinToggleShortcut(candidate)
            if error == nil {
                self.shortcutsPagePinToggleRecorder?.shortcut = candidate
                self.setIntentMessage(nil)
            }
            self.refreshShortcutRowButtonStates()
            return error
        }
        recorder.clearHandler = { [weak self] in
            self?.shortcutHost?.clearGlobalShortcut(for: .pinToggle)
            self?.shortcutsPagePinToggleRecorder?.shortcut = nil
            self?.setPinMessage(nil)
            self?.setIntentMessage(nil)
            self?.refreshShortcutRowButtonStates()
        }
        recorder.onMessage = { [weak self] message in
            self?.setPinMessage(message)
        }
        pinToggleRecorder = recorder

        let nameLabel = NSTextField(labelWithString: "收起 / 展开全部固定截图")
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5
        titleRow.addArrangedSubview(nameLabel)

        let text = NSStackView(views: [titleRow])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        // 吸多余宽度（把键帽与按钮顶到右侧）；同时**提高压缩抵抗**：
        // 否则宽度不够时先压这段文字，它会直接画到键帽下面去——
        // 实测就是这个效果（文案比截图快捷键那张长）。真正该被压的是两侧的空隙。
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let clearButton = SettingsIconButton(
            symbolName: "xmark.circle",
            toolTip: "清空并解绑固定截图快捷键",
            target: self,
            action: #selector(clearPinToggleShortcut)
        )

        let resetButton = SettingsIconButton(
            symbolName: "arrow.counterclockwise",
            toolTip: "恢复默认固定截图快捷键",
            target: self,
            action: #selector(resetPinToggleShortcut)
        )
        pinToggleClearButton = clearButton
        pinToggleResetButton = resetButton

        // 结构由 `makeShortcutRow` 提供，与截图快捷键卡片共用同一份。
        let shortcutRow = makeShortcutRow(
            text: text,
            recorder: recorder,
            clearButton: clearButton,
            resetButton: resetButton
        )

        let message = NSTextField(labelWithString: "")
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 3
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pinMessageLabel = message

        return [shortcutRow, message]
    }

    /// 上限的显示文案。集中一处，避免「20 张」与「20」两种写法同时出现。
    static func pinLimitText(_ count: Int) -> String {
        "\(count) 张"
    }

    // MARK: 截图与标注页（独立高内聚分类）

    /// 卡片 1：「截图与标注行为」——窗体阴影与防误关保护（屏幕提示类开关已统一收口至「通知」页）。
    func makeCaptureBehaviorCard() -> SettingsCardView {
        let shadowRow = SettingsToggleRow(title: "窗体截图柔和阴影")
        shadowRow.toggle.state = settings.windowCaptureShadow ? .on : .off
        shadowRow.toggle.target = self
        shadowRow.toggle.action = #selector(windowCaptureShadowChanged(_:))

        let cancelGuardRow = SettingsToggleRow(title: "Esc 防误关保护")
        cancelGuardRow.toggle.state = settings.confirmCancelWithAnnotations ? .on : .off
        cancelGuardRow.toggle.target = self
        cancelGuardRow.toggle.action = #selector(confirmCancelChanged(_:))

        let grid = SettingsTwoColumnGrid(items: [shadowRow, cancelGuardRow])

        return SettingsCardView(
            symbolName: "viewfinder",
            title: "截图与标注行为",
            accentColor: SettingsPage.capture.badgeColor,
            rows: [grid]
        )
    }

    /// 卡片 2：「滚动长截图」——自动翻页开关与翻页速度。
    func makeLongshotCard() -> SettingsCardView {
        let autoScrollRow = SettingsToggleRow(title: "长截图默认开启自动平滑翻页")
        autoScrollRow.toggle.state = settings.longshotAutoScrollEnabled ? .on : .off
        autoScrollRow.toggle.target = self
        autoScrollRow.toggle.action = #selector(longshotAutoScrollChanged(_:))
        longshotAutoScrollRow = autoScrollRow

        let speedPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for speed in AutoScrollSpeed.allCases {
            speedPopUp.addItem(withTitle: speed.displayName)
        }
        if let speedIndex = AutoScrollSpeed.allCases.firstIndex(of: settings.longshotAutoScrollSpeed) {
            speedPopUp.selectItem(at: speedIndex)
        }
        speedPopUp.target = self
        speedPopUp.action = #selector(longshotSpeedChanged)
        speedPopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 136).isActive = true
        longshotSpeedPopUp = speedPopUp
        let speedRow = SettingsControlRow(
            label: "自动翻页速度",
            control: speedPopUp
        )
        longshotSpeedRow = speedRow
        refreshLongshotControls()

        return SettingsCardView(
            symbolName: "arrow.up.and.down.text.horizontal",
            title: "滚动长截图",
            accentColor: SettingsPage.capture.badgeColor,
            rows: [autoScrollRow, speedRow]
        )
    }

    func refreshLongshotControls() {
        let on = settings.longshotAutoScrollEnabled
        longshotAutoScrollRow?.isOn = on
        longshotSpeedPopUp?.isEnabled = on
        longshotSpeedRow?.alphaValue = on ? 1.0 : 0.48
    }

    /// 卡片 3：「主工具栏快捷项」——现代胶囊开关网格。
    func makeToolbarSlotsCard() -> SettingsCardView {
        let hint = NSTextField(wrappingLabelWithString: "点击切换主工具栏中常驻显示的扩展与动作按钮；隐藏后对应快捷键仍然可用。")
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor

        let grid = SettingsToolbarSlotChipGrid(
            catalog: AnnotationToolbarLayout.customizableSlotCatalog,
            hiddenSlots: settings.toolbarHiddenSlots
        )
        grid.onToggle = { [weak self] slotID, isVisible in
            guard let self else { return }
            self.settings.setToolbarSlot(slotID, visible: isVisible)
            ToolbarCustomizationStore.shared.setLegacyHiddenSlots(
                self.settings.toolbarHiddenSlots,
                for: .screenshot
            )
        }
        toolbarSlotGrid = grid

        let customizeButton = SettingsPushButton(
            title: "可视化拖拽定制与预设…",
            target: self,
            action: #selector(openToolbarCustomizer)
        )
        let resetToolbarButton = SettingsPushButton(
            title: "恢复默认工具栏",
            target: self,
            action: #selector(resetToolbarCustomization)
        )
        let footerRow = NSStackView(views: [customizeButton, resetToolbarButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let stack = NSStackView(views: [hint, grid, footerRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        hint.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        grid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        return SettingsCardView(
            symbolName: "slider.horizontal.3",
            title: "主工具栏快捷项",
            accentColor: SettingsPage.capture.badgeColor,
            content: stack
        )
    }

    @objc func windowCaptureShadowChanged(_ sender: NSSwitch) {
        settings.setWindowCaptureShadow(sender.state == .on)
    }

    @objc func confirmCancelChanged(_ sender: NSSwitch) {
        settings.setConfirmCancelWithAnnotations(sender.state == .on)
    }

    @objc func longshotAutoScrollChanged(_ sender: NSSwitch) {
        settings.setLongshotAutoScrollEnabled(sender.state == .on)
        refreshLongshotControls()
    }

    @objc func longshotSpeedChanged() {
        let index = longshotSpeedPopUp.indexOfSelectedItem
        guard index >= 0, index < AutoScrollSpeed.allCases.count else { return }
        settings.setLongshotAutoScrollSpeed(AutoScrollSpeed.allCases[index])
    }

    @objc func openToolbarCustomizer() {
        if let existing = toolbarCustomizerStorage {
            existing.show()
            return
        }
        let controller = ToolbarCustomizerWindowController(
            store: .shared,
            initialScene: .screenshot
        )
        controller.onClose = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self, let controller,
                      self.toolbarCustomizerStorage === controller else { return }
                self.toolbarCustomizerStorage = nil
                controller.discard()
                self.toolbarSlotGrid?.update(hiddenSlots: self.settings.toolbarHiddenSlots)
            }
        }
        toolbarCustomizerStorage = controller
        controller.show()
    }

    // MARK: 暂存坞设置页（独立分类：开关交互 / 存储信息 / 历史保留 / 整理自检 / 存储位置与数据管理）

    /// 获取当前暂存坞存储实例（若主程序暂存坞已启用则直接共享其 store，否则按需复用窗口期临时实例）。
    func resolveShelfStore() -> ClipboardHistoryStore {
        if let active = shelfStoreProvider?() {
            return active
        }
        let targetDir = topDockShelfPreferences.resolvedStorageDirectory.standardizedFileURL
        if let existing = fallbackShelfStore, existing.directory.standardizedFileURL == targetDir {
            existing.updatePolicy(topDockShelfPreferences.retentionPolicy)
            return existing
        }
        let store = ClipboardHistoryStore(
            directory: targetDir,
            policy: topDockShelfPreferences.retentionPolicy,
            blacklistKeywords: topDockShelfPreferences.blacklistKeywords,
            automaticallyStartsMonitoring: false
        )
        fallbackShelfStore = store
        return store
    }

    /// 卡片 1：「暂存坞与交互行为」——总开关独占顶行，显示位置、快捷键、子开关和外观联动受控。
    func makeShelfBehaviorCard() -> SettingsCardView {
        let currentPlacement = topDockShelfPreferences.placement

        let enabledRow = SettingsToggleRow(title: "启用灵动暂存坞")
        enabledRow.isOn = topDockShelfPreferences.isEnabled
        enabledRow.toggle.target = self
        enabledRow.toggle.action = #selector(topDockEnabledChanged(_:))
        topDockEnabledRow = enabledRow

        let placementPicker = ShelfPlacementVisualPicker(
            selected: currentPlacement,
            theme: topDockShelfPreferences.theme,
            shortcutDisplayText: settings.optionalShortcut(for: .toggleShelf)?.displayName,
            help: "仅「顶部刘海」支持鼠标悬停拉出；底部托盘、居中浮窗与左右抽屉不占任何屏幕边缘热区，均通过快捷键或菜单栏呼出，可彻底避开 Kettu 等顶边工具。"
        )
        placementPicker.isEnabled = topDockShelfPreferences.isEnabled
        placementPicker.onSelect = { [weak self] chosen in
            self?.handleTopDockPlacementSelected(chosen)
        }
        topDockPlacementPicker = placementPicker

        let themePicker = ShelfThemeVisualPicker(selected: topDockShelfPreferences.theme)
        themePicker.isEnabled = topDockShelfPreferences.isEnabled
        themePicker.onSelect = { [weak self] chosen in
            self?.handleTopDockThemeSelected(chosen)
        }
        topDockThemePicker = themePicker

        let shelfShortcutRow = makeShelfPageToggleShortcutRow()
        let shelfShortcutMsg = makeShelfShortcutMessageLabel()
        let shelfShortcutGroup = NSStackView(views: [shelfShortcutRow, shelfShortcutMsg])
        shelfShortcutGroup.orientation = .vertical
        shelfShortcutGroup.alignment = .leading
        shelfShortcutGroup.spacing = 4
        shelfShortcutGroup.translatesAutoresizingMaskIntoConstraints = false
        shelfShortcutRow.widthAnchor.constraint(equalTo: shelfShortcutGroup.widthAnchor).isActive = true
        shelfShortcutMsg.widthAnchor.constraint(equalTo: shelfShortcutGroup.widthAnchor).isActive = true

        let autoPasteRow = SettingsToggleRow(
            title: "点击直接输入到输入框",
            help: SettingsHelpCatalog.detail(for: "shelf.autoPaste")
        )
        autoPasteRow.isOn = topDockShelfPreferences.autoPasteOnClick
        autoPasteRow.toggle.target = self
        autoPasteRow.toggle.action = #selector(topDockAutoPasteChanged(_:))
        topDockAutoPasteRow = autoPasteRow

        let monitorRow = SettingsToggleRow(title: "自动监听系统剪贴板")
        monitorRow.isOn = topDockShelfPreferences.monitorClipboard
        monitorRow.toggle.target = self
        monitorRow.toggle.action = #selector(topDockMonitorClipboardChanged(_:))
        topDockMonitorClipboardRow = monitorRow

        let autoAddRow = SettingsToggleRow(title: "截图后自动挂入暂存坞")
        autoAddRow.isOn = topDockShelfPreferences.autoAddScreenshots
        autoAddRow.toggle.target = self
        autoAddRow.toggle.action = #selector(topDockAutoAddChanged(_:))
        topDockAutoAddRow = autoAddRow

        let autoHoverRow = SettingsToggleRow(title: currentPlacement.hoverToggleTitle)
        autoHoverRow.isOn = topDockShelfPreferences.autoHoverExpand
        autoHoverRow.toggle.target = self
        autoHoverRow.toggle.action = #selector(topDockAutoHoverChanged(_:))
        topDockAutoHoverRow = autoHoverRow

        let toggleGrid = SettingsTwoColumnGrid(items: [
            autoPasteRow, monitorRow,
            autoAddRow, autoHoverRow,
        ])

        let antiTouchRow = SettingsToggleRow(
            title: currentPlacement.antiTouchToggleTitle,
            help: "仅在「顶部刘海」位置生效：开启后，鼠标普通滑过或停在刘海不会误弹暂存坞；需配合按下指定修饰键（如 ⌥ Option）才会展开。"
        )
        antiTouchRow.isOn = topDockShelfPreferences.antiAccidentalTouch
        antiTouchRow.toggle.target = self
        antiTouchRow.toggle.action = #selector(topDockAntiTouchChanged(_:))
        topDockAntiTouchRow = antiTouchRow

        let modifierPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for key in TopDockShelfModifierKey.allCases {
            modifierPopUp.addItem(withTitle: key.displayName)
        }
        if let idx = TopDockShelfModifierKey.allCases.firstIndex(of: topDockShelfPreferences.antiAccidentalModifier) {
            modifierPopUp.selectItem(at: idx)
        }
        modifierPopUp.target = self
        modifierPopUp.action = #selector(topDockAntiTouchModifierChanged)
        modifierPopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 124).isActive = true
        modifierPopUp.isEnabled = topDockShelfPreferences.isEnabled && currentPlacement.supportsEdgeHover && topDockShelfPreferences.antiAccidentalTouch
        topDockAntiTouchModifierPopUp = modifierPopUp

        let modifierRow = SettingsControlRow(
            label: "防误触配合按键",
            control: modifierPopUp
        )
        topDockAntiTouchModifierRow = modifierRow

        let previewButton = SettingsPushButton(
            title: "立即展开暂存坞",
            emphasis: .primary,
            target: self,
            action: #selector(expandTopDockShelfNow)
        )
        topDockExpandButton = previewButton
        let accessLabel = NSTextField(labelWithString: "")
        accessLabel.font = .systemFont(ofSize: 11.5)
        accessLabel.textColor = .secondaryLabelColor
        accessLabel.lineBreakMode = .byTruncatingTail
        accessLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topDockAutoPasteAccessLabel = accessLabel

        let accessButton = SettingsPushButton(
            title: "前往授权",
            target: self,
            action: #selector(openAccessibilitySettingsFromShelf)
        )
        topDockAutoPasteAccessButton = accessButton

        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let actionRow = NSStackView(views: [previewButton, accessLabel, actionSpacer, accessButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10

        return SettingsCardView(
            symbolName: "menubar.dock.rectangle",
            title: "开关与交互行为",
            accentColor: SettingsPage.shelf.badgeColor,
            rows: [enabledRow, placementPicker, themePicker, shelfShortcutGroup, toggleGrid, antiTouchRow, modifierRow, actionRow],
            rowSpacing: 12
        )
    }

    /// 暂存坞页内的「展开 / 收起快捷键」录制行（与「快捷键」页的 `.toggleShelf` 双向同步）。
    func makeShelfPageToggleShortcutRow() -> NSView {
        let recorder = ShortcutRecorderView(shortcut: settings.optionalShortcut(for: .toggleShelf))
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorder.willBeginRecording = { [weak self] in
            guard let self else { return false }
            return self.shortcutHost?.suspendGlobalShortcut(for: .toggleShelf) ?? false
        }
        recorder.didEndRecording = { [weak self] in
            guard let self else { return }
            if let reason = self.shortcutHost?.resumeGlobalShortcut(for: .toggleShelf) {
                self.setShelfShortcutMessage("原快捷键恢复失败：\(reason)")
            }
            self.refreshShortcutRowButtonStates()
        }
        recorder.commitHandler = { [weak self] candidate in
            guard let self else { return "设置窗口已关闭，请重新打开。" }
            let error = self.shortcutHost?.applyGlobalShortcut(candidate, for: .toggleShelf)
            if error == nil {
                self.intentRecorders[.toggleShelf]?.shortcut = candidate
                self.setIntentMessage(nil)
                self.setShelfShortcutMessage(nil)
                self.refreshShelfStorageSummaryIfLoaded()
            }
            self.refreshShortcutRowButtonStates()
            return error
        }
        recorder.clearHandler = { [weak self] in
            self?.shortcutHost?.clearGlobalShortcut(for: .toggleShelf)
            self?.intentRecorders[.toggleShelf]?.shortcut = nil
            self?.setIntentMessage(nil)
            self?.setShelfShortcutMessage(nil)
            self?.refreshShelfStorageSummaryIfLoaded()
        }
        recorder.onMessage = { [weak self] message in
            self?.setShelfShortcutMessage(message)
        }
        shelfToggleShortcutRecorder = recorder

        let nameLabel = NSTextField(labelWithString: "展开 / 收起快捷键")
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor

        let hintLabel = NSTextField(labelWithString: "任意应用内随时呼出暂存坞（非刘海位置仅通过快捷键或菜单栏触发）")
        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = .secondaryLabelColor

        let text = NSStackView(views: [nameLabel, hintLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let clearButton = SettingsIconButton(
            symbolName: "xmark.circle",
            toolTip: "清空并解绑暂存坞快捷键",
            target: self,
            action: #selector(clearShelfToggleShortcutFromShelfPage)
        )
        let resetButton = SettingsIconButton(
            symbolName: "arrow.counterclockwise",
            toolTip: "恢复默认暂存坞快捷键",
            target: self,
            action: #selector(resetShelfToggleShortcutFromShelfPage)
        )
        shelfToggleShortcutClearButton = clearButton
        shelfToggleShortcutResetButton = resetButton

        return makeShortcutRow(text: text, recorder: recorder, clearButton: clearButton, resetButton: resetButton)
    }

    func makeShelfShortcutMessageLabel() -> NSView {
        let message = NSTextField(labelWithString: "")
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 3
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shelfToggleShortcutMessageLabel = message
        return message
    }

    func setShelfShortcutMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            shelfToggleShortcutMessageLabel?.stringValue = ""
            shelfToggleShortcutMessageLabel?.isHidden = true
            return
        }
        shelfToggleShortcutMessageLabel?.stringValue = message
        shelfToggleShortcutMessageLabel?.isHidden = false
    }

    @objc func clearShelfToggleShortcutFromShelfPage() {
        shortcutHost?.clearGlobalShortcut(for: .toggleShelf)
        shelfToggleShortcutRecorder?.shortcut = nil
        intentRecorders[.toggleShelf]?.shortcut = nil
        setShelfShortcutMessage(nil)
        setIntentMessage(nil)
        refreshShelfStorageSummaryIfLoaded()
    }

    @objc func resetShelfToggleShortcutFromShelfPage() {
        guard let desired = settings.defaultShortcut(for: .toggleShelf) else {
            clearShelfToggleShortcutFromShelfPage()
            return
        }
        if let reason = shortcutHost?.applyGlobalShortcut(desired, for: .toggleShelf) {
            setShelfShortcutMessage(reason)
            refreshShortcutRowButtonStates()
            return
        }
        shelfToggleShortcutRecorder?.shortcut = desired
        intentRecorders[.toggleShelf]?.shortcut = desired
        setShelfShortcutMessage(nil)
        setIntentMessage(nil)
        refreshShelfStorageSummaryIfLoaded()
    }

    /// 卡片 2：「存储与一键整理」（合并原存储信息与整理自检，右对齐按钮并把常驻说明收进 `?` 气泡）
    func makeShelfStorageAndOrganizeCard() -> SettingsCardView {
        let countLabel = NSTextField(labelWithString: "0 条")
        countLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        countLabel.textColor = .labelColor
        shelfItemCountValueLabel = countLabel
        let countRow = SettingsControlRow(
            label: "暂存坞条目",
            subtitle: "活跃内容、置顶、收藏与自定义分组统计",
            control: countLabel
        )

        let sizeLabel = NSTextField(labelWithString: "0 KB")
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        sizeLabel.textColor = .labelColor
        shelfStorageSizeValueLabel = sizeLabel
        let sizeRow = SettingsControlRow(
            label: "占用空间",
            subtitle: "索引文件与图片缓存的总磁盘占用",
            control: sizeLabel
        )

        let pathLabel = NSTextField(labelWithString: topDockShelfPreferences.resolvedStorageDirectory.path)
        pathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        shelfStoragePathValueLabel = pathLabel

        let openDirButton = SettingsPushButton(
            title: "打开",
            target: self,
            action: #selector(openShelfStorageDirectory)
        )
        let pathTitle = NSTextField(labelWithString: "存储位置")
        pathTitle.font = .systemFont(ofSize: 13, weight: .medium)
        pathTitle.textColor = .labelColor
        let pathInfoStack = NSStackView(views: [pathTitle, pathLabel])
        pathInfoStack.orientation = .vertical
        pathInfoStack.alignment = .leading
        pathInfoStack.spacing = 2
        pathInfoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        openDirButton.setContentHuggingPriority(.required, for: .horizontal)
        let pathSpacer = NSView()
        pathSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let pathRow = NSStackView(views: [pathInfoStack, pathSpacer, openDirButton])
        pathRow.orientation = .horizontal
        pathRow.alignment = .centerY
        pathRow.spacing = 10

        let orgTitle = NSTextField(labelWithString: "一键整理")
        orgTitle.font = .systemFont(ofSize: 13, weight: .medium)
        orgTitle.textColor = .labelColor
        let orgTitleRow = NSStackView(views: [orgTitle])
        orgTitleRow.orientation = .horizontal
        orgTitleRow.alignment = .centerY
        orgTitleRow.spacing = 5
        if let help = SettingsHelpCatalog.detail(for: "shelf.organize") {
            orgTitleRow.addArrangedSubview(SettingsHelpHintButton(detail: help))
        }

        let statusLabel = NSTextField(labelWithString: "存储状态健康，可随时整理")
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shelfOrganizeStatusLabel = statusLabel

        let orgTextStack = NSStackView(views: [orgTitleRow, statusLabel])
        orgTextStack.orientation = .vertical
        orgTextStack.alignment = .leading
        orgTextStack.spacing = 2
        orgTextStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let undoButton = SettingsPushButton(
            title: "撤销整理",
            target: self,
            action: #selector(undoShelfOrganize)
        )
        undoButton.isHidden = true
        shelfUndoOrganizeButton = undoButton

        let organizeButton = SettingsPushButton(
            title: "立即整理",
            emphasis: .secondary,
            target: self,
            action: #selector(runShelfOrganizeNow)
        )
        shelfOrganizeButton = organizeButton
        let buttonsStack = NSStackView(views: [undoButton, organizeButton])
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = 8
        buttonsStack.setContentHuggingPriority(.required, for: .horizontal)

        let orgSpacer = NSView()
        orgSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let organizeRow = NSStackView(views: [orgTextStack, orgSpacer, buttonsStack])
        organizeRow.orientation = .horizontal
        organizeRow.alignment = .centerY
        organizeRow.spacing = 10

        return SettingsCardView(
            symbolName: "internaldrive.fill",
            title: "存储与一键整理",
            accentColor: SettingsPage.shelf.badgeColor,
            rows: [countRow, sizeRow, pathRow, organizeRow],
            rowSpacing: 10
        )
    }

    /// 卡片 3：「历史保留与隐私」（保留时长、容量上限、保护开关与忽略来源应用）
    func makeShelfRetentionCard() -> SettingsCardView {
        let retentionPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in TopDockShelfPreferences.retentionDayOptions {
            retentionPopUp.addItem(withTitle: option.title)
        }
        retentionPopUp.isBordered = false
        retentionPopUp.bezelStyle = .inline
        retentionPopUp.font = .systemFont(ofSize: 13)
        retentionPopUp.target = self
        retentionPopUp.action = #selector(shelfRetentionDaysChanged)
        shelfRetentionPopUp = retentionPopUp
        let retentionRow = SettingsControlRow(
            label: "保留时长",
            subtitle: "超过此时长的普通历史记录将在整理或更新时自动淘汰",
            control: retentionPopUp
        )

        let maxEntriesPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in TopDockShelfPreferences.maximumEntryOptions {
            maxEntriesPopUp.addItem(withTitle: option.title)
        }
        maxEntriesPopUp.isBordered = false
        maxEntriesPopUp.bezelStyle = .inline
        maxEntriesPopUp.font = .systemFont(ofSize: 13)
        maxEntriesPopUp.target = self
        maxEntriesPopUp.action = #selector(shelfMaxEntriesChanged)
        shelfMaxEntriesPopUp = maxEntriesPopUp
        let maxEntriesRow = SettingsControlRow(
            label: "最大存储数量",
            subtitle: "超出上限时按最近活动时间优先淘汰最久未使用的普通记录",
            control: maxEntriesPopUp
        )

        let maxStoragePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in TopDockShelfPreferences.maximumStorageMBOptions {
            maxStoragePopUp.addItem(withTitle: option.title)
        }
        maxStoragePopUp.isBordered = false
        maxStoragePopUp.bezelStyle = .inline
        maxStoragePopUp.font = .systemFont(ofSize: 13)
        maxStoragePopUp.target = self
        maxStoragePopUp.action = #selector(shelfMaxStorageChanged)
        shelfMaxStoragePopUp = maxStoragePopUp
        let maxStorageRow = SettingsControlRow(
            label: "最大占用空间",
            subtitle: "达到磁盘配额上限时自动回收最旧的图片缓存",
            control: maxStoragePopUp
        )

        let maxImagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in TopDockShelfPreferences.maximumImageSizeMBOptions {
            maxImagePopUp.addItem(withTitle: option.title)
        }
        maxImagePopUp.isBordered = false
        maxImagePopUp.bezelStyle = .inline
        maxImagePopUp.font = .systemFont(ofSize: 13)
        maxImagePopUp.target = self
        maxImagePopUp.action = #selector(shelfMaxImageSizeChanged)
        shelfMaxImageSizePopUp = maxImagePopUp
        let maxImageRow = SettingsControlRow(
            label: "单张图片上限",
            subtitle: "超过此体积的剪贴板原始位图自动跳过缓存",
            control: maxImagePopUp
        )

        let protectRow = SettingsToggleRow(
            title: "保护置顶、收藏与分组条目",
            subtitle: "自动清理过期或超限记录时永不淘汰已置顶、已收藏、已分组条目与便签"
        )
        protectRow.toggle.target = self
        protectRow.toggle.action = #selector(shelfProtectPinnedChanged(_:))
        shelfProtectPinnedRow = protectRow

        let blacklistRow = SettingsFieldRow(
            label: "忽略来源应用",
            placeholder: "如 微信, Adobe（逗号分隔，已内置密码管理器）"
        )
        blacklistRow.field.delegate = self
        blacklistRow.field.target = self
        blacklistRow.field.action = #selector(shelfBlacklistEdited)
        shelfBlacklistRow = blacklistRow

        return SettingsCardView(
            symbolName: "clock.arrow.circlepath",
            title: "历史保留与隐私",
            accentColor: SettingsPage.shelf.badgeColor,
            rows: [retentionRow, maxEntriesRow, maxStorageRow, maxImageRow, protectRow, blacklistRow],
            rowSpacing: 10
        )
    }

    /// 卡片 4：「迁移、备份与数据清理」（低频迁移与导入导出默认折叠，底部清晰隔离危险清理区）
    func makeShelfStorageAndDataCard() -> SettingsCardView {
        let toggleBtn = NSButton(
            title: "▸ 数据迁移与备份（自定义存储位置、导出与导入）",
            target: self,
            action: #selector(toggleShelfMigrationSection)
        )
        toggleBtn.isBordered = false
        toggleBtn.alignment = .left
        toggleBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        toggleBtn.contentTintColor = .secondaryLabelColor
        shelfMigrationToggleButton = toggleBtn

        let customStorageRow = SettingsToggleRow(
            title: "使用自定义存储位置",
            subtitle: "将数据迁移至外置磁盘或云同步目录，切换时自动复制并保留原目录"
        )
        customStorageRow.toggle.target = self
        customStorageRow.toggle.action = #selector(shelfCustomStorageToggled(_:))
        shelfCustomStorageRow = customStorageRow

        let customPathLabel = NSTextField(labelWithString: "")
        customPathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        customPathLabel.textColor = .secondaryLabelColor
        customPathLabel.lineBreakMode = .byTruncatingMiddle
        customPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shelfCustomStoragePathLabel = customPathLabel

        let chooseStorageBtn = SettingsPushButton(
            title: "选择位置…",
            target: self,
            action: #selector(chooseShelfCustomStorageDirectory)
        )
        chooseStorageBtn.setContentHuggingPriority(.required, for: .horizontal)
        shelfChooseStorageButton = chooseStorageBtn

        let customPathSpacer = NSView()
        customPathSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let customPathBar = NSStackView(views: [customPathLabel, customPathSpacer, chooseStorageBtn])
        customPathBar.orientation = .horizontal
        customPathBar.alignment = .centerY
        customPathBar.spacing = 10

        let exportBtn = SettingsPushButton(title: "导出", target: self, action: #selector(exportShelfBackup))
        let exportRow = SettingsControlRow(
            label: "导出暂存坞备份",
            subtitle: "将全部历史、置顶、收藏与自定义分组导出为 JSON 文件",
            control: exportBtn
        )

        let importBtn = SettingsPushButton(title: "导入", target: self, action: #selector(importShelfBackup))
        let importRow = SettingsControlRow(
            label: "导入暂存坞备份",
            subtitle: "从备份文件合并恢复历史记录与分组（自动去重）",
            control: importBtn
        )

        let migrationStack = NSStackView(views: [customStorageRow, customPathBar, exportRow, importRow])
        migrationStack.orientation = .vertical
        migrationStack.alignment = .leading
        migrationStack.spacing = 10
        migrationStack.isHidden = !isShelfMigrationExpanded
        migrationStack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [customStorageRow, customPathBar, exportRow, importRow] as [NSView] {
            sub.widthAnchor.constraint(equalTo: migrationStack.widthAnchor).isActive = true
        }
        shelfMigrationContentStack = migrationStack

        let emptyTrashBtn = SettingsPushButton(title: "清空回收站", target: self, action: #selector(emptyShelfTrash))
        shelfEmptyTrashButton = emptyTrashBtn
        let trashRow = SettingsControlRow(
            label: "回收站",
            subtitle: "彻底删除已移入回收站的条目并释放图片缓存",
            control: emptyTrashBtn
        )

        let clearAllBtn = SettingsPushButton(
            title: "清除全部…",
            emphasis: .destructive,
            target: self,
            action: #selector(clearAllShelfData)
        )
        let clearAllRow = SettingsControlRow(
            label: "清除所有数据",
            subtitle: "永久删除全部暂存坞记录、分组与缓存图片（操作前会二次确认）",
            control: clearAllBtn
        )

        return SettingsCardView(
            symbolName: "externaldrive.badge.timemachine",
            title: "迁移、备份与数据清理",
            accentColor: SettingsPage.shelf.badgeColor,
            rows: [toggleBtn, migrationStack, trashRow, clearAllRow],
            rowSpacing: 10
        )
    }

    @objc func toggleShelfMigrationSection() {
        isShelfMigrationExpanded.toggle()
        shelfMigrationContentStack?.isHidden = !isShelfMigrationExpanded
        shelfMigrationToggleButton?.title = isShelfMigrationExpanded
            ? "▾ 收起数据迁移与备份"
            : "▸ 数据迁移与备份（自定义存储位置、导出与导入）"
    }

    /// 同步「暂存坞」页全部控件与实时存储统计。
    func refreshShelfStorageSummaryIfLoaded() {
        guard topDockEnabledRow != nil else { return }

        let enabled = topDockShelfPreferences.isEnabled
        let placement = topDockShelfPreferences.placement
        let supportsHover = placement.supportsEdgeHover

        topDockEnabledRow.isOn = enabled
        topDockAutoPasteRow.isOn = topDockShelfPreferences.autoPasteOnClick
        topDockMonitorClipboardRow.isOn = topDockShelfPreferences.monitorClipboard
        topDockAutoAddRow.isOn = topDockShelfPreferences.autoAddScreenshots
        topDockAutoHoverRow.title = placement.hoverToggleTitle
        topDockAutoHoverRow.isOn = topDockShelfPreferences.autoHoverExpand
        topDockAntiTouchRow.title = placement.antiTouchToggleTitle
        topDockAntiTouchRow.isOn = topDockShelfPreferences.antiAccidentalTouch

        // 关闭暂存坞总开关时联动淡化禁用子开关；居中浮窗模式不占屏幕边缘，联动禁用边缘悬停与防误触。
        for row in [topDockAutoPasteRow, topDockMonitorClipboardRow, topDockAutoAddRow] {
            row?.toggle.isEnabled = enabled
            row?.alphaValue = enabled ? 1.0 : 0.60
        }
        // 非刘海形态直接折叠隐藏「防误触」两行以减少无效灰项干扰，仅在顶部刘海形态展开。
        topDockAntiTouchRow?.isHidden = !supportsHover
        topDockAntiTouchModifierRow?.isHidden = !supportsHover

        let edgeHoverActive = enabled && supportsHover
        for row in [topDockAutoHoverRow, topDockAntiTouchRow] {
            row?.toggle.isEnabled = edgeHoverActive
            row?.alphaValue = edgeHoverActive ? 1.0 : 0.55
        }
        let antiTouchActive = edgeHoverActive && topDockShelfPreferences.antiAccidentalTouch
        topDockAntiTouchModifierPopUp.isEnabled = antiTouchActive
        topDockAntiTouchModifierRow?.alphaValue = edgeHoverActive ? 1.0 : 0.65
        topDockPlacementPicker?.isEnabled = enabled
        topDockPlacementPicker?.selectedPlacement = placement
        topDockPlacementPicker?.previewTheme = topDockShelfPreferences.theme
        topDockPlacementPicker?.shortcutDisplayText = settings.optionalShortcut(for: .toggleShelf)?.displayName
        topDockThemePicker?.isEnabled = enabled
        topDockThemePicker?.selectedTheme = topDockShelfPreferences.theme

        if let modIdx = TopDockShelfModifierKey.allCases.firstIndex(of: topDockShelfPreferences.antiAccidentalModifier) {
            topDockAntiTouchModifierPopUp.selectItem(at: modIdx)
        }
        shelfToggleShortcutRecorder?.shortcut = settings.optionalShortcut(for: .toggleShelf)
        refreshShortcutRowButtonStates()

        let hasAX = AXIsProcessTrusted()
        if !enabled {
            topDockExpandButton?.title = "启用并展开"
            topDockExpandButton?.emphasis = .secondary
            topDockAutoPasteAccessLabel?.stringValue = "暂存坞已停用（零后台监听与窗口）"
            topDockAutoPasteAccessButton?.isHidden = true
        } else {
            topDockExpandButton?.title = "立即展开暂存坞"
            topDockExpandButton?.emphasis = .primary
            if !placement.supportsEdgeHover && settings.optionalShortcut(for: .toggleShelf) == nil {
                topDockAutoPasteAccessLabel?.stringValue = "当前位置不占边缘悬停，推荐在上方绑定快捷键随时呼出"
                topDockAutoPasteAccessButton?.isHidden = true
            } else if !topDockShelfPreferences.autoPasteOnClick {
                topDockAutoPasteAccessLabel?.stringValue = "当前为仅复制模式（点击不自动粘贴）"
                topDockAutoPasteAccessButton?.isHidden = true
            } else if hasAX {
                topDockAutoPasteAccessLabel?.stringValue = "点击直接输入已就绪（按住 ⌥ 单击仅复制）"
                topDockAutoPasteAccessButton?.isHidden = true
            } else {
                topDockAutoPasteAccessLabel?.stringValue = "需辅助功能权限才能自动粘贴，否则降级为复制"
                topDockAutoPasteAccessButton?.isHidden = false
            }
        }

        // 保留时长与容量上限下拉选中项
        if let popUp = shelfRetentionPopUp {
            let idx = TopDockShelfPreferences.retentionDayOptions.firstIndex(where: {
                $0.days == topDockShelfPreferences.retentionDays
            }) ?? 4
            popUp.selectItem(at: idx)
        }
        if let popUp = shelfMaxEntriesPopUp {
            let idx = TopDockShelfPreferences.maximumEntryOptions.firstIndex(where: {
                $0.count == topDockShelfPreferences.maximumEntries
            }) ?? 1
            popUp.selectItem(at: idx)
        }
        if let popUp = shelfMaxStoragePopUp {
            let idx = TopDockShelfPreferences.maximumStorageMBOptions.firstIndex(where: {
                $0.mb == topDockShelfPreferences.maximumStorageMB
            }) ?? 3
            popUp.selectItem(at: idx)
        }
        if let popUp = shelfMaxImageSizePopUp {
            let idx = TopDockShelfPreferences.maximumImageSizeMBOptions.firstIndex(where: {
                $0.mb == topDockShelfPreferences.maximumImageSizeMB
            }) ?? 2
            popUp.selectItem(at: idx)
        }
        shelfProtectPinnedRow?.isOn = topDockShelfPreferences.protectPinnedAndFavorites

        // 自定义存储位置与黑名单
        let usesCustom = topDockShelfPreferences.usesCustomStorageDirectory
        shelfCustomStorageRow?.isOn = usesCustom
        shelfChooseStorageButton?.isEnabled = usesCustom
        if usesCustom, let custom = topDockShelfPreferences.customStoragePath {
            shelfCustomStoragePathLabel?.stringValue = custom
        } else {
            shelfCustomStoragePathLabel?.stringValue = "当前默认：\(ClipboardHistoryStore.defaultDirectory().path)"
        }
        shelfBlacklistRow?.field.stringValue = topDockShelfPreferences.blacklistKeywords.joined(separator: ", ")

        // 实时存储统计
        let store = resolveShelfStore()
        let stats = store.storageStats()
        var detailParts: [String] = []
        if stats.pinnedCount > 0 { detailParts.append("置顶 \(stats.pinnedCount)") }
        if stats.favoriteCount > 0 { detailParts.append("收藏 \(stats.favoriteCount)") }
        if stats.collectionCount > 0 { detailParts.append("分组 \(stats.collectionCount)") }
        let suffix = detailParts.isEmpty ? "" : "（\(detailParts.joined(separator: " · "))）"
        shelfItemCountValueLabel?.stringValue = "\(stats.activeItemCount) 条\(suffix)"

        let sizeStr = ShelfStorageStats.formattedByteCount(stats.totalBytes)
        shelfStorageSizeValueLabel?.stringValue = stats.trashCount > 0
            ? "\(sizeStr)（含回收站 \(stats.trashCount) 条）"
            : sizeStr
        shelfStoragePathValueLabel?.stringValue = stats.directory.path

        shelfEmptyTrashButton?.isEnabled = stats.trashCount > 0
        shelfEmptyTrashButton?.title = stats.trashCount > 0 ? "清空回收站 (\(stats.trashCount))" : "回收站已空"

        let canUndo = store.canUndoLastOrganize
        shelfUndoOrganizeButton?.isHidden = !canUndo
        var issues: [String] = []
        if stats.missingFileItemCount > 0 { issues.append("\(stats.missingFileItemCount) 条失效文件") }
        if stats.orphanImageCount > 0 { issues.append("\(stats.orphanImageCount) 个孤儿缓存") }
        // 仅在检测到失效项或孤儿缓存时把「立即整理」抬升为主按钮，健康态保持克制次按钮。
        shelfOrganizeButton?.emphasis = issues.isEmpty ? .secondary : .primary
        if canUndo {
            shelfOrganizeStatusLabel?.stringValue = "已完成整理（5 分钟内可撤回）"
        } else {
            shelfOrganizeStatusLabel?.stringValue = issues.isEmpty
                ? "存储状态健康，可随时整理"
                : "检测到 \(issues.joined(separator: "、"))，建议整理"
        }
    }

    func notifyTopDockShelfChanged(expand: Bool = false, reloadStore: Bool = false) {
        var userInfo: [AnyHashable: Any] = [:]
        if expand { userInfo["expand"] = true }
        if reloadStore { userInfo["reloadStore"] = true }
        NotificationCenter.default.post(
            name: AppDelegate.topDockShelfDidChangeNotification,
            object: nil,
            userInfo: userInfo.isEmpty ? nil : userInfo
        )
    }

    @objc func topDockEnabledChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.isEnabled = (sender.state == .on)
        notifyTopDockShelfChanged()
        refreshShelfStorageSummaryIfLoaded()
    }

    @objc func topDockAutoPasteChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.autoPasteOnClick = (sender.state == .on)
        notifyTopDockShelfChanged()
        refreshShelfStorageSummaryIfLoaded()
    }

    @objc func topDockMonitorClipboardChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.monitorClipboard = (sender.state == .on)
        notifyTopDockShelfChanged()
    }

    @objc func topDockAutoAddChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.autoAddScreenshots = (sender.state == .on)
        notifyTopDockShelfChanged()
    }

    @objc func topDockAutoHoverChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.autoHoverExpand = (sender.state == .on)
        notifyTopDockShelfChanged()
    }

    @objc func topDockAntiTouchChanged(_ sender: NSSwitch) {
        let on = (sender.state == .on)
        topDockShelfPreferences.antiAccidentalTouch = on
        let active = topDockShelfPreferences.isEnabled && topDockShelfPreferences.placement.supportsEdgeHover && on
        topDockAntiTouchModifierPopUp?.isEnabled = active
        topDockAntiTouchModifierRow?.alphaValue = 1.0
        notifyTopDockShelfChanged()
    }

    func handleTopDockPlacementSelected(_ placement: TopDockShelfPlacement) {
        topDockShelfPreferences.placement = placement
        notifyTopDockShelfChanged()
        refreshShelfStorageSummaryIfLoaded()
    }

    @objc func topDockAntiTouchModifierChanged() {
        let index = topDockAntiTouchModifierPopUp.indexOfSelectedItem
        guard index >= 0, index < TopDockShelfModifierKey.allCases.count else { return }
        topDockShelfPreferences.antiAccidentalModifier = TopDockShelfModifierKey.allCases[index]
        notifyTopDockShelfChanged()
    }

    func handleTopDockThemeSelected(_ theme: TopDockShelfTheme) {
        topDockShelfPreferences.theme = theme
        notifyTopDockShelfChanged()
        refreshShelfStorageSummaryIfLoaded()
    }

    @objc func expandTopDockShelfNow() {
        if !topDockShelfPreferences.isEnabled {
            topDockShelfPreferences.isEnabled = true
            topDockEnabledRow?.isOn = true
        }
        notifyTopDockShelfChanged(expand: true)
    }

    @objc func openAccessibilitySettingsFromShelf() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openShelfStorageDirectory() {
        let dir = topDockShelfPreferences.resolvedStorageDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc func shelfRetentionDaysChanged() {
        guard let idx = shelfRetentionPopUp?.indexOfSelectedItem,
              idx >= 0, idx < TopDockShelfPreferences.retentionDayOptions.count else { return }
        topDockShelfPreferences.retentionDays = TopDockShelfPreferences.retentionDayOptions[idx].days
        resolveShelfStore().updatePolicy(topDockShelfPreferences.retentionPolicy)
        notifyTopDockShelfChanged()
    }

    @objc func shelfMaxEntriesChanged() {
        guard let idx = shelfMaxEntriesPopUp?.indexOfSelectedItem,
              idx >= 0, idx < TopDockShelfPreferences.maximumEntryOptions.count else { return }
        topDockShelfPreferences.maximumEntries = TopDockShelfPreferences.maximumEntryOptions[idx].count
        resolveShelfStore().updatePolicy(topDockShelfPreferences.retentionPolicy)
        notifyTopDockShelfChanged()
    }

    @objc func shelfMaxStorageChanged() {
        guard let idx = shelfMaxStoragePopUp?.indexOfSelectedItem,
              idx >= 0, idx < TopDockShelfPreferences.maximumStorageMBOptions.count else { return }
        topDockShelfPreferences.maximumStorageMB = TopDockShelfPreferences.maximumStorageMBOptions[idx].mb
        resolveShelfStore().updatePolicy(topDockShelfPreferences.retentionPolicy)
        notifyTopDockShelfChanged()
    }

    @objc func shelfMaxImageSizeChanged() {
        guard let idx = shelfMaxImageSizePopUp?.indexOfSelectedItem,
              idx >= 0, idx < TopDockShelfPreferences.maximumImageSizeMBOptions.count else { return }
        topDockShelfPreferences.maximumImageSizeMB = TopDockShelfPreferences.maximumImageSizeMBOptions[idx].mb
        resolveShelfStore().updatePolicy(topDockShelfPreferences.retentionPolicy)
        notifyTopDockShelfChanged()
    }

    @objc func shelfProtectPinnedChanged(_ sender: NSSwitch) {
        topDockShelfPreferences.protectPinnedAndFavorites = (sender.state == .on)
        resolveShelfStore().updatePolicy(topDockShelfPreferences.retentionPolicy)
        notifyTopDockShelfChanged()
    }

    @objc func runShelfOrganizeNow() {
        let store = resolveShelfStore()
        store.updatePolicy(topDockShelfPreferences.retentionPolicy)
        let report = store.organizeAndClean()
        notifyTopDockShelfChanged(reloadStore: true)
        refreshShelfStorageSummaryIfLoaded()
        if report.didCleanAnything {
            let reclaimed = ShelfStorageStats.formattedByteCount(report.reclaimedBytes)
            let cleanedCount = report.totalCleanedItems + report.orphanFilesRemovedCount
            let message = cleanedCount > 0
                ? "已清理 \(cleanedCount) 项，释放 \(reclaimed)"
                : "已释放 \(reclaimed)"
            presentFeedback(message, style: .success)
        } else {
            presentFeedback("暂存坞已是洁净状态", style: .info)
        }
    }

    @objc func undoShelfOrganize() {
        let store = resolveShelfStore()
        if store.undoLastOrganize() {
            notifyTopDockShelfChanged(reloadStore: true)
            refreshShelfStorageSummaryIfLoaded()
            presentFeedback("已撤回上次整理", style: .success)
        } else {
            refreshShelfStorageSummaryIfLoaded()
            presentFeedback("已超过 5 分钟撤回时限", style: .warning)
        }
    }

    @objc func shelfCustomStorageToggled(_ sender: NSSwitch) {
        let on = (sender.state == .on)
        if on {
            if let existing = topDockShelfPreferences.customStoragePath, !existing.isEmpty {
                topDockShelfPreferences.usesCustomStorageDirectory = true
                migrateShelfStorageIfNeeded(to: URL(fileURLWithPath: existing, isDirectory: true))
            } else {
                chooseShelfCustomStorageDirectory()
            }
        } else {
            topDockShelfPreferences.usesCustomStorageDirectory = false
            migrateShelfStorageIfNeeded(to: ClipboardHistoryStore.defaultDirectory())
        }
    }

    @objc func chooseShelfCustomStorageDirectory() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择此目录"
        panel.message = "选择暂存坞数据的自定义存储位置（现有数据会自动复制过去，原数据保留）"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard response == .OK, let url = panel.url else {
                    if self.topDockShelfPreferences.customStoragePath == nil {
                        self.topDockShelfPreferences.usesCustomStorageDirectory = false
                    }
                    self.refreshShelfStorageSummaryIfLoaded()
                    return
                }
                self.topDockShelfPreferences.customStoragePath = url.path
                self.topDockShelfPreferences.usesCustomStorageDirectory = true
                self.migrateShelfStorageIfNeeded(to: url)
            }
        }
    }

    func migrateShelfStorageIfNeeded(to destination: URL) {
        let store = resolveShelfStore()
        do {
            try store.migrateStorage(to: destination)
            notifyTopDockShelfChanged(reloadStore: true)
            refreshShelfStorageSummaryIfLoaded()
            presentFeedback("已更新存储位置", style: .success)
        } catch {
            refreshShelfStorageSummaryIfLoaded()
            presentFeedback("切换失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
        }
    }

    @objc func shelfBlacklistEdited() {
        guard let raw = shelfBlacklistRow?.field.stringValue else { return }
        let separators = CharacterSet(charactersIn: ",，;\n")
        let keywords = raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        topDockShelfPreferences.blacklistKeywords = keywords
        notifyTopDockShelfChanged()
    }

    @objc func exportShelfBackup() {
        guard let window = view.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "anShot-暂存坞备份.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                do {
                    try self.resolveShelfStore().exportArchive(to: url)
                    self.presentFeedback("已导出暂存坞备份", style: .success)
                } catch {
                    self.presentFeedback("导出失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
                }
            }
        }
    }

    @objc func importShelfBackup() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                do {
                    let count = try self.resolveShelfStore().importArchive(from: url, replaceExisting: false)
                    self.notifyTopDockShelfChanged(reloadStore: true)
                    self.refreshShelfStorageSummaryIfLoaded()
                    self.presentFeedback("已导入 \(count) 条记录", style: .success)
                } catch {
                    self.presentFeedback("导入失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
                }
            }
        }
    }

    @objc func emptyShelfTrash() {
        resolveShelfStore().emptyTrash()
        notifyTopDockShelfChanged(reloadStore: true)
        refreshShelfStorageSummaryIfLoaded()
        presentFeedback("已清空回收站", style: .success)
    }

    @objc func clearAllShelfData() {
        let alert = NSAlert()
        alert.messageText = "清除所有暂存坞数据？"
        alert.informativeText = "此操作将永久删除全部历史记录、置顶、收藏、自定义分组、回收站及缓存图片，且不可恢复。"
        alert.alertStyle = .critical
        alert.addButton(withTitle: "全部清除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        resolveShelfStore().clearAllDataPermanently()
        notifyTopDockShelfChanged(reloadStore: true)
        refreshShelfStorageSummaryIfLoaded()
        presentFeedback("已清除全部暂存坞数据", style: .success)
    }

}
