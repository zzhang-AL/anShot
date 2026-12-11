//
//  SettingsViewController+NotificationsAndSystem.swift
//  AnShotUI
//
//  设置窗口分页：通知气泡、系统权限、自动化/MCP 与导出管线。
//

import AppKit
import ApplicationServices
import AnShotCapture
import AnShotCore
import UniformTypeIdentifiers

@MainActor
extension SettingsViewController {

    // MARK: 通知页（统一管理全局气泡轻提示与屏幕内提示）

    /// 窗口内统一弹出精简反馈气泡（不撑大窗口、不受全局静默开关拦截）。
    func presentFeedback(
        _ message: String,
        style: SettingsFeedbackBubbleView.Style = .info,
        actionTitle: String? = nil,
        duration: TimeInterval? = nil,
        action: (() -> Void)? = nil
    ) {
        feedbackBubble.show(
            message,
            style: style,
            actionTitle: actionTitle,
            duration: duration,
            action: action
        )
    }

    func dismissFeedbackBubbleImmediately() {
        feedbackBubble.dismissImmediately()
    }

    #if DEBUG
    func presentFeedbackForTesting(_ message: String, style: SettingsFeedbackBubbleView.Style) {
        presentFeedback(message, style: style)
    }

    var isFeedbackBubblePresentedForTesting: Bool {
        feedbackBubble.isPresentedForTesting
    }

    var feedbackBubbleMessageForTesting: String {
        feedbackBubble.displayedMessageForTesting
    }

    func triggerNotificationPreviewForTesting() {
        previewNotificationToastClicked()
    }
    #endif

    /// 卡片 1：「全局气泡轻提示」——总开关、展示位置、停留时长、悬停暂停、可交互例外与一键预览。
    func makeGlobalToastCard() -> SettingsCardView {
        let masterRow = SettingsToggleRow(title: "启用全局气泡轻提示")
        masterRow.isOn = settings.showCompletionToast
        masterRow.toggle.target = self
        masterRow.toggle.action = #selector(showCompletionToastChanged(_:))
        toastToggleRow = masterRow

        let posPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for pos in ToastPosition.allCases {
            posPopUp.addItem(withTitle: pos.displayName)
        }
        posPopUp.target = self
        posPopUp.action = #selector(toastPositionChanged)
        posPopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        toastPositionPopUp = posPopUp
        let positionRow = SettingsControlRow(
            label: "展示位置",
            control: posPopUp
        )
        toastPositionRow = positionRow

        let durationSeg = NSSegmentedControl(
            labels: ToastDurationPreset.allCases.map(\.displayName),
            trackingMode: .selectOne,
            target: self,
            action: #selector(toastDurationPresetChanged(_:))
        )
        durationSeg.segmentStyle = .rounded
        toastDurationSegment = durationSeg
        let durationRow = SettingsControlRow(
            label: "停留时长",
            control: durationSeg
        )
        toastDurationRow = durationRow

        let pauseHoverRow = SettingsToggleRow(title: "悬停时暂停消失")
        pauseHoverRow.toggle.target = self
        pauseHoverRow.toggle.action = #selector(toastPauseOnHoverChanged(_:))
        toastPauseOnHoverRow = pauseHoverRow

        let previewHint = NSTextField(labelWithString: "修改即时生效，可预览当前位置与节奏")
        previewHint.font = .systemFont(ofSize: 11.5)
        previewHint.textColor = .secondaryLabelColor
        previewHint.lineBreakMode = .byTruncatingTail
        previewHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let resetBtn = SettingsPushButton(
            title: "恢复全部默认",
            target: self,
            action: #selector(resetNotificationDefaultsClicked)
        )
        let previewBtn = SettingsPushButton(
            title: "预览气泡效果",
            emphasis: .primary,
            target: self,
            action: #selector(previewNotificationToastClicked)
        )
        let actionBar = NSStackView(views: [previewHint, spacer, resetBtn, previewBtn])
        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 8

        let card = SettingsCardView(
            symbolName: "bubble.left.and.text.bubble.right.fill",
            title: "全局气泡轻提示",
            accentColor: SettingsPage.notifications.badgeColor,
            compactPadding: true,
            rows: [masterRow, positionRow, durationRow, pauseHoverRow, actionBar],
            rowSpacing: 6
        )
        refreshNotificationControls()
        return card
    }

    /// 卡片 2：「按场景管理通知」——精准控制 4 大业务场景气泡与静默时的两项兜底例外。
    func makeNotificationCategoriesCard() -> SettingsCardView {
        let captureRow = SettingsToggleRow(title: "截图、标注与固定截图")
        captureRow.toggle.target = self
        captureRow.toggle.action = #selector(toastCatCaptureChanged(_:))
        toastCatCaptureRow = captureRow

        let recordingRow = SettingsToggleRow(title: "录屏与演播室")
        recordingRow.toggle.target = self
        recordingRow.toggle.action = #selector(toastCatRecordingChanged(_:))
        toastCatRecordingRow = recordingRow

        let shelfRow = SettingsToggleRow(title: "暂存坞与多端同步")
        shelfRow.toggle.target = self
        shelfRow.toggle.action = #selector(toastCatShelfChanged(_:))
        toastCatShelfRow = shelfRow

        let updatesRow = SettingsToggleRow(title: "更新与系统提醒")
        updatesRow.toggle.target = self
        updatesRow.toggle.action = #selector(toastCatUpdatesChanged(_:))
        toastCatUpdatesRow = updatesRow

        let categoryGrid = SettingsTwoColumnGrid(items: [captureRow, recordingRow, shelfRow, updatesRow])

        // 两项静默兜底例外并列归位至场景治理卡；去除冗余问号后标题完整展示绝不截断。
        let actionableRow = SettingsToggleRow(title: "静默时显示带按钮提示")
        actionableRow.toggle.target = self
        actionableRow.toggle.action = #selector(toastAlwaysActionableChanged(_:))
        toastAlwaysActionableRow = actionableRow

        let warningsRow = SettingsToggleRow(title: "静默时显示错误与警告")
        warningsRow.toggle.target = self
        warningsRow.toggle.action = #selector(toastAlwaysWarningsChanged(_:))
        toastAlwaysWarningsRow = warningsRow

        let exceptionGrid = SettingsTwoColumnGrid(items: [actionableRow, warningsRow])

        let card = SettingsCardView(
            symbolName: "slider.horizontal.3",
            title: "按场景管理通知",
            accentColor: SettingsPage.notifications.badgeColor,
            compactPadding: true,
            rows: [categoryGrid, exceptionGrid],
            rowSpacing: 6
        )
        refreshNotificationControls()
        return card
    }

