//
//  ImageStudioWindowController.swift
//  AnShotUI
//
//  轻量图片工作室独立窗口：左侧实时预览舞台 + 素材条带，右侧极简属性面板。
//
//  ── 产品定位 ─────────────────────────────────────────────────
//
//  轻量图片编辑工作室：把「几张截图拼成一张长图」与「多张截图
//  合成一份可打印 PDF」这两件高频小事，收进一个不需要学习成本的独立窗口。
//  因此本文件只有三块内容：预览、素材顺序、参数，没有任何图层 / 滤镜 /
//  画笔概念——那些属于标注编辑器，不属于工作室。
//
//  ── 视觉约束 ─────────────────────────────────────────────────
//
//  - 全部颜色取自 `AnShotTheme`，浅色 / 深色外观动态解析，绝不冻结 `.cgColor`；
//  - 左侧舞台使用细微点阵网格 + 居中卡片式预览，右上角显示「自适应 / 100%」
//    缩放徽章，点击即可切换；
//  - 右侧面板固定 272pt：顶部高反差极性反色分段胶囊切换双模式，底部动作按钮
//    永远贴底，参数区不会被窗口缩放挤走；
//  - 素材条带是紧凑缩略图行，支持拖拽导入、前后调序、单张删除与清空。
//
//  ── 生命周期 ─────────────────────────────────────────────────
//
//  本应用「空闲期零窗口」：窗口关闭（`windowWillClose`）或 `discard()` 时
//  立即取消挂起合成、清空素材与预览缓存、断开 delegate / 闭包，再
//  `orderOut` + `close`，最后触发 `IdleMemoryReclaimer`。`onClose` 只回调一次，
//  宿主可放心在回调里丢掉控制器的最后一个引用。
//

import AnShotCapture
import AnShotCore
import AppKit
import UniformTypeIdentifiers

// MARK: - 文件内动效助手

/// 本文件专属的极简 Apple 贝塞尔 / 交叉淡化助手。
///
/// 与浮窗一致的纪律：动画只落在 `CALayer` 上，不持有窗口；
/// 全部尊重系统「减弱动态效果」，开启时降级为瞬时切换。
@MainActor
private enum ImageStudioMotion {

    /// Apple snappy ease-out 曲线 `(0.22, 1.0, 0.36, 1.0)`。
    static var snappyTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    /// 预览 / 参数区交叉淡化的柔和快出曲线。
    static var softTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.25, 0.6, 0.3, 1.0)
    }

    static var prefersReducedMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// 柔和 `.fade` 交叉淡化（预览图更新 / 模式切换）。
    static func addContentFade(to view: NSView, duration: CFTimeInterval) {
        guard !prefersReducedMotion, view.window != nil, let layer = view.layer else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        transition.timingFunction = softTiming
        layer.add(transition, forKey: "imageStudioContentFade")
    }

    /// 弹性滑动极性反色指示块（从 presentation 续接，快速连点不跳闪）。
    static func slideIndicator(_ indicator: CALayer, to target: CGRect, animated: Bool) {
        let targetPosition = CGPoint(x: target.midX, y: target.midY)
        let fromPosition = indicator.presentation()?.position ?? indicator.position
        let fromBounds = indicator.presentation()?.bounds ?? indicator.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indicator.bounds = target
        indicator.position = targetPosition
        CATransaction.commit()

        indicator.removeAnimation(forKey: "imageStudioSlide")
        indicator.removeAnimation(forKey: "imageStudioSlideBounds")
        guard animated, !prefersReducedMotion else { return }

        let position = CASpringAnimation(keyPath: "position")
        position.fromValue = NSValue(point: fromPosition)
        position.toValue = NSValue(point: targetPosition)
        position.mass = 1
        position.stiffness = 480
        position.damping = 32
        position.initialVelocity = 0
        position.duration = min(position.settlingDuration, 0.40)
        indicator.add(position, forKey: "imageStudioSlide")

        if abs(fromBounds.width - target.width) > 0.5
            || abs(fromBounds.height - target.height) > 0.5 {
            let bounds = CABasicAnimation(keyPath: "bounds")
            bounds.fromValue = NSValue(rect: fromBounds)
            bounds.toValue = NSValue(rect: target)
            bounds.duration = 0.22
            bounds.timingFunction = snappyTiming
            indicator.add(bounds, forKey: "imageStudioSlideBounds")
        }
    }

    /// 窗口首次呈现：内容图层 0.18s 淡入（图层动画不持有窗口）。
    static func playEntrance(on view: NSView, duration: CFTimeInterval = 0.18) {
        guard !prefersReducedMotion, let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = duration
        fade.timingFunction = snappyTiming
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        CATransaction.commit()
        layer.add(fade, forKey: "imageStudioEntrance")
    }

    /// 立刻收束内容图层的过渡动画（关闭 / `discard()` 时调用）。
    static func resetLayerTransitions(_ view: NSView?) {
        guard let layer = view?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "imageStudioEntrance")
        layer.removeAnimation(forKey: "imageStudioContentFade")
        layer.opacity = 1
        CATransaction.commit()
    }
}

// MARK: - 窗口控制器

/// 「图片工作室」独立窗口控制器。
///
/// 公开入口供 `AppDelegate` 菜单项与历史记录面板调用：构造时注入初始模式
/// 与初始素材，`show()` 打开窗口，关闭或 `discard()` 后即可释放。
@MainActor
public final class ImageStudioWindowController: NSWindowController, NSWindowDelegate {

    /// 工作室双模式（公开别名，宿主可用 `ImageStudioWindowController.Mode` 引用）。
    public typealias Mode = ImageStudioMode

    /// 窗口关闭 / `discard()` 时回调一次；宿主通常在此时释放控制器。
    public var onClose: (() -> Void)?

    private static let contentSize = NSSize(width: 1120, height: 720)
    private static let minimumSize = NSSize(width: 940, height: 620)
    private static let foregroundToken = "imageStudio"

