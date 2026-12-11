//
//  SettingsViewController+ShortcutsAndGeneral.swift
//  AnShotUI
//
//  设置窗口分页：快捷键、直达入口与外观/语言/启动。
//

import AppKit
import ApplicationServices
import AnShotCapture
import AnShotCore
import UniformTypeIdentifiers

@MainActor
extension SettingsViewController {

    // MARK: 快捷键卡片

    func makeShortcutCard() -> SettingsCardView {
        let rows: [NSView] = [makeShortcutRecorderRow(), makeShortcutMessageLabel()]

        let content = NSStackView(views: rows)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        for row in rows {
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }

        return SettingsCardView(
            symbolName: "command",
            title: "核心快捷键",
            accentColor: SettingsPage.shortcuts.badgeColor,
            content: content
        )
    }

    // MARK: 直达入口卡片

    func makeDirectActionCard() -> SettingsCardView {
        var actionRows = Self.intentShortcutActions.map { makeIntentShortcutRow($0) }
        // 把「收起 / 展开全部固定截图」全局热键同步收口进快捷键页，避免用户在此页找不到第 8 项全局热键。
        actionRows.append(makeShortcutsPagePinToggleRow())
        let msgLabel = makeIntentShortcutMessageLabel()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        for (idx, row) in actionRows.enumerated() {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if idx < actionRows.count - 1 {
                let divider = SettingsRowDivider()
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        stack.addArrangedSubview(msgLabel)
        msgLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let resetAllBtn = SettingsPushButton(
            title: "恢复直达默认",
            target: self,
            action: #selector(resetAllIntentShortcuts)
        )

        refreshShortcutRowButtonStates()
        return SettingsCardView(
            symbolName: "bolt.horizontal.fill",
            title: "直达入口",
            accentColor: SettingsPage.shortcuts.badgeColor,
            trailingAccessory: resetAllBtn,
            content: stack
        )
    }

    /// 快捷键页中的「收起 / 展开全部固定截图」行：与固定截图页的热键录制器双向同步。
    func makeShortcutsPagePinToggleRow() -> NSView {
        let recorder = ShortcutRecorderView(shortcut: settings.optionalShortcut(for: .pinToggle))
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorder.willBeginRecording = { [weak self] in
            guard let self else { return false }
            return self.shortcutHost?.suspendPinToggleShortcut() ?? false
        }
        recorder.didEndRecording = { [weak self] in
            guard let self else { return }
            if let reason = self.shortcutHost?.resumePinToggleShortcut() {
                self.setIntentMessage("原快捷键恢复失败：\(reason)")
            }
            self.refreshShortcutRowButtonStates()
        }
        recorder.commitHandler = { [weak self] candidate in
            guard let self else { return "设置窗口已关闭，请重新打开。" }
            let error = self.shortcutHost?.applyPinToggleShortcut(candidate)
            if error == nil {
                self.pinToggleRecorder?.shortcut = candidate
                self.setPinMessage(nil)
            }
            self.refreshShortcutRowButtonStates()
            return error
        }
        recorder.clearHandler = { [weak self] in
            self?.shortcutHost?.clearGlobalShortcut(for: .pinToggle)
            self?.pinToggleRecorder?.shortcut = nil
            self?.setIntentMessage(nil)
            self?.setPinMessage(nil)
            self?.refreshShortcutRowButtonStates()
        }
        recorder.onMessage = { [weak self] message in
            self?.setIntentMessage(message)
        }
        shortcutsPagePinToggleRecorder = recorder

        let nameLabel = NSTextField(labelWithString: "收起 / 展开全部固定截图")
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor

        let hintLabel = NSTextField(labelWithString: "一键临时隐藏或恢复桌面上全部固定截图")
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
        shortcutsPagePinToggleClearButton = clearButton
        shortcutsPagePinToggleResetButton = resetButton

        return makeShortcutRow(text: text, recorder: recorder, clearButton: clearButton, resetButton: resetButton)
    }

    /// 统一刷新全部快捷键行尾「清空 (⊗) / 复位 (↺)」按钮可用态：
    /// 未绑定时禁用清空按钮，已与默认值一致且无报错时禁用复位按钮，消除满屏无效亮图标。
    func refreshShortcutRowButtonStates() {
        let captureCurrent = recorder?.shortcut
        let captureDefault = settings.defaultShortcut(for: .capture)
        let hasCaptureError = !(messageLabel?.stringValue.isEmpty ?? true)
        captureClearButton?.isEnabled = (captureCurrent != nil)
        captureResetButton?.isEnabled = (captureCurrent != captureDefault) || hasCaptureError

        let hasIntentError = !(intentMessageLabel?.stringValue.isEmpty ?? true)
        for action in Self.intentShortcutActions {
            let current = intentRecorders[action]?.shortcut
            let desired = settings.defaultShortcut(for: action)
            intentClearButtons[action]?.isEnabled = (current != nil)
            intentResetButtons[action]?.isEnabled = (current != desired) || hasIntentError
        }

        let shelfCurrent = shelfToggleShortcutRecorder?.shortcut ?? intentRecorders[.toggleShelf]?.shortcut
        let shelfDefault = settings.defaultShortcut(for: .toggleShelf)
        let hasShelfShortcutError = !(shelfToggleShortcutMessageLabel?.stringValue.isEmpty ?? true)
        shelfToggleShortcutClearButton?.isEnabled = (shelfCurrent != nil)
        shelfToggleShortcutResetButton?.isEnabled = (shelfCurrent != shelfDefault) || hasShelfShortcutError || hasIntentError
        topDockPlacementPicker?.shortcutDisplayText = shelfCurrent?.displayName

        let pinCurrent = pinToggleRecorder?.shortcut ?? shortcutsPagePinToggleRecorder?.shortcut
        let pinDefault = settings.defaultShortcut(for: .pinToggle)
        let hasPinError = !(pinMessageLabel?.stringValue.isEmpty ?? true)
        pinToggleClearButton?.isEnabled = (pinCurrent != nil)
        pinToggleResetButton?.isEnabled = (pinCurrent != pinDefault) || hasPinError
        shortcutsPagePinToggleClearButton?.isEnabled = (pinCurrent != nil)
        shortcutsPagePinToggleResetButton?.isEnabled = (pinCurrent != pinDefault) || hasPinError || hasIntentError
    }

    @objc func resetAllIntentShortcuts() {
        guard confirmResetAllIntentShortcuts() else { return }
        applyDefaultIntentShortcuts()
    }

    #if DEBUG
    /// 供测试触发「全部恢复默认」的完整流程（含确认门禁），不依赖真实按钮点击。
    func resetAllIntentShortcutsForTesting() {
        resetAllIntentShortcuts()
    }
    #endif

    /// 「全部恢复默认」的二次确认。
    ///
    /// 这会一次性覆盖多个自定义组合键，属于难以撤销的批量操作，
    /// 必须与「重置 MCP 令牌」「重置 TCC」保持同样的确认纪律。
    /// 用户取消时返回 `false`，调用方绝不执行任何覆盖。
    func confirmResetAllIntentShortcuts() -> Bool {
        if let confirmResetShortcutsOverride {
            return confirmResetShortcutsOverride()
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "将全部直达快捷键恢复默认？"
        alert.informativeText = "这会覆盖你为窗体截图、长截图、OCR、录屏、框选/划词翻译与暂存坞自定义的组合键，并恢复为当前版本的默认方案（未设默认项将清空解绑）。"
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 逐个动作按当前架构版本恢复默认状态：有默认组合则向宿主注册，默认未绑定则清空解绑。
    func applyDefaultIntentShortcuts() {
        var firstError: String?
        for action in Self.intentShortcutActions {
            if let desired = settings.defaultShortcut(for: action) {
                if let reason = shortcutHost?.applyGlobalShortcut(desired, for: action) {
                    if firstError == nil { firstError = reason }
                } else {
                    intentRecorders[action]?.shortcut = desired
                    if action == .toggleShelf {
                        shelfToggleShortcutRecorder?.shortcut = desired
                    }
                }
            } else {
                shortcutHost?.clearGlobalShortcut(for: action)
                intentRecorders[action]?.shortcut = nil
                if action == .toggleShelf {
                    shelfToggleShortcutRecorder?.shortcut = nil
                }
            }
        }
        setIntentMessage(firstError)
        setShelfShortcutMessage(nil)
        refreshShortcutRowButtonStates()
    }

    func makeIntentShortcutRow(_ action: GlobalShortcutAction) -> NSView {
        let recorder = ShortcutRecorderView(shortcut: settings.optionalShortcut(for: action))
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorder.willBeginRecording = { [weak self] in
            guard let self else { return false }
            return self.shortcutHost?.suspendGlobalShortcut(for: action) ?? false
        }
        recorder.didEndRecording = { [weak self] in
            guard let self else { return }
            if let reason = self.shortcutHost?.resumeGlobalShortcut(for: action) {
                self.setIntentMessage("原快捷键恢复失败：\(reason)")
            }
            self.refreshShortcutRowButtonStates()
        }
        recorder.commitHandler = { [weak self] candidate in
            guard let self else { return "设置窗口已关闭，请重新打开。" }
            let error = self.shortcutHost?.applyGlobalShortcut(candidate, for: action)
            if error == nil, action == .toggleShelf {
                self.shelfToggleShortcutRecorder?.shortcut = candidate
                self.setShelfShortcutMessage(nil)
            }
            self.refreshShortcutRowButtonStates()
            return error
        }
        recorder.clearHandler = { [weak self] in
            self?.shortcutHost?.clearGlobalShortcut(for: action)
            if action == .toggleShelf {
                self?.shelfToggleShortcutRecorder?.shortcut = nil
                self?.setShelfShortcutMessage(nil)
            }
            self?.setIntentMessage(nil)
            self?.refreshShortcutRowButtonStates()
        }
        recorder.onMessage = { [weak self] message in
            self?.setIntentMessage(message)
        }
        intentRecorders[action] = recorder

        let nameLabel = NSTextField(labelWithString: action.displayName)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor

        let hintLabel = NSTextField(labelWithString: action.hint)
        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = .secondaryLabelColor

        let text = NSStackView(views: [nameLabel, hintLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let idx = Self.intentShortcutActions.firstIndex(of: action) ?? 0
        let clearButton = SettingsIconButton(
            symbolName: "xmark.circle",
            toolTip: "清空并解绑该快捷键",
            target: self,
            action: #selector(clearIntentShortcut(_:))
        )
        clearButton.tag = idx
        intentClearButtons[action] = clearButton

        let resetButton = SettingsIconButton(
            symbolName: "arrow.counterclockwise",
            toolTip: "恢复默认快捷键",
            target: self,
            action: #selector(resetIntentShortcut(_:))
        )
        resetButton.tag = idx
        intentResetButtons[action] = resetButton

        return makeShortcutRow(text: text, recorder: recorder, clearButton: clearButton, resetButton: resetButton)
    }

    func makeIntentShortcutMessageLabel() -> NSView {
        let message = NSTextField(labelWithString: "")
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 3
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        intentMessageLabel = message
        return message
    }

    func setIntentMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            intentMessageLabel?.stringValue = ""
            intentMessageLabel?.isHidden = true
            return
        }
        intentMessageLabel?.stringValue = message
        intentMessageLabel?.isHidden = false
    }

    /// 截图快捷键的录制行：说明文字 + 键帽 + 轻巧图标动作。
    func makeShortcutRecorderRow() -> NSView {
        let recorder = ShortcutRecorderView(shortcut: settings.optionalShortcut(for: .capture))
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorder.willBeginRecording = { [weak self] in
            guard let self else { return false }
            return self.shortcutHost?.suspendCaptureShortcut() ?? false
        }
        recorder.didEndRecording = { [weak self] in
            guard let self else { return }
            if let reason = self.shortcutHost?.resumeCaptureShortcut() {
                self.setMessage("原快捷键恢复失败：\(reason)")
            }
            self.refreshShortcutRowButtonStates()
        }
        recorder.commitHandler = { [weak self] candidate in
            guard let self else { return "设置窗口已关闭，请重新打开。" }
            let error = self.shortcutHost?.applyCaptureShortcut(candidate)
            self.refreshShortcutRowButtonStates()
            return error
        }
        recorder.clearHandler = { [weak self] in
            self?.shortcutHost?.clearGlobalShortcut(for: .capture)
            self?.setMessage(nil)
            self?.refreshShortcutRowButtonStates()
        }
        recorder.onMessage = { [weak self] message in
            self?.setMessage(message)
        }
        self.recorder = recorder

        let nameLabel = NSTextField(labelWithString: "开始截图")
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor

        let hintLabel = NSTextField(labelWithString: "支持组合键或单键 F1–F20；录制态按 Delete 可解绑")
        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = .secondaryLabelColor

        let text = NSStackView(views: [nameLabel, hintLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let clearButton = SettingsIconButton(
            symbolName: "xmark.circle",
            toolTip: "清空并解绑截图快捷键",
            target: self,
            action: #selector(clearCaptureShortcut)
        )
        let resetButton = SettingsIconButton(
            symbolName: "arrow.counterclockwise",
            toolTip: "恢复默认快捷键",
            target: self,
            action: #selector(resetShortcut)
        )
        captureClearButton = clearButton
        captureResetButton = resetButton

        return makeShortcutRow(text: text, recorder: recorder, clearButton: clearButton, resetButton: resetButton)
    }

    func makeShortcutMessageLabel() -> NSView {
        let message = NSTextField(labelWithString: "")
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 3
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.messageLabel = message
        return message
    }

    /// 精简三段式热键行：左说明 + 右键帽胶囊 + 极简 26pt 图标动作，视觉零噪音。
    func makeShortcutRow(
        text: NSView,
        recorder: NSView,
        clearButton: NSView? = nil,
        resetButton: NSView
    ) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(text)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(recorder)
        if let clearButton {
            clearButton.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(clearButton)
        }
        row.addArrangedSubview(resetButton)

        recorder.translatesAutoresizingMaskIntoConstraints = false
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        recorder.widthAnchor.constraint(equalToConstant: 124).isActive = true
        return row
    }

    // MARK: 通用页（外观偏好与开机启动 / 系统权限与自愈）

    func makeAppearanceAndLanguageCard() -> SettingsCardView {
        // 1. 可视化迷你桌面外观主题选择卡
        let themeTitle = NSTextField(labelWithString: "外观主题")
        themeTitle.font = .systemFont(ofSize: 13, weight: .medium)
        themeTitle.textColor = .labelColor

        let picker = SettingsAppearancePicker(selected: settings.appearanceMode)
        picker.onSelect = { [weak self] mode in
            self?.settings.setAppearanceMode(mode)
        }
        appearancePicker = picker

        let themeBlock = NSStackView(views: [themeTitle, picker])
        themeBlock.orientation = .vertical
        themeBlock.alignment = .leading
        themeBlock.spacing = 5
        picker.widthAnchor.constraint(equalTo: themeBlock.widthAnchor).isActive = true

        // 2. 界面语言（明确以纯次级说明呈现，不使用状态灯胶囊避免误解为运行态）
        let langValueLabel = NSTextField(labelWithString: "简体中文（暂仅支持中文）")
        langValueLabel.font = .systemFont(ofSize: 12.5)
        langValueLabel.textColor = .secondaryLabelColor
        langValueLabel.alignment = .right
        let langRow = SettingsControlRow(
            label: "界面语言",
            control: langValueLabel
        )

        // 3. 登录自动启动（原「完成时显示轻提示」已统一收口至「通知」设置页）
        let loginRow = SettingsToggleRow(title: "登录时自动启动")
        loginRow.toggle.target = self
        loginRow.toggle.action = #selector(launchAtLoginChanged(_:))
        launchAtLoginRow = loginRow
        refreshLaunchAtLoginState()

        return SettingsCardView(
            symbolName: "paintbrush.fill",
            title: "外观、语言与启动",
            accentColor: SettingsPage.general.badgeColor,
            compactPadding: true,
            rows: [themeBlock, langRow, loginRow],
            rowSpacing: 8
        )
    }

}