    /// 卡片 3：「屏幕内操作提示」——收口原分散在截图页的覆盖层快捷提示与录屏边界框开关。
    func makeInScreenHintsCard() -> SettingsCardView {
        let shortcutHintRow = SettingsToggleRow(title: "截图覆盖层快捷提示")
        shortcutHintRow.isOn = settings.showOverlayShortcutHint
        shortcutHintRow.toggle.target = self
        shortcutHintRow.toggle.action = #selector(showOverlayShortcutHintChanged(_:))
        overlayShortcutHintToggleRow = shortcutHintRow

        let recFrameRow = SettingsToggleRow(title: "录屏边界提示框")
        recFrameRow.isOn = settings.recordingShowRegionFrame
        recFrameRow.toggle.target = self
        recFrameRow.toggle.action = #selector(recordingShowRegionFrameChanged(_:))
        recordingFrameToggleRow = recFrameRow

        let grid = SettingsTwoColumnGrid(items: [shortcutHintRow, recFrameRow])

        return SettingsCardView(
            symbolName: "macwindow.badge.plus",
            title: "屏幕内操作提示",
            accentColor: SettingsPage.notifications.badgeColor,
            compactPadding: true,
            rows: [grid],
            rowSpacing: 6
        )
    }

    func refreshNotificationControls() {
        let masterOn = settings.showCompletionToast
        toastToggleRow?.isOn = masterOn

        if let posIdx = ToastPosition.allCases.firstIndex(of: settings.toastPosition) {
            toastPositionPopUp?.selectItem(at: posIdx)
        }
        if let durIdx = ToastDurationPreset.allCases.firstIndex(of: settings.toastDurationPreset) {
            toastDurationSegment?.selectedSegment = durIdx
        }

        toastPauseOnHoverRow?.isOn = settings.toastPauseOnHover
        toastAlwaysActionableRow?.isOn = settings.toastAlwaysShowActionable
        toastAlwaysWarningsRow?.isOn = settings.toastAlwaysShowWarningsAndErrors

        toastCatCaptureRow?.isOn = settings.toastCaptureAndEditEnabled
        toastCatRecordingRow?.isOn = settings.toastRecordingAndStudioEnabled
        toastCatShelfRow?.isOn = settings.toastShelfAndSyncEnabled
        toastCatUpdatesRow?.isOn = settings.toastUpdatesAndSystemEnabled

        // 关闭总开关时统一联动禁用并淡化样式与 4 项场景分类开关，保留两项静默例外独立生效。
        toastPositionPopUp?.isEnabled = masterOn
        toastPositionRow?.alphaValue = masterOn ? 1.0 : 0.52
        toastDurationSegment?.isEnabled = masterOn
        toastDurationRow?.alphaValue = masterOn ? 1.0 : 0.52
        toastPauseOnHoverRow?.toggle.isEnabled = masterOn
        toastPauseOnHoverRow?.alphaValue = masterOn ? 1.0 : 0.52

        for row in [toastCatCaptureRow, toastCatRecordingRow, toastCatShelfRow, toastCatUpdatesRow] {
            row?.toggle.isEnabled = masterOn
            row?.alphaValue = masterOn ? 1.0 : 0.58
        }

        recordingFrameToggleRow?.isOn = settings.recordingShowRegionFrame
        overlayShortcutHintToggleRow?.isOn = settings.showOverlayShortcutHint
    }

    func makePermissionsCard() -> SettingsCardView {
        // 三行权限各自带一个直达按钮：它们对应三个**不同的**系统设置子面板。
        // 旧设计整张卡片只有一个「打开系统设置」且永远跳屏幕录制，
        // 麦克风/辅助功能用户点进去只会看到一个与问题无关的列表。
        func makeStatusRow(
            title: String,
            subtitle: String,
            actionTitle: String,
            action: Selector
        ) -> (row: NSStackView, pill: SettingsStatusPill, button: SettingsPushButton) {
            let name = NSTextField(labelWithString: title)
            name.font = .systemFont(ofSize: 13, weight: .medium)
            name.textColor = .labelColor

            let sub = NSTextField(labelWithString: subtitle)
            sub.font = .systemFont(ofSize: 11.5)
            sub.textColor = .secondaryLabelColor

            let textStack = NSStackView(views: [name, sub])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2
            textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let pill = SettingsStatusPill()
            pill.setContentHuggingPriority(.required, for: .horizontal)
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)

            let button = SettingsPushButton(
                title: actionTitle,
                emphasis: .secondary,
                target: self,
                action: action
            )
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            // 统一行尾按钮最小宽度，确保 3 行权限状态胶囊右缘垂直精准对齐。
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let row = NSStackView(views: [textStack, spacer, pill, button])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            return (row, pill, button)
        }

        // 行尾多了一个直达按钮，说明文字相应收紧，避免卡片默认宽度下被截断。
        let (screenRow, screenPill, screenButton) = makeStatusRow(
            title: "屏幕与系统音频录制",
            subtitle: "截图、长截图与录屏必需的核心权限",
            actionTitle: "打开设置",
            action: #selector(openScreenRecordingPermissionSettings)
        )
        let (micRow, micPill, micButton) = makeStatusRow(
            title: "麦克风",
            subtitle: "仅在录屏勾选旁白收音时按需使用",
            actionTitle: "打开设置",
            action: #selector(requestOrOpenMicrophonePermissionSettings)
        )
        let (axRow, axPill, axButton) = makeStatusRow(
            title: "辅助功能",
            subtitle: "长截图自动翻页、划词翻译与控件吸附",
            actionTitle: "去授权",
            action: #selector(openAccessibilityPermissionSettings)
        )
        screenPermPill = screenPill
        micPermPill = micPill
        axPermPill = axPill
        screenPermissionButton = screenButton
        micPermissionButton = micButton
        axPermissionButton = axButton