    /// 窗口时间戳文件名统一格式（秒级即可，避免同名覆盖由保存面板负责）。
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter
    }()

    private let model: ImageStudioViewModel
    private let initialImageURLs: [URL]
    private let initialImages: [CGImage]

    private var content: ImageStudioContentView?
    private var didLoadInitialMaterials = false
    private var didAcquireForeground = false
    private var isTearingDown = false
    private var isPerformingAction = false
    private var actionTask: Task<Void, Never>?

    // MARK: 构造

    /// 创建工作室窗口控制器（窗口本身延迟到 `show()` 才真正创建，保证空闲期零窗口）。
    ///
    /// - Parameters:
    ///   - initialMode: 初始模式（创造拼图 / 合并 PDF）。
    ///   - initialImageURLs: 打开时直接导入的磁盘图片。
    ///   - initialImages: 打开时直接导入的内存图片（例如历史记录缩略图对应的原图）。
    public init(
        initialMode: Mode = .collage,
        initialImageURLs: [URL] = [],
        initialImages: [CGImage] = []
    ) {
        self.model = ImageStudioViewModel(initialMode: initialMode)
        self.initialImageURLs = initialImageURLs
        self.initialImages = initialImages
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 显示

    /// 显示窗口；首次调用时才创建 NSWindow 与整棵视图树。
    public func show() {
        guard !isTearingDown else { return }

        var isFirstPresentation = false
        if window == nil {
            window = makeWindow()
            // 回调必须在导入初始素材之前装好，首帧才能收到素材与预览刷新。
            installModelCallbacks()
            loadInitialMaterialsIfNeeded()
            syncFromModel()
            isFirstPresentation = true
        }

        if !didAcquireForeground {
            didAcquireForeground = true
            ForegroundPolicyCoordinator.acquire(Self.foregroundToken)
        }
        // 菜单栏应用平时不是活跃应用：不主动激活，窗口会开在后台。
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        // 首次呈现：轻盈 0.18s 淡入。动画落在内容图层上，不持有窗口。
        if isFirstPresentation, let contentView = window?.contentView {
            ImageStudioMotion.playEntrance(on: contentView, duration: 0.18)
        }
    }

    // MARK: 释放

    /// 立即关闭并释放窗口、素材与预览缓存。
    ///
    /// 可在任意时刻重复调用；与用户点击红色关闭按钮走同一条收尾路径。
    public func discard() {
        teardown(closeWindow: true)
    }

    public func windowWillClose(_ notification: Notification) {
        teardown(closeWindow: false)
    }

    /// 统一收尾：取消任务 → 清空模型 → 断开视图引用 → 关窗 → 回调 → 空闲回收。
    private func teardown(closeWindow: Bool) {
        guard !isTearingDown else { return }
        isTearingDown = true

        actionTask?.cancel()
        actionTask = nil
        isPerformingAction = false

        // 先让模型释放全部位图与挂起任务，再拆视图，避免视图回调读空数据。
        model.discard()

        let closingWindow = window
        closingWindow?.delegate = nil
        closingWindow?.windowController = nil
        // 收束入场淡入与预览交叉淡化，绝不让图层动画延长窗口寿命。
        ImageStudioMotion.resetLayerTransitions(closingWindow?.contentView)

        if let content {
            content.detach()
            self.content = nil
        }

        if closeWindow {
            closingWindow?.orderOut(nil)
            closingWindow?.close()
        }
        self.window = nil

        // 只释放自己真正登记过的 token：未 show 就 discard 的控制器
        // 不该影响其它窗口共享的前台策略计数。
        if didAcquireForeground {
            didAcquireForeground = false
            ForegroundPolicyCoordinator.release(Self.foregroundToken)
        }

        // 回调先取到本地并置空：宿主通常在 onClose 里释放本控制器，
        // 之后再访问属性就不再安全。
        let notify = onClose
        onClose = nil
        notify?()

        // 关窗后统一归还空闲堆页，维持 P0 内存纪律。
        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: 窗口构建

    private func makeWindow() -> NSWindow {
        let contentView = ImageStudioContentView(model: model)
        wireContentCallbacks(contentView)
        self.content = contentView

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "图片工作室"
        // 窗口由控制器持有，关闭后交给 ARC 统一释放；绝不让 AppKit 二次释放。
        window.isReleasedWhenClosed = false
        // 菜单栏程序切到别的应用时，工作室不能跟着消失。
        window.hidesOnDeactivate = false
        window.minSize = Self.minimumSize
        window.backgroundColor = AnShotTheme.windowBackground
        window.contentView = contentView
        window.delegate = self
        window.center()
        window.tabbingMode = .disallowed
        return window
    }

    private func wireContentCallbacks(_ content: ImageStudioContentView) {
        content.onAddImages = { [weak self] in self?.chooseImages() }
        content.onCopy = { [weak self] in self?.copyCollage() }
        content.onSave = { [weak self] in self?.saveCollage() }
        content.onExportPDF = { [weak self] in self?.exportPDF() }
        content.onMoveItem = { [weak self] id, offset in
            self?.model.moveItem(id: id, by: offset)
        }
        content.onRemoveItem = { [weak self] id in
            self?.model.removeItem(id: id)
        }
        content.onClearItems = { [weak self] in self?.clearItemsWithConfirmation() }
    }

    private func installModelCallbacks() {
        model.onItemsChanged = { [weak self] in
            guard let self else { return }
            self.refreshContentFromModel()
        }
        model.onPreviewChanged = { [weak self] image in
            self?.content?.setPreviewImage(image)
        }
        model.onComposingChanged = { [weak self] composing in
            self?.content?.setComposing(composing)
        }
    }

    private func loadInitialMaterialsIfNeeded() {
        guard !didLoadInitialMaterials else { return }
        didLoadInitialMaterials = true

        if !initialImageURLs.isEmpty {
            let added = model.addImageURLs(initialImageURLs)
            if added == 0 {
                ToastPresenter.show("无法读取传入的图片", tone: .warning)
            }
        }
        if !initialImages.isEmpty {
            _ = model.addImages(initialImages)
        }
    }

    private func syncFromModel() {
        guard let content else { return }
        content.applyMode(model.mode)
        content.reloadItems(model.items)
        content.setPreviewImage(model.previewImage)
        content.setComposing(model.isComposingPreview)
        content.updatePDFSummary(pageCount: model.itemCount, names: model.itemDisplayNames)
        content.setHasItems(model.hasItems)
    }

    private func refreshContentFromModel() {
        guard let content else { return }
        content.reloadItems(model.items)
        content.updatePDFSummary(pageCount: model.itemCount, names: model.itemDisplayNames)
        content.setHasItems(model.hasItems)
    }

    // MARK: 动作 · 导入

    private func chooseImages() {
        guard !isTearingDown, !isPerformingAction else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        // 用 UTType 而不是后缀白名单：HEIC / TIFF / JPEG / PNG 与未来格式自动覆盖。
        panel.allowedContentTypes = [.image]
        panel.prompt = "添加"
        panel.message = "选择要加入工作室的图片"

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        let added = model.addImageURLs(urls)
        if added == 0 {
            ToastPresenter.show("无法读取所选图片", tone: .warning)
        } else if added < urls.count {
            ToastPresenter.show("已添加 \(added) 张，其余图片无法读取", tone: .warning)
        }
    }

    // MARK: 动作 · 复制 / 保存

    private func copyCollage() {
        guard beginAction() else { return }

        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let success = await self.model.copyCollageToPasteboard()
            guard !Task.isCancelled else { return }
            self.finishAction()
            guard !self.isTearingDown else { return }

            if success {
                // 按钮原地给出「✓ 已复制」反馈，不再叠弹全局气泡造成双重打扰。
                self.content?.flashCopySuccess()
            } else if self.model.hasItems {
                ToastPresenter.show("无法生成拼图，请检查素材", tone: .error)
            } else {
                ToastPresenter.show("请先添加图片", tone: .warning)
            }
        }
    }

    private func saveCollage() {
        guard beginAction() else { return }

        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let image = await self.model.composeFullResolutionCollage() else {
                self.finishAction()
                self.reportFailure("无法生成拼图，请检查素材")
                return
            }
            guard !Task.isCancelled else { return }
            self.finishAction()
            guard !self.isTearingDown else { return }

            guard let selection = self.runCollageSavePanel() else { return }
            let format = ImageEncoding.effectiveFormat(
                for: image,
                requested: selection.format.imageFormat
            )
            // 超过 WebP 规格上限时编码层会降级 PNG，扩展名必须跟着改，
            // 否则会出现「.webp 文件其实是 PNG」的坏文件。
            //
            // 这里必须用 `let`：后台闭包按引用捕获可变局部变量会与
            // await 之后的读取形成并发访问，Swift 6 会直接拒绝。
            let chosenURL = selection.url
            let targetURL: URL = chosenURL.pathExtension.lowercased() == format.fileExtension
                ? chosenURL
                : chosenURL.deletingPathExtension()
                    .appendingPathExtension(format.fileExtension)

            let backingScale = self.window?.backingScaleFactor ?? 2
            let written: Bool = await Task.detached(priority: .userInitiated) {
                do {
                    try ImageEncoding.write(
                        image,
                        to: targetURL,
                        format: format,
                        backingScale: backingScale
                    )
                    return true
                } catch {
                    return false
                }
            }.value

            guard !self.isTearingDown else { return }
            if written {
                ToastPresenter.show("已保存拼图：\(targetURL.lastPathComponent)")
            } else {
                ToastPresenter.show("无法写入文件：\(targetURL.path)", tone: .error)
            }
        }
    }

    private struct CollageSaveSelection {
        let url: URL
        let format: ImageStudioViewModel.CollageExportFormat
    }

    private func runCollageSavePanel() -> CollageSaveSelection? {
        let baseName = "拼图 \(Self.timestampFormatter.string(from: Date()))"
        let panel = NSSavePanel()
        panel.title = "保存拼图"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let accessory = ImageStudioSaveFormatAccessoryView(initialFormat: .png)
        panel.accessoryView = accessory
        panel.allowedContentTypes = [accessory.selectedFormat.utType]
        panel.nameFieldStringValue = "\(baseName).\(accessory.selectedFormat.fileExtension)"
        accessory.onSelectionChanged = { [weak panel] format in
            guard let panel else { return }
            panel.allowedContentTypes = [format.utType]
            panel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        }

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return CollageSaveSelection(url: url, format: accessory.selectedFormat)
    }

    // MARK: 动作 · PDF

    private func exportPDF() {
        guard beginAction() else { return }

        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let panel = NSSavePanel()
            panel.title = "导出 PDF"
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue =
                "合并文档 \(Self.timestampFormatter.string(from: Date())).pdf"

            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else {
                self.finishAction()
                return
            }

            let success = await self.model.exportPDF(to: url)
            guard !Task.isCancelled else { return }
            self.finishAction()
            guard !self.isTearingDown else { return }

            if success {
                ToastPresenter.show("已导出 PDF：\(url.lastPathComponent)")
            } else {
                ToastPresenter.show("PDF 导出失败，请检查素材", tone: .error)
            }
        }
    }

    // MARK: 动作 · 清空

    private func clearItemsWithConfirmation() {
        guard model.hasItems, !isPerformingAction, !isTearingDown else { return }

        let alert = NSAlert()
        alert.messageText = "清空全部素材？"
        alert.informativeText = "素材只从工作室移除，不会删除磁盘上的原始文件。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.clearItems()
    }

    // MARK: 动作辅助

    /// 进入一次性导出动作：空态直接拒绝，避免打开空保存面板。
    private func beginAction() -> Bool {
        guard !isPerformingAction, !isTearingDown else { return false }
        guard model.hasItems else {
            ToastPresenter.show(
                model.mode == .collage ? "请先添加图片" : "请先添加要合并的图片",
                tone: .warning
            )
            return false
        }
        isPerformingAction = true
        content?.setBusy(true)
        return true
    }

    private func finishAction() {
        isPerformingAction = false
        actionTask = nil
        content?.setBusy(false)
    }

    private func reportFailure(_ message: String) {
        guard !isTearingDown else { return }
        ToastPresenter.show(message, tone: .error)
    }
}

// MARK: - 保存格式附件视图

/// `NSSavePanel` 的格式选择附件：PNG / JPEG / WebP 三选一。
///
/// 切换格式时同时更新面板允许的类型与文件名后缀，避免用户手动改后缀
/// 得到「扩展名与内容不一致」的文件。
@MainActor
private final class ImageStudioSaveFormatAccessoryView: NSView {

    var onSelectionChanged: ((ImageStudioViewModel.CollageExportFormat) -> Void)?

    private let formatPopup = NSPopUpButton()

    var selectedFormat: ImageStudioViewModel.CollageExportFormat {
        let formats = ImageStudioViewModel.CollageExportFormat.allCases
        let index = max(0, min(formats.count - 1, formatPopup.indexOfSelectedItem))
        return formats[index]
    }

    init(initialFormat: ImageStudioViewModel.CollageExportFormat) {
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 44))

        let label = NSTextField(labelWithString: "格式")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .secondaryLabelColor

        for format in ImageStudioViewModel.CollageExportFormat.allCases {
            formatPopup.addItem(withTitle: format.displayName)
        }
        if let index = ImageStudioViewModel.CollageExportFormat.allCases
            .firstIndex(of: initialFormat) {
            formatPopup.selectItem(at: index)
        }
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)

        let row = NSStackView(views: [label, formatPopup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    @objc private func formatChanged() {
        onSelectionChanged?(selectedFormat)
    }
}

// MARK: - 内容视图

/// 工作室主内容：左侧「预览舞台 + 素材条带」，右侧属性面板。
///
/// 视图只负责「显示与转发」：参数变化直接写回 `ImageStudioViewModel`，
/// 文件面板 / Toast 等需要宿主上下文的动作通过闭包交给窗口控制器。
@MainActor
private final class ImageStudioContentView: NSView {

    var onAddImages: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onExportPDF: (() -> Void)?
    var onMoveItem: ((UUID, Int) -> Void)?
    var onRemoveItem: ((UUID) -> Void)?
    var onClearItems: (() -> Void)?

    private let model: ImageStudioViewModel
    private let stage: ImageStudioPreviewStageView
    private let strip: ImageStudioThumbnailStripView
    private let inspector: ImageStudioInspectorView

    /// 缓存动作可用性：素材回调与忙碌回调可能交叉到达，
    /// 统一在这里合并后再下发给面板，避免「导出中删素材」把按钮误启用。
    private var hasItems = false
    private var isBusy = false

    init(model: ImageStudioViewModel) {
        self.model = model
        self.stage = ImageStudioPreviewStageView()
        self.strip = ImageStudioThumbnailStripView()
        self.inspector = ImageStudioInspectorView(model: model)
        super.init(frame: .zero)

        wantsLayer = true
        buildLayout()
        wireSubviews()
        applyMode(model.mode)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.windowBackground.cgColor
    }

    // MARK: 对外刷新

    func applyMode(_ mode: ImageStudioMode) {
        inspector.applyMode(mode)
    }

    func reloadItems(_ items: [ImageStudioItem]) {
        strip.reload(items: items)
    }

    func setPreviewImage(_ image: CGImage?) {
        stage.setPreviewImage(image)
    }

    func setComposing(_ composing: Bool) {
        stage.setComposing(composing)
    }

    func setBusy(_ busy: Bool) {
        isBusy = busy
        inspector.setActionsEnabled(hasItems: hasItems, isBusy: busy)
    }

    func setHasItems(_ hasItems: Bool) {
        self.hasItems = hasItems
        inspector.setActionsEnabled(hasItems: hasItems, isBusy: isBusy)
    }

    func updatePDFSummary(pageCount: Int, names: [String]) {
        inspector.updatePDFSummary(pageCount: pageCount, names: names)
    }

    /// 复制成功：让底部「复制拼图」按钮原地闪现「✓ 已复制」。
    func flashCopySuccess() {
        inspector.flashCopySuccess()
    }

    /// 关闭窗口前断开所有回调与位图引用（由控制器统一调用）。
    func detach() {
        onAddImages = nil
        onCopy = nil
        onSave = nil
        onExportPDF = nil
        onMoveItem = nil
        onRemoveItem = nil
        onClearItems = nil

        stage.detach()
        strip.detach()
        inspector.detach()
    }

    // MARK: 布局

    private func buildLayout() {
        stage.translatesAutoresizingMaskIntoConstraints = false
        strip.translatesAutoresizingMaskIntoConstraints = false
        inspector.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stage)
        addSubview(strip)
        addSubview(inspector)

        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stage.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stage.trailingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: -16),

            strip.topAnchor.constraint(equalTo: stage.bottomAnchor, constant: 12),
            strip.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            strip.heightAnchor.constraint(equalToConstant: 132),

            inspector.topAnchor.constraint(equalTo: topAnchor),
            inspector.trailingAnchor.constraint(equalTo: trailingAnchor),
            inspector.bottomAnchor.constraint(equalTo: bottomAnchor),
            inspector.widthAnchor.constraint(equalToConstant: 272),
        ])
    }

    private func wireSubviews() {
        stage.onFilesDropped = { [weak self] urls in
            guard let self else { return }
            let added = self.model.addImageURLs(urls)
            if added == 0 {
                ToastPresenter.show("拖入的图片无法读取", tone: .warning)
            } else if added < urls.count {
                ToastPresenter.show("已添加 \(added) 张，其余图片无法读取", tone: .warning)
            }
        }

        strip.onAdd = { [weak self] in self?.onAddImages?() }
        strip.onMove = { [weak self] id, offset in self?.onMoveItem?(id, offset) }
        strip.onDelete = { [weak self] id in self?.onRemoveItem?(id) }
        strip.onClear = { [weak self] in self?.onClearItems?() }

        inspector.onCopy = { [weak self] in self?.onCopy?() }
        inspector.onSave = { [weak self] in self?.onSave?() }
        inspector.onExportPDF = { [weak self] in self?.onExportPDF?() }
    }
}

