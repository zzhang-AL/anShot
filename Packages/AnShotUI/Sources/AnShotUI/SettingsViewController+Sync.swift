//
//  SettingsViewController+Sync.swift
//  AnShotUI
//
//  设置窗口分页：多端加密同步（局域网 / Tailscale / 自部署）引导、二维码与高级策略。
//

import AppKit
import ApplicationServices
import AnShotCapture
import AnShotCore
import UniformTypeIdentifiers

@MainActor
extension SettingsViewController {

    // MARK: 多端加密同步设置页（局域网与自部署双套独立引导 + 按模式隔离的高级区）

    static let syncMaxImageMBOptions: [Int] = [2, 5, 10, 15]
    static let syncInstallScriptURL = "https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh"
    static let syncDockerImage = "ghcr.io/zzhang-al/anshot-sync-server:latest"

    func makeSyncQRContainer(
        onTap: @escaping () -> Void
    ) -> (container: SyncQRInteractiveContainerView, imageView: NSImageView, overlay: NSView) {
        let box = SyncQRInteractiveContainerView()
        box.onClick = onTap

        let qrView = NSImageView()
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(qrView)

        // 未开启同步时的半透明遮罩，避免用户误以为直接扫灰码即可连接。
        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        overlay.translatesAutoresizingMaskIntoConstraints = false

        let badge = ThemedSurfaceView(kind: .inset, cornerRadius: 6)
        badge.translatesAutoresizingMaskIntoConstraints = false
        let badgeLabel = NSTextField(labelWithString: "开启同步后扫码")
        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.textColor = .labelColor
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(badgeLabel)
        overlay.addSubview(badge)
        box.addSubview(overlay)
        box.attachZoomBadgeOnTop()

        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 132),
            box.heightAnchor.constraint(equalToConstant: 132),

            qrView.topAnchor.constraint(equalTo: box.topAnchor),
            qrView.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            qrView.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            qrView.trailingAnchor.constraint(equalTo: box.trailingAnchor),

            overlay.topAnchor.constraint(equalTo: box.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: box.trailingAnchor),

