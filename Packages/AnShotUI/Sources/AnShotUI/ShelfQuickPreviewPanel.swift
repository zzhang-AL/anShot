//
//  ShelfQuickPreviewPanel.swift
//  AnShotUI
//
//  暂存坞卡片快速预览浮层（Space / 右键「快速预览」）：
//  - 针对截图原图、长文本/命令代码、长链接、色值、文件列表与便签提供就近高清浮层预览；
//  - 严格自适应五种停靠形态的就近展开方向并钳制在目标屏幕安全区内；
//  - 支持 Space / Esc 瞬关、Enter 直接输入、⌥+Enter / ⌘C 仅复制，关闭后彻底释放位图与窗口引用。
//

import AnShotCore
import AppKit
import ImageIO
import QuartzCore

/// 快速预览浮层的操作回调集合。
@MainActor
struct ShelfQuickPreviewActions {
    let onPaste: (ShelfClipboardItem) -> Void
    let onCopy: (ShelfClipboardItem) -> Void
    let onPinImage: ((ShelfClipboardItem) -> Void)?
    let onClose: () -> Void
}

/// 承载预览内容的非激活毛玻璃面板：接收 Space / Esc / Enter / ⌘C 按键但不抢占系统菜单栏。
private final class ShelfQuickPreviewWindow: NSPanel {

    var onDismiss: (() -> Void)?
    var onActivate: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 49, 53: // Space / Esc
            onDismiss?()
            return
        case 36, 76: // Return / Keypad Enter
            onActivate?(flags.contains(.option))
            return
        case 8 where flags.contains(.command): // ⌘C
            // 若用户正在文本区划选了局部内容，则优先交给 NSTextView 原生复制；否则整条复制。
            if let textView = firstResponder as? NSTextView, textView.selectedRange().length > 0 {
                super.keyDown(with: event)
            } else {
                onActivate?(true)
            }
            return
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}

/// 暂存坞快速预览控制器（按需懒建、关闭后释放图片纹理，空闲零常驻定时器）。
@MainActor
final class ShelfQuickPreviewController {

    private var previewWindow: ShelfQuickPreviewWindow?
    private var rootView: ShelfQuickPreviewRootView?
    private(set) var currentItemID: UUID?
    private var currentActions: ShelfQuickPreviewActions?
    /// 预览打开期间的轻量同进程点击监听（点到预览窗外任意本应用窗口立即关预览，关闭即销毁零常驻）。
    private var localOutsideClickMonitor: Any?

    /// 当前是否正在展示预览浮层。
    var isVisible: Bool {
        previewWindow?.isVisible == true
    }

    /// 当前预览浮层在屏幕坐标系下的外框（供父控制器判断外部点击）。
    var windowFrameOnScreen: NSRect? {
        guard let previewWindow, previewWindow.isVisible else { return nil }
        return previewWindow.frame
    }

    #if DEBUG
    /// 供测试观测：当前预览窗口实例。
    var windowForTesting: NSWindow? { previewWindow }
    #endif

    /// 切换预览：若正在预览同一条则关闭；否则就近弹出或切换到目标条目。
    func toggle(
        item: ShelfClipboardItem,
        anchorScreenRect: NSRect,
        placement: TopDockShelfPlacement,
        theme: TopDockShelfTheme,
        screen: NSScreen?,
        level: NSWindow.Level,
        actions: ShelfQuickPreviewActions
    ) {
        if isVisible, currentItemID == item.id {
            dismiss()
            return
        }
        present(
            item: item,
            anchorScreenRect: anchorScreenRect,
            placement: placement,
            theme: theme,
            screen: screen,
            level: level,
            actions: actions
        )
    }

