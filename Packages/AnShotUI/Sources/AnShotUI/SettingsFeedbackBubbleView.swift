//
//  SettingsFeedbackBubbleView.swift
//  AnShotUI
//
//  设置窗口内容舞台底部居中的原生真毛玻璃悬浮反馈气泡。
//
//  ── 为什么独立于窗口表单布局 ──────────────────────────────────
//  把「测试连接 / 整理 / 复制 / 检查更新」等瞬态结果塞进卡片按钮右侧的
//  内联标签，长译文或报错会直接把整张卡片与设置窗口横向撑爆。
//  这里以独立 overlay 浮层叠放在舞台底部上方，视觉 100% 同源 `ToastPresenter`
//  的 `AnShotGlassSurfaceView` 液态毛玻璃胶囊：
//  - 绝不参与表单卡片与窗口尺寸的 Auto Layout 计算，彻底杜绝撑大窗口；
//  - 不受「关闭全局完成轻提示」静默开关影响（用户在设置窗内主动点击测试/整理
//    时始终需要即时答复）；
//  - 切页或关闭窗口时同步销毁定时器与动画，保持空闲零残留。
//
import AppKit

/// 设置窗口内悬浮液态玻璃反馈气泡。
@MainActor
final class SettingsFeedbackBubbleView: NSView {

    enum Style: Equatable {
        case info
        case success
        case warning
        case error
        case loading

        var symbolName: String? {
            switch self {
            case .info:    return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error:   return "xmark.circle.fill"
            case .loading: return nil
            }
        }

        var tintColor: NSColor {
            switch self {
            case .info:    return AnShotTheme.accent
            case .success: return AnShotTheme.success
            case .warning: return AnShotTheme.warning
            case .error:   return AnShotTheme.danger
            case .loading: return .secondaryLabelColor
            }
        }

        var defaultDuration: TimeInterval {
            switch self {
            case .loading: return 0
            case .info, .success: return 2.4
            case .warning, .error: return 3.6
            }
        }
    }

    /// 气泡最大宽度上限（视觉紧凑，绝不横跨整页）。
    static let maxBubbleWidth: CGFloat = 380

    private let surface: AnShotGlassSurfaceView
    private let iconView: NSImageView
    private let spinner: NSProgressIndicator
    private let messageLabel: NSTextField
    private let actionButton: NSButton
    private let stack: NSStackView

    private var dismissTimer: Timer?
    private var generation: UInt64 = 0
    private var activeDuration: TimeInterval = 0
    private var isHovered = false
    private var actionHandler: (() -> Void)?
    private var currentStyle: Style = .info
    private var hoverTrackingArea: NSTrackingArea?

    /// 供测试读取当前气泡是否处于展示态及文案/样式。
    var isPresentedForTesting: Bool { !isHidden }
    var displayedMessageForTesting: String { messageLabel.stringValue }
    var displayedStyleForTesting: Style { currentStyle }

    override init(frame frameRect: NSRect = .zero) {
        surface = AnShotGlassSurfaceView(
            frame: .zero,
            cornerRadius: AnShotTheme.popoverRadius,
            isSecondaryPanel: true,
            blendingMode: .withinWindow
        )
        surface.translatesAutoresizingMaskIntoConstraints = false

        iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isHidden = true

        messageLabel = NSTextField(wrappingLabelWithString: "")
        messageLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.alignment = .left
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.maximumNumberOfLines = 2
        messageLabel.isSelectable = false
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        actionButton = NSButton(title: "", target: nil, action: nil)
        actionButton.isBordered = false
        actionButton.bezelStyle = .regularSquare
        actionButton.focusRingType = .none
        actionButton.font = .systemFont(ofSize: 11.5, weight: .semibold)
        actionButton.wantsLayer = true
        actionButton.layer?.cornerRadius = AnShotTheme.controlRadius
        actionButton.layer?.cornerCurve = .continuous
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.isHidden = true

        stack = NSStackView(views: [iconView, spinner, messageLabel, actionButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false
        isHidden = true
        alphaValue = 0

        actionButton.target = self
        actionButton.action = #selector(actionButtonClicked)

        surface.onClick = { [weak self] in
            self?.dismiss(animated: true)
        }

        addSubview(surface)
        surface.addSubview(stack)

        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),

            actionButton.heightAnchor.constraint(equalToConstant: 22),

            stack.topAnchor.constraint(equalTo: surface.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -9),
            stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 13),
            stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -13),

            widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxBubbleWidth),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])

        refreshVisualTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 清洗并截断冗长的底层错误或说明，保证气泡文案简短易读。
    static func conciseDetail(_ raw: String, maxCharacters: Int = 46) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxCharacters else { return collapsed }
        return String(collapsed.prefix(maxCharacters - 1)) + "…"
    }

    /// 展示或原地替换为一条精简气泡反馈。
    func show(
        _ message: String,
        style: Style = .info,
        actionTitle: String? = nil,
        duration: TimeInterval? = nil,
        action: (() -> Void)? = nil
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        generation &+= 1
        let currentGen = generation
        currentStyle = style
        actionHandler = action

        messageLabel.stringValue = message

        if style == .loading {
            iconView.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            iconView.isHidden = false
            if let symbol = style.symbolName {
                iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                iconView.contentTintColor = style.tintColor
            }
        }

        let trimmedAction = actionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedAction, !trimmedAction.isEmpty, action != nil {
            actionButton.title = "  \(trimmedAction)  "
            actionButton.isHidden = false
        } else {
            actionButton.title = ""
            actionButton.isHidden = true
        }

        let resolvedDuration: TimeInterval
        if let duration {
            resolvedDuration = max(0, duration)
        } else if action != nil {
            resolvedDuration = 5.5
        } else {
            resolvedDuration = style.defaultDuration
        }
        activeDuration = resolvedDuration

        refreshVisualTokens()
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateShadowPath()

        let wasHidden = isHidden || alphaValue < 0.05
        isHidden = false
        if wasHidden {
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }

        if resolvedDuration > 0 && !isHovered {
            scheduleDismiss(after: resolvedDuration, generation: currentGen)
        }
    }

    /// 淡出或立即收起气泡。
    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !isHidden else {
            cleanupState()
            return
        }
        generation &+= 1
        let expectedGen = generation
        if !animated {
            cleanupState()
            alphaValue = 0
            isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                self.cleanupState()
                self.isHidden = true
            }
        })
    }

    /// 立即同步收起并释放定时器、动画与动作闭包（切页 / 关窗调用）。
    func dismissImmediately() {
        dismiss(animated: false)
    }

    private func cleanupState() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        actionHandler = nil
        activeDuration = 0
        isHovered = false
    }

    private func scheduleDismiss(after interval: TimeInterval, generation expectedGen: UInt64) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard interval > 0 else { return }
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == expectedGen else { return }
                self.dismiss(animated: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer
    }

    @objc private func actionButtonClicked() {
        let handler = actionHandler
        dismissImmediately()
        handler?()
    }

    override func layout() {
        super.layout()
        updateShadowPath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshVisualTokens()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        guard !isHidden, activeDuration > 0 else { return }
        scheduleDismiss(after: max(1.0, activeDuration * 0.6), generation: generation)
    }

    private func refreshVisualTokens() {
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)
        let palette = AnShotTheme.GlassPalette.resolve(isDark: isDark)

        actionButton.contentTintColor = palette.primaryInk
        actionButton.layer?.backgroundColor = palette.controlFill.cgColor
        actionButton.layer?.borderWidth = 0.5
        actionButton.layer?.borderColor = palette.controlBorder.cgColor

        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = isDark ? 0.42 : 0.16
        layer?.shadowRadius = isDark ? 14 : 10
        layer?.shadowOffset = CGSize(width: 0, height: -4)
    }

    private func updateShadowPath() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let radius = min(AnShotTheme.popoverRadius, min(bounds.width, bounds.height) / 2)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}