            badge.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            badge.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            badgeLabel.topAnchor.constraint(equalTo: badge.topAnchor, constant: 4),
            badgeLabel.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -4),
            badgeLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 8),
            badgeLabel.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -8),
        ])
        return (box, qrView, overlay)
    }

    /// 卡片 1：顶部主开关 + 模式切换 + 各自独立的「局域网引导」与「自部署三步引导」。
    func makeSyncQuickStartCard() -> SettingsCardView {
        shelfSyncPreferences.ensurePassphraseIfEmpty()

        let enabledRow = SettingsToggleRow(title: "开启多端实时同步")
        enabledRow.isOn = shelfSyncPreferences.isEnabled
        enabledRow.toggle.target = self
        enabledRow.toggle.action = #selector(syncEnabledChanged(_:))
        syncEnabledRow = enabledRow

        // 精简状态指示行，紧贴主开关下方不占独立分割区块。
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])
        syncStatusDot = dot

        let statusLabel = NSTextField(labelWithString: "未开启（后台零占用）")
        statusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncStatusLabel = statusLabel

        let statusBar = NSStackView(views: [dot, statusLabel])
        statusBar.orientation = .horizontal
        statusBar.alignment = .centerY
        statusBar.spacing = 6

        let topHeaderBlock = NSStackView(views: [enabledRow, statusBar])
        topHeaderBlock.orientation = .vertical
        topHeaderBlock.alignment = .leading
        topHeaderBlock.spacing = 4
        enabledRow.widthAnchor.constraint(equalTo: topHeaderBlock.widthAnchor).isActive = true

        // 同步模式四段切换（全宽舒展排布，支持局域网、双活兜底与 Tailscale 虚拟内网）
        let modeTitle = NSTextField(labelWithString: "连接方式")
        modeTitle.font = .systemFont(ofSize: 13, weight: .medium)
        modeTitle.textColor = .labelColor

        let modeSeg = NSSegmentedControl(
            labels: ShelfSyncMode.allCases.map(\.segmentTitle),
            trackingMode: .selectOne,
            target: self,
            action: #selector(syncModeChanged(_:))
        )
        modeSeg.segmentStyle = .rounded
        modeSeg.segmentDistribution = .fillProportionally
        modeSeg.selectedSegment = ShelfSyncMode.allCases.firstIndex(of: shelfSyncPreferences.mode) ?? 0
        syncModeControl = modeSeg

        let modeSubtitle = NSTextField(wrappingLabelWithString: "")
        modeSubtitle.font = .systemFont(ofSize: 11.5)
        modeSubtitle.textColor = .secondaryLabelColor
        modeSubtitle.maximumNumberOfLines = 2
        syncModeSubtitleLabel = modeSubtitle

        let modeRow = NSStackView(views: [modeTitle, modeSeg, modeSubtitle])
        modeRow.orientation = .vertical
        modeRow.alignment = .leading
        modeRow.spacing = 6
        modeRow.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            modeSeg.widthAnchor.constraint(equalTo: modeRow.widthAnchor),
            modeSubtitle.widthAnchor.constraint(equalTo: modeRow.widthAnchor),
        ])

        // ═══════════════════════════════════════════════════════════
        // 模式 A / C 专属引导：局域网直连（含可选 Tailscale 跨网兜底）
        // ═══════════════════════════════════════════════════════════
        let lanHeader = NSTextField(labelWithString: "局域网直连 · 两步即可同步（免服务器）")
        lanHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        lanHeader.textColor = .labelColor
        syncLANHeaderLabel = lanHeader

        // Tailscale 跨网兜底配置块（仅 `lanWithTailscale` 模式显示）
        let tsStatusLabel = NSTextField(wrappingLabelWithString: "正在探测本机 Tailscale 状态…")
        tsStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        tsStatusLabel.textColor = .secondaryLabelColor
        tsStatusLabel.maximumNumberOfLines = 2
        syncTailscaleStatusLabel = tsStatusLabel

        let tsRefreshBtn = SettingsPushButton(title: "刷新检测", target: self, action: #selector(refreshSyncLANInterfaces))
        let tsTestBtn = SettingsPushButton(title: "测试 Tailscale", target: self, action: #selector(testSyncConnection))
        syncTailscaleTestButton = tsTestBtn

        let tsStatusBar = NSStackView(views: [tsStatusLabel, tsRefreshBtn, tsTestBtn])
        tsStatusBar.orientation = .horizontal
        tsStatusBar.alignment = .centerY
        tsStatusBar.spacing = 8
        tsStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tsStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let tsHostRow = SettingsFieldRow(
            label: "Tailscale 地址",
            placeholder: "留空自动使用本机 100.x.y.z，也可填 MagicDNS（如 mac.tailxxx.ts.net）"
        )
        tsHostRow.field.delegate = self
        tsHostRow.field.target = self
        tsHostRow.field.action = #selector(syncFieldsEdited)
        syncTailscaleHostRow = tsHostRow

        let tsDivider = SettingsRowDivider()
        let tsConfigBox = NSStackView(views: [tsStatusBar, tsHostRow, tsDivider])
        tsConfigBox.orientation = .vertical
        tsConfigBox.alignment = .leading
        tsConfigBox.spacing = 8
        tsConfigBox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tsStatusBar.widthAnchor.constraint(equalTo: tsConfigBox.widthAnchor),
            tsHostRow.widthAnchor.constraint(equalTo: tsConfigBox.widthAnchor),
            tsDivider.widthAnchor.constraint(equalTo: tsConfigBox.widthAnchor),
        ])
        syncTailscaleConfigBox = tsConfigBox

        let (lanQRBox, lanQR, lanOverlay) = makeSyncQRContainer { [weak self] in
            self?.presentSyncQRCodeEnlargedSheet(forSelfHosted: false)
        }
        syncLANQRContainer = lanQRBox
        syncLANQRImageView = lanQR
        syncLANQROverlayView = lanOverlay

        let lanStep1 = NSTextField(wrappingLabelWithString: "① 打开上方总开关，确保手机与 Mac 连接同一个 Wi-Fi")
        lanStep1.font = .systemFont(ofSize: 11.5)
        lanStep1.textColor = .secondaryLabelColor
        lanStep1.maximumNumberOfLines = 2
        syncLANStep1Label = lanStep1

        let lanStep2 = NSTextField(wrappingLabelWithString: "② 手机扫码配对：Android 安装客户端，iPhone 添加「anShot 同步」快捷指令")
        lanStep2.font = .systemFont(ofSize: 11.5)
        lanStep2.textColor = .secondaryLabelColor
        lanStep2.maximumNumberOfLines = 2
        syncLANStep2Label = lanStep2

        let lanAddr = NSTextField(labelWithString: "")
        lanAddr.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        lanAddr.textColor = .secondaryLabelColor
        lanAddr.lineBreakMode = .byTruncatingMiddle
        lanAddr.isSelectable = true
        lanAddr.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncLANAddressLabel = lanAddr

        let lanFallbackAddr = NSTextField(labelWithString: "")
        lanFallbackAddr.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        lanFallbackAddr.textColor = .secondaryLabelColor
        lanFallbackAddr.lineBreakMode = .byTruncatingMiddle
        lanFallbackAddr.isSelectable = true
        lanFallbackAddr.isHidden = true
        lanFallbackAddr.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncLANFallbackAddressLabel = lanFallbackAddr

        let lanPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        lanPopUp.isBordered = false
        lanPopUp.bezelStyle = .inline
        lanPopUp.font = .systemFont(ofSize: 11.5)
        lanPopUp.target = self
        lanPopUp.action = #selector(syncLANInterfaceChanged)
        syncLANInterfacePopUp = lanPopUp

        let refreshIPBtn = SettingsPushButton(title: "刷新 IP", target: self, action: #selector(refreshSyncLANInterfaces))
        let lanIfaceBar = NSStackView(views: [lanPopUp, refreshIPBtn])
        lanIfaceBar.orientation = .horizontal
        lanIfaceBar.alignment = .centerY
        lanIfaceBar.spacing = 6
        syncLANInterfaceBar = lanIfaceBar

        let lanZoomBtn = SettingsPushButton(title: "放大二维码", target: self, action: #selector(enlargeLANQRCodeClicked))
        syncLANZoomQRButton = lanZoomBtn
        let lanCopyBtn = SettingsPushButton(title: "复制配对链接", target: self, action: #selector(copySyncPairingLink))
        syncLANCopyLinkButton = lanCopyBtn
        let lanSyncNowBtn = SettingsPushButton(title: "立即同步", target: self, action: #selector(triggerSyncNow))
        syncLANSyncNowButton = lanSyncNowBtn

        let lanBtnRow = NSStackView(views: [lanZoomBtn, lanCopyBtn, lanSyncNowBtn])
        lanBtnRow.orientation = .horizontal
        lanBtnRow.alignment = .centerY
        lanBtnRow.spacing = 8

        let lanRight = NSStackView(views: [lanHeader, lanStep1, lanStep2, lanAddr, lanFallbackAddr, lanIfaceBar, lanBtnRow])
        lanRight.orientation = .vertical
        lanRight.alignment = .leading
        lanRight.spacing = 5
        lanRight.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let lanQRRow = NSStackView(views: [lanQRBox, lanRight])
        lanQRRow.orientation = .horizontal
        lanQRRow.alignment = .centerY
        lanQRRow.spacing = 14

        let lanGuideBox = NSStackView(views: [tsConfigBox, lanQRRow])
        lanGuideBox.orientation = .vertical
        lanGuideBox.alignment = .leading
        lanGuideBox.spacing = 10
        lanGuideBox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tsConfigBox.widthAnchor.constraint(equalTo: lanGuideBox.widthAnchor),
            lanQRRow.widthAnchor.constraint(equalTo: lanGuideBox.widthAnchor),
        ])
        syncLANGuideContainer = lanGuideBox

        // ═══════════════════════════════════════════════════════════
        // 模式 B / D 专属引导：自部署服务器（支持纯自部署 & 局域网优先+自部署兜底）
        // ═══════════════════════════════════════════════════════════
        let shStep1Title = NSTextField(labelWithString: "① 一行命令部署服务器（在 Linux VPS / NAS 终端粘贴回车，免上传包）")
        shStep1Title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        shStep1Title.textColor = .labelColor
        syncSHStep1TitleLabel = shStep1Title

        let cmdLabel = NSTextField(wrappingLabelWithString: "")
        cmdLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        cmdLabel.textColor = .secondaryLabelColor
        cmdLabel.maximumNumberOfLines = 2
        cmdLabel.isSelectable = true
        syncOneLineCmdLabel = cmdLabel

        let copyOneLineBtn = SettingsPushButton(title: "复制一行安装命令", target: self, action: #selector(copySelfHostOneLineCommand))
        let copyHTTPSBtn = SettingsPushButton(title: "复制自动 HTTPS 版", target: self, action: #selector(copySelfHostHTTPSCommand))
        let copyDockerBtn = SettingsPushButton(title: "复制单行 Docker 版", target: self, action: #selector(copySelfHostDockerCommand))
        let deployBtnBar = NSStackView(views: [copyOneLineBtn, copyHTTPSBtn, copyDockerBtn])
        deployBtnBar.orientation = .horizontal
        deployBtnBar.alignment = .centerY
        deployBtnBar.spacing = 8

        let shSep1 = SettingsRowDivider()

        let shStep2Title = NSTextField(labelWithString: "② 填入部署后输出的地址与访问密钥并测试连通性")
        shStep2Title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        shStep2Title.textColor = .labelColor
        syncSHStep2TitleLabel = shStep2Title

        let serverRow = SettingsFieldRow(
            label: "服务器地址",
            placeholder: "如 https://sync.example.com 或 http://IP:8787"
        )
        serverRow.field.delegate = self
        serverRow.field.target = self
        serverRow.field.action = #selector(syncFieldsEdited)
        syncServerURLRow = serverRow

        let accessKeyRow = SettingsFieldRow(
            label: "访问密钥",
            placeholder: "可选：服务端启用 ACCESS_KEY 时填此项（留空则仅用口令鉴权）",
            isSecure: true
        )
        accessKeyRow.field.delegate = self
        accessKeyRow.field.target = self
        accessKeyRow.field.action = #selector(syncFieldsEdited)
        syncAccessKeyRow = accessKeyRow

        let testBtn = SettingsPushButton(title: "测试连接", target: self, action: #selector(testSyncConnection))
        syncTestButton = testBtn

        let testBar = NSStackView(views: [testBtn])
        testBar.orientation = .horizontal
        testBar.alignment = .centerY
        testBar.spacing = 10

        let shSep2 = SettingsRowDivider()

        let shStep3Title = NSTextField(labelWithString: "③ 开启总开关后，用手机相机扫码安装与配对（5G / Wi-Fi 任意网络可用）")
        shStep3Title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        shStep3Title.textColor = .labelColor
        syncSHStep3TitleLabel = shStep3Title

        let (shQRBox, shQR, shOverlay) = makeSyncQRContainer { [weak self] in
            self?.presentSyncQRCodeEnlargedSheet(forSelfHosted: true)
        }
        syncSelfHostedQRContainer = shQRBox
        syncSelfHostedQRImageView = shQR
        syncSelfHostedQROverlayView = shOverlay

        let shQRDesc = NSTextField(wrappingLabelWithString:
            "用手机相机扫左侧二维码即可连接：Android 客户端后台自动同步，iPhone 添加「anShot 同步」快捷指令即可双向同步。"
        )
        shQRDesc.font = .systemFont(ofSize: 11.5)
        shQRDesc.textColor = .secondaryLabelColor
        shQRDesc.maximumNumberOfLines = 4

        let shPrimaryLANAddr = NSTextField(labelWithString: "")
        shPrimaryLANAddr.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        shPrimaryLANAddr.textColor = .secondaryLabelColor
        shPrimaryLANAddr.lineBreakMode = .byTruncatingMiddle
        shPrimaryLANAddr.isSelectable = true
        shPrimaryLANAddr.isHidden = true
        shPrimaryLANAddr.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncSelfHostedPrimaryLANLabel = shPrimaryLANAddr

        let shAddr = NSTextField(labelWithString: "")
        shAddr.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        shAddr.textColor = .secondaryLabelColor
        shAddr.lineBreakMode = .byTruncatingMiddle
        shAddr.isSelectable = true
        shAddr.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncSelfHostedAddressLabel = shAddr

        let shZoomBtn = SettingsPushButton(title: "放大二维码", target: self, action: #selector(enlargeSelfHostedQRCodeClicked))
        syncSelfHostedZoomQRButton = shZoomBtn
        let shCopyBtn = SettingsPushButton(title: "复制配对链接", target: self, action: #selector(copySyncPairingLink))
        syncSelfHostedCopyLinkButton = shCopyBtn
        let shSyncNowBtn = SettingsPushButton(title: "立即同步", target: self, action: #selector(triggerSyncNow))
        syncSelfHostedSyncNowButton = shSyncNowBtn

        let shBtnRow = NSStackView(views: [shZoomBtn, shCopyBtn, shSyncNowBtn])
        shBtnRow.orientation = .horizontal
        shBtnRow.alignment = .centerY
        shBtnRow.spacing = 8

        let shRight = NSStackView(views: [shQRDesc, shPrimaryLANAddr, shAddr, shBtnRow])
        shRight.orientation = .vertical
        shRight.alignment = .leading
        shRight.spacing = 6
        shRight.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let shQRRow = NSStackView(views: [shQRBox, shRight])
        shQRRow.orientation = .horizontal
        shQRRow.alignment = .centerY
        shQRRow.spacing = 14

        let selfHostedGuideBox = NSStackView(views: [
            shStep1Title, cmdLabel, deployBtnBar,
            shSep1, shStep2Title, serverRow, accessKeyRow, testBar,
            shSep2, shStep3Title, shQRRow,
        ])
        selfHostedGuideBox.orientation = .vertical
        selfHostedGuideBox.alignment = .leading
        selfHostedGuideBox.spacing = 8
        selfHostedGuideBox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cmdLabel.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            shSep1.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            serverRow.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            accessKeyRow.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            testBar.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            shSep2.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
            shQRRow.widthAnchor.constraint(equalTo: selfHostedGuideBox.widthAnchor),
        ])
        syncSelfHostedGuideContainer = selfHostedGuideBox

        return SettingsCardView(
            symbolName: "arrow.triangle.2.circlepath",
            title: "同步模式与连接引导",
            accentColor: SettingsPage.sync.badgeColor,
            rows: [topHeaderBlock, modeRow, lanGuideBox, selfHostedGuideBox],
            rowSpacing: 8
        )
    }

    /// 卡片 2：「同步偏好」—— 紧凑 2×2 日常开关与单图上限（主开关关闭时整体淡化禁用）。
    func makeSyncPolicyCard() -> SettingsCardView {
        let imagesRow = SettingsToggleRow(title: "同步截图与图片")
        imagesRow.toggle.target = self
        imagesRow.toggle.action = #selector(syncPolicyToggled)
        syncImagesRow = imagesRow

        let autoCopyRow = SettingsToggleRow(title: "手机发来内容自动进剪贴板")
        autoCopyRow.toggle.target = self
        autoCopyRow.toggle.action = #selector(syncPolicyToggled)
        syncAutoCopyRow = autoCopyRow

        let pinFavRow = SettingsToggleRow(title: "同步置顶与收藏")
        pinFavRow.toggle.target = self
        pinFavRow.toggle.action = #selector(syncPolicyToggled)
        syncPinFavRow = pinFavRow

        let shortcutsRow = SettingsToggleRow(
            title: "允许 iOS 快捷指令接入",
            help: SettingsHelpCatalog.detail(for: "sync.shortcuts")
        )
        shortcutsRow.toggle.target = self
        shortcutsRow.toggle.action = #selector(syncPolicyToggled)
        syncShortcutsRow = shortcutsRow

        let toggleGrid = SettingsTwoColumnGrid(items: [
            imagesRow, autoCopyRow,
            pinFavRow, shortcutsRow,
        ])

        let sizePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        for mb in Self.syncMaxImageMBOptions {
            sizePopUp.addItem(withTitle: "\(mb) MB")
        }
        sizePopUp.target = self
        sizePopUp.action = #selector(syncMaxImageMBChanged)
        sizePopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        syncMaxImageMBPopUp = sizePopUp

        let sizeRow = SettingsControlRow(
            label: "单张图片上限",
            subtitle: "超限时自动压缩，保持极速低内存同步",
            control: sizePopUp
        )
        syncMaxImageRow = sizeRow

        let card = SettingsCardView(
            symbolName: "slider.horizontal.3",
            title: "同步偏好",
            accentColor: SettingsPage.sync.badgeColor,
            rows: [toggleGrid, sizeRow],
            rowSpacing: 8
        )
        syncPolicyCardView = card
        return card
    }

    /// 卡片 3：「高级选项」（默认折叠，且严格按当前模式隔离专属配置）。
    func makeSyncAdvancedCard() -> SettingsCardView {
        let toggleBtn = NSButton(title: "▸ 局域网高级选项（加密口令、监听端口与 iOS 快捷指令）", target: self, action: #selector(toggleSyncAdvancedSection))
        toggleBtn.isBordered = false
        toggleBtn.alignment = .left
        toggleBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        toggleBtn.contentTintColor = .secondaryLabelColor
        syncAdvancedToggleButton = toggleBtn

        let passRow = SettingsFieldRow(
            label: "加密口令",
            placeholder: "自动生成，所有设备一致即可端到端加密互通",
            isSecure: true
        )
        passRow.field.delegate = self
        passRow.field.target = self
        passRow.field.action = #selector(syncFieldsEdited)
        syncPassphraseRow = passRow

        let genPassBtn = SettingsPushButton(title: "更换口令", target: self, action: #selector(regenerateSyncPassphrase))
        let copyPassBtn = SettingsPushButton(title: "复制口令", target: self, action: #selector(copySyncPassphrase))
        let importPairBtn = SettingsPushButton(title: "导入配对码", target: self, action: #selector(showImportSyncPairingSheet))
        let passNote = NSTextField(labelWithString: "仅保存在本机，端到端 AES-256-GCM 加密")
        passNote.font = .systemFont(ofSize: 11)
        passNote.textColor = .tertiaryLabelColor
        passNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let passActions = NSStackView(views: [passNote, importPairBtn, genPassBtn, copyPassBtn])
        passActions.orientation = .horizontal
        passActions.alignment = .centerY
        passActions.spacing = 8

        let deviceRow = SettingsFieldRow(
            label: "本机名称",
            placeholder: Host.current().localizedName ?? "Mac"
        )
        deviceRow.field.delegate = self
        deviceRow.field.target = self
        deviceRow.field.action = #selector(syncFieldsEdited)
        syncDeviceNameRow = deviceRow

        let lanPortRow = SettingsFieldRow(
            label: "局域网端口",
            placeholder: "默认 8787（若被占用会自动顺延）"
        )
        lanPortRow.field.delegate = self
        lanPortRow.field.target = self
        lanPortRow.field.action = #selector(syncFieldsEdited)
        syncLANPortRow = lanPortRow

        let ipv6FallbackRow = SettingsToggleRow(title: "附带公网 IPv6 跨网直连兜底（免服务器）")
        ipv6FallbackRow.toggle.target = self
        ipv6FallbackRow.toggle.action = #selector(syncPolicyToggled)
        syncIPv6FallbackRow = ipv6FallbackRow

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        let summaryLabel = NSTextField(wrappingLabelWithString: "")
        summaryLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.maximumNumberOfLines = 3
        summaryLabel.isSelectable = true
        syncEndpointSummaryLabel = summaryLabel

        let exportShortcutBtn = SettingsPushButton(title: "导出 iOS 快捷指令", target: self, action: #selector(exportSignedIOSShortcut))
        let copyPushURLBtn = SettingsPushButton(title: "复制推送地址", target: self, action: #selector(copyShortcutPushURL))
        let copyRoomBtn = SettingsPushButton(title: "复制房间号", target: self, action: #selector(copySyncRoomID))
        let copyTokenBtn = SettingsPushButton(title: "复制认证令牌", target: self, action: #selector(copySyncAuthToken))
        let shortcutBtnBar = NSStackView(views: [exportShortcutBtn, copyPushURLBtn, copyRoomBtn, copyTokenBtn])
        shortcutBtnBar.orientation = .horizontal
        shortcutBtnBar.alignment = .centerY
        shortcutBtnBar.spacing = 8

        let advStack = NSStackView(views: [
            passRow, passActions, deviceRow, lanPortRow, ipv6FallbackRow,
            sep, summaryLabel, shortcutBtnBar,
        ])
        advStack.orientation = .vertical
        advStack.alignment = .leading
        advStack.spacing = 9
        advStack.isHidden = !isSyncAdvancedExpanded
        advStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            passRow.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            passActions.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            deviceRow.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            lanPortRow.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            ipv6FallbackRow.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: advStack.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: advStack.widthAnchor),
        ])
        syncAdvancedContentStack = advStack

        // 省去重复的外层「高级设置」标题，避免与内部「▸ 局域网高级选项…」叠床架屋。
        return SettingsCardView(
            symbolName: "gearshape.2",
            title: "高级设置",
            accentColor: SettingsPage.sync.badgeColor,
            showsHeader: false,
            rows: [toggleBtn, advStack],
            rowSpacing: 10,
            showsDividers: false
        )
    }

    func updateSyncAdvancedToggleTitle() {
        let usesLAN = shelfSyncPreferences.mode.usesLANRelay
        if isSyncAdvancedExpanded {
            syncAdvancedToggleButton?.title = usesLAN ? "▾ 收起同步高级选项" : "▾ 收起服务器高级选项"
        } else {
            syncAdvancedToggleButton?.title = usesLAN
                ? "▸ 高级选项（加密口令、监听端口与 iOS 快捷指令）"
                : "▸ 服务器高级选项（加密口令与 iOS 快捷指令）"
        }
    }

    @objc func toggleSyncAdvancedSection() {
        isSyncAdvancedExpanded.toggle()
        syncAdvancedContentStack?.isHidden = !isSyncAdvancedExpanded
        updateSyncAdvancedToggleTitle()
    }

    func reloadLANInterfacePopUp() {
        detectedLANInterfaces = ShelfLANNetworkInspector.detectSelectableLANInterfaces()
        detectedGlobalIPv6Interfaces = detectedLANInterfaces.filter(\.isIPv6)
        detectedTailscaleInterfaces = ShelfLANNetworkInspector.detectTailscaleInterfaces()
        guard let popUp = syncLANInterfacePopUp else { return }
        popUp.removeAllItems()
        if detectedLANInterfaces.isEmpty {
            popUp.addItem(withTitle: "未检测到局域网 IP")
            popUp.isEnabled = false
            return
        }
        popUp.isEnabled = true
        for iface in detectedLANInterfaces {
            popUp.addItem(withTitle: "\(iface.displayName) [\(iface.kind.badgeText)] · \(iface.ipAddress)")
        }
        let pref = shelfSyncPreferences.lanPreferredInterface
        if let idx = detectedLANInterfaces.firstIndex(where: { $0.selectionIdentifier == pref || $0.name == pref }) {
            popUp.selectItem(at: idx)
        } else {
            popUp.selectItem(at: 0)
        }
    }

    func buildOneLineInstallCommand(withHTTPSDomain: Bool) -> String {
        var envParts: [String] = []
        if withHTTPSDomain {
            envParts.append("DOMAIN=sync.你的域名.com")
        }
        let key = shelfSyncPreferences.serverAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            let escaped = key.replacingOccurrences(of: "'", with: "'\\''")
            envParts.append("ACCESS_KEY='\(escaped)'")
        }
        let prefix = envParts.isEmpty ? "" : envParts.joined(separator: " ") + " "
        return "\(prefix)curl -fsSL \(Self.syncInstallScriptURL) | bash"
    }

    func buildOneLineDockerCommand() -> String {
        let key = shelfSyncPreferences.serverAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var extra = ""
        if !key.isEmpty {
            let escaped = key.replacingOccurrences(of: "'", with: "'\\''")
            extra = " -e ANSHOT_SERVER_ACCESS_KEY='\(escaped)'"
        }
        return "docker run -d --name anshot-sync-server --restart unless-stopped -p 8787:8787 -v anshot-sync-data:/data\(extra) \(Self.syncDockerImage)"
    }

    /// 刷新「多端同步」页面控件、模式专属引导与实时连接状态。
    func refreshSyncPageIfLoaded() {
        guard syncEnabledRow != nil else { return }

        let mode = shelfSyncPreferences.mode
        let enabled = shelfSyncPreferences.isEnabled
        syncEnabledRow?.isOn = enabled
        if let modeIdx = ShelfSyncMode.allCases.firstIndex(of: mode) {
            syncModeControl?.selectedSegment = modeIdx
        }

        // 模式副标题与两套引导容器互斥显示，零交叉干扰
        switch mode {
        case .lan:
            syncModeSubtitleLabel?.stringValue = "同一 Wi-Fi 去中心化对等直连（1~3 ms），任意设备离网其余节点仍可互通"
        case .lanWithSelfHosted:
            syncModeSubtitleLabel?.stringValue = "有网时以服务器为中心、同 Wi-Fi 大图直连加速；断网或服务器不可达时自动切局域网兜底，恢复后自动补齐"
        case .lanWithTailscale:
            syncModeSubtitleLabel?.stringValue = "同 Wi-Fi 去中心化直连，切 5G / 异地时自动走 Tailscale 虚拟内网直连 Mac"
        case .selfHosted:
            syncModeSubtitleLabel?.stringValue = "所有设备以自部署服务器为中心直连，互联网 / 5G 随时加密互通"
        }

        let showLANContainer = (mode == .lan || mode == .lanWithTailscale)
        let showSelfHostedContainer = (mode == .selfHosted || mode == .lanWithSelfHosted)
        syncLANGuideContainer?.isHidden = !showLANContainer
        syncSelfHostedGuideContainer?.isHidden = !showSelfHostedContainer
        syncTailscaleConfigBox?.isHidden = (mode != .lanWithTailscale)
        syncLANPortRow?.isHidden = !mode.usesLANRelay
        syncIPv6FallbackRow?.isHidden = (mode != .lan)
        syncIPv6FallbackRow?.isOn = shelfSyncPreferences.enableIPv6Fallback
        updateSyncAdvancedToggleTitle()

        if mode.usesLANRelay {
            reloadLANInterfacePopUp()
            syncLANInterfaceBar?.isHidden = (detectedLANInterfaces.count <= 1 && !detectedLANInterfaces.isEmpty)
        }

        if syncLANPortRow?.field.currentEditor() == nil {
            syncLANPortRow?.field.stringValue = String(shelfSyncPreferences.lanPort)
        }
        if syncTailscaleHostRow?.field.currentEditor() == nil {
            syncTailscaleHostRow?.field.stringValue = shelfSyncPreferences.tailscaleHost
        }
        if syncServerURLRow?.field.currentEditor() == nil {
            syncServerURLRow?.field.stringValue = shelfSyncPreferences.serverURL
        }
        if syncPassphraseRow?.field.currentEditor() == nil {
            syncPassphraseRow?.field.stringValue = shelfSyncPreferences.passphrase
        }
        if syncAccessKeyRow?.field.currentEditor() == nil {
            syncAccessKeyRow?.field.stringValue = shelfSyncPreferences.serverAccessKey
        }
        if syncDeviceNameRow?.field.currentEditor() == nil {
            syncDeviceNameRow?.field.stringValue = shelfSyncPreferences.deviceName
        }

        syncImagesRow?.isOn = shelfSyncPreferences.syncImages
        syncAutoCopyRow?.isOn = shelfSyncPreferences.autoCopyRemoteToPasteboard
        syncPinFavRow?.isOn = shelfSyncPreferences.syncPinnedAndFavorites
        syncShortcutsRow?.isOn = shelfSyncPreferences.allowPlaintextShortcuts

        // 总开关关闭时仅淡化开关行，含系统下拉的行保留 0.82 轻收退避免与 disabled 叠成双重变暗。
        syncPolicyCardView?.alphaValue = 1.0
        for row in [syncImagesRow, syncAutoCopyRow, syncPinFavRow, syncShortcutsRow] {
            row?.toggle.isEnabled = enabled
            row?.alphaValue = enabled ? 1.0 : 0.60
        }

        if let popUp = syncMaxImageMBPopUp {
            let idx = Self.syncMaxImageMBOptions.firstIndex(of: shelfSyncPreferences.maxSyncImageMB) ?? 1
            popUp.selectItem(at: idx)
            let imageSizeActive = enabled && shelfSyncPreferences.syncImages
            popUp.isEnabled = imageSizeActive
            syncMaxImageRow?.alphaValue = 1.0
        }

        // 刷新实时连接状态灯
        let svc = shelfSyncServiceProvider?()
        let activeLANPort = svc?.activeLANPort ?? 0
        let liveState: ShelfSyncConnectionState
        if !enabled {
            liveState = .disabled
        } else if let svc {
            liveState = svc.state
        } else if !shelfSyncPreferences.isConfigured {
            liveState = .unconfigured(mode == .lan ? "等待启动局域网服务" : "请先填写第 ② 步服务器地址")
        } else {
            liveState = .connecting
        }

        if mode == .lan, activeLANPort > 0, case .connected(let peers, let rttMs) = liveState {
            let rttText = rttMs.map { " · \($0) ms" } ?? ""
            syncStatusLabel?.stringValue = "局域网已就绪（端口 \(activeLANPort)）· \(peers) 台在线\(rttText)"
        } else if mode == .lanWithTailscale, activeLANPort > 0, case .connected(let peers, let rttMs) = liveState {
            let rttText = rttMs.map { " · \($0) ms" } ?? ""
            let tsReady = shelfSyncPreferences.resolveTailscaleServerURL(
                activeLANPort: activeLANPort,
                tailscaleInterfaces: detectedTailscaleInterfaces
            ) != nil
            let tsNote = tsReady ? "Tailscale 兜底就绪" : "Tailscale 待启动"
            syncStatusLabel?.stringValue = "局域网已就绪（端口 \(activeLANPort)）· \(tsNote) · \(peers) 台在线\(rttText)"
        } else if mode == .lanWithSelfHosted, case .connected(let peers, let rttMs) = liveState {
            let lanNote = activeLANPort > 0 ? "局域网加速就绪（端口 \(activeLANPort)）" : "局域网启动中"
            let srvNote: String
            if let svc, svc.fallbackConnected {
                let srvRtt = svc.fallbackRTTMs.map { " \($0) ms" } ?? ""
                srvNote = "服务器中心正常\(srvRtt)"
            } else if let svc, svc.isLANFailoverActive {
                srvNote = "已自动切局域网兜底"
            } else if let msg = svc?.fallbackStatusMessage, !msg.isEmpty {
                srvNote = msg
            } else {
                srvNote = "服务器连接中…"
            }
            let rttText = (svc?.fallbackConnected == false) ? (rttMs.map { " · \($0) ms" } ?? "") : ""
            syncStatusLabel?.stringValue = "\(srvNote) · \(lanNote) · \(peers) 台在线\(rttText)"
        } else {
            syncStatusLabel?.stringValue = liveState.displayText
        }

        let dotColor: NSColor
        switch liveState {
        case .connected:
            dotColor = .systemGreen
        case .connecting, .reconnecting:
            dotColor = .systemOrange
        case .error:
            dotColor = .systemRed
        case .disabled, .unconfigured:
            dotColor = .tertiaryLabelColor
        }
        syncStatusDot?.layer?.backgroundColor = dotColor.cgColor

        // ── 刷新「局域网 / Tailscale」引导区
        let effectivePort: UInt16? = activeLANPort > 0 ? activeLANPort : nil
        let lanServerURL = shelfSyncPreferences.resolveLANServerURL(
            activeLANPort: effectivePort,
            interfaces: detectedLANInterfaces
        )
        let tailscaleServerURL = shelfSyncPreferences.resolveTailscaleServerURL(
            activeLANPort: effectivePort,
            tailscaleInterfaces: detectedTailscaleInterfaces
        )

        if mode == .lanWithTailscale {
            syncLANHeaderLabel?.stringValue = "局域网优先 + Tailscale 兜底（免自建服务器）"
            syncLANStep1Label?.stringValue = enabled
                ? "① 已就绪：同 Wi-Fi 自动走局域网，外出 5G 自动切 Tailscale 直连本机"
                : "① 确保 Mac 与手机都登录同一 Tailscale 账号，打开上方总开关"
            syncLANStep2Label?.stringValue = "② 手机扫码配对一次即可：切换 Wi-Fi / 5G 自动无感切网不断连"

            if let autoTS = detectedTailscaleInterfaces.first {
                syncTailscaleStatusLabel?.textColor = .systemGreen
                syncTailscaleStatusLabel?.stringValue = "已自动检测到本机 Tailscale：\(autoTS.ipAddress)（\(autoTS.name)）"
            } else if !shelfSyncPreferences.tailscaleHost.isEmpty, let resolved = tailscaleServerURL {
                syncTailscaleStatusLabel?.textColor = SettingsPage.sync.badgeColor
                syncTailscaleStatusLabel?.stringValue = "已使用自定义 Tailscale 地址：\(resolved)"
            } else {
                syncTailscaleStatusLabel?.textColor = .systemOrange
                syncTailscaleStatusLabel?.stringValue = "未检测到本机 Tailscale（100.x.y.z），请启动 Tailscale 或在下方手动填写地址"
            }

            let pairPrimary = lanServerURL ?? tailscaleServerURL
            let pairFallback = (lanServerURL != nil) ? tailscaleServerURL : nil
            if let pairPrimary,
               let pairURL = ShelfSyncCrypto.smartPairingURL(
                   serverURL: pairPrimary,
                   passphrase: shelfSyncPreferences.passphrase,
                   fallbackServerURL: pairFallback
               )
            {
                let appURL = ShelfSyncCrypto.appPairingURL(
                    serverURL: pairPrimary,
                    passphrase: shelfSyncPreferences.passphrase,
                    fallbackServerURL: pairFallback
                )?.absoluteString ?? pairURL.absoluteString
                let lines = [
                    lanServerURL.map { "优先局域网：\($0)" } ?? "主通道：\(pairPrimary)",
                    tailscaleServerURL.map { "兜底 Tailscale：\($0)" } ?? "兜底 Tailscale：待检测",
                ]
                syncLANQRPreviewInfo = SyncQRPreviewInfo(
                    title: "扫码配对 · 局域网 + Tailscale 兜底",
                    subtitle: "同 Wi-Fi 自动走局域网，外出 5G 自动走 Tailscale 虚拟内网直连",
                    smartURL: pairURL.absoluteString,
                    appPairingURL: appURL,
                    addressLines: lines
                )
                syncLANQRContainer?.isInteractive = enabled
                syncLANQRImageView?.image = ShelfSyncCrypto.generateQRCodeImage(for: pairURL.absoluteString, size: 132)
                syncLANQRImageView?.alphaValue = enabled ? 1.0 : 0.42
                syncLANQROverlayView?.isHidden = enabled
                syncLANAddressLabel?.textColor = enabled ? SettingsPage.sync.badgeColor : .secondaryLabelColor
                syncLANAddressLabel?.stringValue = lanServerURL.map { "优先局域网：\($0)" } ?? "主通道：\(pairPrimary)"
                syncLANFallbackAddressLabel?.isHidden = false
                if let tsURL = tailscaleServerURL {
                    syncLANFallbackAddressLabel?.textColor = .secondaryLabelColor
                    syncLANFallbackAddressLabel?.stringValue = "兜底 Tailscale：\(tsURL)"
                } else {
                    syncLANFallbackAddressLabel?.textColor = .systemOrange
                    syncLANFallbackAddressLabel?.stringValue = "兜底 Tailscale：待检测（启动 Tailscale 后自动生效）"
                }
                syncLANZoomQRButton?.isEnabled = enabled
                syncLANCopyLinkButton?.isEnabled = enabled
                syncLANSyncNowButton?.isEnabled = enabled
            } else {
                syncLANQRPreviewInfo = nil
                syncLANQRContainer?.isInteractive = false
                syncLANQRImageView?.image = NSImage(systemSymbolName: "wifi.exclamationmark", accessibilityDescription: "未检测到可用网络")
                syncLANQRImageView?.alphaValue = 0.35
                syncLANQROverlayView?.isHidden = true
                syncLANAddressLabel?.textColor = .secondaryLabelColor
                syncLANAddressLabel?.stringValue = "未检测到局域网或 Tailscale 地址，请联网后点刷新检测"
                syncLANFallbackAddressLabel?.isHidden = true
                syncLANZoomQRButton?.isEnabled = false
                syncLANCopyLinkButton?.isEnabled = false
                syncLANSyncNowButton?.isEnabled = false
            }
        } else {
            syncLANHeaderLabel?.stringValue = "局域网直连 · 两步即可同步（免服务器）"
            syncLANStep1Label?.stringValue = enabled
                ? "① 已就绪：确保手机与 Mac 连接同一个 Wi-Fi（也可直连网页临时收发）"
                : "① 打开上方总开关，确保手机与 Mac 连接同一个 Wi-Fi"
            syncLANStep2Label?.stringValue = "② 手机扫码配对：Android 客户端 / iPhone 快捷指令，或直接在浏览器临时收发"

            let ipv6FallbackURL: String? = {
                guard shelfSyncPreferences.enableIPv6Fallback else { return nil }
                let candidate = shelfSyncPreferences.resolveGlobalIPv6ServerURL(
                    activeLANPort: effectivePort,
                    ipv6Interfaces: detectedGlobalIPv6Interfaces
                )
                return (candidate != nil && candidate != lanServerURL) ? candidate : nil
            }()

            if let lanServerURL,
               let pairURL = ShelfSyncCrypto.smartPairingURL(
                   serverURL: lanServerURL,
                   passphrase: shelfSyncPreferences.passphrase,
                   fallbackServerURL: ipv6FallbackURL,
                   pageBaseURL: lanServerURL
               )
            {
                let appURL = ShelfSyncCrypto.appPairingURL(
                    serverURL: lanServerURL,
                    passphrase: shelfSyncPreferences.passphrase,
                    fallbackServerURL: ipv6FallbackURL
                )?.absoluteString ?? pairURL.absoluteString
                var addrLines = ["局域网地址：\(lanServerURL)/pair"]
                if let ipv6FallbackURL {
                    addrLines.append("公网 IPv6 兜底：\(ipv6FallbackURL)")
                }
                syncLANQRPreviewInfo = SyncQRPreviewInfo(
                    title: ipv6FallbackURL != nil ? "扫码配对 · 局域网 + 公网 IPv6 双栈" : "扫码配对 · 局域网直连",
                    subtitle: ipv6FallbackURL != nil
                        ? "同 Wi-Fi 走局域网直连，5G/异地自动走公网 IPv6 免服务器直连"
                        : "同一 Wi-Fi 下免服务器直连，手机扫码 1 秒完成端到端加密配对或网页临时收发",
                    smartURL: pairURL.absoluteString,
                    appPairingURL: appURL,
                    addressLines: addrLines
                )
                syncLANQRContainer?.isInteractive = enabled
                syncLANQRImageView?.image = ShelfSyncCrypto.generateQRCodeImage(for: pairURL.absoluteString, size: 132)
                syncLANQRImageView?.alphaValue = enabled ? 1.0 : 0.42
                syncLANQROverlayView?.isHidden = enabled
                syncLANAddressLabel?.textColor = enabled ? SettingsPage.sync.badgeColor : .secondaryLabelColor
                syncLANAddressLabel?.stringValue = enabled ? "扫码安装/配对：\(lanServerURL)/pair" : "开启后可扫码：\(lanServerURL)/pair"
                if let ipv6FallbackURL {
                    syncLANFallbackAddressLabel?.isHidden = false
                    syncLANFallbackAddressLabel?.textColor = .secondaryLabelColor
                    syncLANFallbackAddressLabel?.stringValue = "公网 IPv6 兜底：\(ipv6FallbackURL)"
                } else if shelfSyncPreferences.enableIPv6Fallback {
                    syncLANFallbackAddressLabel?.isHidden = false
                    if !detectedGlobalIPv6Interfaces.isEmpty,
                       shelfSyncPreferences.lanPreferredInterface.hasSuffix("#v6") || (lanServerURL.contains("[") && lanServerURL.contains("]"))
                    {
                        syncLANFallbackAddressLabel?.textColor = .secondaryLabelColor
                        syncLANFallbackAddressLabel?.stringValue = "公网 IPv6：当前主地址已直接使用公网 IPv6"
                    } else {
                        syncLANFallbackAddressLabel?.textColor = .systemOrange
                        syncLANFallbackAddressLabel?.stringValue = "公网 IPv6 兜底：当前网络未分配公网 IPv6（2000::/3）"
                    }
                } else {
                    syncLANFallbackAddressLabel?.isHidden = true
                }
                syncLANZoomQRButton?.isEnabled = enabled
                syncLANCopyLinkButton?.isEnabled = enabled
                syncLANSyncNowButton?.isEnabled = enabled
            } else {
                syncLANQRPreviewInfo = nil
                syncLANQRContainer?.isInteractive = false
                syncLANQRImageView?.image = NSImage(systemSymbolName: "wifi.exclamationmark", accessibilityDescription: "未检测到局域网")
                syncLANQRImageView?.alphaValue = 0.35
                syncLANQROverlayView?.isHidden = true
                syncLANAddressLabel?.textColor = .secondaryLabelColor
                syncLANAddressLabel?.stringValue = "未检测到局域网 Wi-Fi，请联网后点刷新 IP"
                syncLANFallbackAddressLabel?.isHidden = true
                syncLANZoomQRButton?.isEnabled = false
                syncLANCopyLinkButton?.isEnabled = false
                syncLANSyncNowButton?.isEnabled = false
            }
        }

        // ── 刷新「自部署 / 服务器中心+局域网直传」三步引导区
        syncOneLineCmdLabel?.stringValue = buildOneLineInstallCommand(withHTTPSDomain: false)
        let shServerURL = ShelfSyncCrypto.normalizeServerURLString(shelfSyncPreferences.serverURL)
        let isHybridSelfHosted = (mode == .lanWithSelfHosted)
        syncSHStep1TitleLabel?.stringValue = isHybridSelfHosted
            ? "① 部署中心服务器（如已有自部署服务器，直接跳到第 ② 步）"
            : "① 一行命令部署服务器（在 Linux VPS / NAS 终端粘贴回车，免上传包）"
        syncSHStep2TitleLabel?.stringValue = isHybridSelfHosted
            ? "② 填入自部署服务器地址与访问密钥并测试连通性"
            : "② 填入部署后输出的地址与访问密钥并测试连通性"
        syncSHStep3TitleLabel?.stringValue = isHybridSelfHosted
            ? "③ 开启总开关后扫码配对（服务器为中心，5G/互联网与局域网均可打开，同网保留局域网直传）"
            : "③ 开启总开关后，用手机相机扫码安装与配对（5G / Wi-Fi 任意网络可用）"

        if !shServerURL.isEmpty {
            // 有服务器时严格以服务器为中心与扫码引导宿主，确保互联网（5G/异地）与局域网均可打开二维码页面
            let pairPrimary = shServerURL
            let pairPrimaryKey = shelfSyncPreferences.serverAccessKey
            let pairFallback: String? = (isHybridSelfHosted && lanServerURL != nil && lanServerURL != shServerURL) ? lanServerURL : nil
            let pairFallbackKey = ""

            if let pairURL = ShelfSyncCrypto.smartPairingURL(
                serverURL: pairPrimary,
                passphrase: shelfSyncPreferences.passphrase,
                accessKey: pairPrimaryKey,
                fallbackServerURL: pairFallback,
                fallbackAccessKey: pairFallbackKey
            ) {
                let appURL = ShelfSyncCrypto.appPairingURL(
                    serverURL: pairPrimary,
                    passphrase: shelfSyncPreferences.passphrase,
                    accessKey: pairPrimaryKey,
                    fallbackServerURL: pairFallback,
                    fallbackAccessKey: pairFallbackKey
                )?.absoluteString ?? pairURL.absoluteString
                let lines = isHybridSelfHosted
                    ? [
                        "中心服务器（互联网/局域网通用）：\(shServerURL)/pair",
                        lanServerURL.map { "局域网直传/兜底：\($0)" } ?? "局域网直传：暂未检测到 Wi-Fi",
                    ]
                    : ["服务器地址：\(shServerURL)/pair"]
                syncSelfHostedQRPreviewInfo = SyncQRPreviewInfo(
                    title: isHybridSelfHosted ? "扫码配对 · 服务器中心 + 局域网直传" : "扫码配对 · 自部署服务器",
                    subtitle: isHybridSelfHosted
                        ? "以服务器为中心，5G 互联网与局域网均可扫码直连，Mac 关机不影响其他设备互通"
                        : "任意 Wi-Fi / 5G 网络扫码即连，支持 Android、iPhone 与多端剪贴板互通",
                    smartURL: pairURL.absoluteString,
                    appPairingURL: appURL,
                    addressLines: lines
                )
                syncSelfHostedQRContainer?.isInteractive = enabled
                syncSelfHostedQRImageView?.image = ShelfSyncCrypto.generateQRCodeImage(for: pairURL.absoluteString, size: 132)
                syncSelfHostedQRImageView?.alphaValue = enabled ? 1.0 : 0.42
                syncSelfHostedQROverlayView?.isHidden = enabled
                if isHybridSelfHosted {
                    syncSelfHostedPrimaryLANLabel?.isHidden = false
                    syncSelfHostedPrimaryLANLabel?.textColor = enabled ? SettingsPage.sync.badgeColor : .secondaryLabelColor
                    syncSelfHostedPrimaryLANLabel?.stringValue = enabled ? "扫码中心：\(shServerURL)/pair" : "开启后可扫码：\(shServerURL)/pair"
                    syncSelfHostedAddressLabel?.textColor = .secondaryLabelColor
                    syncSelfHostedAddressLabel?.stringValue = lanServerURL.map { "局域网直传/兜底：\($0)" } ?? "局域网直传：暂未检测到 Wi-Fi"
                } else {
                    syncSelfHostedPrimaryLANLabel?.isHidden = true
                    syncSelfHostedAddressLabel?.textColor = enabled ? SettingsPage.sync.badgeColor : .secondaryLabelColor
                    syncSelfHostedAddressLabel?.stringValue = enabled ? "扫码安装/配对：\(shServerURL)/pair" : "开启后可扫码：\(shServerURL)/pair"
                }
                syncSelfHostedZoomQRButton?.isEnabled = enabled
                syncSelfHostedCopyLinkButton?.isEnabled = enabled
                syncSelfHostedSyncNowButton?.isEnabled = enabled
            }
        } else {
            syncSelfHostedQRPreviewInfo = nil
            syncSelfHostedQRContainer?.isInteractive = false
            syncSelfHostedPrimaryLANLabel?.isHidden = true
            syncSelfHostedQRImageView?.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: "填写服务器地址后生成二维码")
            syncSelfHostedQRImageView?.alphaValue = 0.35
            syncSelfHostedQROverlayView?.isHidden = true
            syncSelfHostedAddressLabel?.textColor = .secondaryLabelColor
            syncSelfHostedAddressLabel?.stringValue = "先完成第 ② 步填写服务器地址，此处自动生成二维码"
            syncSelfHostedZoomQRButton?.isEnabled = false
            syncSelfHostedCopyLinkButton?.isEnabled = false
            syncSelfHostedSyncNowButton?.isEnabled = false
        }

        let preferredShortcutBase = preferredShortcutEndpoint(activeLANPort: effectivePort)?.url
        let activeBase = preferredShortcutBase
            ?? (mode.usesLANRelay ? "http://<Mac局域网IP>:8787" : "https://<你的服务器域名>")
        if let keys = shelfSyncPreferences.derivedKeys {
            syncEndpointSummaryLabel?.stringValue = "快捷指令推送：\(activeBase)/api/v1/shortcuts/push\nRoom ID：\(keys.roomID.prefix(12))…（点下方按钮复制完整值）"
        } else {
            syncEndpointSummaryLabel?.stringValue = "快捷指令推送：\(activeBase)/api/v1/shortcuts/push"
        }
    }

    func preferredShortcutEndpoint(activeLANPort: UInt16?) -> (url: String, accessKey: String)? {
        let lanIfs = detectedLANInterfaces.isEmpty ? ShelfLANNetworkInspector.detectSelectableLANInterfaces() : detectedLANInterfaces
        let v6Ifs = detectedGlobalIPv6Interfaces.isEmpty ? ShelfLANNetworkInspector.detectGlobalIPv6Interfaces() : detectedGlobalIPv6Interfaces
        let tsIfs = detectedTailscaleInterfaces.isEmpty ? ShelfLANNetworkInspector.detectTailscaleInterfaces() : detectedTailscaleInterfaces
        guard let ep = shelfSyncPreferences.resolvePairingEndpoints(
            activeLANPort: activeLANPort,
            interfaces: lanIfs,
            tailscaleInterfaces: tsIfs,
            ipv6Interfaces: v6Ifs
        ) else {
            return nil
        }
        if ShelfSyncCrypto.isPublicInternetURL(ep.primaryURL) {
            return (ep.primaryURL, ep.primaryAccessKey)
        }
        if let fb = ep.fallbackURL, !ShelfSyncCrypto.isPrivateLANOrLoopbackURL(fb) {
            return (fb, ep.fallbackAccessKey)
        }
        return (ep.primaryURL, ep.primaryAccessKey)
    }

    func notifyShelfSyncChanged(restart: Bool = false, seedPeerURL: String? = nil) {
        var info: [String: Any] = ["restart": restart]
        if let seedPeerURL, !seedPeerURL.isEmpty {
            info["seedPeerURL"] = seedPeerURL
        }
        NotificationCenter.default.post(
            name: AppDelegate.shelfSyncDidChangeNotification,
            object: nil,
            userInfo: info
        )
    }

    func persistSyncTextFields(restartIfChanged: Bool, refreshUI: Bool = true) {
        let oldURL = shelfSyncPreferences.serverURL
        let oldPass = shelfSyncPreferences.passphrase
        let oldKey = shelfSyncPreferences.serverAccessKey
        let oldName = shelfSyncPreferences.deviceName
        let oldPort = shelfSyncPreferences.lanPort
        let oldTailscale = shelfSyncPreferences.tailscaleHost

        if let rawPort = syncLANPortRow?.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsedPort = Int(rawPort), (1024...65535).contains(parsedPort)
        {
            shelfSyncPreferences.lanPort = parsedPort
        }
        if let rawTS = syncTailscaleHostRow?.field.stringValue {
            shelfSyncPreferences.tailscaleHost = rawTS
        }
        if let rawURL = syncServerURLRow?.field.stringValue {
            shelfSyncPreferences.serverURL = rawURL
        }
        if let rawPass = syncPassphraseRow?.field.stringValue {
            shelfSyncPreferences.passphrase = rawPass
        }
        if let rawKey = syncAccessKeyRow?.field.stringValue {
            shelfSyncPreferences.serverAccessKey = rawKey
        }
        if let rawName = syncDeviceNameRow?.field.stringValue {
            shelfSyncPreferences.deviceName = rawName
        }

        let changed = oldURL != shelfSyncPreferences.serverURL
            || oldPass != shelfSyncPreferences.passphrase
            || oldKey != shelfSyncPreferences.serverAccessKey
            || oldName != shelfSyncPreferences.deviceName
            || oldPort != shelfSyncPreferences.lanPort
            || oldTailscale != shelfSyncPreferences.tailscaleHost

        if refreshUI {
            refreshSyncPageIfLoaded()
        }
        if changed || restartIfChanged {
            notifyShelfSyncChanged(restart: changed)
        }
    }

    @objc func syncModeChanged(_ sender: NSSegmentedControl) {
        // 必须先读取控件新值，绝不能在读 sender 前触发 refreshSyncPageIfLoaded 把控件弹回旧值！
        let idx = sender.selectedSegment
        guard ShelfSyncMode.allCases.indices.contains(idx) else { return }
        let nextMode = ShelfSyncMode.allCases[idx]
        persistSyncTextFields(restartIfChanged: false, refreshUI: false)
        guard shelfSyncPreferences.mode != nextMode else {
            refreshSyncPageIfLoaded()
            return
        }
        shelfSyncPreferences.mode = nextMode
        feedbackBubble.dismissImmediately()
        refreshSyncPageIfLoaded()
        if shelfSyncPreferences.isEnabled {
            notifyShelfSyncChanged(restart: true)
        }
    }

    @objc func syncLANInterfaceChanged() {
        guard let popUp = syncLANInterfacePopUp else { return }
        let idx = popUp.indexOfSelectedItem
        guard detectedLANInterfaces.indices.contains(idx) else { return }
        shelfSyncPreferences.lanPreferredInterface = detectedLANInterfaces[idx].selectionIdentifier
        shelfSyncServiceProvider?()?.syncLANPublicIPv6AccessPolicy()
        refreshSyncPageIfLoaded()
    }

    @objc func refreshSyncLANInterfaces() {
        refreshSyncPageIfLoaded()
        presentFeedback("已刷新局域网地址", style: .info)
    }

    @objc func syncEnabledChanged(_ sender: NSSwitch) {
        // 必须先读取开关新状态再同步文本框，否则 refreshSyncPageIfLoaded 会把开关弹回关闭！
        let enable = sender.state == .on
        persistSyncTextFields(restartIfChanged: false, refreshUI: false)
        if enable {
            shelfSyncPreferences.ensurePassphraseIfEmpty()
        }
        shelfSyncPreferences.isEnabled = enable
        notifyShelfSyncChanged(restart: enable)
        refreshSyncPageIfLoaded()
        if enable, !shelfSyncPreferences.isConfigured {
            presentFeedback("请填写服务器地址后自动连接", style: .warning)
        }
    }

    #if DEBUG
    /// 供单元测试直接模拟用户点击「多端同步」开关与模式切换器，回归控件回弹缺陷。
    func simulateSyncToggleForTesting(enabled: Bool) {
        guard let row = syncEnabledRow else { return }
        row.toggle.state = enabled ? .on : .off
        syncEnabledChanged(row.toggle)
    }

    func simulateSyncModeSelectForTesting(_ mode: ShelfSyncMode) {
        guard let seg = syncModeControl,
              let idx = ShelfSyncMode.allCases.firstIndex(of: mode)
        else { return }
        seg.selectedSegment = idx
        syncModeChanged(seg)
    }

    var isSyncToggleOnForTesting: Bool {
        syncEnabledRow?.isOn ?? false
    }

    var selectedSyncModeIndexForTesting: Int {
        syncModeControl?.selectedSegment ?? -1
    }

    var isSyncLANGuideVisibleForTesting: Bool {
        syncLANGuideContainer?.isHidden == false
    }

    var isSyncSelfHostedGuideVisibleForTesting: Bool {
        syncSelfHostedGuideContainer?.isHidden == false
    }

    var isDetailSheetPresentedForTesting: Bool {
        activeDetailSheet != nil
    }

    @discardableResult
    func presentSyncQRPreviewForTesting(selfHosted: Bool) -> Bool {
        presentSyncQRCodeEnlargedSheet(forSelfHosted: selfHosted)
    }

    @discardableResult
    func importSyncPairingStringForTesting(_ raw: String) -> Bool {
        applyImportedSyncPairing(raw)
    }
    #endif

    @objc func enlargeLANQRCodeClicked() {
        presentSyncQRCodeEnlargedSheet(forSelfHosted: false)
    }

    @objc func enlargeSelfHostedQRCodeClicked() {
        presentSyncQRCodeEnlargedSheet(forSelfHosted: true)
    }

    @discardableResult
    func presentSyncQRCodeEnlargedSheet(forSelfHosted: Bool) -> Bool {
        persistSyncTextFields(restartIfChanged: false)
        guard shelfSyncPreferences.isEnabled else {
            presentFeedback("请先开启「开启多端实时同步」后再放大扫码", style: .info)
            return false
        }
        let info = forSelfHosted ? syncSelfHostedQRPreviewInfo : syncLANQRPreviewInfo
        guard let info else {
            presentFeedback(
                forSelfHosted ? "请先填写服务器地址后再查看二维码" : "未检测到可用网络地址，请联网后刷新",
                style: .warning
            )
            return false
        }
        if !forSelfHosted {
            shelfSyncServiceProvider?()?.prewarmIOSShortcutIfAppropriate()
        }
        let sheet = SettingsDetailSheetPanel.makeQRCodePreviewSheet(
            title: info.title,
            subtitle: info.subtitle,
            qrPayload: info.smartURL,
            addressLines: info.addressLines,
            primaryButtonTitle: "复制配对码",
            secondaryButtonTitle: "复制网页引导链接",
            onCopyPrimary: { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(info.appPairingURL, forType: .string)
                self?.presentFeedback("已复制配对码", style: .success)
            },
            onCopySecondary: { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(info.smartURL, forType: .string)
                self?.presentFeedback("已复制网页引导链接", style: .success)
            },
            onClose: { [weak self] in
                self?.dismissActiveDetailSheet()
            }
        )
        presentDetailSheet(sheet)
        return true
    }

    @objc func showImportSyncPairingSheet() {
        let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prefill = ShelfSyncCrypto.parsePairingString(clip) != nil ? clip : ""
        let sheet = SettingsDetailSheetPanel.makeImportPairingSheet(
            initialValue: prefill,
            onImport: { [weak self] raw in
                guard let self else { return }
                if self.applyImportedSyncPairing(raw) {
                    self.dismissActiveDetailSheet()
                }
            },
            onClose: { [weak self] in
                self?.dismissActiveDetailSheet()
            }
        )
        presentDetailSheet(sheet)
    }

    @discardableResult
    func applyImportedSyncPairing(_ raw: String) -> Bool {
        guard let cfg = ShelfSyncCrypto.parsePairingString(raw) else {
            presentFeedback("未识别有效配对码或链接，请检查后重试", style: .warning)
            return false
        }
        // 严格遵循架构边界：
        // - 有公网/自部署服务器（或带 accessKey / 独立 Tailscale 自部署）时以服务器为中心；
        // - 纯局域网地址（含局域网 + 公网 IPv6 双栈）则加入去中心化局域网对等网，并通过通知把 seedPeerURL 透传到新建服务。
        let primaryIsPublic = ShelfSyncCrypto.isPublicInternetURL(cfg.serverURL)
        let primaryIsTailscale: Bool = {
            let host = URLComponents(string: cfg.serverURL)?.host?.lowercased() ?? ""
            return host.hasSuffix(".ts.net") || ShelfLANNetworkInspector.isTailscaleIPv4(host)
        }()
        let primaryIsPrivateNAS = !cfg.accessKey.isEmpty
        if primaryIsPublic || primaryIsPrivateNAS || (primaryIsTailscale && cfg.fallbackServerURL.isEmpty) {
            shelfSyncPreferences.mode = .selfHosted
            shelfSyncPreferences.serverURL = cfg.serverURL
            shelfSyncPreferences.serverAccessKey = cfg.accessKey
            shelfSyncPreferences.passphrase = cfg.passphrase
            shelfSyncPreferences.isEnabled = true
            refreshSyncPageIfLoaded()
            notifyShelfSyncChanged(restart: true)
            presentFeedback("已导入服务器配置并开始连接", style: .success)
            return true
        }
        let fallbackIsIPv6Literal = cfg.fallbackServerURL.contains("[") && cfg.fallbackServerURL.contains("]")
        if ShelfSyncCrypto.isPublicInternetURL(cfg.fallbackServerURL) && !fallbackIsIPv6Literal {
            shelfSyncPreferences.mode = .selfHosted
            shelfSyncPreferences.serverURL = cfg.fallbackServerURL
            shelfSyncPreferences.serverAccessKey = cfg.fallbackAccessKey
            shelfSyncPreferences.passphrase = cfg.passphrase
            shelfSyncPreferences.isEnabled = true
            refreshSyncPageIfLoaded()
            notifyShelfSyncChanged(restart: true)
            presentFeedback("已导入中心服务器配置并开始连接", style: .success)
            return true
        }
        shelfSyncPreferences.mode = .lan
        if fallbackIsIPv6Literal {
            shelfSyncPreferences.enableIPv6Fallback = true
        }
        shelfSyncPreferences.passphrase = cfg.passphrase
        shelfSyncPreferences.isEnabled = true
        shelfSyncServiceProvider?()?.addLANSeedPeerURL(cfg.serverURL)
        refreshSyncPageIfLoaded()
        notifyShelfSyncChanged(restart: true, seedPeerURL: cfg.serverURL)
        presentFeedback("已加入去中心化局域网房间", style: .success)
        return true
    }

    @objc func syncFieldsEdited() {
        persistSyncTextFields(restartIfChanged: false)
    }

    @objc func regenerateSyncPassphrase() {
        let generated = ShelfSyncCrypto.generateStrongPassphrase()
        shelfSyncPreferences.passphrase = generated
        syncPassphraseRow?.field.stringValue = generated
        refreshSyncPageIfLoaded()
        if shelfSyncPreferences.isEnabled {
            notifyShelfSyncChanged(restart: true)
        }
        presentFeedback("已生成新同步口令，请重新扫码配对", style: .info)
    }

    @objc func copySyncPassphrase() {
        persistSyncTextFields(restartIfChanged: false)
        guard !shelfSyncPreferences.passphrase.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shelfSyncPreferences.passphrase, forType: .string)
        presentFeedback("已复制同步口令", style: .success)
    }

    @objc func testSyncConnection() {
        persistSyncTextFields(restartIfChanged: false)
        syncTestButton?.isEnabled = false
        syncTestButton?.title = "测试中…"
        syncTailscaleTestButton?.isEnabled = false
        syncTailscaleTestButton?.title = "测试中…"
        presentFeedback("正在测试同步连接…", style: .loading)

        let prefs = shelfSyncPreferences
        let store = resolveShelfStore()
        let service = shelfSyncServiceProvider?() ?? ShelfSyncService(preferences: prefs, store: store)

        Task { @MainActor [weak self] in
            let result = await service.testConnection()
            guard let self else { return }
            self.syncTestButton?.isEnabled = true
            self.syncTestButton?.title = "测试连接"
            self.syncTailscaleTestButton?.isEnabled = true
            self.syncTailscaleTestButton?.title = "测试 Tailscale"
            guard self.currentPage == .sync else { return }
            switch result {
            case .success(let info):
                self.presentFeedback("连接正常 · \(info.rttMs) ms", style: .success)
            case .failure(let error):
                self.presentFeedback("连接失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
            }
        }
    }

    @objc func triggerSyncNow() {
        persistSyncTextFields(restartIfChanged: false)
        guard shelfSyncPreferences.isEnabled else {
            presentFeedback("请先开启多端同步", style: .info)
            return
        }
        if let svc = shelfSyncServiceProvider?() {
            svc.syncNow()
            presentFeedback("已触发增量同步", style: .success)
        } else {
            notifyShelfSyncChanged(restart: true)
        }
    }

    @objc func copySyncPairingLink() {
        persistSyncTextFields(restartIfChanged: false)
        let activePort = shelfSyncServiceProvider?()?.activeLANPort ?? 0
        let lanIfs = detectedLANInterfaces.isEmpty ? ShelfLANNetworkInspector.detectSelectableLANInterfaces() : detectedLANInterfaces
        let v6Ifs = lanIfs.filter(\.isIPv6)
        guard let endpoints = shelfSyncPreferences.resolvePairingEndpoints(
            activeLANPort: activePort > 0 ? activePort : nil,
            interfaces: lanIfs,
            tailscaleInterfaces: detectedTailscaleInterfaces.isEmpty ? ShelfLANNetworkInspector.detectTailscaleInterfaces() : detectedTailscaleInterfaces,
            ipv6Interfaces: v6Ifs
        ),
        let url = ShelfSyncCrypto.appPairingURL(
            serverURL: endpoints.primaryURL,
            passphrase: shelfSyncPreferences.passphrase,
            accessKey: endpoints.primaryAccessKey,
            fallbackServerURL: endpoints.fallbackURL,
            fallbackAccessKey: endpoints.fallbackAccessKey
        ) else {
            presentFeedback(shelfSyncPreferences.mode.usesSelfHostedServer ? "请先填写服务器地址与口令" : "未检测到可用局域网或 Tailscale 地址", style: .warning)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        presentFeedback(endpoints.fallbackURL != nil ? "已复制双通道配对码（含自动兜底）" : "已复制配对码", style: .success)
    }

    @objc func exportSignedIOSShortcut() {
        persistSyncTextFields(restartIfChanged: false)
        let activePort = shelfSyncServiceProvider?()?.activeLANPort ?? 0
        guard let scEndpoint = preferredShortcutEndpoint(activeLANPort: activePort > 0 ? activePort : nil),
              let keys = shelfSyncPreferences.derivedKeys
        else {
            presentFeedback(shelfSyncPreferences.mode.usesSelfHostedServer ? "请先填写服务器地址与口令" : "未检测到可用局域网或 Tailscale 地址", style: .warning)
            return
        }
        let config = IOSShortcutConfig(
            serverURL: scEndpoint.url,
            roomID: keys.roomID,
            authToken: keys.authToken,
            accessKey: scEndpoint.accessKey
        )
        presentFeedback("正在生成快捷指令…", style: .loading)
        Task.detached(priority: .userInitiated) {
            do {
                let data = try IOSShortcutGenerator.generateSignedShortcut(kind: .sync, config: config)
                let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let outURL = downloadsDir.appendingPathComponent(IOSShortcutKind.sync.filename)
                try data.write(to: outURL, options: .atomic)
                await MainActor.run { [weak self] in
                    NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    guard let self, self.currentPage == .sync else { return }
                    self.presentFeedback("已导出 iOS 快捷指令", style: .success)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.currentPage == .sync else { return }
                    self.presentFeedback("导出失败：\(SettingsFeedbackBubbleView.conciseDetail(error.localizedDescription))", style: .error)
                }
            }
        }
    }

    @objc func syncPolicyToggled() {
        if let row = syncImagesRow { shelfSyncPreferences.syncImages = row.isOn }
        if let row = syncAutoCopyRow { shelfSyncPreferences.autoCopyRemoteToPasteboard = row.isOn }
        if let row = syncPinFavRow { shelfSyncPreferences.syncPinnedAndFavorites = row.isOn }
        if let row = syncShortcutsRow { shelfSyncPreferences.allowPlaintextShortcuts = row.isOn }
        if let row = syncIPv6FallbackRow { shelfSyncPreferences.enableIPv6Fallback = row.isOn }
        shelfSyncServiceProvider?()?.syncLANPublicIPv6AccessPolicy()
        shelfSyncServiceProvider?()?.refreshShortcutSnapshotPolicy()
        refreshSyncPageIfLoaded()
    }

    @objc func syncMaxImageMBChanged() {
        guard let popUp = syncMaxImageMBPopUp else { return }
        let idx = popUp.indexOfSelectedItem
        guard Self.syncMaxImageMBOptions.indices.contains(idx) else { return }
        shelfSyncPreferences.maxSyncImageMB = Self.syncMaxImageMBOptions[idx]
    }

    @objc func copyShortcutPushURL() {
        persistSyncTextFields(restartIfChanged: false)
        let activePort = shelfSyncServiceProvider?()?.activeLANPort ?? 0
        let base = preferredShortcutEndpoint(activeLANPort: activePort > 0 ? activePort : nil)?.url
            ?? "http://<你的服务器IP>:8787"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(base)/api/v1/shortcuts/push", forType: .string)
        presentFeedback("已复制推送地址", style: .success)
    }

    @objc func copySyncRoomID() {
        persistSyncTextFields(restartIfChanged: false)
        guard let keys = shelfSyncPreferences.derivedKeys else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(keys.roomID, forType: .string)
        presentFeedback("已复制 Room ID", style: .success)
    }

    @objc func copySyncAuthToken() {
        persistSyncTextFields(restartIfChanged: false)
        guard let keys = shelfSyncPreferences.derivedKeys else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Bearer \(keys.authToken)", forType: .string)
        presentFeedback("已复制鉴权令牌", style: .success)
    }

    @objc func copySelfHostOneLineCommand() {
        persistSyncTextFields(restartIfChanged: false)
        let cmd = buildOneLineInstallCommand(withHTTPSDomain: false)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        presentFeedback("已复制安装命令", style: .success)
    }

    @objc func copySelfHostHTTPSCommand() {
        persistSyncTextFields(restartIfChanged: false)
        let cmd = buildOneLineInstallCommand(withHTTPSDomain: true)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        presentFeedback("已复制 HTTPS 安装命令", style: .success)
    }

    @objc func copySelfHostDockerCommand() {
        persistSyncTextFields(restartIfChanged: false)
        let cmd = buildOneLineDockerCommand()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        presentFeedback("已复制 Docker 启动命令", style: .success)
    }

    @objc func resetToolbarCustomization() {
        settings.setToolbarHiddenSlots([])
        ToolbarCustomizationStore.shared.resetToDefault(for: .screenshot)
        toolbarSlotGrid?.update(hiddenSlots: settings.toolbarHiddenSlots)
        presentFeedback("已恢复默认工具栏", style: .success)
    }

}