// MARK: - 预览舞台

/// 实时预览舞台：点阵网格底 + 居中图片卡片 + 缩放徽章 + 拖拽导入。
///
/// 坐标不做翻转（沿用 AppKit 默认左下原点），`CGContext.draw(_:in:)` 与
/// 阴影偏移都不需要额外翻转变换，是这里最不容易出错的画法。
@MainActor
private final class ImageStudioPreviewStageView: NSView {

    enum ZoomMode {
        case fit
        case actual
    }

    var onFilesDropped: (([URL]) -> Void)?

    private var previewImage: CGImage?
    private var previewNSImage: NSImage?
    private var zoomMode: ZoomMode = .fit
    private var scrollOffset = CGSize.zero
    private var isComposing = false
    private var isDropTarget = false

    private static let canvasRadius: CGFloat = 12
    private static let imageRadius: CGFloat = 10
    private static let contentInset: CGFloat = 28

    init() {
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 状态

    func setPreviewImage(_ image: CGImage?) {
        let hadContent = previewImage != nil
        previewImage = image
        if let image {
            previewNSImage = NSImage(
                cgImage: image,
                size: NSSize(width: image.width, height: image.height)
            )
        } else {
            previewNSImage = nil
            zoomMode = .fit
            scrollOffset = .zero
        }
        // 后台防抖合成的新预览：0.14s 轻柔交叉淡化，滑块松手后画面如丝绸般定格。
        // 首次出现与清空同样淡入淡出，避免舞台「啪」地换脸。
        if hadContent || image != nil {
            ImageStudioMotion.addContentFade(to: self, duration: 0.14)
        }
        needsDisplay = true
    }

    func setComposing(_ composing: Bool) {
        guard isComposing != composing else { return }
        isComposing = composing
        needsDisplay = true
    }

    func detach() {
        onFilesDropped = nil
        layer?.removeAllAnimations()
        previewImage = nil
        previewNSImage = nil
        isComposing = false
        isDropTarget = false
        scrollOffset = .zero
        zoomMode = .fit
    }

    // MARK: 绘制

    override var isOpaque: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let canvasRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard canvasRect.width > 1, canvasRect.height > 1 else { return }
        let canvasPath = CGPath(
            roundedRect: canvasRect,
            cornerWidth: Self.canvasRadius,
            cornerHeight: Self.canvasRadius,
            transform: nil
        )

        // 底面 + 点阵网格。
        context.saveGState()
        context.addPath(canvasPath)
        context.clip()
        context.setFillColor(AnShotTheme.previewCanvasBackground.cgColor)
        context.fill(canvasRect)
        drawDotGrid(in: context, within: canvasRect)
        context.restoreGState()

        context.saveGState()
        context.addPath(canvasPath)
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()

        if let previewNSImage {
            drawPreviewCard(previewNSImage, in: context)
        } else if isComposing {
            drawComposingPlaceholder(in: context)
        } else {
            drawEmptyGuide(in: context)
        }

        if previewImage != nil {
            drawZoomBadge(in: context)
        }
        if isComposing && previewNSImage != nil {
            drawComposingChip(in: context)
        }
        if isDropTarget {
            drawDropHighlight(in: context, canvasRect: canvasRect)
        }
    }

    private func drawDotGrid(in context: CGContext, within rect: CGRect) {
        // 浅色 / 深色各 8% 的极淡点阵：只提示「这里是工作台」，不抢预览的视线。
        let dotColor = AnShotTheme.dynamic(
            light: NSColor.black.withAlphaComponent(0.08),
            dark: NSColor.white.withAlphaComponent(0.08)
        )
        context.setFillColor(dotColor.cgColor)
        let spacing: CGFloat = 22
        let radius: CGFloat = 1.1
        var y = rect.minY + spacing / 2
        while y < rect.maxY {
            var x = rect.minX + spacing / 2
            while x < rect.maxX {
                context.fillEllipse(in: CGRect(
                    x: x - radius,
                    y: y - radius,
                    width: radius * 2,
                    height: radius * 2
                ))
                x += spacing
            }
            y += spacing
        }
    }

    /// 半透明棋盘格衬底（浅 / 深外观各一套低对比灰色）。
    private func drawTransparencyCheckerboard(in context: CGContext, rect: CGRect) {
        let light = AnShotTheme.dynamic(
            light: NSColor(white: 0.985, alpha: 1),
            dark: NSColor(white: 0.205, alpha: 1)
        )
        let dark = AnShotTheme.dynamic(
            light: NSColor(white: 0.885, alpha: 1),
            dark: NSColor(white: 0.16, alpha: 1)
        )
        let cell: CGFloat = 10
        context.setFillColor(light.cgColor)
        context.fill(rect)
        context.setFillColor(dark.cgColor)
        var row = 0
        var y = rect.minY
        while y < rect.maxY {
            var column = 0
            var x = rect.minX
            while x < rect.maxX {
                if (row + column) % 2 == 1 {
                    context.fill(CGRect(
                        x: x,
                        y: y,
                        width: min(cell, rect.maxX - x),
                        height: min(cell, rect.maxY - y)
                    ))
                }
                x += cell
                column += 1
            }
            y += cell
            row += 1
        }
    }

    private func drawPreviewCard(_ image: NSImage, in context: CGContext) {
        let rect = displayRect()
        guard rect.width > 1, rect.height > 1 else { return }
        let clipPath = CGPath(
            roundedRect: rect,
            cornerWidth: Self.imageRadius,
            cornerHeight: Self.imageRadius,
            transform: nil
        )

        // 柔和悬浮投影 + 卡片底色：拼图像放在设计师工作台中央的一件作品，
        // 投影只在卡片外缘轻轻散开，绝不在透明区域留下灰雾。
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = AnShotTheme.dynamic(
            light: NSColor.black.withAlphaComponent(0.16),
            dark: NSColor.black.withAlphaComponent(0.46)
        )
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -5)
        shadow.set()
        AnShotTheme.fillRoundedRect(
            rect,
            radius: Self.imageRadius,
            color: AnShotTheme.cardBackground,
            in: context
        )
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        context.addPath(clipPath)
        context.clip()
        // 透明拼图需要看得见「哪里是透明」：先铺一层棋盘格，不透明像素会
        // 自然盖住它，只有 alpha = 0 的区域才露出棋盘。
        drawTransparencyCheckerboard(in: context, rect: rect)
        image.draw(
            in: rect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: false,
            hints: [.interpolation: NSImageInterpolation.high]
        )
        NSGraphicsContext.restoreGraphicsState()