        let refreshBtn = SettingsPushButton(
            title: "刷新状态",
            target: self,
            action: #selector(refreshPermissionsClicked)
        )
        let repairBtn = SettingsPushButton(
            title: "重置录屏授权…",
            emphasis: .destructive,
            target: self,
            action: #selector(resetTCCScreenCapturePermission)
        )
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let btnRow = NSStackView(views: [refreshBtn, spacer, repairBtn])
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 8

        let hint = NSTextField(labelWithString: "若已勾选屏幕录制仍无法截图，可重置该项授权记录后重新勾选。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail

        let actionBlock = NSStackView(views: [btnRow, hint])
        actionBlock.orientation = .vertical
        actionBlock.alignment = .leading
        actionBlock.spacing = 5
        btnRow.widthAnchor.constraint(equalTo: actionBlock.widthAnchor).isActive = true
        hint.widthAnchor.constraint(equalTo: actionBlock.widthAnchor).isActive = true

        refreshPermissionStatusLabels()
        return SettingsCardView(
            symbolName: "lock.shield.fill",
            title: "系统权限与修复",
            accentColor: SettingsPage.general.badgeColor,
            compactPadding: true,
            rows: [screenRow, micRow, axRow, actionBlock],
            rowSpacing: 7
        )
    }

    /// 卡片 3：「AI 与自动化（MCP）」——合并原安全与接入指南两张重卡并默认折叠高级细节，让通用页完整落入首屏。
    func makeAutomationAndAgentCard() -> SettingsCardView {
        let security = AutomationSecuritySettings.shared

        let enabledRow = SettingsToggleRow(title: "允许 MCP 与自动化后台服务")
        enabledRow.isOn = security.isAutomationEnabled
        enabledRow.toggle.target = self
        enabledRow.toggle.action = #selector(automationEnabledChanged(_:))
        automationEnabledToggleRow = enabledRow

        let toggleBtn = NSButton(
            title: "▸ 展开安全配置与 AI 接入指南（Claude Code / Cursor / Codex）",
            target: self,
            action: #selector(toggleAutomationGuideSection)
        )
        toggleBtn.isBordered = false
        toggleBtn.alignment = .left
        toggleBtn.font = .systemFont(ofSize: 12, weight: .medium)
        toggleBtn.contentTintColor = .secondaryLabelColor
        automationGuideToggleButton = toggleBtn

        // ── 折叠区 1：安全开关与令牌管理
        let summaryDesc = NSTextField(wrappingLabelWithString:
            "通过本地私有协议为 AI 助手提供截屏、离线文字识别与窗口控件识别（AX），直接复用 anShot 权限。"
        )
        summaryDesc.font = .systemFont(ofSize: 11.5)
        summaryDesc.textColor = .secondaryLabelColor

        let tokenRow = SettingsToggleRow(
            title: "要求访问令牌（ANSHOT_MCP_TOKEN）",
            help: SettingsHelpCatalog.detail(for: "general.automation.token")
        )
        tokenRow.isOn = security.requireAccessToken
        tokenRow.toggle.target = self
        tokenRow.toggle.action = #selector(automationRequireTokenChanged(_:))
        automationRequireTokenToggleRow = tokenRow

        let privacyRow = SettingsToggleRow(title: "自动屏蔽密码管理器等敏感隐私窗口")
        privacyRow.isOn = security.protectSensitiveWindows
        privacyRow.toggle.target = self
        privacyRow.toggle.action = #selector(automationProtectSensitiveChanged(_:))
        automationProtectSensitiveToggleRow = privacyRow

        let tokenStatus = NSTextField(labelWithString: "")
        tokenStatus.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        tokenStatus.textColor = .secondaryLabelColor
        tokenStatus.lineBreakMode = .byTruncatingMiddle
        tokenStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        automationTokenStatusLabel = tokenStatus

        let copyTokenBtn = SettingsPushButton(
            title: "复制令牌",
            target: self,
            action: #selector(copyAutomationTokenClicked)
        )
        let regenBtn = SettingsPushButton(
            title: "重置令牌",
            emphasis: .destructive,
            target: self,
            action: #selector(regenerateAutomationTokenClicked)
        )
        let tokenSpacer = NSView()
        tokenSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tokenBtnRow = NSStackView(views: [copyTokenBtn, tokenSpacer, regenBtn])
        tokenBtnRow.orientation = .horizontal
        tokenBtnRow.alignment = .centerY
        tokenBtnRow.spacing = 8

        let secHint = NSTextField(wrappingLabelWithString: "本地私有连接默认验证同签名身份，配合访问令牌与敏感窗口屏蔽保护隐私。")
        secHint.font = .systemFont(ofSize: 11)
        secHint.textColor = .tertiaryLabelColor

        // ── 折叠区 2：MCP 配置片段与 Skill 引导
        let midDivider = SettingsRowDivider()

        let mcpTitle = NSTextField(labelWithString: "MCP 客户端配置片段")
        mcpTitle.font = .systemFont(ofSize: 12.5, weight: .semibold)
        mcpTitle.textColor = .labelColor

        let previewLabel = NSTextField(wrappingLabelWithString: "")
        previewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.isSelectable = true
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        automationMCPConfigPreviewLabel = previewLabel

        let codeBox = ThemedSurfaceView(kind: .inset, cornerRadius: 8)
        codeBox.translatesAutoresizingMaskIntoConstraints = false
        codeBox.addSubview(previewLabel)
        NSLayoutConstraint.activate([
            previewLabel.topAnchor.constraint(equalTo: codeBox.topAnchor, constant: 9),
            previewLabel.bottomAnchor.constraint(equalTo: codeBox.bottomAnchor, constant: -9),
            previewLabel.leadingAnchor.constraint(equalTo: codeBox.leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(equalTo: codeBox.trailingAnchor, constant: -10),
        ])

        let copyMCPBtn = SettingsPushButton(
            title: "复制 MCP JSON 配置",
            emphasis: .primary,
            target: self,
            action: #selector(copyAutomationMCPSnippetClicked)
        )
        let mcpGuideBtn = SettingsPushButton(
            title: "查看使用说明",
            target: self,
            action: #selector(showMCPGuideAlertClicked)
        )
        let mcpBtnRow = NSStackView(views: [copyMCPBtn, mcpGuideBtn])
        mcpBtnRow.orientation = .horizontal
        mcpBtnRow.alignment = .centerY
        mcpBtnRow.spacing = 8

        let skillDivider = SettingsRowDivider()

        let skillTitle = NSTextField(labelWithString: "Agent Skill 引导（anshot-screenshot）")
        skillTitle.font = .systemFont(ofSize: 12.5, weight: .semibold)
        skillTitle.textColor = .labelColor

        let skillDesc = NSTextField(wrappingLabelWithString:
            "内置说明文档帮助 AI 按场景选用截屏、离线文字识别或窗口控件识别。anShot 绝不静默修改外部目录，仅在您手动确认后写入。"
        )
        skillDesc.font = .systemFont(ofSize: 11.5)
        skillDesc.textColor = .secondaryLabelColor

        let previewSkillBtn = SettingsPushButton(
            title: "查看 / 复制 Skill",
            target: self,
            action: #selector(showAgentSkillPreviewClicked)
        )
        let installSkillBtn = SettingsPushButton(
            title: "安装到指定目录…",
            target: self,
            action: #selector(installAgentSkillWithConfirmationClicked)
        )
        let skillBtnRow = NSStackView(views: [previewSkillBtn, installSkillBtn])
        skillBtnRow.orientation = .horizontal
        skillBtnRow.alignment = .centerY
        skillBtnRow.spacing = 8

        let detailStack = NSStackView(views: [
            summaryDesc, tokenRow, privacyRow, tokenStatus, tokenBtnRow, secHint,
            midDivider, mcpTitle, codeBox, mcpBtnRow,
            skillDivider, skillTitle, skillDesc, skillBtnRow,
        ])
        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 9
        detailStack.isHidden = !isAutomationGuideExpanded
        detailStack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [summaryDesc, tokenRow, privacyRow, tokenStatus, tokenBtnRow, secHint, midDivider, mcpTitle, codeBox, skillDivider, skillTitle, skillDesc] as [NSView] {
            sub.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
        }
        automationGuideContentStack = detailStack

        refreshAutomationControls()
        refreshAutomationTokenStatusLabel()
        return SettingsCardView(
            symbolName: "sparkles.rectangle.stack",
            title: "AI 与自动化（MCP）",
            accentColor: SettingsPage.general.badgeColor,
            compactPadding: true,
            rows: [enabledRow, toggleBtn, detailStack],
            rowSpacing: 6,
            showsDividers: false
        )
    }

    @objc func toggleAutomationGuideSection() {
        isAutomationGuideExpanded.toggle()
        automationGuideContentStack?.isHidden = !isAutomationGuideExpanded
        automationGuideToggleButton?.title = isAutomationGuideExpanded
            ? "▾ 收起安全配置与 AI 接入指南"
            : "▸ 展开安全配置与 AI 接入指南（Claude Code / Cursor / Codex）"
    }

    func refreshAutomationControls() {
        let on = AutomationSecuritySettings.shared.isAutomationEnabled
        automationEnabledToggleRow?.isOn = on
        for row in [automationRequireTokenToggleRow, automationProtectSensitiveToggleRow] {
            row?.toggle.isEnabled = on
            row?.alphaValue = on ? 1.0 : 0.56
        }
    }

    func buildAutomationMCPConfigSnippet(includeTokenSecret: Bool) -> String {
        let security = AutomationSecuritySettings.shared
        let execPath = Bundle.main.executablePath ?? "/Applications/anShot.app/Contents/MacOS/anShot"
        if security.requireAccessToken {
            let tokenText: String
            if includeTokenSecret, let token = try? security.ensureAccessToken() {
                tokenText = token
            } else if let existing = security.currentAccessToken(), existing.count >= 16 {
                tokenText = "\(existing.prefix(11))••••••••\(existing.suffix(4))"
            } else {
                tokenText = "<点击复制自动生成>"
            }
            return """
            {
              "mcpServers": {
                "anshot": {
                  "command": "\(execPath)",
                  "args": ["--mcp"],
                  "env": { "ANSHOT_MCP_TOKEN": "\(tokenText)" }
                }
              }
            }
            """
        }
        return """
        {
          "mcpServers": {
            "anshot": {
              "command": "\(execPath)",
              "args": ["--mcp"]
            }
          }
        }
        """
    }

    func refreshAutomationMCPPreview() {
        automationMCPConfigPreviewLabel?.stringValue = buildAutomationMCPConfigSnippet(includeTokenSecret: false)
    }

    func refreshAutomationTokenStatusLabel() {
        let security = AutomationSecuritySettings.shared
        guard let token = security.currentAccessToken(), token.count >= 16 else {
            automationTokenStatusLabel?.stringValue = security.requireAccessToken
                ? "当前令牌：未生成（点击「复制令牌」自动生成）"
                : "当前令牌：未启用强制令牌校验（可随时开启并复制）"
            refreshAutomationMCPPreview()
            return
        }
        let prefix = token.prefix(11)
        let suffix = token.suffix(4)
        let stateHint = security.requireAccessToken ? "已启用强制校验" : "已生成，未强制校验"
        automationTokenStatusLabel?.stringValue = "当前令牌：\(prefix)••••••••\(suffix) · \(stateHint)"
        refreshAutomationMCPPreview()
    }

    func makeOverlayShortcutReferenceCard() -> SettingsCardView {
        let items: [([String], String)] = [
            (["Space", "Tab"], "切换独立窗体模式 / 穿透选择光标下叠放窗口"),
            (["↑↓←→", "⌥+方向键"], "1px 移动选区 / 调整宽高（按住 ⇧ 步进 5px/10px）"),
            (["Space+拖拽", "⇧+拖拽"], "整体平移选区 / 锁定当前宽高比等比缩放"),
            (["C", "⇧C"], "复制放大镜采样 HEX 色值 / RGB 色值"),
            (["R", "O", "A", "P"], "矩形 / 椭圆 / 箭头 / 画笔"),
            (["H", "T", "M", "N"], "荧光笔 / 文字 / 马赛克 / 编号"),
            (["滚轮", "⌘Z", "⇧⌘Z"], "即时调节粗细与字号 / 撤销与重做"),
            (["Enter", "⌘S", "⌥+保存", "⌘P"], "复制 / 静默保存 / 另存为 / 固定截图"),
        ]
        var rows: [NSView] = []
        for (badges, desc) in items {
            let keyStack = NSStackView()
            keyStack.orientation = .horizontal
            keyStack.alignment = .centerY
            keyStack.spacing = 4
            keyStack.setContentHuggingPriority(.required, for: .horizontal)
            for badge in badges {
                keyStack.addArrangedSubview(makeMiniKeycapBadge(badge))
            }

            let dLabel = NSTextField(wrappingLabelWithString: desc)
            dLabel.font = .systemFont(ofSize: 11.5)
            dLabel.textColor = .secondaryLabelColor
            dLabel.alignment = .right
            dLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let line = NSStackView(views: [keyStack, spacer, dLabel])
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = 10
            rows.append(line)
        }
        return SettingsCardView(
            symbolName: "keyboard.fill",
            title: "覆盖层内快捷键速查",
            accentColor: SettingsPage.shortcuts.badgeColor,
            rows: rows,
            rowSpacing: 8
        )
    }

    /// 立体小键帽徽章（用于覆盖层快捷键速查表）。
    func makeMiniKeycapBadge(_ text: String) -> NSView {
        let container = ThemedSurfaceView(kind: .inset, cornerRadius: 5)
        container.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
        ])
        return container
    }

    func makeExportPipelineCard() -> SettingsCardView {
        let formatPop = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in ExportFormatOption.allCases {
            formatPop.addItem(withTitle: option.displayName)
        }
        if let idx = ExportFormatOption.allCases.firstIndex(of: settings.exportFormat) {
            formatPop.selectItem(at: idx)
        }
        formatPop.target = self
        formatPop.action = #selector(exportFormatChanged(_:))
        formatPop.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        exportFormatPopUp = formatPop
        let formatRow = SettingsControlRow(
            label: "默认保存格式",
            control: formatPop
        )

        let slider = NSSlider(value: settings.exportQuality, minValue: 0.1, maxValue: 1.0, target: self, action: #selector(exportQualityChanged(_:)))
        slider.isContinuous = true
        exportQualitySlider = slider
        let valLabel = NSTextField(labelWithString: "\(Int((settings.exportQuality * 100).rounded()))%")
        valLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        valLabel.textColor = .secondaryLabelColor
        valLabel.alignment = .right
        exportQualityValueLabel = valLabel

        let qualityBox = NSStackView(views: [slider, valLabel])
        qualityBox.orientation = .horizontal
        qualityBox.alignment = .centerY
        qualityBox.spacing = 8
        slider.widthAnchor.constraint(equalToConstant: 146).isActive = true
        valLabel.widthAnchor.constraint(equalToConstant: 68).isActive = true
        let qualityRow = SettingsControlRow(
            label: "JPEG / HEIC 压缩质量",
            control: qualityBox
        )
        exportQualityRow = qualityRow

        let oxiRow = SettingsToggleRow(title: "自动无损压缩 PNG")
        oxiRow.isOn = settings.pngLosslessOptimize
        oxiRow.toggle.target = self
        oxiRow.toggle.action = #selector(pngLosslessOptimizeChanged(_:))
        pngOptimizeRow = oxiRow

        let tiffRow = SettingsToggleRow(
            title: "剪贴板兼容旧应用 (TIFF)",
            help: SettingsHelpCatalog.detail(for: "save.tiff")
        )
        tiffRow.isOn = settings.pasteboardLazyTIFF
        tiffRow.toggle.target = self
        tiffRow.toggle.action = #selector(pasteboardLazyTIFFChanged(_:))
        lazyTIFFRow = tiffRow

        // 两个导出开关并排：宽窗双列、窄窗单列的呼吸感胶囊。
        let compactToggles = SettingsTwoColumnGrid(items: [oxiRow, tiffRow])

        refreshExportFormatControls()
        return SettingsCardView(
            symbolName: "doc.zipper",
            title: "导出格式、无损压缩与剪贴板",
            accentColor: SettingsPage.save.badgeColor,
            rows: [formatRow, qualityRow, compactToggles]
        )
    }

    /// 刷新三行权限徽章与麦克风按钮文案。
    ///
    /// 由窗口的 `windowDidBecomeKey` 与 `NSApplication.didBecomeActiveNotification`
    /// 共同驱动：用户去系统设置授权后切回来，必须立刻看到最新状态，
    /// 而不是对着过期徽章再去点一次「刷新状态」。
    func refreshPermissionStatusLabels() {
        let screenGranted = ScreenCapturePermissionService().current() == .granted
        screenPermPill?.render(
            text: screenGranted ? "已授权" : "尚未授权",
            tone: screenGranted ? .success : .warning
        )
        let screenButtonTitle = screenGranted ? "打开设置" : "去授权"
        if screenPermissionButton?.title != screenButtonTitle {
            screenPermissionButton?.title = screenButtonTitle
        }

        let micStatus = MicrophonePermission.status
        micPermPill?.render(
            text: SettingsWindowController.microphonePermissionText(for: micStatus),
            tone: Self.microphonePermissionTone(for: micStatus)
        )
        // 只有 `.notDetermined` 还能触发系统授权弹窗；其余状态系统不会再问，
        // 按钮必须改为引导去系统设置，否则用户会反复点一个无效按钮。
        let micButtonTitle = micStatus == .notDetermined ? "请求授权" : "打开设置"
        if micPermissionButton?.title != micButtonTitle {
            micPermissionButton?.title = micButtonTitle
        }

        let axGranted = SystemElementDetector().hasAccessibilityPermission
        axPermPill?.render(
            text: axGranted ? "已授权" : "未授权（可选）",
            tone: axGranted ? .success : .neutral
        )
        let axButtonTitle = axGranted ? "打开设置" : "去授权"
        if axPermissionButton?.title != axButtonTitle {
            axPermissionButton?.title = axButtonTitle
        }
        refreshTranslationAXBanner()
    }

    /// 麦克风四态 → 徽章语义色：只有已授权是成功色，
    /// 未询问是中性色（不是错误），被拒/受限需要用户处理，用警示色。
    static func microphonePermissionTone(
        for status: MicrophonePermission.Status
    ) -> SettingsStatusPill.Tone {
        switch status {
        case .granted:          return .success
        case .notDetermined:    return .neutral
        case .denied, .restricted: return .warning
        }
    }

    func refreshExportFormatControls() {
        if let idx = ExportFormatOption.allCases.firstIndex(of: settings.exportFormat) {
            exportFormatPopUp?.selectItem(at: idx)
        }
        let supportsQuality = settings.exportFormat.supportsQuality
        exportQualitySlider?.doubleValue = settings.exportQuality
        exportQualitySlider?.isEnabled = supportsQuality
        exportQualityRow?.alphaValue = supportsQuality ? 1.0 : 0.48
        exportQualityValueLabel?.stringValue = supportsQuality
            ? "\(Int((settings.exportQuality * 100).rounded()))%"
            : "无损不适用"
        exportQualityValueLabel?.textColor = supportsQuality ? .labelColor : .tertiaryLabelColor
        pngOptimizeRow?.isOn = settings.pngLosslessOptimize
        lazyTIFFRow?.isOn = settings.pasteboardLazyTIFF
    }

    @objc func showCompletionToastChanged(_ sender: NSSwitch) {
        settings.setShowCompletionToast(sender.state == .on)
        refreshNotificationControls()
    }

    @objc func toastPositionChanged() {
        guard let popUp = toastPositionPopUp else { return }
        let idx = popUp.indexOfSelectedItem
        guard ToastPosition.allCases.indices.contains(idx) else { return }
        settings.setToastPosition(ToastPosition.allCases[idx])
    }

    @objc func toastDurationPresetChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard ToastDurationPreset.allCases.indices.contains(idx) else { return }
        settings.setToastDurationPreset(ToastDurationPreset.allCases[idx])
    }

    @objc func toastPauseOnHoverChanged(_ sender: NSSwitch) {
        settings.setToastPauseOnHover(sender.state == .on)
    }

    @objc func toastAlwaysActionableChanged(_ sender: NSSwitch) {
        settings.setToastAlwaysShowActionable(sender.state == .on)
    }

    @objc func toastAlwaysWarningsChanged(_ sender: NSSwitch) {
        settings.setToastAlwaysShowWarningsAndErrors(sender.state == .on)
    }

    @objc func toastCatCaptureChanged(_ sender: NSSwitch) {
        settings.setToastCategory(.captureAndEdit, enabled: sender.state == .on)
    }

    @objc func toastCatRecordingChanged(_ sender: NSSwitch) {
        settings.setToastCategory(.recordingAndStudio, enabled: sender.state == .on)
    }

    @objc func toastCatShelfChanged(_ sender: NSSwitch) {
        settings.setToastCategory(.shelfAndSync, enabled: sender.state == .on)
    }

    @objc func toastCatUpdatesChanged(_ sender: NSSwitch) {
        settings.setToastCategory(.updatesAndSystem, enabled: sender.state == .on)
    }

    @objc func previewNotificationToastClicked() {
        settings.applyNotificationSettingsToPresenter()
        ToastPresenter.show(
            "气泡轻提示预览 · \(settings.toastPosition.displayName)",
            on: view.window?.screen,
            tone: .success,
            category: .general,
            force: true
        )
    }

    @objc func resetNotificationDefaultsClicked() {
        settings.resetNotificationSettingsToDefaults()
        refreshNotificationControls()
        presentFeedback("已恢复默认通知设置", style: .success)
    }

    @objc func recordingShowRegionFrameChanged(_ sender: NSSwitch) {
        settings.setRecordingShowRegionFrame(sender.state == .on)
    }

    @objc func showOverlayShortcutHintChanged(_ sender: NSSwitch) {
        settings.setShowOverlayShortcutHint(sender.state == .on)
    }

    @objc func automationEnabledChanged(_ sender: NSSwitch) {
        AutomationSecuritySettings.shared.setAutomationEnabled(sender.state == .on)
        refreshAutomationControls()
    }

    @objc func automationRequireTokenChanged(_ sender: NSSwitch) {
        let security = AutomationSecuritySettings.shared
        let hadTokenBefore = security.currentAccessToken() != nil
        security.setRequireAccessToken(sender.state == .on)
        refreshAutomationTokenStatusLabel()

        // 首次开启且系统刚自动生成了新令牌：已接入的 MCP 客户端会立刻校验失败。
        // 必须主动告知并给出「复制配置」入口，不能静默踢断已有连接。
        if sender.state == .on && !hadTokenBefore {
            presentFeedback(
                "已启用令牌校验，已有客户端需更新令牌",
                style: .info,
                actionTitle: "复制配置"
            ) { [weak self] in
                self?.copyAutomationMCPSnippetClicked()
            }
        }
    }

    @objc func automationProtectSensitiveChanged(_ sender: NSSwitch) {
        AutomationSecuritySettings.shared.setProtectSensitiveWindows(sender.state == .on)
    }

    @objc func copyAutomationTokenClicked() {
        do {
            let token = try AutomationSecuritySettings.shared.ensureAccessToken()
            SettingsWindowController.copySecretToPasteboard(token)
            refreshAutomationTokenStatusLabel()
            presentFeedback("已复制访问令牌（60 秒后清空）", style: .success)
        } catch {
            presentFeedback("生成令牌失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
        }
    }

    @objc func copyAutomationMCPSnippetClicked() {
        let security = AutomationSecuritySettings.shared
        if security.requireAccessToken {
            do {
                _ = try security.ensureAccessToken()
                let snippet = buildAutomationMCPConfigSnippet(includeTokenSecret: true)
                SettingsWindowController.copySecretToPasteboard(snippet)
                refreshAutomationTokenStatusLabel()
                presentFeedback("已复制 MCP 配置（60 秒后清空）", style: .success)
            } catch {
                presentFeedback("生成配置失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
            }
        } else {
            let snippet = buildAutomationMCPConfigSnippet(includeTokenSecret: false)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(snippet, forType: .string)
            refreshAutomationMCPPreview()
            presentFeedback("已复制 MCP 配置", style: .success)
        }
    }

    func presentDetailSheet(_ sheet: SettingsDetailSheetPanel) {
        dismissActiveDetailSheet()
        activeDetailSheet = sheet
        if let hostWindow = view.window {
            hostWindow.beginSheet(sheet) { [weak self] _ in
                self?.activeDetailSheet = nil
            }
        } else {
            sheet.center()
            sheet.makeKeyAndOrderFront(nil)
        }
    }

    func dismissActiveDetailSheet(completion: (@MainActor () -> Void)? = nil) {
        guard let sheet = activeDetailSheet else {
            completion?()
            return
        }
        activeDetailSheet = nil
        if let hostWindow = view.window, sheet.sheetParent === hostWindow {
            hostWindow.endSheet(sheet)
            if let completion {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    completion()
                }
            }
        } else {
            sheet.orderOut(nil)
            completion?()
        }
    }

    @objc func showMCPGuideAlertClicked() {
        let sheet = SettingsDetailSheetPanel.makeMCPGuideSheet(
            onCopyConfig: { [weak self] in
                self?.copyAutomationMCPSnippetClicked()
            },
            onClose: { [weak self] in
                self?.dismissActiveDetailSheet()
            }
        )
        presentDetailSheet(sheet)
    }

    @objc func showAgentSkillPreviewClicked() {
        guard let skillText = SettingsWindowController.loadBundledAgentSkillMarkdown() else {
            presentFeedback("未找到内置 Skill 文件", style: .warning)
            return
        }
        let sheet = SettingsDetailSheetPanel.makeSkillPreviewSheet(
            skillMarkdown: skillText,
            onCopyAll: { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(skillText, forType: .string)
                self?.presentFeedback("已复制 SKILL.md", style: .success)
            },
            onInstallToFolder: { [weak self] in
                self?.dismissActiveDetailSheet {
                    self?.installAgentSkillWithConfirmationClicked()
                }
            },
            onClose: { [weak self] in
                self?.dismissActiveDetailSheet()
            }
        )
        presentDetailSheet(sheet)
    }

    /// 显式两步确认安装 Skill：先由用户亲手选择目标 skills 根目录，再二次确认精确写入路径，绝不静默写入。
    @objc func installAgentSkillWithConfirmationClicked() {
        guard let skillText = SettingsWindowController.loadBundledAgentSkillMarkdown() else {
            presentFeedback("未找到内置 Skill 文件", style: .warning)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "选择要安装 anshot-screenshot Skill 的目标目录"
        panel.message = "请选择 AI 客户端的 skills 根目录（如 ~/.agents/skills、~/.claude/skills、~/.cursor/skills 等）；anShot 绝不静默写入，选择后仍需你再次确认完整路径。"
        panel.prompt = "选择此目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let chosenDir = panel.url else { return }
            self.confirmAndWriteAgentSkill(skillText: skillText, chosenDir: chosenDir)
        }

        if let hostWindow = view.window {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    func confirmAndWriteAgentSkill(skillText: String, chosenDir: URL) {
        let targetDir: URL
        if chosenDir.lastPathComponent == "anshot-screenshot" {
            targetDir = chosenDir
        } else {
            targetDir = chosenDir.appendingPathComponent("anshot-screenshot", isDirectory: true)
        }
        let targetFile = targetDir.appendingPathComponent("SKILL.md")
        let alreadyExists = FileManager.default.fileExists(atPath: targetFile.path)

        let confirm = NSAlert()
        confirm.alertStyle = alreadyExists ? .warning : .informational
        confirm.messageText = alreadyExists ? "确认更新已有 Skill 文件？" : "确认写入 Skill 文件？"
        confirm.informativeText = """
        将写入路径：
        \(targetFile.path)

        文件大小：\(skillText.utf8.count) 字节\(alreadyExists ? "\n注意：该路径已存在旧版 SKILL.md，确认后将替换为当前版本。" : "")
        """
        confirm.addButton(withTitle: alreadyExists ? "确认替换" : "确认写入")
        confirm.addButton(withTitle: "取消")

        let performWrite: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                try Data(skillText.utf8).write(to: targetFile, options: .atomic)
                self?.presentFeedback("已写入 Skill 文件", style: .success)
            } catch {
                self?.presentFeedback("写入失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
            }
        }

        if let hostWindow = view.window {
            confirm.beginSheetModal(for: hostWindow, completionHandler: performWrite)
        } else {
            performWrite(confirm.runModal())
        }
    }

    @objc func regenerateAutomationTokenClicked() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "重置自动化访问令牌？"
        alert.informativeText = "重置后旧的 ANSHOT_MCP_TOKEN 将立即失效，需要把新令牌更新到已接入的 MCP 客户端配置中。"
        alert.addButton(withTitle: "重置令牌")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let token = try AutomationSecuritySettings.shared.regenerateAccessToken()
            SettingsWindowController.copySecretToPasteboard(token)
            refreshAutomationTokenStatusLabel()
            presentFeedback("已重置并复制令牌（60 秒后清空）", style: .success)
        } catch {
            presentFeedback("重置令牌失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
        }
    }

    @objc func refreshPermissionsClicked() {
        refreshPermissionStatusLabels()
    }

    /// 屏幕录制行的直达入口。
    ///
    /// 从未请求过权限时先 `requestAccess()` 让系统把本应用登记进隐私列表，
    /// 否则用户打开面板只会看到一个没有 anShot 的列表（与欢迎页同一策略）。
    @objc func openScreenRecordingPermissionSettings() {
        let service = ScreenCapturePermissionService()
        if service.current() == .notRequested {
            _ = service.requestAccess()
            refreshPermissionStatusLabels()
        }
        openSystemPrivacySettings()
    }

    /// 麦克风行的直达入口：未询问时直接触发系统授权弹窗，其余状态跳转隐私面板。
    @objc func requestOrOpenMicrophonePermissionSettings() {
        guard MicrophonePermission.status == .notDetermined else {
            if let url = MicrophonePermission.settingsURL {
                NSWorkspace.shared.open(url)
            }
            return
        }
        Task { [weak self] in
            _ = await MicrophonePermission.request()
            self?.refreshPermissionStatusLabels()
        }
    }

    /// 辅助功能行的直达入口：仅在用户显式点击时走「先登记再跳转」。
    @objc func openAccessibilityPermissionSettings() {
        SystemElementDetector.requestAccessibilityPermissionAndOpenSettings()
        refreshPermissionStatusLabels()
    }

    @objc func openSystemPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func resetTCCScreenCapturePermission() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.anshot.app"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "重置屏幕录制权限缓存？"
        alert.informativeText = "将执行 `tccutil reset ScreenCapture \(bundleID)` 清除可能损坏的权限条目。执行期间不会阻塞界面，完成后会引导你重新勾选并重启应用。"
        alert.addButton(withTitle: "执行重置")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        performTCCResetInBackground(bundleID: bundleID)
    }

    /// 在后台执行 `tccutil reset`，绝不在主线程 `waitUntilExit()` 阻塞设置窗口。
    ///
    /// 进程对象在后台隔离任务内创建并持有，不捕获或跨隔离域传递 `self`；
    /// 只有退出码与 stderr 文本（均为 `Sendable` 值）返回主线程展示。
    func performTCCResetInBackground(bundleID: String) {
        Task { [weak self] in
            let outcome: Result<(status: Int32, stderrText: String), Error> = await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", "ScreenCapture", bundleID]
                let stderrPipe = Pipe()
                process.standardError = stderrPipe
                // 丢弃 stdout：tccutil 成功时无输出，保留管道只会增加无人读取的风险。
                process.standardOutput = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    return .failure(error)
                }

                process.waitUntilExit()
                let status = process.terminationStatus
                // 进程已退出，此处读取管道是安全的；tccutil 的输出很小，不会填满缓冲。
                let stderrText = String(
                    data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
                    encoding: .utf8
                ) ?? ""
                return .success((status: status, stderrText: stderrText))
            }.value

            guard let self else { return }
            switch outcome {
            case .failure(let error):
                self.presentTCCResetFailure(reason: "无法启动系统重置工具：\(error.localizedDescription)")
            case .success(let result):
                self.handleTCCResetOutcome(status: result.status, stderrText: result.stderrText)
            }
        }
    }

    /// 处理 `tccutil` 的退出结果：失败明确告知原因，成功给出「重新勾选并重启」的收尾引导。
    func handleTCCResetOutcome(status: Int32, stderrText: String) {
        refreshPermissionStatusLabels()
        guard status == 0 else {
            let detail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            presentTCCResetFailure(
                reason: detail.isEmpty ? "tccutil 退出码 \(status)" : "tccutil 退出码 \(status)：\(detail)"
            )
            return
        }
        presentTCCResetSuccess()
    }

    func presentTCCResetFailure(reason: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "重置屏幕录制权限失败"
        alert.informativeText = """
        \(reason)

        可在「系统设置 → 隐私与安全性 → 屏幕录制」中手动移除 anShot 后重新添加，或稍后再试。
        """
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    func presentTCCResetSuccess() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "屏幕录制权限记录已重置"
        alert.informativeText = "请先在系统设置中重新勾选 anShot，并重启应用使新授权生效。"
        alert.addButton(withTitle: "打开系统设置并重启")
        alert.addButton(withTitle: "仅打开系统设置")
        alert.addButton(withTitle: "稍后")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            // 先打开面板再重启：重启由独立 shell 延迟拉起新实例，
            // 用户在这个间隙里能看到正确的那一页隐私设置。
            openSystemPrivacySettings()
            onRelaunch?()
        } else if response == .alertSecondButtonReturn {
            openSystemPrivacySettings()
        }
    }

    @objc func exportFormatChanged(_ sender: NSPopUpButton) {
        let idx = max(0, min(ExportFormatOption.allCases.count - 1, sender.indexOfSelectedItem))
        settings.setExportFormat(ExportFormatOption.allCases[idx])
        refreshExportFormatControls()
    }

    @objc func exportQualityChanged(_ sender: NSSlider) {
        settings.setExportQuality(sender.doubleValue)
        exportQualityValueLabel?.stringValue = "\(Int((settings.exportQuality * 100).rounded()))%"
    }

    @objc func pngLosslessOptimizeChanged(_ sender: NSSwitch) {
        settings.setPNGLosslessOptimize(sender.state == .on)
    }

    @objc func pasteboardLazyTIFFChanged(_ sender: NSSwitch) {
        settings.setPasteboardLazyTIFF(sender.state == .on)
    }

    @objc func clearCaptureShortcut() {
        shortcutHost?.clearGlobalShortcut(for: .capture)
        recorder.shortcut = nil
        setMessage(nil)
        refreshShortcutRowButtonStates()
    }

    @objc func clearIntentShortcut(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.intentShortcutActions.count else { return }
        let action = Self.intentShortcutActions[sender.tag]
        shortcutHost?.clearGlobalShortcut(for: action)
        intentRecorders[action]?.shortcut = nil
        if action == .toggleShelf {
            shelfToggleShortcutRecorder?.shortcut = nil
            setShelfShortcutMessage(nil)
        }
        setIntentMessage(nil)
        refreshShortcutRowButtonStates()
    }

    @objc func clearPinToggleShortcut() {
        shortcutHost?.clearGlobalShortcut(for: .pinToggle)
        pinToggleRecorder?.shortcut = nil
        shortcutsPagePinToggleRecorder?.shortcut = nil
        setPinMessage(nil)
        setIntentMessage(nil)
        refreshShortcutRowButtonStates()
    }

}