    /// 展示指定条目的高清快速预览浮层。
    func present(
        item: ShelfClipboardItem,
        anchorScreenRect: NSRect,
        placement: TopDockShelfPlacement,
        theme: TopDockShelfTheme,
        screen: NSScreen?,
        level: NSWindow.Level,
        actions: ShelfQuickPreviewActions
    ) {
        currentItemID = item.id
        currentActions = actions

        let panelSize = Self.preferredSize(for: item)
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.resolvedFrame(
            size: panelSize,
            anchorRect: anchorScreenRect,
            placement: placement,
            visibleFrame: visibleFrame
        )

        let window = makeWindowIfNeeded(frame: frame, level: level)
        window.level = level
        window.onDismiss = { [weak self] in
            self?.dismiss()
        }
        window.onActivate = { [weak self] copyOnly in
            guard let self else { return }
            let capturedActions = self.currentActions
            self.dismiss(notifyOwner: false)
            if copyOnly {
                capturedActions?.onCopy(item)
            } else {
                capturedActions?.onPaste(item)
            }
            capturedActions?.onClose()
        }

        let content = ShelfQuickPreviewRootView(
            item: item,
            theme: theme,
            onPaste: { [weak self] in
                guard let self else { return }
                let captured = self.currentActions
                self.dismiss(notifyOwner: false)
                captured?.onPaste(item)
                captured?.onClose()
            },
            onCopy: { [weak self] in
                guard let self else { return }
                let captured = self.currentActions
                self.dismiss(notifyOwner: false)
                captured?.onCopy(item)
                captured?.onClose()
            },
            onPinImage: actions.onPinImage.map { handler in
                { [weak self] in
                    guard let self else { return }
                    let capturedClose = self.currentActions?.onClose
                    self.dismiss(notifyOwner: false)
                    handler(item)
                    capturedClose?()
                }
            },
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )
        content.frame = NSRect(origin: .zero, size: frame.size)
        content.autoresizingMask = [.width, .height]
        rootView = content
        window.contentView = content
        window.setFrame(frame, display: true)
        installLocalOutsideClickMonitor()

        if AnShotMotion.prefersReducedMotion {
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil)
            return
        }

        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            window.animator().alphaValue = 1
        }
    }

    /// 立即收起预览浮层并释放原图位图缓存。
    func dismiss(notifyOwner: Bool = true) {
        removeLocalOutsideClickMonitor()
        let wasVisible = isVisible
        let closeCallback = notifyOwner ? currentActions?.onClose : nil
        currentItemID = nil
        currentActions = nil

        if let window = previewWindow {
            window.orderOut(nil)
            window.contentView = nil
        }
        rootView = nil

        if wasVisible {
            closeCallback?()
        }
    }

    private func installLocalOutsideClickMonitor() {
        guard localOutsideClickMonitor == nil else { return }
        localOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let preview = self.previewWindow, preview.isVisible else { return }
                if event.window !== preview {
                    self.dismiss()
                }
            }
            return event
        }
    }

    private func removeLocalOutsideClickMonitor() {
        if let monitor = localOutsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            localOutsideClickMonitor = nil
        }
    }

    /// 彻底销毁浮层资源。
    func discard() {
        dismiss(notifyOwner: false)
        previewWindow?.close()
        previewWindow = nil
    }

    private func makeWindowIfNeeded(frame: NSRect, level: NSWindow.Level) -> ShelfQuickPreviewWindow {
        if let previewWindow {
            return previewWindow
        }
        let window = ShelfQuickPreviewWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = level
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = true
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        previewWindow = window
        return window
    }

    /// 按条目类型估算最舒展的预览浮层尺寸。
    static func preferredSize(for item: ShelfClipboardItem) -> NSSize {
        switch item.kind {
        case .image:
            if let pw = item.imagePixelWidth, let ph = item.imagePixelHeight, pw > 0, ph > 0 {
                let aspect = CGFloat(pw) / CGFloat(ph)
                let maxCanvasW: CGFloat = 520
                let maxCanvasH: CGFloat = 380
                let canvasW: CGFloat
                let canvasH: CGFloat
                if aspect >= maxCanvasW / maxCanvasH {
                    canvasW = min(maxCanvasW, max(300, CGFloat(pw) / 2))
                    canvasH = max(180, canvasW / aspect)
                } else {
                    canvasH = min(maxCanvasH, max(200, CGFloat(ph) / 2))
                    canvasW = max(300, min(maxCanvasW, canvasH * aspect))
                }
                return NSSize(width: ceil(canvasW) + 28, height: ceil(canvasH) + 86)
            }
            return NSSize(width: 460, height: 360)
        case .color:
            return NSSize(width: 360, height: 248)
        case .link:
            return NSSize(width: 440, height: 240)
        case .file:
            let rows = min(8, max(2, item.fileURLs.count))
            return NSSize(width: 440, height: CGFloat(130 + rows * 28))
        case .text, .note:
            let length = (item.textContent ?? item.title).count
            if length > 420 {
                return NSSize(width: 500, height: 372)
            }
            return NSSize(width: 440, height: 286)
        }
    }

    /// 按当前停靠形态和卡片锚点自动推算不遮挡卡片且不出屏的浮层坐标。
    static func resolvedFrame(
        size: NSSize,
        anchorRect: NSRect,
        placement: TopDockShelfPlacement,
        visibleFrame: NSRect
    ) -> NSRect {
        let gap: CGFloat = 12
        let margin: CGFloat = 14
        let rawOrigin: NSPoint

        switch placement {
        case .topNotch:
            // 刘海在顶部，预览紧贴卡片下方居中弹出
            rawOrigin = NSPoint(
                x: anchorRect.midX - size.width / 2,
                y: anchorRect.minY - size.height - gap
            )
        case .bottomDock:
            // 底部托盘在底部，预览紧贴卡片上方弹出
            rawOrigin = NSPoint(
                x: anchorRect.midX - size.width / 2,
                y: anchorRect.maxY + gap
            )
        case .leftEdge:
            // 左侧抽屉向右展开到屏幕内侧
            rawOrigin = NSPoint(
                x: anchorRect.maxX + gap,
                y: anchorRect.midY - size.height / 2
            )
        case .rightEdge:
            // 右侧抽屉向左展开到屏幕内侧
            rawOrigin = NSPoint(
                x: anchorRect.minX - size.width - gap,
                y: anchorRect.midY - size.height / 2
            )
        case .floatingCenter:
            // 居中浮窗优先向下，空间不够则向上
            let belowY = anchorRect.minY - size.height - gap
            if belowY >= visibleFrame.minY + margin {
                rawOrigin = NSPoint(x: anchorRect.midX - size.width / 2, y: belowY)
            } else {
                rawOrigin = NSPoint(x: anchorRect.midX - size.width / 2, y: anchorRect.maxY + gap)
            }
        }

        let safe = visibleFrame.insetBy(dx: margin, dy: margin)
        let clampedW = min(size.width, max(240, safe.width))
        let clampedH = min(size.height, max(180, safe.height))
        let x = min(max(safe.minX, rawOrigin.x.rounded()), safe.maxX - clampedW)
        let y = min(max(safe.minY, rawOrigin.y.rounded()), safe.maxY - clampedH)
        return NSRect(x: x, y: y, width: clampedW, height: clampedH)
    }
}