        context.saveGState()
        context.addPath(clipPath)
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()
    }

    /// 有素材但首帧尚未回传时的居中轻盈占位，绝不误显「把图片拖到这里」。
    private func drawComposingPlaceholder(in context: CGContext) {
        let title = NSAttributedString(
            string: "正在合成拼图预览…",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        let size = title.size()
        let pill = CGRect(
            x: bounds.midX - size.width / 2 - 18,
            y: bounds.midY - 17,
            width: size.width + 36,
            height: 34
        )
        AnShotTheme.fillRoundedRect(
            pill,
            radius: 17,
            color: AnShotTheme.dynamic(
                light: NSColor.white.withAlphaComponent(0.90),
                dark: NSColor.white.withAlphaComponent(0.08)
            ),
            in: context
        )
        AnShotTheme.strokeRoundedRect(
            pill,
            radius: 17,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: context
        )
        title.draw(at: NSPoint(x: pill.midX - size.width / 2, y: pill.midY - size.height / 2))
    }

    private func drawEmptyGuide(in context: CGContext) {
        let guideRect = bounds.insetBy(dx: 40, dy: 40)
        guard guideRect.width > 80, guideRect.height > 80 else { return }

        context.saveGState()
        let dashed = CGPath(
            roundedRect: guideRect,
            cornerWidth: 14,
            cornerHeight: 14,
            transform: nil
        )
        context.addPath(dashed)
        context.setStrokeColor(AnShotTheme.dynamic(
            light: NSColor.black.withAlphaComponent(0.14),
            dark: NSColor.white.withAlphaComponent(0.16)
        ).cgColor)
        context.setLineWidth(1.2)
        context.setLineDash(phase: 0, lengths: [5, 5])
        context.strokePath()
        context.restoreGState()

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
            .applying(NSImage.SymbolConfiguration(paletteColors: [
                AnShotTheme.dynamic(
                    light: NSColor.black.withAlphaComponent(0.34),
                    dark: NSColor.white.withAlphaComponent(0.40)
                ),
            ]))
        let symbol = NSImage(
            systemSymbolName: "photo.on.rectangle.angled",
            accessibilityDescription: "添加图片"
        )?.withSymbolConfiguration(symbolConfig)

        let title = NSAttributedString(
            string: "把图片拖到这里",
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        let hint = NSAttributedString(
            string: "支持 PNG · JPEG · HEIC · WebP，或点击下方「添加图片…」",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        )
        let titleSize = title.size()
        let hintSize = hint.size()
        let symbolSize = symbol?.size ?? .zero
        let totalHeight = symbolSize.height + 14 + titleSize.height + 6 + hintSize.height
        var cursorY = guideRect.midY + totalHeight / 2

        if let symbol {
            symbol.draw(in: NSRect(
                x: guideRect.midX - symbolSize.width / 2,
                y: cursorY - symbolSize.height,
                width: symbolSize.width,
                height: symbolSize.height
            ))
        }
        cursorY -= symbolSize.height + 14
        title.draw(at: NSPoint(x: guideRect.midX - titleSize.width / 2, y: cursorY - titleSize.height))
        cursorY -= titleSize.height + 6
        hint.draw(at: NSPoint(x: guideRect.midX - hintSize.width / 2, y: cursorY - hintSize.height))
    }

    private func drawZoomBadge(in context: CGContext) {
        let text = badgeText()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let textSize = attributed.size()
        let badgeHeight: CGFloat = 22
        let badgeWidth = ceil(textSize.width) + 18
        let rect = CGRect(
            x: bounds.maxX - badgeWidth - 14,
            y: bounds.maxY - badgeHeight - 14,
            width: badgeWidth,
            height: badgeHeight
        )

        AnShotTheme.fillRoundedRect(
            rect,
            radius: badgeHeight / 2,
            color: AnShotTheme.dynamic(
                light: NSColor.white.withAlphaComponent(0.82),
                dark: NSColor.white.withAlphaComponent(0.10)
            ),
            in: context
        )
        AnShotTheme.strokeRoundedRect(
            rect,
            radius: badgeHeight / 2,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: context
        )
        attributed.draw(at: CGPoint(
            x: rect.midX - textSize.width / 2,
            y: rect.midY - textSize.height / 2
        ))
    }

    private func drawComposingChip(in context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let attributed = NSAttributedString(string: "正在合成预览…", attributes: attributes)
        let textSize = attributed.size()
        let rect = CGRect(
            x: bounds.minX + 14,
            y: bounds.minY + 14,
            width: ceil(textSize.width) + 18,
            height: 22
        )
        AnShotTheme.fillRoundedRect(
            rect,
            radius: 11,
            color: AnShotTheme.dynamic(
                light: NSColor.white.withAlphaComponent(0.82),
                dark: NSColor.white.withAlphaComponent(0.10)
            ),
            in: context
        )
        attributed.draw(at: CGPoint(
            x: rect.midX - textSize.width / 2,
            y: rect.midY - textSize.height / 2
        ))
    }

    private func drawDropHighlight(in context: CGContext, canvasRect: CGRect) {
        context.saveGState()
        context.addPath(CGPath(
            roundedRect: canvasRect.insetBy(dx: 3, dy: 3),
            cornerWidth: Self.canvasRadius,
            cornerHeight: Self.canvasRadius,
            transform: nil
        ))
        context.setStrokeColor(AnShotTheme.accent.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(2)
        context.strokePath()
        context.restoreGState()
    }

    // MARK: 几何

    /// 图片在舞台上的显示矩形（逻辑点）。
    private func displayRect() -> CGRect {
        guard let previewImage else { return .zero }
        let backingScale = max(1, window?.backingScaleFactor ?? 2)
        let logicalSize = CGSize(
            width: CGFloat(previewImage.width) / backingScale,
            height: CGFloat(previewImage.height) / backingScale
        )
        guard logicalSize.width > 0, logicalSize.height > 0 else { return .zero }

        let available = bounds.insetBy(dx: Self.contentInset, dy: Self.contentInset)
        guard available.width > 1, available.height > 1 else { return .zero }

        let fitScale = min(
            available.width / logicalSize.width,
            available.height / logicalSize.height
        )
        // 自适应模式下不放大超过 100%：小图保持原始观感，不被拉糊。
        let scale = zoomMode == .fit ? min(1, fitScale) : 1
        let size = CGSize(
            width: logicalSize.width * scale,
            height: logicalSize.height * scale
        )
        let offset = zoomMode == .actual ? clampedScrollOffset(for: size, in: available) : .zero
        return CGRect(
            x: available.midX - size.width / 2 + offset.width,
            y: available.midY - size.height / 2 + offset.height,
            width: size.width,
            height: size.height
        )
    }

    private func clampedScrollOffset(for size: CGSize, in available: CGRect) -> CGSize {
        let maxX = max(0, (size.width - available.width) / 2)
        let maxY = max(0, (size.height - available.height) / 2)
        return CGSize(
            width: min(max(scrollOffset.width, -maxX), maxX),
            height: min(max(scrollOffset.height, -maxY), maxY)
        )
    }

    private func badgeText() -> String {
        guard previewImage != nil else { return "" }
        if zoomMode == .actual { return "100%" }
        let rect = displayRect()
        guard let previewImage else { return "自适应" }
        let logicalWidth = CGFloat(previewImage.width) / max(1, window?.backingScaleFactor ?? 2)
        guard logicalWidth > 0 else { return "自适应" }
        let percent = Int((rect.width / logicalWidth * 100).rounded())
        return "自适应 \(percent)%"
    }

    private func zoomBadgeRect() -> CGRect {
        let text = badgeText()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
        ]
        let textWidth = (text as NSString).size(withAttributes: attributes).width
        let badgeHeight: CGFloat = 22
        let badgeWidth = ceil(textWidth) + 18
        return CGRect(
            x: bounds.maxX - badgeWidth - 14,
            y: bounds.maxY - badgeHeight - 14,
            width: badgeWidth,
            height: badgeHeight
        )
    }

    // MARK: 交互

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard previewImage != nil, zoomBadgeRect().contains(point) else {
            super.mouseDown(with: event)
            return
        }
        zoomMode = zoomMode == .fit ? .actual : .fit
        scrollOffset = .zero
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard previewImage != nil, zoomMode == .actual else {
            super.scrollWheel(with: event)
            return
        }
        let rect = displayRect()
        let available = bounds.insetBy(dx: Self.contentInset, dy: Self.contentInset)
        let maxX = max(0, (rect.width - available.width) / 2)
        let maxY = max(0, (rect.height - available.height) / 2)
        scrollOffset.width = min(
            max(scrollOffset.width + event.scrollingDeltaX, -maxX),
            maxX
        )
        scrollOffset.height = min(
            max(scrollOffset.height - event.scrollingDeltaY, -maxY),
            maxY
        )
        needsDisplay = true
    }

    override func resetCursorRects() {
        // 只给缩放徽章加手型：整块舞台保持箭头，拖拽导入时由系统接管光标。
        if previewImage != nil {
            addCursorRect(zoomBadgeRect(), cursor: .pointingHand)
        }
    }

    // MARK: 拖拽导入

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !draggedImageURLs(from: sender).isEmpty else { return [] }
        isDropTarget = true
        needsDisplay = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedImageURLs(from: sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        guard isDropTarget else { return }
        isDropTarget = false
        needsDisplay = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = draggedImageURLs(from: sender)
        isDropTarget = false
        needsDisplay = true
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func draggedImageURLs(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [URL] else {
            return []
        }
        // 只接受系统能识别为图片的文件；无扩展名时交给 ImageIO 再判定。
        return urls.filter { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else {
                return true
            }
            return type.conforms(to: .image)
        }
    }
}

// MARK: - 素材条带

/// 底部素材条带：缩略图横向滚动 + 调序 / 删除 / 清空。
@MainActor
private final class ImageStudioThumbnailStripView: NSView {

    var onAdd: (() -> Void)?
    var onMove: ((UUID, Int) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onClear: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "素材")
    private let addButton = SettingsPushButton(
        title: "添加图片…", size: .compact, target: nil, action: nil
    )
    // 调序用两枚克制利落的线性箭头图标：比文字箭头更安静，也给删除让出呼吸。
    private let backwardButton = SettingsIconButton(
        symbolName: "chevron.left", toolTip: "前移一位", target: nil, action: nil
    )
    private let forwardButton = SettingsIconButton(
        symbolName: "chevron.right", toolTip: "后移一位", target: nil, action: nil
    )
    private let deleteButton = SettingsPushButton(
        title: "删除", size: .compact, target: nil, action: nil
    )
    private let clearButton = SettingsPushButton(
        title: "清空", size: .compact, target: nil, action: nil
    )
    private let scrollView = NSScrollView()
    private let documentView = NSView()
    private let emptyState = ImageStudioStripEmptyView()

    private var items: [ImageStudioItem] = []
    private var cells: [ImageStudioThumbnailCell] = []
    private var selectedID: UUID?
    private var lastSelectedIndex = 0

    private static let cellWidth: CGFloat = 82
    private static let cellHeight: CGFloat = 66
    private static let cellGap: CGFloat = 8

    init() {
        super.init(frame: .zero)

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        addButton.target = self
        addButton.action = #selector(addTapped)
        backwardButton.target = self
        backwardButton.action = #selector(backwardTapped)
        forwardButton.target = self
        forwardButton.action = #selector(forwardTapped)
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        clearButton.target = self
        clearButton.action = #selector(clearTapped)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.horizontalScrollElasticity = .automatic
        scrollView.verticalScrollElasticity = .none

        documentView.frame = NSRect(x: 0, y: 0, width: 0, height: Self.cellHeight)
        documentView.autoresizingMask = [.height]
        scrollView.documentView = documentView

        emptyState.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toolbar = NSStackView(views: [
            titleLabel,
            spacer,
            addButton,
            backwardButton,
            forwardButton,
            deleteButton,
            clearButton,
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(toolbar)
        addSubview(scrollView)
        addSubview(emptyState)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
        ])

        updateButtonStates()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 刷新

    func reload(items newItems: [ImageStudioItem]) {
        let previousID = selectedID
        let previousIndex = lastSelectedIndex
        items = newItems

        for cell in cells {
            cell.removeFromSuperview()
        }
        cells.removeAll()
        documentView.subviews.forEach { $0.removeFromSuperview() }

        for (index, item) in items.enumerated() {
            let cell = ImageStudioThumbnailCell(item: item, index: index)
            cell.onClick = { [weak self] id in self?.select(id: id) }
            documentView.addSubview(cell)
            cells.append(cell)
        }

        if let previousID, items.contains(where: { $0.id == previousID }) {
            selectedID = previousID
        } else if !items.isEmpty {
            let index = min(max(previousIndex, 0), items.count - 1)
            selectedID = previousID == nil ? items.first?.id : items[index].id
        } else {
            selectedID = nil
        }
        lastSelectedIndex = items.firstIndex(where: { $0.id == selectedID }) ?? 0

        for cell in cells {
            cell.setSelected(cell.itemID == selectedID)
        }

        titleLabel.stringValue = items.isEmpty ? "素材" : "素材 · \(items.count) 张"
        emptyState.isHidden = !items.isEmpty
        emptyState.needsDisplay = true
        scrollView.isHidden = items.isEmpty
        updateButtonStates()
        needsLayout = true

        if let selectedID,
           let index = items.firstIndex(where: { $0.id == selectedID }) {
            scrollCellToVisible(index: index)
        }
    }

    func detach() {
        onAdd = nil
        onMove = nil
        onDelete = nil
        onClear = nil
        for cell in cells {
            cell.onClick = nil
            cell.resetHoverForDetach()
        }
        cells.removeAll()
        items.removeAll()
        selectedID = nil
        documentView.subviews.forEach { $0.removeFromSuperview() }
        emptyState.isHidden = false
        layer?.removeAllAnimations()
    }

    override func layout() {
        super.layout()
        guard !cells.isEmpty else {
            documentView.frame = NSRect(x: 0, y: 0, width: 0, height: Self.cellHeight)
            return
        }
        let contentWidth = CGFloat(cells.count) * Self.cellWidth
            + CGFloat(max(0, cells.count - 1)) * Self.cellGap
            + Self.cellGap
        let visibleSize = scrollView.contentSize
        documentView.frame = NSRect(
            x: 0,
            y: 0,
            width: max(contentWidth, visibleSize.width),
            height: max(Self.cellHeight, visibleSize.height)
        )
        let topInset = max(0, (documentView.frame.height - Self.cellHeight) / 2)
        for (index, cell) in cells.enumerated() {
            cell.frame = NSRect(
                x: Self.cellGap + CGFloat(index) * (Self.cellWidth + Self.cellGap),
                y: topInset,
                width: Self.cellWidth,
                height: Self.cellHeight
            )
        }
    }

    private func scrollCellToVisible(index: Int) {
        guard cells.indices.contains(index) else { return }
        let rect = cells[index].frame.insetBy(dx: -Self.cellGap, dy: 0)
        documentView.scrollToVisible(rect)
    }

    // MARK: 选择与动作

    private func select(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        selectedID = id
        lastSelectedIndex = index
        for cell in cells {
            cell.setSelected(cell.itemID == id)
        }
        updateButtonStates()
    }

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return items.firstIndex(where: { $0.id == selectedID })
    }

    private func updateButtonStates() {
        let hasItems = !items.isEmpty
        addButton.isEnabled = true
        let index = selectedIndex
        backwardButton.isEnabled = hasItems && (index ?? 0) > 0
        forwardButton.isEnabled = hasItems && (index ?? -1) < items.count - 1
        deleteButton.isEnabled = hasItems && index != nil
        clearButton.isEnabled = hasItems
    }

    @objc private func addTapped() {
        onAdd?()
    }

    @objc private func backwardTapped() {
        guard let selectedID, let index = selectedIndex, index > 0 else { return }
        lastSelectedIndex = index - 1
        onMove?(selectedID, -1)
    }

    @objc private func forwardTapped() {
        guard let selectedID, let index = selectedIndex, index < items.count - 1 else { return }
        lastSelectedIndex = index + 1
        onMove?(selectedID, 1)
    }

    @objc private func deleteTapped() {
        guard let selectedID else { return }
        onDelete?(selectedID)
    }

    @objc private func clearTapped() {
        onClear?()
    }
}

/// 素材条带空态：优雅虚线圆角框 + 居中图标与呼吸感排版。
@MainActor
private final class ImageStudioStripEmptyView: NSView {

    override var isHidden: Bool {
        didSet { if oldValue != isHidden { needsDisplay = true } }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let card = bounds.insetBy(dx: 1, dy: 1)
        guard card.width > 40, card.height > 34 else { return }
        let isDark = AnShotTheme.isDark(for: effectiveAppearance)

        // 虚线圆角框：浅色 12% 黑、深色 14% 白，只做一条呼吸感的引导线。
        ctx.saveGState()
        ctx.addPath(CGPath(
            roundedRect: card,
            cornerWidth: 8,
            cornerHeight: 8,
            transform: nil
        ))
        ctx.setStrokeColor((isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.12)).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.strokePath()
        ctx.restoreGState()

        let tint = AnShotTheme.secondaryIcon
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        let symbol = NSImage(
            systemSymbolName: "photo.badge.plus",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(symbolConfig)

        let title = NSAttributedString(
            string: "把图片拖进来，或点击「添加图片…」",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        let titleSize = title.size()
        let iconSize = symbol?.size ?? .zero
        let gap: CGFloat = 6
        let totalHeight = iconSize.height + gap + titleSize.height

        // 非翻转坐标：先画底部的文字，再在其上方画图标，视觉顺序为「图标在上」。
        var cursorY = card.midY - totalHeight / 2
        title.draw(at: NSPoint(
            x: card.midX - titleSize.width / 2,
            y: cursorY
        ))
        cursorY += titleSize.height + gap
        if let symbol {
            symbol.draw(in: NSRect(
                x: card.midX - iconSize.width / 2,
                y: cursorY,
                width: iconSize.width,
                height: iconSize.height
            ))
        }
    }
}

/// 单张素材缩略图卡片：图片 + 序号 + 选中描边 + 悬停微抬升。
@MainActor
private final class ImageStudioThumbnailCell: NSView {

    let itemID: UUID
    var onClick: ((UUID) -> Void)?

    private let imageView = NSImageView()
    private let indexBadge = ImageStudioIndexBadgeView()
    private var isHovered = false

    init(item: ImageStudioItem, index: Int) {
        self.itemID = item.id
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0
        layer?.shadowRadius = 5
        layer?.shadowOffset = CGSize(width: 0, height: -1.5)

        imageView.image = NSImage(
            cgImage: item.thumbnail,
            size: NSSize(width: item.thumbnail.width, height: item.thumbnail.height)
        )
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 5
        imageView.layer?.cornerCurve = .continuous
        imageView.layer?.masksToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        indexBadge.number = index + 1
        indexBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(indexBadge)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            indexBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            indexBadge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            indexBadge.heightAnchor.constraint(equalToConstant: 14),
            indexBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
        ])

        toolTip = "\(item.displayName) · \(item.pixelWidth) × \(item.pixelHeight)"
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedForDisplay != selected else { return }
        isSelectedForDisplay = selected
        needsDisplay = true
    }

    private var isSelectedForDisplay = false

    override var wantsUpdateLayer: Bool { true }

    /// 动态色必须在 updateLayer 中重新解析，浅 / 深外观切换时选中底色才不会冻结。
    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (isSelectedForDisplay
            ? AnShotTheme.accentSoft
            : (isHovered ? AnShotTheme.capsuleBackground : AnShotTheme.insetBackground)).cgColor
        layer?.borderWidth = isSelectedForDisplay ? 1.5 : 1
        if isSelectedForDisplay {
            layer?.borderColor = AnShotTheme.accent.withAlphaComponent(0.75).cgColor
        } else if isHovered {
            layer?.borderColor = AnShotTheme.accent.withAlphaComponent(0.30).cgColor
        } else {
            layer?.borderColor = AnShotTheme.cardBorder.cgColor
        }
        // 投影透明度只在悬停动画里驱动，避免 updateLayer 把飞行中的淡变瞬间拍平。
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    /// 悬停微抬升：1.025 倍缩放 + 轻投影，离场时原路退回。
    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        animateHoverState()
        needsDisplay = true
    }

    private func animateHoverState() {
        guard let layer else { return }
        let target = isHovered
            ? CATransform3DMakeScale(1.025, 1.025, 1)
            : CATransform3DIdentity
        let targetShadow: Float = isHovered ? 0.16 : 0

        guard window != nil, !ImageStudioMotion.prefersReducedMotion else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            layer.shadowOpacity = targetShadow
            CATransaction.commit()
            return
        }

        let fromTransform = layer.presentation()?.transform ?? layer.transform
        let fromShadow = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        layer.shadowOpacity = targetShadow
        CATransaction.commit()

        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = NSValue(caTransform3D: fromTransform)
        transformAnimation.toValue = NSValue(caTransform3D: target)
        transformAnimation.duration = 0.16
        transformAnimation.timingFunction = ImageStudioMotion.snappyTiming
        layer.add(transformAnimation, forKey: "imageStudioCellHover")

        let shadowAnimation = CABasicAnimation(keyPath: "shadowOpacity")
        shadowAnimation.fromValue = fromShadow
        shadowAnimation.toValue = targetShadow
        shadowAnimation.duration = 0.16
        shadowAnimation.timingFunction = ImageStudioMotion.snappyTiming
        layer.add(shadowAnimation, forKey: "imageStudioCellShadow")
    }

    /// 关闭窗口时立即回到常态，避免在拆视图期间还挂着动画。
    func resetHoverForDetach() {
        isHovered = false
        layer?.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.transform = CATransform3DIdentity
        layer?.shadowOpacity = 0
        CATransaction.commit()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(itemID)
    }
}

