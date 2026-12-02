//
//  RecordingFailurePanel.swift
//  AnShotUI
//
//  非阻塞、永不卡死桌面的录制失败浮层通知卡片。
//
//  ── 为什么必须彻底替代 `NSAlert.runModal()` ────────────────────────
//
//  anShot 是 `LSUIElement = true` 菜单栏代理程序。直接调用阻塞的 `NSAlert.runModal()`
//  会冻结主线程事件循环（连同 `releaseRecordingUI()` 排队的延迟释放一起锁死），
//  在 macOS 26/27 下极易导致弹窗无法接收鼠标点击、整个菜单栏应用假死。
//
//  改为 `.nonactivatingPanel` 浮动液态玻璃通知卡片：
//    - 完全非阻塞，绝不锁死 RunLoop 或桌面；
//    - 任意按钮支持首击即触发（`acceptsFirstMouse`），按 Esc / 回车也可即时关闭；
//    - 关闭即彻底销毁释放，严守空闲期零窗口纪律。
//

import AnShotCore
import AppKit
import Foundation

@MainActor
final class RecordingFailurePanel: NSObject {

    private let panel: NSPanel
    private var localKeyMonitor: Any?
    private var onCloseCallback: (() -> Void)?

    private var revealURL: URL?
    private var onRevealAction: ((URL) -> Void)?
    private var onSettingsAction: (() -> Void)?

    var isVisible: Bool { panel.isVisible }

    init(
        title: String = "录制失败",
        message: String,
        kept: KeptRecording?,
        showsSettingsButton: Bool,
        onReveal: ((URL) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.revealURL = kept?.url
        self.onRevealAction = onReveal
        self.onSettingsAction = onOpenSettings
        self.onCloseCallback = onClose

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.appearance = nil
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true

        buildContent(
            title: title,
            message: message,
            kept: kept,
            showsSettingsButton: showsSettingsButton
        )
    }

    func show() {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let visible = screen?.visibleFrame {
            let size = panel.frame.size
            let origin = CGPoint(
                x: (visible.midX - size.width * 0.5).rounded(),
                y: (visible.midY - size.height * 0.5 + 40).rounded()
            )
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        installEscapeMonitor()
        panel.orderFrontRegardless()
        AnShotMotion.animatePanelPresent(panel, offsetY: 6)
    }

    func dismiss() {
        removeEscapeMonitor()
        panel.orderOut(nil)
        panel.close()
        let cb = onCloseCallback
        onCloseCallback = nil
        onRevealAction = nil
        onSettingsAction = nil
        cb?()
    }

    private func buildContent(
        title: String,
        message: String,
        kept: KeptRecording?,
        showsSettingsButton: Bool
    ) {
        let width: CGFloat = 410
        let container = AnShotGlassSurfaceView(
            frame: NSRect(x: 0, y: 0, width: width, height: 180),
            cornerRadius: AnShotTheme.floatingRadius,
            isSecondaryPanel: true
        )
        panel.contentView = container

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "警告") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
            iconView.image = sym.withSymbolConfiguration(cfg)
        }
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor

        let headerRow = NSStackView(views: [iconView, titleLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        var detailLines = [message]
        if let kept {
            detailLines.append(
                kept.isAtRequestedLocation
                    ? "已录片段已保留：\(kept.url.lastPathComponent)"
                    : "已录片段暂存临时目录：\(kept.url.path)"
            )
        }
        if showsSettingsButton {
            detailLines.append("可在「系统设置 › 隐私与安全性」开启权限后重试。")
        }

        let bodyLabel = NSTextField(wrappingLabelWithString: detailLines.joined(separator: "\n"))
        bodyLabel.font = .systemFont(ofSize: 12.5)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.maximumNumberOfLines = 8

        var buttons: [NSView] = []
        if kept != nil {
            let revealBtn = FirstMouseActionButton(title: "在访达中显示", target: self, action: #selector(revealTapped))
            revealBtn.bezelStyle = .rounded
            revealBtn.controlSize = .regular
            buttons.append(revealBtn)
        }
        if showsSettingsButton {
            let settingsBtn = FirstMouseActionButton(title: "打开系统设置", target: self, action: #selector(settingsTapped))
            settingsBtn.bezelStyle = .rounded
            settingsBtn.controlSize = .regular
            buttons.append(settingsBtn)
        }
        let okBtn = FirstMouseActionButton(title: "知道了", target: self, action: #selector(okTapped))
        okBtn.bezelStyle = .rounded
        okBtn.controlSize = .regular
        okBtn.keyEquivalent = "\r"
        buttons.append(okBtn)

        let buttonRow = NSStackView(views: buttons)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let stack = NSStackView(views: [headerRow, bodyLabel, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            bodyLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.trailingAnchor.constraint(equalTo: stack.trailingAnchor)
        ])

        container.layoutSubtreeIfNeeded()
        let finalHeight = max(132, ceil(stack.fittingSize.height) + 32)
        let size = CGSize(width: width, height: finalHeight)
        panel.setContentSize(size)
        container.frame = NSRect(origin: .zero, size: size)
        container.layoutSubtreeIfNeeded()
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.keyCode == 53 || event.keyCode == 36 { // Esc / Return
                self.dismiss()
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    @objc private func okTapped() { dismiss() }

    @objc private func revealTapped() {
        if let url = revealURL {
            onRevealAction?(url)
        }
        dismiss()
    }

    @objc private func settingsTapped() {
        onSettingsAction?()
        dismiss()
    }
}

/// 即使菜单栏应用未激活，首次点击也立即触发响应的按钮。
private final class FirstMouseActionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