// MARK: - 快速预览根视图

@MainActor
private final class ShelfQuickPreviewRootView: NSView {

    private let item: ShelfClipboardItem
    private let theme: TopDockShelfTheme
    private let effectView = NSVisualEffectView()
    private let borderLayer = CAShapeLayer()

    override var isFlipped: Bool { true }

    init(
        item: ShelfClipboardItem,
        theme: TopDockShelfTheme,
        onPaste: @escaping () -> Void,
        onCopy: @escaping () -> Void,
        onPinImage: (() -> Void)?,
        onDismiss: @escaping () -> Void
    ) {
        self.item = item
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        if theme == .obsidian {
            appearance = NSAppearance(named: .darkAqua)
        }

        effectView.material = (theme == .obsidian) ? .hudWindow : .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        borderLayer.fillColor = nil
        borderLayer.lineWidth = 0.85
        layer?.addSublayer(borderLayer)

        let header = buildHeader(onDismiss: onDismiss)
        let body = buildBody()
        let footer = buildFooter(onPaste: onPaste, onCopy: onCopy, onPinImage: onPinImage)

        let topSep = makeDivider()
        let bottomSep = makeDivider()

        for v in [header, topSep, body, bottomSep, footer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            header.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            header.heightAnchor.constraint(equalToConstant: 24),

            topSep.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            topSep.leadingAnchor.constraint(equalTo: leadingAnchor),
            topSep.trailingAnchor.constraint(equalTo: trailingAnchor),
            topSep.heightAnchor.constraint(equalToConstant: 0.75),

            body.topAnchor.constraint(equalTo: topSep.bottomAnchor, constant: 10),
            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            body.bottomAnchor.constraint(equalTo: bottomSep.topAnchor, constant: -10),

            bottomSep.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSep.heightAnchor.constraint(equalToConstant: 0.75),
            bottomSep.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            footer.heightAnchor.constraint(equalToConstant: 26),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        borderLayer.frame = bounds
        borderLayer.path = CaptureFrameStyle.continuousRoundedRect(rect, radius: 13.5)
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        borderLayer.strokeColor = (dark ? NSColor(white: 1, alpha: 0.18) : NSColor.black.withAlphaComponent(0.11)).cgColor
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        let tint: NSColor
        switch theme {
        case .liquidGlass:
            tint = dark ? NSColor(white: 0.12, alpha: 0.42) : NSColor(white: 1, alpha: 0.48)
        case .clothesline:
            tint = dark
                ? NSColor(srgbRed: 0.18, green: 0.16, blue: 0.13, alpha: 0.84)
                : NSColor(srgbRed: 0.985, green: 0.972, blue: 0.945, alpha: 0.92)
        case .obsidian:
            tint = NSColor(srgbRed: 0.085, green: 0.09, blue: 0.105, alpha: 0.88)
        }
        tint.setFill()
        bounds.fill()
    }

    private func makeDivider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        line.layer?.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.09) : NSColor.black.withAlphaComponent(0.07)).cgColor
        return line
    }

    private func buildHeader(onDismiss: @escaping () -> Void) -> NSView {
        let icon = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        icon.image = NSImage(systemSymbolName: item.kind.symbolName, accessibilityDescription: item.kind.displayName)?
            .withSymbolConfiguration(cfg)
        icon.contentTintColor = AnShotTheme.accent
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let title = NSTextField(labelWithString: headerTitleText())
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let meta = NSTextField(labelWithString: headerMetaText())
        meta.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        meta.textColor = .secondaryLabelColor
        meta.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let closeBtn = ShelfPillButton(title: "", symbolName: "xmark", style: .icon, accessibilityTitle: "关闭预览")
        closeBtn.toolTip = "关闭预览（Space / Esc）"
        closeBtn.onPress = onDismiss
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        closeBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let row = NSStackView(views: [icon, title, meta, spacer, closeBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        return row
    }

    private func headerTitleText() -> String {
        switch item.kind {
        case .link: return item.linkDomain ?? item.displayTitle
        case .color: return item.colorHex ?? item.displayTitle
        default: return item.displayTitle
        }
    }

    private func headerMetaText() -> String {
        var parts: [String] = []
        if let app = item.sourceAppName, !app.isEmpty {
            parts.append(app)
        }
        switch item.kind {
        case .image:
            if let w = item.imagePixelWidth, let h = item.imagePixelHeight, w > 0, h > 0 {
                parts.append("\(w)×\(h)")
            }
        case .text, .note, .link:
            let count = (item.textContent ?? item.title).count
            parts.append("\(count) 字符")
        case .file:
            parts.append("\(item.fileURLs.count) 项")
        case .color:
            break
        }
        return parts.joined(separator: " · ")
    }

    private func buildBody() -> NSView {
        switch item.kind {
        case .image:
            return buildImageBody()
        case .color:
            return buildColorBody()
        case .file:
            return buildFileBody()
        case .link, .text, .note:
            return buildTextBody()
        }
    }

    private func buildImageBody() -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        container.layer?.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.04) : NSColor.black.withAlphaComponent(0.035)).cgColor

        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.translatesAutoresizingMaskIntoConstraints = false
        let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .light)
        imageView.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "图片加载中")?
            .withSymbolConfiguration(cfg)
        imageView.contentTintColor = .tertiaryLabelColor
        container.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])

        // 后台线程使用 ImageIO 按最大 1200px 硬件下采样解码，彻底杜绝 4K/6K 大截图阻塞主线程弹出动画。
        if let path = item.imagePath {
            let url = URL(fileURLWithPath: path)
            DispatchQueue.global(qos: .userInitiated).async { [weak imageView] in
                let decoded = Self.decodePreviewImage(at: url, maxPixelSize: 1200)
                DispatchQueue.main.async {
                    guard let imageView, let decoded else { return }
                    imageView.image = decoded
                }
            }
        }
        return container
    }

    private nonisolated static func decodePreviewImage(at url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private func buildColorBody() -> NSView {
        let hex = item.colorHex ?? item.textContent ?? "#000000"
        let rgba = ClipboardColorParser.color(fromHex: hex)
        let color = rgba.map {
            NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: $0.a)
        } ?? NSColor.controlAccentColor

        let swatch = NSView()
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 10
        swatch.layer?.cornerCurve = .continuous
        swatch.layer?.backgroundColor = color.cgColor
        swatch.layer?.borderWidth = 0.8
        swatch.layer?.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
        swatch.translatesAutoresizingMaskIntoConstraints = false
        swatch.heightAnchor.constraint(equalToConstant: 106).isActive = true

        let detailLines: String
        if let c = rgba {
            let r = Int((c.r * 255).rounded())
            let g = Int((c.g * 255).rounded())
            let b = Int((c.b * 255).rounded())
            let hsl = Self.rgbToHSL(r: c.r, g: c.g, b: c.b)
            detailLines = "HEX   \(hex.uppercased())\nRGB   rgb(\(r), \(g), \(b))\nHSL   hsl(\(hsl.h)°, \(hsl.s)%, \(hsl.l)%)"
        } else {
            detailLines = hex
        }

        let label = NSTextField(labelWithString: detailLines)
        label.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .labelColor
        label.isSelectable = true
        label.maximumNumberOfLines = 4

        let stack = NSStackView(views: [swatch, label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        swatch.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func buildFileBody() -> NSView {
        let paths = item.fileURLs.isEmpty ? [item.displayTitle] : item.fileURLs
        let text = paths.enumerated().map { idx, path in
            let name = URL(fileURLWithPath: path).lastPathComponent
            return "\(idx + 1). \(name)\n   \(path)"
        }.joined(separator: "\n\n")
        return makeScrollableTextBox(text: text, monospace: true, warmNotePaper: false)
    }

    private func buildTextBody() -> NSView {
        let text = item.textContent ?? item.title
        let looksLikeCode = item.kind == .link
            || text.contains("sudo ")
            || text.contains("http://")
            || text.contains("https://")
            || text.contains("{")
            || text.contains("=>")
            || text.contains("--")
        return makeScrollableTextBox(text: text, monospace: looksLikeCode, warmNotePaper: item.kind == .note)
    }

    private func makeScrollableTextBox(text: String, monospace: Bool, warmNotePaper: Bool) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 9
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        if warmNotePaper {
            container.layer?.backgroundColor = (dark
                ? NSColor(srgbRed: 0.25, green: 0.22, blue: 0.14, alpha: 0.65)
                : NSColor(srgbRed: 1.0, green: 0.975, blue: 0.86, alpha: 0.88)).cgColor
        } else {
            container.layer?.backgroundColor = (dark
                ? NSColor(white: 1, alpha: 0.045)
                : NSColor.black.withAlphaComponent(0.032)).cgColor
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 220))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        let style = NSMutableParagraphStyle()
        style.lineSpacing = monospace ? 3.0 : 4.0
        style.lineBreakMode = monospace ? .byCharWrapping : .byWordWrapping
        let font: NSFont = monospace
            ? .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            : .systemFont(ofSize: 12.5, weight: .regular)
        textView.textStorage?.setAttributedString(
            NSAttributedString(
                string: text,
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: style,
                ]
            )
        )

        scroll.documentView = textView
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildFooter(
        onPaste: @escaping () -> Void,
        onCopy: @escaping () -> Void,
        onPinImage: (() -> Void)?
    ) -> NSView {
        let hint = NSTextField(labelWithString: "Space / Esc 关闭 · ⏎ 输入")
        hint.font = .systemFont(ofSize: 10.5)
        hint.textColor = .tertiaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        var views: [NSView] = [hint, spacer]

        if item.kind == .link,
           let raw = item.textContent,
           let url = URL(string: raw)
        {
            let openBtn = ShelfPillButton(title: "打开链接", symbolName: "safari", style: .pill)
            openBtn.onPress = {
                NSWorkspace.shared.open(url)
            }
            views.append(openBtn)
        } else if item.kind == .file, !item.fileURLs.isEmpty {
            let urls = item.fileURLs.map { URL(fileURLWithPath: $0) }
            let revealBtn = ShelfPillButton(title: "访达显示", symbolName: "folder", style: .pill)
            revealBtn.onPress = {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            views.append(revealBtn)
        } else if item.kind == .image, let onPinImage {
            let pinBtn = ShelfPillButton(title: "钉在屏幕上", symbolName: "pin", style: .pill)
            pinBtn.onPress = onPinImage
            views.append(pinBtn)
        }

        let copyBtn = ShelfPillButton(title: "仅复制", symbolName: "doc.on.doc", style: .pill)
        copyBtn.onPress = onCopy
        views.append(copyBtn)

        let pasteBtn = ShelfPillButton(title: "直接输入", symbolName: "arrow.up.doc.on.clipboard", style: .pill)
        pasteBtn.isSelectedStyle = true
        pasteBtn.isEmphasized = true
        pasteBtn.onPress = onPaste
        views.append(pasteBtn)

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private static func rgbToHSL(r: CGFloat, g: CGFloat, b: CGFloat) -> (h: Int, s: Int, l: Int) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) / 2
        var h: CGFloat = 0
        var s: CGFloat = 0
        if delta > 0.0001 {
            s = delta / (1 - abs(2 * l - 1))
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                h = (b - r) / delta + 2
            } else {
                h = (r - g) / delta + 4
            }
            h *= 60
            if h < 0 { h += 360 }
        }
        return (Int(h.rounded()), Int((s * 100).rounded()), Int((l * 100).rounded()))
    }
}