/// 缩略图左下角的序号徽标。
@MainActor
private final class ImageStudioIndexBadgeView: NSView {

    var number: Int = 1 {
        didSet { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        AnShotTheme.fillRoundedRect(
            bounds,
            radius: 4,
            color: NSColor.black.withAlphaComponent(0.58),
            in: context
        )
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let text = NSAttributedString(string: "\(number)", attributes: attributes)
        let size = text.size()
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

// MARK: - 复制反馈按钮

/// 「复制拼图」主按钮：复制成功后原地变成柔和绿底「✓ 已复制」胶囊，1.2s 后恢复。
///
/// 与 `SettingsPushButton(.primary)` 同一套尺寸与字形；因为反馈态需要
/// 可动画的配色插值，这里独立实现，避免影响设置窗等其它按钮。
@MainActor
private final class ImageStudioCopyFeedbackButton: NSButton {

    private let defaultTitle = "复制拼图"
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }
    private var isShowingSuccess = false {
        didSet { if oldValue != isShowingSuccess { needsDisplay = true } }
    }
    private var resetTask: Task<Void, Never>?

    /// 反馈进度：0 = 常态强调蓝主按钮，1 = 柔和绿底反馈胶囊。
    @objc dynamic var feedbackFraction: CGFloat = 0 {
        didSet { if abs(oldValue - feedbackFraction) > 0.0005 { needsDisplay = true } }
    }

    private static let height: CGFloat = 28
    private static let radius: CGFloat = 7.5

    init(target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = defaultTitle
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        if key == "feedbackFraction" {
            let animation = CABasicAnimation()
            animation.timingFunction = ImageStudioMotion.snappyTiming
            return animation
        }
        return super.defaultAnimation(forKey: key)
    }

    // MARK: 反馈

    func flashSuccess() {
        resetTask?.cancel()
        guard !isShowingSuccess else {
            scheduleReset()
            return
        }
        isShowingSuccess = true
        invalidateIntrinsicContentSize()
        animateFeedback(to: 1, duration: 0.16)
        scheduleReset()
    }

    func resetFeedback() {
        resetTask?.cancel()
        resetTask = nil
        if feedbackFraction != 0 || isShowingSuccess {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                animator().feedbackFraction = 0
            }
            feedbackFraction = 0
        }
        if isShowingSuccess {
            isShowingSuccess = false
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    private func scheduleReset() {
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.isShowingSuccess = false
            self.invalidateIntrinsicContentSize()
            self.animateFeedback(to: 0, duration: 0.20)
        }
    }

    private func animateFeedback(to value: CGFloat, duration: CFTimeInterval) {
        guard window != nil, !ImageStudioMotion.prefersReducedMotion else {
            feedbackFraction = value
            needsDisplay = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = ImageStudioMotion.snappyTiming
            animator().feedbackFraction = value
        }
    }

    // MARK: 呈现

    private var displayTitle: String {
        isShowingSuccess ? "✓ 已复制" : defaultTitle
    }

    private var titleFont: NSFont {
        .systemFont(ofSize: 12.5, weight: .semibold)
    }

    override var intrinsicContentSize: NSSize {
        let width = ceil((displayTitle as NSString).size(withAttributes: [.font: titleFont]).width)
        return NSSize(width: width + 26, height: Self.height)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Self.radius, yRadius: Self.radius).fill()
    }

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    override var isHighlighted: Bool {
        didSet { if oldValue != isHighlighted { needsDisplay = true } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let mix = min(max(feedbackFraction, 0), 1)
        let dark = AnShotTheme.isDark(for: effectiveAppearance)

        // 次级原生中性按钮（与右侧实心强调蓝「保存图片…」形成清晰主次层级），复制成功时丝滑转为翠绿胶囊。
        let idleFill = dark
            ? NSColor(white: 1, alpha: isHovered ? 0.14 : 0.09)
            : NSColor(white: 1, alpha: isHovered ? 0.96 : 0.88)
        let successFill = AnShotTheme.success.withAlphaComponent(0.16)
        var background = Self.blend(idleFill, successFill, fraction: mix)
        let idleInk = dark ? NSColor(white: 0.94, alpha: 1) : NSColor(white: 0.14, alpha: 1)
        var foreground = Self.blend(
            idleInk,
            AnShotTheme.dynamic(
                light: NSColor(srgbRed: 0.07, green: 0.47, blue: 0.26, alpha: 1),
                dark: NSColor(srgbRed: 0.38, green: 0.89, blue: 0.58, alpha: 1)
            ),
            fraction: mix
        )

        let stateAlpha: CGFloat = isEnabled ? (isHighlighted ? 0.72 : 1) : 0.42
        background = background.withAlphaComponent(background.alphaComponent * stateAlpha)
        foreground = foreground.withAlphaComponent(foreground.alphaComponent * stateAlpha)

        let drawRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        AnShotTheme.fillRoundedRect(
            drawRect,
            radius: Self.radius,
            color: background,
            in: context
        )
        let borderColor = Self.blend(
            dark ? NSColor(white: 1, alpha: 0.14) : NSColor.black.withAlphaComponent(0.12),
            AnShotTheme.success.withAlphaComponent(0.40),
            fraction: mix
        ).withAlphaComponent(stateAlpha * 0.9)
        AnShotTheme.strokeRoundedRect(
            drawRect,
            radius: Self.radius,
            color: borderColor,
            lineWidth: 0.8,
            in: context
        )

        let attributed = NSAttributedString(string: displayTitle, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: foreground,
        ])
        let size = attributed.size()
        attributed.draw(at: CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        ))
    }

    private static func blend(_ from: NSColor, _ to: NSColor, fraction: CGFloat) -> NSColor {
        guard fraction > 0.001 else { return from }
        guard fraction < 0.999 else { return to }
        guard let lhs = from.usingColorSpace(.sRGB),
              let rhs = to.usingColorSpace(.sRGB) else {
            return fraction > 0.5 ? to : from
        }
        return NSColor(
            srgbRed: lhs.redComponent + (rhs.redComponent - lhs.redComponent) * fraction,
            green: lhs.greenComponent + (rhs.greenComponent - lhs.greenComponent) * fraction,
            blue: lhs.blueComponent + (rhs.blueComponent - lhs.blueComponent) * fraction,
            alpha: lhs.alphaComponent + (rhs.alphaComponent - lhs.alphaComponent) * fraction
        )
    }
}

// MARK: - 属性面板

/// 右侧极简属性面板：模式切换 + 参数卡片 + 底部动作按钮。
@MainActor
private final class ImageStudioInspectorView: NSView {

    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onExportPDF: (() -> Void)?

    private weak var model: ImageStudioViewModel?

    private let modeControl = ImageStudioSegmentedControl(titles: ["创造拼图", "合并 PDF"])
    private let collagePanel = NSStackView()
    private let pdfPanel = NSStackView()
    private var hasAppliedModeOnce = false
    private var modeTransitionGeneration = 0

    // 拼图参数
    private let layoutControl = ImageStudioSegmentedControl(
        titles: ImageStudioViewModel.CollageLayoutPreset.allCases.map(\.displayName)
    )
    private let fillControl = ImageStudioSegmentedControl(
        titles: ImageStudioViewModel.CollageFillMode.allCases.map(\.displayName)
    )
    private let customColumnsRow = NSStackView()
    private let columnValueLabel = NSTextField(labelWithString: "2")
    private let columnStepper = NSStepper()
    private let paddingRow = ImageStudioSliderRow(title: "外边距", range: 0 ... 120, unit: "px")
    private let spacingRow = ImageStudioSliderRow(title: "图片间距", range: 0 ... 80, unit: "px")
    private let cornerRow = ImageStudioSliderRow(title: "圆角", range: 0 ... 80, unit: "px")
    private let swatchRow = ImageStudioSwatchRow()

    // PDF 参数
    private let pageModeControl = ImageStudioSegmentedControl(
        titles: ["按原图", "A4 纵向", "A4 横向"]
    )
    private let qualityControl = ImageStudioSegmentedControl(
        titles: ImageStudioViewModel.PDFQualityPreset.allCases.map(\.shortDisplayName)
    )
    private let qualityDetailLabel = NSTextField(labelWithString: "")
    private let pdfMarginRow = ImageStudioSliderRow(title: "页边距", range: 0 ... 96, unit: "pt")
    private let summaryView = ImageStudioPDFSummaryView()

    // 动作
    private let copyButton = ImageStudioCopyFeedbackButton(target: nil, action: nil)
    private let saveButton = SettingsPushButton(
        title: "保存图片…", emphasis: .primary, target: nil, action: nil
    )
    private let exportButton = SettingsPushButton(
        title: "导出 PDF…", emphasis: .primary, target: nil, action: nil
    )
    private let collageActions = NSStackView()
    private let pdfActions = NSStackView()

    init(model: ImageStudioViewModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        buildLayout()
        wireControls()
        applyModelDefaults()
        applyMode(model.mode)
        setActionsEnabled(hasItems: false, isBusy: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.sidebarBackground.cgColor
    }

    // MARK: 对外

    /// 切换模式：顶部极性反色指示块弹性滑行，右侧参数区 0.16s 柔和交叉淡化。
    func applyMode(_ mode: ImageStudioMode) {
        let isCollage = mode == .collage
        modeControl.setSelectedIndex(isCollage ? 0 : 1, animated: true)

        let incomingPanels: [NSView] = isCollage ? [collagePanel, collageActions] : [pdfPanel, pdfActions]
        let outgoingPanels: [NSView] = isCollage ? [pdfPanel, pdfActions] : [collagePanel, collageActions]

        modeTransitionGeneration += 1
        let generation = modeTransitionGeneration

        guard hasAppliedModeOnce else {
            hasAppliedModeOnce = true
            incomingPanels.forEach { $0.alphaValue = 1; $0.isHidden = false }
            outgoingPanels.forEach { $0.alphaValue = 1; $0.isHidden = true }
            return
        }

        // 目标面板已经可见：内容没变，收束即可，不重复播放淡化。
        guard outgoingPanels.contains(where: { !$0.isHidden }) else {
            incomingPanels.forEach { $0.alphaValue = 1; $0.isHidden = false }
            return
        }

        guard !ImageStudioMotion.prefersReducedMotion, window != nil else {
            incomingPanels.forEach { $0.alphaValue = 1; $0.isHidden = false }
            outgoingPanels.forEach { $0.alphaValue = 1; $0.isHidden = true }
            return
        }

        incomingPanels.forEach { $0.alphaValue = 0; $0.isHidden = false }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = ImageStudioMotion.softTiming
            outgoingPanels.forEach { $0.animator().alphaValue = 0 }
            incomingPanels.forEach { $0.animator().alphaValue = 1 }
        }, completionHandler: { [weak self] in
            // 快速连续切换时只有最后一代收尾，避免把新一轮的入场面板再次藏起来。
            Task { @MainActor in
                guard let self, self.modeTransitionGeneration == generation else { return }
                outgoingPanels.forEach {
                    $0.isHidden = true
                    $0.alphaValue = 1
                }
            }
        })
    }

    func updatePDFSummary(pageCount: Int, names: [String]) {
        summaryView.update(pageCount: pageCount, names: names)
    }

    func setActionsEnabled(hasItems: Bool, isBusy: Bool) {
        copyButton.isEnabled = hasItems && !isBusy
        saveButton.isEnabled = hasItems && !isBusy
        exportButton.isEnabled = hasItems && !isBusy
    }

    /// 复制成功：底部按钮原地闪现「✓ 已复制」，1.2 秒后丝滑恢复。
    func flashCopySuccess() {
        copyButton.flashSuccess()
    }

    func detach() {
        onCopy = nil
        onSave = nil
        onExportPDF = nil
        model = nil
        copyButton.resetFeedback()
        swatchRow.detach()
        paddingRow.onValueChanged = nil
        spacingRow.onValueChanged = nil
        cornerRow.onValueChanged = nil
        pdfMarginRow.onValueChanged = nil
        collagePanel.alphaValue = 1
        pdfPanel.alphaValue = 1
        collageActions.alphaValue = 1
        pdfActions.alphaValue = 1
    }

    // MARK: 构建

    private func buildLayout() {
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        collagePanel.translatesAutoresizingMaskIntoConstraints = false
        pdfPanel.translatesAutoresizingMaskIntoConstraints = false

        buildCollagePanel()
        buildPDFPanel()
        buildActions()

        addSubview(modeControl)
        addSubview(collagePanel)
        addSubview(pdfPanel)
        addSubview(collageActions)
        addSubview(pdfActions)

        // 左侧 1pt 分隔线用独立子视图承载：本视图是 updateLayer 型，
        // 不能再依赖 draw(_:) 画线（wantsUpdateLayer 为真时 AppKit 不会调用 draw）。
        let divider = ImageStudioVerticalDividerView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        let margin: CGFloat = 16

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            modeControl.topAnchor.constraint(equalTo: topAnchor, constant: margin),
            modeControl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            modeControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),

            collagePanel.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 14),
            collagePanel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            collagePanel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),

            pdfPanel.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 14),
            pdfPanel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            pdfPanel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),

            collageActions.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            collageActions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
            collageActions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -margin),

            pdfActions.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            pdfActions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
            pdfActions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -margin),
        ])
    }

    private func buildCollagePanel() {
        configureVerticalStack(collagePanel, spacing: 12)

        // 布局与样式卡片
        let layoutLabel = makeFieldLabel("布局")
        let fillLabel = makeFieldLabel("填充方式")

        let customColumnsStack = customColumnsRow
        customColumnsStack.orientation = .horizontal
        customColumnsStack.alignment = .centerY
        customColumnsStack.spacing = 8
        let columnsTitle = NSTextField(labelWithString: "自定义列数")
        columnsTitle.font = .systemFont(ofSize: 11)
        columnsTitle.textColor = .secondaryLabelColor
        columnValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        columnValueLabel.textColor = .secondaryLabelColor
        columnValueLabel.alignment = .right
        columnValueLabel.widthAnchor.constraint(equalToConstant: 18).isActive = true
        columnStepper.minValue = 1
        columnStepper.maxValue = Double(ImageStudioViewModel.maximumCustomColumns)
        columnStepper.increment = 1
        columnStepper.valueWraps = false
        columnStepper.controlSize = .small
        let columnsSpacer = NSView()
        columnsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        columnsSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        customColumnsStack.setViews([
            columnsTitle,
            columnsSpacer,
            columnValueLabel,
            columnStepper,
        ], in: .leading)

        let layoutCard = makeCard(title: "布局与样式", contentViews: [
            layoutLabel,
            layoutControl,
            customColumnsStack,
            fillLabel,
            fillControl,
            paddingRow,
            spacingRow,
            cornerRow,
        ])

        let backgroundLabel = makeFieldLabel("背景")
        let backgroundCard = makeCard(title: "背景色", contentViews: [
            backgroundLabel,
            swatchRow,
        ])

        collagePanel.setViews([layoutCard, backgroundCard], in: .leading)
        for view in [layoutCard, backgroundCard] {
            view.widthAnchor.constraint(equalTo: collagePanel.widthAnchor).isActive = true
        }
    }

    private func buildPDFPanel() {
        configureVerticalStack(pdfPanel, spacing: 12)

        let pageLabel = makeFieldLabel("页面模式")
        let qualityLabel = makeFieldLabel("图片质量")
        qualityDetailLabel.font = .systemFont(ofSize: 10.5)
        qualityDetailLabel.textColor = .tertiaryLabelColor
        qualityDetailLabel.lineBreakMode = .byTruncatingTail
        qualityDetailLabel.maximumNumberOfLines = 1
        let pageCard = makeCard(title: "页面", contentViews: [
            pageLabel,
            pageModeControl,
            pdfMarginRow,
            qualityLabel,
            qualityControl,
            qualityDetailLabel,
        ])
        let summaryCard = makeCard(title: "预计页数与素材", contentViews: [summaryView])

        pdfPanel.setViews([pageCard, summaryCard], in: .leading)
        for view in [pageCard, summaryCard] {
            view.widthAnchor.constraint(equalTo: pdfPanel.widthAnchor).isActive = true
        }
    }

    private func buildActions() {
        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        saveButton.target = self
        saveButton.action = #selector(saveTapped)
        exportButton.target = self
        exportButton.action = #selector(exportTapped)

        configureHorizontalActions(collageActions, views: [copyButton, saveButton])
        configureHorizontalActions(pdfActions, views: [exportButton])
    }

    private func configureHorizontalActions(_ stack: NSStackView, views: [NSView]) {
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fillEqually
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setViews(views, in: .leading)
    }

    private func configureVerticalStack(_ stack: NSStackView, spacing: CGFloat) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
    }

    private func makeFieldLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        return label
    }

    /// 圆角卡片：与设置窗口同一套 `ThemedSurfaceView(.card)` 外观。
    private func makeCard(title: String, contentViews: [NSView]) -> NSView {
        let card = ThemedSurfaceView(kind: .card)
        card.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setViews([titleLabel] + contentViews, in: .leading)

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
        ])
        for view in [titleLabel] + contentViews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return card
    }

    // MARK: 初始值

    private func applyModelDefaults() {
        guard let model else { return }

        modeControl.selectedIndex = model.mode == .collage ? 0 : 1

        if let index = ImageStudioViewModel.CollageLayoutPreset.allCases
            .firstIndex(of: model.layoutPreset) {
            layoutControl.selectedIndex = index
        }
        customColumnsRow.isHidden = model.layoutPreset != .custom
        columnStepper.integerValue = model.customColumnCount
        columnValueLabel.stringValue = "\(model.customColumnCount)"

        if let index = ImageStudioViewModel.CollageFillMode.allCases
            .firstIndex(of: model.fillMode) {
            fillControl.selectedIndex = index
        }
        paddingRow.setValue(model.outerPadding)
        spacingRow.setValue(model.spacing)
        cornerRow.setValue(model.cornerRadius)
        swatchRow.setSelection(model.background)

        if let index = [PDFPageMode.fitImage, .a4Portrait, .a4Landscape]
            .firstIndex(of: model.pdfPageMode) {
            pageModeControl.selectedIndex = index
        }
        pdfMarginRow.setValue(model.pdfMargin)
        if let index = ImageStudioViewModel.PDFQualityPreset.allCases
            .firstIndex(of: model.pdfQuality) {
            qualityControl.selectedIndex = index
        }
        qualityDetailLabel.stringValue = model.pdfQuality.detailText
        summaryView.update(pageCount: model.itemCount, names: model.itemDisplayNames)
    }

    // MARK: 控件联动

    private func wireControls() {
        modeControl.onSelectionChanged = { [weak self] index in
            guard let self, let model = self.model else { return }
            let mode: ImageStudioMode = index == 0 ? .collage : .mergePDF
            model.setMode(mode)
            self.applyMode(mode)
        }

        layoutControl.onSelectionChanged = { [weak self] index in
            guard let self, let model = self.model else { return }
            let presets = ImageStudioViewModel.CollageLayoutPreset.allCases
            guard presets.indices.contains(index) else { return }
            let preset = presets[index]
            model.updateLayoutPreset(preset)
            self.customColumnsRow.isHidden = preset != .custom
        }

        columnStepper.target = self
        columnStepper.action = #selector(columnStepperChanged)

        fillControl.onSelectionChanged = { [weak self] index in
            guard let model = self?.model else { return }
            let modes = ImageStudioViewModel.CollageFillMode.allCases
            guard modes.indices.contains(index) else { return }
            model.updateFillMode(modes[index])
        }

        paddingRow.onValueChanged = { [weak self] value in
            self?.model?.updateOuterPadding(value)
        }
        spacingRow.onValueChanged = { [weak self] value in
            self?.model?.updateSpacing(value)
        }
        cornerRow.onValueChanged = { [weak self] value in
            self?.model?.updateCornerRadius(value)
        }

        swatchRow.onSelect = { [weak self] background in
            self?.model?.updateBackground(background)
        }
        swatchRow.onCustomColor = { [weak self] color in
            self?.model?.updateBackground(.custom(color))
        }

        pageModeControl.onSelectionChanged = { [weak self] index in
            guard let model = self?.model else { return }
            let modes: [PDFPageMode] = [.fitImage, .a4Portrait, .a4Landscape]
            guard modes.indices.contains(index) else { return }
            model.updatePDFPageMode(modes[index])
        }
        pdfMarginRow.onValueChanged = { [weak self] value in
            self?.model?.updatePDFMargin(value)
        }
        qualityControl.onSelectionChanged = { [weak self] index in
            guard let self else { return }
            let presets = ImageStudioViewModel.PDFQualityPreset.allCases
            guard presets.indices.contains(index) else { return }
            self.qualityDetailLabel.stringValue = presets[index].detailText
            self.model?.updatePDFQuality(presets[index])
        }
    }

    @objc private func columnStepperChanged() {
        let value = columnStepper.integerValue
        columnValueLabel.stringValue = "\(value)"
        model?.updateCustomColumnCount(value)
    }

    @objc private func copyTapped() {
        onCopy?()
    }

    @objc private func saveTapped() {
        onSave?()
    }

    @objc private func exportTapped() {
        onExportPDF?()
    }
}

// MARK: - 分段胶囊

/// 高反差极性反色的分段胶囊。
///
/// 选中段用 `labelColor` 填充、`windowBackground` 作字色：浅色模式下是
/// 黑底白字，深色模式下是白底黑字，与面板其余低对比控件形成清晰层级。
@MainActor
private final class ImageStudioSegmentedControl: NSView {

    var onSelectionChanged: ((Int) -> Void)?

    /// 选中段（程序化同步时 `animated` 默认开启，指示块照样滑行）。
    var selectedIndex: Int {
        get { storedSelectedIndex }
        set { setSelectedIndex(newValue, animated: true) }
    }

    private(set) var storedSelectedIndex: Int

    private let titles: [String]
    private var hoveredIndex: Int? {
        didSet {
            if oldValue != hoveredIndex {
                needsDisplay = true
                labelOverlay.needsDisplay = true
            }
        }
    }

    private let indicator = CALayer()
    private let labelOverlay = ImageStudioSegmentLabelOverlay()
    private var hasLaidOutIndicator = false

    private static let outerRadius: CGFloat = 8
    private static let innerInset: CGFloat = 2

    init(titles: [String], selectedIndex: Int = 0, height: CGFloat = 28) {
        self.titles = titles
        self.storedSelectedIndex = min(max(selectedIndex, 0), max(0, titles.count - 1))
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        wantsLayer = true
        indicator.cornerCurve = .continuous
        indicator.cornerRadius = Self.outerRadius - Self.innerInset
        indicator.masksToBounds = false
        indicator.shadowColor = NSColor.black.cgColor
        indicator.shadowRadius = 2.5
        indicator.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(indicator)
        refreshIndicatorColor()

        labelOverlay.autoresizingMask = [.width, .height]
        labelOverlay.drawLabels = { [weak self] ctx in self?.drawLabels(in: ctx) }
        addSubview(labelOverlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    // MARK: 选择

    /// 程序化同步选中段；`notify` 为真时回传用户意图。
    func setSelectedIndex(_ index: Int, notify: Bool = false, animated: Bool = true) {
        guard titles.indices.contains(index), index != storedSelectedIndex else { return }
        storedSelectedIndex = index
        needsDisplay = true
        labelOverlay.needsDisplay = true
        updateIndicatorFrame(animated: animated)
        guard notify else { return }
        onSelectionChanged?(index)
    }

    // MARK: 几何

    private func segmentRects() -> [CGRect] {
        guard !titles.isEmpty else { return [] }
        let inner = bounds.insetBy(dx: Self.innerInset, dy: Self.innerInset)
        guard inner.width > 0, inner.height > 0 else { return [] }
        let width = inner.width / CGFloat(titles.count)
        return titles.indices.map { index in
            CGRect(
                x: inner.minX + CGFloat(index) * width,
                y: inner.minY,
                width: index == titles.count - 1
                    ? inner.maxX - (inner.minX + CGFloat(index) * width)
                    : width,
                height: inner.height
            )
        }
    }

    private func segmentRect(_ index: Int) -> CGRect {
        let rects = segmentRects()
        guard rects.indices.contains(index) else { return .zero }
        return rects[index]
    }

    override func layout() {
        super.layout()
        labelOverlay.frame = bounds
        refreshIndicatorColor()
        guard !titles.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        ImageStudioMotion.slideIndicator(
            indicator,
            to: segmentRect(storedSelectedIndex),
            animated: hasLaidOutIndicator
        )
        hasLaidOutIndicator = true
    }

    private func updateIndicatorFrame(animated: Bool) {
        guard !titles.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        ImageStudioMotion.slideIndicator(
            indicator,
            to: segmentRect(storedSelectedIndex),
            animated: animated && hasLaidOutIndicator
        )
    }

    private func refreshIndicatorColor() {
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        // 原生 macOS 浮起分段胶囊：浅色净白微浮、深色柔和亮灰磨砂，告别沉重死黑/纯白块。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dark {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor
            indicator.borderWidth = 0.6
            indicator.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
            indicator.shadowOpacity = 0.28
        } else {
            indicator.backgroundColor = NSColor(white: 1, alpha: 0.98).cgColor
            indicator.borderWidth = 0.5
            indicator.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
            indicator.shadowOpacity = 0.12
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshIndicatorColor()
        needsDisplay = true
        labelOverlay.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshIndicatorColor()
    }

    // MARK: 交互

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hoveredIndex = segmentRects().firstIndex { $0.contains(point) }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = segmentRects().firstIndex(where: { $0.contains(point) }),
              index != storedSelectedIndex else {
            return
        }
        setSelectedIndex(index, notify: true, animated: true)
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        AnShotTheme.fillRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.polarTrackBackground,
            in: context
        )
        AnShotTheme.strokeRoundedRect(
            bounds,
            radius: Self.outerRadius,
            color: AnShotTheme.cardBorder,
            lineWidth: 0.8,
            in: context
        )

        // 悬停微底（选中块的滑行由 `indicator` 图层负责）。
        if let hoveredIndex, hoveredIndex != storedSelectedIndex {
            AnShotTheme.fillRoundedRect(
                segmentRect(hoveredIndex),
                radius: Self.outerRadius - Self.innerInset,
                color: AnShotTheme.hoverSurface,
                in: context
            )
        }
    }

    private func drawLabels(in context: CGContext) {
        let rects = segmentRects()
        let dark = AnShotTheme.isDark(for: effectiveAppearance)
        for (index, rect) in rects.enumerated() where index < titles.count {
            let isSelected = index == storedSelectedIndex
            let weight: NSFont.Weight = isSelected ? .semibold : .medium
            let tint: NSColor
            if isSelected {
                tint = dark ? NSColor(white: 0.98, alpha: 1) : NSColor(white: 0.10, alpha: 1)
            } else {
                tint = dark ? NSColor(white: 0.68, alpha: 1) : NSColor(white: 0.40, alpha: 1)
            }
            var font = NSFont.systemFont(ofSize: 11.5, weight: weight)
            var attributed = NSAttributedString(string: titles[index], attributes: [
                .font: font,
                .foregroundColor: tint,
            ])
            // 分段宽度是等分的；兜底缩一档字号，避免长标签压到相邻段上。
            if attributed.size().width > rect.width - 6 {
                font = NSFont.systemFont(ofSize: 10, weight: weight)
                attributed = NSAttributedString(string: titles[index], attributes: [
                    .font: font,
                    .foregroundColor: tint,
                ])
            }
            let size = attributed.size()
            attributed.draw(at: CGPoint(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2
            ))
        }
    }
}

/// 分段文字层：位于极性反色指示块之上，只负责绘制标题。
private final class ImageStudioSegmentLabelOverlay: NSView {

    var drawLabels: ((CGContext) -> Void)?

    /// 事件穿透到分段控件本体。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawLabels?(context)
    }
}

// MARK: - 滑块行

/// 标题 + 当前值 + 连续滑块的单行参数控件。
@MainActor
private final class ImageStudioSliderRow: NSView {

    var onValueChanged: ((Double) -> Void)?

    private let titleLabel: NSTextField
    private let valueLabel = NSTextField(labelWithString: "")
    private let slider: NSSlider
    private let unit: String

    init(title: String, range: ClosedRange<Double>, unit: String) {
        self.titleLabel = NSTextField(labelWithString: title)
        self.slider = NSSlider(
            value: range.lowerBound,
            minValue: range.lowerBound,
            maxValue: range.upperBound,
            target: nil,
            action: nil
        )
        self.unit = unit
        super.init(frame: .zero)

        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.textColor = .secondaryLabelColor

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        valueLabel.textColor = .tertiaryLabelColor
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(sliderChanged)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [titleLabel, spacer, valueLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6

        let stack = NSStackView(views: [topRow, slider])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            slider.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refreshValueLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setValue(_ value: Double) {
        slider.doubleValue = value
        refreshValueLabel()
    }

    @objc private func sliderChanged() {
        refreshValueLabel()
        onValueChanged?(slider.doubleValue)
    }

    private func refreshValueLabel() {
        valueLabel.stringValue = "\(Int(slider.doubleValue.rounded())) \(unit)"
    }
}

// MARK: - 背景色板

/// 背景预设色块 + 系统取色器。
@MainActor
private final class ImageStudioSwatchRow: NSView {

    var onSelect: ((ImageStudioViewModel.CollageBackground) -> Void)?
    var onCustomColor: ((RGBAColor) -> Void)?

    private var buttons: [ImageStudioSwatchButton] = []
    private let colorWell = NSColorWell()
    private var background: ImageStudioViewModel.CollageBackground = .transparent

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let presets = ImageStudioViewModel.CollageBackground.presets
        var views: [NSView] = []
        for preset in presets {
            let button = ImageStudioSwatchButton(background: preset)
            button.onPick = { [weak self] in self?.choose(preset) }
            buttons.append(button)
            views.append(button)
        }

        colorWell.target = self
        colorWell.action = #selector(colorWellChanged)
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.toolTip = "自定义背景色"
        // 极简取色器：只显示一小块颜色，不扩展出整条系统色板。
        colorWell.colorWellStyle = .minimal
        views.append(colorWell)

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        var constraints: [NSLayoutConstraint] = [
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            colorWell.widthAnchor.constraint(equalToConstant: 26),
            colorWell.heightAnchor.constraint(equalToConstant: 26),
        ]
        for button in buttons {
            constraints.append(button.widthAnchor.constraint(equalToConstant: 26))
            constraints.append(button.heightAnchor.constraint(equalToConstant: 26))
        }
        NSLayoutConstraint.activate(constraints)

        setSelection(.transparent)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    /// 同步选中态；仅由面板内部与外部模型同步调用。
    func setSelection(_ newBackground: ImageStudioViewModel.CollageBackground) {
        background = newBackground
        let presets = ImageStudioViewModel.CollageBackground.presets
        for (index, button) in buttons.enumerated() where index < presets.count {
            button.setChosen(presets[index] == newBackground)
        }
        if case let .custom(color) = newBackground {
            colorWell.color = NSColor(
                srgbRed: CGFloat(color.r),
                green: CGFloat(color.g),
                blue: CGFloat(color.b),
                alpha: CGFloat(color.a)
            )
        }
    }

    func detach() {
        onSelect = nil
        onCustomColor = nil
        for button in buttons {
            button.onPick = nil
        }
        buttons.removeAll()
    }

    private func choose(_ preset: ImageStudioViewModel.CollageBackground) {
        setSelection(preset)
        onSelect?(preset)
    }

    @objc private func colorWellChanged() {
        guard let rgb = colorWell.color.usingColorSpace(.sRGB) else { return }
        let color = RGBAColor(
            r: Double(rgb.redComponent),
            g: Double(rgb.greenComponent),
            b: Double(rgb.blueComponent),
            a: Double(rgb.alphaComponent)
        )
        setSelection(.custom(color))
        onCustomColor?(color)
    }
}

/// 单个背景色块。
///
/// 透明底画经典棋盘格，实色直接铺色；选中态用强调色描边而不是填色，
/// 避免改变用户正在挑选的颜色本身。
@MainActor
private final class ImageStudioSwatchButton: NSButton {

    var onPick: (() -> Void)?

    private let background: ImageStudioViewModel.CollageBackground
    private var isChosen = false

    init(background: ImageStudioViewModel.CollageBackground) {
        self.background = background
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        toolTip = background.displayName
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func setChosen(_ chosen: Bool) {
        guard isChosen != chosen else { return }
        isChosen = chosen
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        onPick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let swatchRect = bounds.insetBy(dx: 2, dy: 2)
        let path = CGPath(
            roundedRect: swatchRect,
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )

        context.saveGState()
        context.addPath(path)
        context.clip()
        if let color = background.rgba {
            context.setFillColor(color.cgColor)
            context.fill(swatchRect)
        } else {
            drawCheckerboard(in: context, rect: swatchRect)
        }
        context.restoreGState()

        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(AnShotTheme.cardBorder.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.restoreGState()

        if isChosen {
            context.saveGState()
            context.addPath(CGPath(
                roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75),
                cornerWidth: 7,
                cornerHeight: 7,
                transform: nil
            ))
            context.setStrokeColor(AnShotTheme.accent.cgColor)
            context.setLineWidth(2)
            context.strokePath()
            context.restoreGState()
        }
    }

    private func drawCheckerboard(in context: CGContext, rect: CGRect) {
        let cell: CGFloat = 5
        let light = NSColor(white: 0.985, alpha: 1)
        let dark = NSColor(white: 0.82, alpha: 1)
        context.setFillColor(light.cgColor)
        context.fill(rect)
        context.setFillColor(dark.cgColor)
        var row = 0
        var y = rect.minY
        while y < rect.maxY {
            var column = 0
            var x = rect.minX
            while x < rect.maxX {
                if (row + column) % 2 == 1 {
                    context.fill(CGRect(
                        x: x,
                        y: y,
                        width: min(cell, rect.maxX - x),
                        height: min(cell, rect.maxY - y)
                    ))
                }
                x += cell
                column += 1
            }
            y += cell
            row += 1
        }
    }
}

// MARK: - PDF 页数与素材清单

/// 合并 PDF 模式的实时摘要：预计页数 + 可滚动的素材清单。
@MainActor
private final class ImageStudioPDFSummaryView: NSView {

    /// 素材清单最多展示多少行；超出时最后一行汇总，避免面板被长清单撑爆。
    private static let maximumListRows = 5

    private let pageCountLabel = NSTextField(labelWithString: "0")
    private let pageUnitLabel = NSTextField(labelWithString: "页")
    private let captionLabel = NSTextField(labelWithString: "尚未添加素材")
    private let listStack = NSStackView()
    private var rowLabels: [NSTextField] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        pageCountLabel.font = .monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
        pageCountLabel.textColor = .labelColor
        pageUnitLabel.font = .systemFont(ofSize: 12, weight: .medium)
        pageUnitLabel.textColor = .secondaryLabelColor

        let pageRow = NSStackView(views: [pageCountLabel, pageUnitLabel])
        pageRow.orientation = .horizontal
        pageRow.alignment = .lastBaseline
        pageRow.spacing = 4

        captionLabel.font = .systemFont(ofSize: 10.5)
        captionLabel.textColor = .tertiaryLabelColor
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.maximumNumberOfLines = 1

        // 用一组预建标签而不是 NSTextView：
        // 清单只有几行，标签栈的行高与裁剪完全由 Auto Layout 决定，
        // 不会出现文本视图在滚动视口里被裁掉首行的问题。
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 2
        for _ in 0..<Self.maximumListRows {
            let label = NSTextField(labelWithString: "")
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.isHidden = true
            listStack.addArrangedSubview(label)
            rowLabels.append(label)
        }

        let stack = NSStackView(views: [pageRow, captionLabel, listStack])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            pageRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            captionLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            listStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for label in rowLabels {
            label.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }

        update(pageCount: 0, names: [])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    func update(pageCount: Int, names: [String]) {
        pageCountLabel.stringValue = "\(pageCount)"
        captionLabel.stringValue = names.isEmpty
            ? "尚未添加素材"
            : "共 \(names.count) 个素材 · 每张图一页"

        guard !names.isEmpty else {
            for label in rowLabels {
                label.isHidden = true
            }
            rowLabels[0].isHidden = false
            rowLabels[0].stringValue = "添加图片后可在此查看素材清单"
            rowLabels[0].textColor = .tertiaryLabelColor
            return
        }

        let maxVisible = Self.maximumListRows
        for (index, label) in rowLabels.enumerated() {
            label.textColor = .secondaryLabelColor
            if names.count <= maxVisible {
                label.isHidden = index >= names.count
                if index < names.count {
                    label.stringValue = "\(index + 1). \(names[index])"
                }
            } else {
                // 超长清单：前 maxVisible-1 行逐条列出，最后一行汇总剩余数量。
                let detailCount = maxVisible - 1
                if index < detailCount {
                    label.isHidden = false
                    label.stringValue = "\(index + 1). \(names[index])"
                } else if index == detailCount {
                    label.isHidden = false
                    label.stringValue = "…另有 \(names.count - detailCount) 个素材"
                    label.textColor = .tertiaryLabelColor
                } else {
                    label.isHidden = true
                }
            }
        }
    }
}

// MARK: - 分隔线

/// 面板左侧 1pt 竖向分隔线。
///
/// 单独成视图而不是在面板的 `draw(_:)` 里画：面板走 `wantsUpdateLayer`，
/// AppKit 不会调用它的 `draw`，线也就永远不会出现。
@MainActor
private final class ImageStudioVerticalDividerView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.sidebarDivider.cgColor
    }
}
