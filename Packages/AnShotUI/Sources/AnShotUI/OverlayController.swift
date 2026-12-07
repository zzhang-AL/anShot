//
//  OverlayController.swift
//  AnShotUI
//
//  覆盖层会话的生命周期管理（P3）。
//
//  职责边界：
//    - 决定抓哪些显示器、何时抓、何时释放
//    - 维护「同一时刻只有一个会话」的不变量
//    - 记录分阶段耗时，供延迟预算核对
//
//  不负责：窗口参数（见 OverlayWindow）、事件语义（见 OverlayView）。
//
//  ── 内存纪律 ────────────────────────────────────────────────
//
//  底图的生命周期 = 会话生命周期。`dismiss()` 会显式置空每个视图的
//  `backdrop` 再关闭窗口，不依赖 ARC 的延迟释放，也不进入任何缓存。
//  这是 plan.md §3.3「会话结束立即释放」的落实点。
//

import AppKit
import AnShotCapture
import AnShotCore
import Foundation

private let logger = AnShotLog.overlay

/// 这次会话是「普通截图」还是「按热键直达某个动作」。
///
/// 直达动作（录制 / 长截图 / OCR）与普通截图共用同一套覆盖层、选区与识别，
/// 区别只在于「选区确定后做什么」。把差异压成一个枚举，而不是复制三套
/// 会话创建代码：三套代码一旦分叉，选区吸附、坐标换算、多屏同步就会各自漂移。
public enum OverlaySessionIntent: String, Sendable {
    case capture
    case windowCapture
    case recording
    case longScreenshot
    case ocr
    /// 框选文字识别后自动触发翻译（默认 ⌥S）。
    case ocrAutoTranslate
}

@MainActor
public final class OverlayController {

    /// 覆盖层状态变化回调（用于菜单栏刷新可用性等）。
    public var onSessionStateChanged: (() -> Void)?

    /// 当前选区（**底图像素坐标**）。
    ///
    /// 放在控制器而非视图：视图是可替换的渲染层，
    /// 而 P5 的 `CaptureSession` 需要从这里取选区构造会话，
    /// 多显示器时也不存在「哪个视图持有真值」的歧义。
    public private(set) var selection: PixelRect?

    /// 选区变化回调（像素坐标），供后续阶段的导出 UI 与诊断使用。
    public var onSelectionChanged: ((PixelRect?) -> Void)?

    /// 当前是否正在展示覆盖层。
    public private(set) var isPresenting = false

    /// 本次会话的意图。只影响「选区确定后做什么」，不影响选区本身。
    private var pendingIntent: OverlaySessionIntent = .capture

    /// 图片编辑会话的来源。普通截图会话为 nil。
    private var documentSource: HistorySource?

    /// 独立图片编辑会话绑定的物理缩放系数（用于导出与剪贴板写入 Retina DPI）。
    private var sessionBackingScale: CGFloat?

    /// 当前编辑图像是否已内置独立窗体柔和外阴影（贴图时用于避免叠加双阴影）。
    private var sessionImageHasEmbeddedShadow = false

    /// 贴图原地补画模式所绑定的目标贴图（导出完成原地替换，取消则无损恢复显示）。
    private weak var inlineEditingPin: PinWindow?

    /// 正在后台抓取一个窗口。防止连点菜单叠出多个会话。
    private var pendingWindowCapture = false

    /// `teardown()` 重入守卫，防止系统关窗通知 `windowWillClose` 递归调用 `dismiss()`。
    private var isTearingDown = false

    /// 标注编辑器状态（仅会话期间存在，随 `teardown` 释放）。
    ///
    /// 它是标注的唯一权威：工具、样式、已提交标注、草稿、撤销历史全在这里。
    /// 覆盖层视图只读它。当前仅供模块内（含诊断）使用。
    private(set) var editorState: AnnotationEditorState?

    /// 当前选区所在的显示器。
    ///
    /// M1 不允许跨屏选区（见 plan.md DP4-2），因此最多只有一块屏持有选区，
    /// 记住它是为了在撤销/重做后把选区放回正确的屏幕。
    /// 不是 private：诊断扩展在另一文件读取/驱动（滚动截图入口验证）。
    var selectionDisplayID: CGDirectDisplayID?

    /// 已提交选区快照 → 所属显示器。
    ///
    /// 撤销/重做恢复的 `EditState` 只含像素矩形；像素坐标以各屏左上角为原点，
    /// 同样的矩形在不同屏上无法靠坐标区分（两块同分辨率副屏尤其如此）。
    /// 因此在选区稳定下来时记下归属，历史回退到某个快照时按值找回。
    ///
    /// 只记「稳定」状态（见 `syncSelectionFromEditor`），数量与用户的手势 /
    /// 标注次数同阶；上限只兜住极端的长会话。
    private var selectionDisplayHistory: [(selection: PixelRect, displayID: CGDirectDisplayID)] = []
    private static let selectionDisplayHistoryLimit = 128

    /// 是否正在执行撤销 / 重做。
    ///
    /// 历史回退是唯一需要「按快照找回显示器」的时机；
    /// 识别预览等其它同步不能查表，否则同尺寸的另一块屏会把
    /// 一个恰好相同的局部矩形误判成历史快照。
    private var isRestoringHistory = false

    private let capturer: ScreenCapturing

    /// 应用设置。保存位置从这里读——导出时**即时读**而不是缓存，
    /// 这样用户改完设置立即生效，不需要重新开会话。
    private let settings: AppSettings

    /// 原位 OCR 的两项呈现偏好（静默复制 / 优先原位浮窗）。
    /// 注入以便单测用独立 suite，绝不污染真实用户配置。
    private let inPlaceOCRPreferences: InPlaceOCRPreferences

    /// 各屏覆盖层（不是 private：诊断扩展在另一文件读它）。
    var windows: [OverlayWindow] = []
    private(set) var sessionTask: Task<Void, Never>?
    private var sessionID: UUID?

    public init(
        capturer: ScreenCapturing = CapturerFactory.makeDefault(),
        settings: AppSettings = AppSettings()
    ) {
        self.capturer = capturer
        self.settings = settings
        self.inPlaceOCRPreferences = InPlaceOCRPreferences.shared
        self.pinManager = PinManager(settings: settings)
        AppleTranslationBridgeBootstrap.installIfSupported()
        // 这里**不**创建任何浮窗：覆盖层控制器在应用整个生命周期内常驻，
        // 若在 init 里提前建好 OCR 面板/长截图浮层/录制准备面板，用户即使
        // 一次都没用过，这十几个隐藏窗口与它们的视图树也会终身留在内存里。
    }

    /// 测试/诊断注入入口：允许使用独立 `UserDefaults` suite 的原位 OCR 偏好。
    init(
        capturer: ScreenCapturing = CapturerFactory.makeDefault(),
        settings: AppSettings = AppSettings(),
        inPlaceOCRPreferences: InPlaceOCRPreferences
    ) {
        self.capturer = capturer
        self.settings = settings
        self.inPlaceOCRPreferences = inPlaceOCRPreferences
        self.pinManager = PinManager(settings: settings)
        AppleTranslationBridgeBootstrap.installIfSupported()
    }

    // MARK: - 会话控制

    /// 展示覆盖层：抓取全部显示器底图 → 建窗 → 显示。
    ///
    /// 已在展示时重复调用会被忽略（热键抖动、菜单与热键同时触发都可能发生），
    /// 而不是重入或叠加会话。
    public func present(
        intent: OverlaySessionIntent = .capture,
        delayNanoseconds: UInt64 = 0
    ) {
        guard !isPresenting else {
            logger.debug("present ignored: a session is already presenting")
            return
        }
        pendingIntent = intent
        let sessionID = UUID()
        self.sessionID = sessionID
        isPresenting = true
        onSessionStateChanged?()
        sessionTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                guard let self, self.sessionID == sessionID, !Task.isCancelled else { return }
            }
            await self?.runSession(id: sessionID)
        }
    }

    /// 独立图片编辑窗口的布局计算结果：窗口可视区尺寸与严格等比的文档画布尺寸。
    struct ImageEditorLayout: Equatable {
        let windowSize: CGSize
        let canvasSize: CGSize
    }

    /// 计算图片编辑窗口尺寸与画布尺寸，保证画布严格保持原图宽高比。
    ///
    /// - 纵向/横向超长图（例如长截图）按短边适配可见区并保留另一边完整可滚动尺寸，
    ///   避免被压成极细线条或横向拉宽变形；
    /// - 常规图与小图采用统一标量缩放，确保 `canvasSize` 宽高比与像素宽高比一致，
    ///   窗口不足最小可视尺寸时由居中容器留白而非拉伸画布。
    static func imageEditorLayout(
        pixelWidth: Int,
        pixelHeight: Int,
        backingScale: CGFloat,
        visibleFrame: CGRect
    ) -> ImageEditorLayout {
        let safeScale = max(1, backingScale)
        let logicalWidth = max(1, CGFloat(pixelWidth) / safeScale)
        let logicalHeight = max(1, CGFloat(pixelHeight) / safeScale)

        let maxWidth = max(360, (visibleFrame.width * 0.9).rounded(.down))
        let maxHeight = max(260, (visibleFrame.height * 0.9).rounded(.down))
        let minWindowWidth = min(maxWidth, 420)
        let minWindowHeight = min(maxHeight, 260)

        let isTallStrip = logicalHeight > maxHeight && (logicalHeight / logicalWidth) > 2.0
        let isWideStrip = logicalWidth > maxWidth && (logicalWidth / logicalHeight) > 2.0

        let canvasSize: CGSize
        if isTallStrip {
            let fitScale = max(1, logicalWidth / maxWidth)
            canvasSize = CGSize(
                width: max(1, (logicalWidth / fitScale).rounded()),
                height: max(1, (logicalHeight / fitScale).rounded())
            )
        } else if isWideStrip {
            let fitScale = max(1, logicalHeight / maxHeight)
            canvasSize = CGSize(
                width: max(1, (logicalWidth / fitScale).rounded()),
                height: max(1, (logicalHeight / fitScale).rounded())
            )
        } else {
            let downScale = max(1, logicalWidth / maxWidth, logicalHeight / maxHeight)
            let scale: CGFloat
            if downScale > 1 {
                scale = downScale
            } else {
                let maxUpFactor = min(2.0, maxWidth / logicalWidth, maxHeight / logicalHeight)
                let desiredUpFactor = max(1.0, min(600 / logicalWidth, 400 / logicalHeight))
                let upFactor = max(1.0, min(desiredUpFactor, maxUpFactor))
                scale = 1.0 / upFactor
            }
            canvasSize = CGSize(
                width: max(1, (logicalWidth / scale).rounded()),
                height: max(1, (logicalHeight / scale).rounded())
            )
        }

        let windowSize = CGSize(
            width: min(maxWidth, max(minWindowWidth, canvasSize.width)),
            height: min(maxHeight, max(minWindowHeight, canvasSize.height))
        )
        return ImageEditorLayout(windowSize: windowSize, canvasSize: canvasSize)
    }

    /// 编辑一张已有图片（不截图）。
    ///
    /// 复用截图覆盖层的选区/标注/导出，只是窗口改成围着图片本身：
    /// 用户已经有一张图时，不该为了加一个箭头再截一次屏。
    /// 源文件只读载入，导出仍走保存/复制/钉住，绝不写回原文件。
    public func present(
        image: CGImage,
        sourceURL: URL? = nil,
        scaleFactor: CGFloat? = nil,
        hasEmbeddedShadow: Bool = false,
        preferredCenter: CGPoint? = nil
    ) {
        guard !isPresenting else {
            logger.debug("present(image:) ignored: a session is already presenting")
            return
        }
        let targetScreen: NSScreen? = preferredCenter.flatMap { point in
            NSScreen.screens.first { $0.frame.contains(point) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen,
              let displayID = screen.displayID else { return }

        let effectiveScale = max(1, scaleFactor ?? screen.backingScaleFactor)
        sessionBackingScale = effectiveScale
        sessionImageHasEmbeddedShadow = hasEmbeddedShadow

        let visible = screen.visibleFrame
        let layout = Self.imageEditorLayout(
            pixelWidth: image.width,
            pixelHeight: image.height,
            backingScale: effectiveScale,
            visibleFrame: visible
        )
        let center = preferredCenter ?? CGPoint(x: visible.midX, y: visible.midY)
        let rawOrigin = CGPoint(
            x: center.x - layout.windowSize.width / 2,
            y: center.y - layout.windowSize.height / 2
        )
        let clampedOrigin = PinManager.clampOrigin(rawOrigin, size: layout.windowSize, into: visible)
        let frame = CGRect(origin: clampedOrigin, size: layout.windowSize)

        let window = OverlayWindow(
            imageFrame: frame,
            canvasSize: layout.canvasSize,
            displayID: displayID
        )
        window.onWindowWillClose = { [weak self] in
            self?.dismiss()
        }
        let pixel = PixelRect(
            origin: .zero,
            size: PixelSize(width: Double(image.width), height: Double(image.height))
        )
        let editor = AnnotationEditorState(selection: pixel)
        editor.confirmSelection()
        editor.style = EditorStyleStore.shared.load()
        editor.onChange = { [weak self] in self?.refreshAnnotationDisplay() }
        editor.onTextContentChange = { [weak self] in
            guard let self else { return }
            for window in self.windows {
                window.overlayView.syncTextEditorFromState()
            }
        }

        window.overlayView.editorState = editor
        window.overlayView.appSettings = settings
        window.overlayView.backdrop = image
        window.overlayView.hidesToolbarForIntent = false
        // 图片编辑器不提供录制与长截图（需要实时屏幕流），但保留 OCR 直接作用于当前画布位图。
        window.overlayView.allowsCaptureActions = false
        window.overlayView.onCancel = { [weak self] in self?.dismiss() }
        window.overlayView.onExport = { [weak self, weak window] image, action in
            self?.handleExport(image, action: action, in: window)
        }
        window.overlayView.onRecognizeText = { [weak self, weak window] rect in
            guard let self, let window else { return }
            self.handleRecognizeTextRequest(
                rect,
                displayID: displayID,
                overlayWindow: window,
                autoTranslate: false
            )
        }
        window.overlayView.onUndoRequested = { [weak self] in self?.undoEditing() }
        window.overlayView.onRedoRequested = { [weak self] in self?.redoEditing() }

        editorState = editor
        selection = pixel
        selectionDisplayID = displayID
        documentSource = HistorySource(
            appName: "图片",
            windowTitle: sourceURL?.lastPathComponent,
            mode: "imported"
        )
        windows = [window]
        isPresenting = true
        onSessionStateChanged?()

        window.presentWithoutActivating()
        window.makeKey()
        window.makeFirstResponder(window.overlayView)

        // 把编辑器里的「整幅图片」选区同步到视图。
        //
        // 少了这一步，视图的 `selectionRect` 仍是 nil：遮罩会把整幅图压暗，
        // 工具栏也因为没有选区而不出现——用户看到的是一张变灰的图，
        // 没有任何可操作控件（实测正是这个症状）。
        syncSelectionFromEditor()
        window.overlayView.refreshToolbar()
        logger.notice("""
            image editor opened; size=\(image.width, privacy: .public)x\(image.height, privacy: .public) \
            scale=\(effectiveScale, privacy: .public) canvas=\(NSStringFromSize(layout.canvasSize), privacy: .public) \
            visible=\(NSStringFromRect(visible), privacy: .public) \
            frame=\(NSStringFromRect(frame), privacy: .public) actual=\(NSStringFromRect(window.frame), privacy: .public)
            """)
    }

    /// 直接截取一个窗口并进入编辑（不显示全屏覆盖层）。
    ///
    /// 这条路径把「窗口选择器」与「图片编辑器」接起来：用户选中的窗口可能
    /// 被遮挡、甚至在别的桌面，全屏覆盖层根本点不到它；按 windowID 抓取
    /// 是唯一稳定的方式。抓到的图与磁盘图片走同一个编辑会话。
    public func present(
        windowID: CGWindowID,
        appName: String? = nil,
        windowTitle: String? = nil,
        applyShadow: Bool? = nil
    ) {
        guard !isPresenting, !pendingWindowCapture else {
            logger.debug("present(windowID:) ignored: session or capture already active")
            return
        }
        pendingWindowCapture = true
        let shouldApplyShadow = applyShadow ?? settings.windowCaptureShadow
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingWindowCapture = false }
            do {
                let frame = try await self.capturer.captureFrame(scope: .window(windowID))
                let outputImage: CGImage
                let hasShadow: Bool
                if shouldApplyShadow,
                   let shadowed = AnnotationRenderer.applyWindowDropShadow(
                       frame.image,
                       backingScale: frame.scaleFactor
                   ) {
                    outputImage = shadowed
                    hasShadow = true
                } else {
                    outputImage = frame.image
                    hasShadow = false
                }
                self.present(
                    image: outputImage,
                    scaleFactor: frame.scaleFactor,
                    hasEmbeddedShadow: hasShadow
                )
                self.documentSource = HistorySource(
                    appName: appName,
                    windowTitle: windowTitle,
                    mode: "window"
                )
                logger.notice("window capture opened in editor; id=\(windowID, privacy: .public) shadow=\(hasShadow, privacy: .public)")
            } catch {
                logger.error("window capture failed: \(String(describing: error), privacy: .public)")
                ToastPresenter.show("窗口截图失败：\(error.localizedDescription)")
            }
        }
    }

    /// 覆盖层独立窗体模式下单击某个候选窗口：收起全屏覆盖层，按 `desktopIndependentWindow`
    /// 抓取透明圆角窗口并根据设置（及 `⌥` 临时反转）合成阴影，无缝进入可标注编辑舞台。
    private func handleWindowPickerCommit(_ target: DetectionTarget, toggleNoShadow: Bool) {
        guard let windowID = target.windowID else {
            NSSound.beep()
            return
        }
        let applyShadow = toggleNoShadow ? !settings.windowCaptureShadow : settings.windowCaptureShadow
        let appName = target.applicationName ?? target.title
        let title = target.title
        // 先收起当前全屏覆盖层释放内存，再立刻抓取无遮挡独立窗体并切入编辑舞台。
        dismiss()
        present(
            windowID: windowID,
            appName: appName,
            windowTitle: title,
            applyShadow: applyShadow
        )
    }

    /// 进入贴图原地补画模式：先隐藏原贴图并在其屏幕坐标展开编辑画布，
    /// 完成时原地替换原贴图位图且不增加贴图计数，取消时无损恢复原贴图显示。
    func presentInlinePinEdit(_ pin: PinWindow) {
        guard !isPresenting else {
            ToastPresenter.show("请先完成或关闭当前标注窗口")
            return
        }
        guard let image = pin.contentImage else { return }
        let center = CGPoint(x: pin.frame.midX, y: pin.frame.midY)
        inlineEditingPin = pin
        pin.hidePin()
        present(
            image: image,
            sourceURL: nil,
            scaleFactor: pin.screenScale,
            hasEmbeddedShadow: !pin.hasShadow,
            preferredCenter: center
        )
        // 若打开编辑窗口失败（例如屏幕不可用），立刻恢复原贴图防止丢失。
        if !isPresenting {
            inlineEditingPin = nil
            pin.showPin()
        }
    }

    /// 关闭覆盖层并立即释放全部底图。未在展示时调用是安全的空操作。
    public func dismiss() {
        sessionTask?.cancel()
        sessionTask = nil
        guard isPresenting else { return }
        teardown()
        logger.notice("overlay dismissed")
    }

    // MARK: - 选区

    /// 以编程方式设置选区（视图逻辑点坐标）。诊断与后续阶段的程序化构造使用。
    ///
    /// 作用于首个窗口（主显示器）。跨显示器选区不在 M1 范围内。
    @discardableResult
    public func setSelection(_ logicalRect: CGRect) -> Bool {
        guard let window = windows.first else { return false }
        window.overlayView.setSelection(logicalRect)
        // 程序式设置选区同样要落进编辑器状态。
        // 否则下次状态刷新时 `syncSelectionFromEditor` 会发现编辑器里没有选区，
        // 反过来把视图上刚设好的选区清掉——诊断曾因此完全失效。
        selectionDidCommit(
            logicalRect,
            displayID: window.displayID,
            pixelsPerPoint: window.overlayView.pixelsPerPoint
        )
        return true
    }

    /// 首个覆盖层窗口（主显示器）。
    ///
    /// 供诊断向窗口投递合成事件，以验证真实的鼠标事件路径
    /// （`setSelection` 绕过了视图的事件处理，无法证明那条链路正确）。
    public var primaryOverlayWindow: NSWindow? {
        windows.first
    }

    #if DEBUG
    /// 诊断专用：把某块显示器的底图换成指定图像。
    ///
    /// 存在的理由：装饰控件的可见性取决于底图明暗，
    /// 而桌面内容不可控。只有换成纯色底才能系统性地比对
    /// 「白 hairline + 深色阴影」和「白色手柄」在浅底与深底上的表现。
    func setBackdropForDiagnostics(_ image: CGImage?, displayID: CGDirectDisplayID) {
        guard let window = windows.first(where: { $0.displayID == displayID }) else { return }
        window.overlayView.backdrop = image
        // 底图变化会影响工具栏的可见性（无底图时不显示），必须重算。
        window.overlayView.refreshToolbar()
    }

    /// 诊断：某点会命中哪个手柄。
    func debugHandleName(at point: CGPoint) -> String? {
        windows.first?.overlayView.debugHandleName(at: point)
    }

    /// 诊断：标记悬停中的手柄，用于渲染审查高亮配色。
    func debugSetHoveredHandle(_ handle: SelectionHandle?) {
        windows.first?.overlayView.debugSetHoveredHandle(handle)
    }

    /// 诊断：注入一次识别命中（走真实的候选应用路径）。
    func debugApplyDetectionTarget(_ target: DetectionTarget) {
        guard let window = windows.first else { return }
        selectionDisplayID = window.displayID
        window.overlayView.debugApplyDetectionTarget(target)
    }

    /// 诊断：选区是否已确认（false 表示它仍是自动识别给出的候选）。
    var debugIsSelectionConfirmed: Bool {
        editorState?.isSelectionConfirmed ?? true
    }

    /// 诊断：当前选区对应的识别身份。
    var debugDetectionTarget: DetectionTarget? {
        windows.first?.overlayView.detectionTargetForDiagnostics
    }

    /// 诊断：暂停 / 恢复全部窗口的真实识别。
    ///
    /// 受控渲染必须挡住它：识别结果取决于鼠标下恰好有什么窗口，
    /// 不挡就同一张预览图每次都不一样。
    func debugSetDetectionPaused(_ paused: Bool) {
        for window in windows {
            window.overlayView.isDetectionPausedForDiagnostics = paused
        }
    }
    #endif

    /// 手势过程中的选区变化。
    ///
    /// - Parameter pixelsPerPoint: 「逻辑点 → 底图像素」的比例，**必须由发起手势的
    ///   那个视图提供**（即 `OverlayView.pixelsPerPoint`）。不要在这里改查
    ///   `DisplayGeometry.scaleFactor(for:)`：那是实时查询显示器 mode，
    ///   与「这张底图实际有多大」是两回事，两者不一致时提交给模型的选区
    ///   会与底图错位——用户看到的现象是「框选一大片，导出只有左上角一小块」。
    private func selectionDidChange(
        _ logicalRect: CGRect?,
        displayID: CGDirectDisplayID,
        pixelsPerPoint: CGFloat
    ) {
        guard let logicalRect else {
            selection = nil
            selectionDisplayID = nil
            onSelectionChanged?(nil)
            // 清除选区同样是一次选区编辑，必须进历史；
            // 否则撤销时会回到「有选区」而画面上选区已消失，两边脱节。
            editorState?.commitSelection(Self.emptyPixelRect)
            return
        }

        // 唯一跨边界换算：逻辑点 → 底图像素。
        let pixel = CoordinateConversion.pixelRect(
            fromLogical: logicalRect,
            scaleFactor: pixelsPerPoint
        )
        selection = pixel
        selectionDisplayID = displayID
        // 多屏拖拽起点立即清理其余屏残留的旧选框与工具栏。
        resetOverlaySelections(except: displayID)
        onSelectionChanged?(pixel)
    }

    /// 空选区（零尺寸）的像素矩形。
    private static let emptyPixelRect = PixelRect(
        origin: .zero,
        size: PixelSize(width: 0, height: 0)
    )

    /// 编辑器状态变化后刷新全部覆盖层。
    ///
    /// 视图不各自订阅编辑器回调（多窗口会重复持有），
    /// 由控制器统一扇出，保证「一处状态、多屏一致」。
    ///
    /// 除了重绘，还要把模型里的**选区**同步回视图：
    /// 撤销/重做恢复的是整个 `EditState`（选区 + 标注），
    /// 只更新标注而让画面上的选区留在原处，用户看到的历史就是错的。
    private func refreshAnnotationDisplay() {
        syncSelectionFromEditor()

        for window in windows {
            window.overlayView.needsDisplay = true
            window.overlayView.refreshToolbar()
        }
    }

    /// 把编辑器里的选区同步到视图与控制器状态。
    private func syncSelectionFromEditor() {
        guard let editor = editorState else { return }

        let pixel = editor.selection
        let isEmpty = pixel.size.width <= 0 || pixel.size.height <= 0

        guard !isEmpty else {
            selection = nil
            selectionDisplayID = nil
            // 空选区是编辑器给出的权威结论，静默清掉所有屏即可；
            // 若逐窗回调 `onSelectionChanged(nil)`，控制器会把「清空」
            // 当成一次新的编辑再提交回编辑器，造成无意义的回灌。
            resetOverlaySelections(except: nil)
            onSelectionChanged?(nil)
            return
        }

        // 撤销/重做恢复的只是像素矩形，而像素坐标是**显示器局部**的：
        // 在 A 屏框选、再到 B 屏框选后按 ⌘Z，矩形本身仍是 A 屏的坐标，
        // 若继续按当前的 `selectionDisplayID`（B）绘制，A 的框就会出现在 B 屏上。
        // 归属在每次选区提交时记过，历史回退时按值找回来。
        // 只在选区**真的换了**时才查表：标注类的撤销不改变选区，
        // 当前归属本来就是对的，没必要（也不能）用旧快照去覆盖它。
        if isRestoringHistory, pixel != selection,
           let restored = selectionDisplayHistory.last(where: { $0.selection == pixel }) {
            selectionDisplayID = restored.displayID
        }

        // 记录时机：只有当编辑器选区与控制器当前选区一致时才算「稳定」状态
        // （提交、标注编辑、确认候选）。识别预览连续换矩形时不记录，
        // 免得鼠标划过几十个窗口就把历史快照挤掉。
        let wasAdopted = pixel == selection
        selection = pixel

        guard let displayID = selectionDisplayID,
              let window = windows.first(where: { $0.displayID == displayID }) else {
            // 有选区却没有归属窗口：宁可不画，也不能把框留在其它屏幕上。
            resetOverlaySelections(except: nil)
            return
        }

        // 非空选区同样要清掉其它屏：它们可能留着上一块屏的旧框与工具栏。
        // 必须静默重置——回调会把刚提交的选区当作「用户清空」再提交一次。
        resetOverlaySelections(except: displayID)

        // 拖动中的手势不进历史，也就不会走到这里；
        // 万一外部状态先变，也不该把用户正拖着的框拽回去。
        guard !window.overlayView.isInteracting else { return }

        if !isRestoringHistory, wasAdopted {
            rememberSelectionDisplay(pixel, displayID: displayID)
        }

        // 选区换了显示器，键盘焦点也必须跟着换：否则回车 / ⌘C 仍由旧窗口
        // 处理，导出会用旧屏的底图去裁新屏的像素矩形。
        focusOverlayWindow(for: displayID)

        let logical = CoordinateConversion.logicalRect(
            fromPixel: pixel,
            scaleFactor: window.overlayView.pixelsPerPoint
        )
        window.overlayView.setSelection(logical)
    }

    /// 重置除指定显示器以外所有窗口的选区。
    ///
    /// - Parameter displayID: 要保留的显示器；`nil` 表示全部重置。
    ///
    /// 正在拖动的那块屏跳过：那是尚未结束的用户手势，
    /// 被外部同步清掉会表现为「拖着拖着框自己没了」。
    private func resetOverlaySelections(except displayID: CGDirectDisplayID?) {
        for window in windows where window.displayID != displayID {
            guard !window.overlayView.isInteracting else { continue }
            window.overlayView.resetSelection(notifying: false)
        }
    }

    /// 手势结束后提交选区。
    ///
    /// - Parameter pixelsPerPoint: 同 `selectionDidChange`——比例必须来自
    ///   发起手势的视图，而不是实时查询的显示器 mode。
    private func selectionDidCommit(
        _ logicalRect: CGRect,
        displayID: CGDirectDisplayID,
        pixelsPerPoint: CGFloat
    ) {
        let pixel = CoordinateConversion.pixelRect(
            fromLogical: logicalRect,
            scaleFactor: pixelsPerPoint
        )
        // 先落到控制器状态：随后 `commitSelection` 会同步触发
        // `syncSelectionFromEditor`，此时编辑器选区与控制器一致，
        // 才能被认定为「稳定状态」并记下归属。
        selection = pixel
        selectionDisplayID = displayID
        rememberSelectionDisplay(pixel, displayID: displayID)
        // 提交不一定触发 `onChange`（几何未变时编辑器会忽略），
        // 所以焦点切换不能只依赖随后那次同步。
        focusOverlayWindow(for: displayID)
        // 手势结束后提交一个选区快照：选区属于编辑状态，
        // 撤销一次应当整体回到上一步（含选区和标注）。
        editorState?.commitSelection(pixel)
        logger.notice("""
            selection committed: logical=\(NSStringFromRect(logicalRect), privacy: .public) \
            pixel=\(Int(pixel.size.width.rounded()), privacy: .public)x\(Int(pixel.size.height.rounded()), privacy: .public) \
            origin=(\(Int(pixel.origin.x.rounded()), privacy: .public),\(Int(pixel.origin.y.rounded()), privacy: .public)) \
            pixelsPerPoint=\(Double(pixelsPerPoint), privacy: .public)
            """)

        // 直达动作：选区一旦确定就不再等第二次点击。
        // 查找发起屏幕的窗口而不是 `windows.first`，多显示器时才能把
        // 录制范围 / OCR 面板放到用户正在操作的那块屏。
        if pendingIntent != .capture,
           let window = windows.first(where: { $0.displayID == displayID }) {
            performPendingIntent(pixel, displayID: displayID, window: window)
        }
    }

    /// 执行「直达动作」。
    ///
    /// 先把意图清回 `.capture`：下面的处理函数会打开准备面板 / 长截图 / OCR，
    /// 其中录制准备允许用户取消并回到普通截图；如果意图还留着，取消后
    /// 随便动一下选区又会重新弹面板，用户会觉得「取消不掉」。
    private func performPendingIntent(
        _ pixel: PixelRect,
        displayID: CGDirectDisplayID,
        window: OverlayWindow
    ) {
        let intent = pendingIntent
        guard intent != .capture else { return }
        pendingIntent = .capture
        window.overlayView.hidesToolbarForIntent = false

        let scale = window.overlayView.pixelsPerPoint
        let logical = CoordinateConversion.logicalRect(fromPixel: pixel, scaleFactor: scale)
        guard logical.width >= 8, logical.height >= 8 else {
            NSSound.beep()
            window.overlayView.refreshToolbar()
            return
        }

        logger.notice("""
            intent \(intent.rawValue, privacy: .public) 启动：\
            选区 \(Int(logical.width), privacy: .public)x\(Int(logical.height), privacy: .public)
            """)

        switch intent {
        case .capture, .windowCapture:
            break
        case .recording:
            handleRecordRequest(
                logical,
                detected: window.overlayView.detectionTargetForIntent,
                displayID: displayID,
                overlayWindow: window
            )
        case .longScreenshot:
            let axis: ScrollAxis = NSEvent.modifierFlags.contains(.option) ? .horizontal : .vertical
            handleLongScreenshotRequest(
                logical,
                displayID: displayID,
                overlayWindow: window,
                axis: axis
            )
        case .ocr:
            handleRecognizeTextRequest(
                logical,
                displayID: displayID,
                overlayWindow: window,
                autoTranslate: false
            )
        case .ocrAutoTranslate:
            handleRecognizeTextRequest(
                logical,
                displayID: displayID,
                overlayWindow: window,
                autoTranslate: true
            )
        }
    }

    /// 记下某个稳定选区属于哪块显示器。
    private func rememberSelectionDisplay(_ pixel: PixelRect, displayID: CGDirectDisplayID) {
        guard pixel.size.width > 0, pixel.size.height > 0 else { return }
        // 同一矩形只保留最新归属，避免自动识别在同一位置反复命中时膨胀。
        if let index = selectionDisplayHistory.firstIndex(where: { $0.selection == pixel }) {
            selectionDisplayHistory[index] = (pixel, displayID)
            return
        }
        selectionDisplayHistory.append((pixel, displayID))
        if selectionDisplayHistory.count > Self.selectionDisplayHistoryLimit {
            selectionDisplayHistory.removeFirst(
                selectionDisplayHistory.count - Self.selectionDisplayHistoryLimit
            )
        }
    }

    /// 执行一次撤销。选区恢复后由 `syncSelectionFromEditor` 放回原显示器。
    private func undoEditing() {
        guard let editor = editorState else { return }
        isRestoringHistory = true
        editor.undo()
        isRestoringHistory = false
        // 撤销后可能切换了显示器，焦点与选区一起由同步流程处理；
        // 这里不主动 dismiss，会话保持打开（用户可能继续编辑）。
    }

    /// 执行一次重做。同 `undoEditing`。
    private func redoEditing() {
        guard let editor = editorState else { return }
        isRestoringHistory = true
        editor.redo()
        isRestoringHistory = false
    }

    // MARK: - 会话执行

    private func runSession(id: UUID) async {
        guard sessionID == id, !Task.isCancelled else { return }
        // 使用单调时钟：Date 会受系统时间调整影响，不适合测延迟。
        let clock = ContinuousClock()
        let sessionStart = clock.now

        let targets = Self.screenTargets()
        guard !targets.isEmpty else {
            logger.error("overlay aborted: no active displays reported by NSScreen")
            teardown()
            return
        }

        // ── 阶段 1 与 2 并行 ──
        // 抓取底图（主要成本，冷启动约 150ms）与建窗（约 17ms）互不依赖，
        // 串行会让总延迟变成两者之和。
        let captureStart = clock.now
        let displayIDs = targets.map(\.displayID)
        async let backdropTask = Self.captureBackdrops(
            displayIDs: displayIDs,
            using: capturer,
            clock: clock
        )

        // 静默首帧不变量：初始选区为 nil，底图保持 100% 原亮度且工具栏隐藏，
        // 避免呼出瞬间全屏闪暗或弹出整屏虚线框与工具栏。
        // 仍保留「未框选直接按 Enter 截全屏」兜底（见 OverlayView.performExport）。
        let editor = AnnotationEditorState(selection: nil)
        // 恢复上一次会话的样式：颜色/线宽/字号每次重选是纯重复劳动，
        // 而工具栏面板本身就展示当前值，持久化不会制造看不见的隐状态。
        editor.style = EditorStyleStore.shared.load()
        editor.onChange = { [weak self] in
            self?.refreshAnnotationDisplay()
        }
        // 文字内容变化只同步输入控件：输入框自己就是变化来源，
        // 走全量重绘既没必要，也会在快速输入时白白重合成位图。
        editor.onTextContentChange = { [weak self] in
            guard let self else { return }
            for window in self.windows {
                window.overlayView.syncTextEditorFromState()
            }
        }
        editorState = editor

        // 元素识别器：会话级一个实例，各屏共用。
        let detector = SystemElementDetector()
        let startsInWindowPickerMode = (pendingIntent == .windowCapture)

        var created: [OverlayWindow] = []
        for target in targets {
            let window = OverlayWindow(screen: target.screen, displayID: target.displayID)
            window.overlayView.hidesToolbarForIntent = (pendingIntent != .capture && pendingIntent != .windowCapture)
            if pendingIntent == .longScreenshot {
                window.overlayView.intentBannerText = "滚动长截图 · 拖选滚动区域 · 按住 ⌥ 可横向滚动 · Esc 退出"
                window.overlayView.preventsImplicitFullScreenExport = true
            } else if pendingIntent == .ocr {
                window.overlayView.intentBannerText = "文字识别 (OCR) · 拖选包含文字或二维码的区域 · Esc 退出"
            } else if pendingIntent == .ocrAutoTranslate {
                window.overlayView.intentBannerText = "框选翻译 · 拖选文字区域后将自动翻译 · Esc 退出"
            }
            window.overlayView.editorState = editor
            window.overlayView.appSettings = settings
            window.overlayView.isWindowPickerMode = startsInWindowPickerMode
            // 每屏一个识别会话：窗口列表按显示器裁剪，坐标也各按各的屏换算。
            // 普通区域模式下抑制最大化窗口误吸附；窗体选择模式允许选择任意窗口。
            let detection = DetectionSession(
                detector: detector,
                displayID: target.displayID,
                displayBounds: DisplayGeometry.bounds(for: target.displayID)
            )
            detection.suppressesMaximizedWindow = !startsInWindowPickerMode
            window.overlayView.detectionSession = detection
            window.overlayView.onWindowPickerModeChanged = { [weak self] enabled in
                guard let self else { return }
                for item in self.windows {
                    item.overlayView.isWindowPickerMode = enabled
                    item.overlayView.detectionSession?.suppressesMaximizedWindow = !enabled
                }
            }
            window.overlayView.onWindowPickerCommit = { [weak self] pickedTarget, toggleNoShadow in
                self?.handleWindowPickerCommit(pickedTarget, toggleNoShadow: toggleNoShadow)
            }
            window.overlayView.onCancel = { [weak self] in
                self?.dismiss()
            }
            window.overlayView.onExport = { [weak self, weak window] image, action in
                self?.handleExport(image, action: action, in: window)
            }
            window.overlayView.onRecognizeText = { [weak self, weak window] rect in
                guard let self, let window else { return }
                self.handleRecognizeTextRequest(
                    rect,
                    displayID: target.displayID,
                    overlayWindow: window,
                    autoTranslate: false
                )
            }
            window.overlayView.onLongScreenshot = { [weak self, weak window] rect in
                guard let self, let window else { return }
                // ── 方向由**修饰键**决定，不靠选区形状推断 ──────────────
                //
                // 曾经按宽高比自动判：宽 ≥ 高的 1.2 倍就当横向。那个假设是错的：
                // 用户完全可能选一个「宽而矮」的区域去滚**纵向**内容（长对话、
                // 日志、聊天记录、代码文件都长这样），结果被当成横向拼成一张
                // 错乱的长图。实测就是这么踩的。
                //
                // 根本原因：选区形状描述的是「看多大范围」，与「内容往哪个方向
                // 滚」没有任何关系。两者只能由用户显式区分。
                //
                // 所以：默认竖向（绝大多数场景）；按住 Option 点长截图 = 横向。
                let axis: ScrollAxis = NSEvent.modifierFlags.contains(.option)
                    ? .horizontal
                    : .vertical
                self.handleLongScreenshotRequest(
                    rect,
                    displayID: target.displayID,
                    overlayWindow: window,
                    axis: axis
                )
            }
            window.overlayView.onRecord = { [weak self, weak window] rect, detected in
                guard let self, let window else { return }
                self.handleRecordRequest(
                    rect,
                    detected: detected,
                    displayID: target.displayID,
                    overlayWindow: window
                )
            }
            window.overlayView.onDetectedDisplayID = { [weak self] displayID in
                guard let self else { return }
                let changed = self.selectionDisplayID != displayID
                self.selectionDisplayID = displayID
                // 仅当识别跨屏切换到另一块显示器时才转移窗口焦点，避免同屏慢移反复抢焦闪烁。
                if changed {
                    self.focusOverlayWindow(for: displayID)
                }
            }
            window.overlayView.onUndoRequested = { [weak self] in
                self?.undoEditing()
            }
            window.overlayView.onRedoRequested = { [weak self] in
                self?.redoEditing()
            }
            // 录制目标选取：悬停只报候选，单击才锁定身份。
            // 回调都带上发起窗口——目标矩形要经它换算成 AppKit 屏幕坐标。
            window.overlayView.onRecordingPickHover = { [weak self, weak window] target in
                guard let self, let window else { return }
                self.recordingPickHovered(target, in: window)
            }
            window.overlayView.onRecordingPickCommit = { [weak self, weak window] target in
                guard let self, let window else { return }
                self.recordingPickCommitted(target, in: window)
            }
            window.overlayView.onRecordingPickCancel = { [weak self] in
                self?.cancelRecordingTargetPick()
            }
            window.overlayView.onSelectionChanged = { [weak self, weak window] logicalRect in
                guard let self, let window else { return }
                self.selectionDidChange(
                    logicalRect,
                    displayID: target.displayID,
                    pixelsPerPoint: window.overlayView.pixelsPerPoint
                )
            }
            window.overlayView.onSelectionCommitted = { [weak self, weak window] logicalRect in
                guard let self, let window else { return }
                self.selectionDidCommit(
                    logicalRect,
                    displayID: target.displayID,
                    pixelsPerPoint: window.overlayView.pixelsPerPoint
                )
            }
            created.append(window)
        }
        let windowEnd = clock.now

        let backdrops = await backdropTask
        let captureEnd = clock.now

        // 会话可能已在抓取期间被取消（例如用户在热键后立刻按 ESC——
        // 虽然此刻还没有窗口可接收 ESC，但 cancellation 来源不止一处）。
        guard sessionID == id, !Task.isCancelled else {
            logger.notice("overlay session cancelled during capture")
            for window in created { window.close() }
            // 旧请求可能在用户重开后才返回，只能清理它自己创建的窗口。
            if sessionID == id { teardown() }
            return
        }

        // 一块屏幕的底图都没拿到：不展示覆盖层。
        //
        // 照常展示的结果是**所有屏幕被纯黑窗口盖住**——用户看不到任何内容，
        // 也不知道为什么，只能按 ESC 退出。最常见的原因是屏幕录制权限缺失或被撤销
        // （系统会定期要求重新确认），这时应该给出授权引导，而不是一片黑。
        // 部分屏幕失败时仍然展示：其余屏幕可用，失败的那块已有日志。
        if backdrops.isEmpty {
            logger.error("overlay aborted: no backdrop captured on any of \(created.count, privacy: .public) display(s)")
            for window in created { window.close() }
            teardown()
            onBackdropUnavailable?()
            return
        }

        // ── 阶段 3：绑定底图并显示 ──
        let bindStart = clock.now
        for window in created {
            let image = backdrops[window.displayID]
            // 绑定失败会让该屏显示纯黑，必须留下痕迹而不是静默降级。
            if image == nil {
                logger.error("no backdrop for display=\(window.displayID, privacy: .public); window will show black")
            }
            window.overlayView.backdrop = image
        }
        let bindEnd = clock.now

        let showStart = clock.now
        for window in created {
            window.presentWithoutActivating()
        }

        // 识别用不到底图，但与展示同样要在用户开始移动鼠标前就绪。
        // 放在展示之后异步载入：窗口枚举约 10ms，不阻塞覆盖层出现。
        let createdWindows = created
        Task { @MainActor in
            for window in createdWindows {
                if let session = window.overlayView.detectionSession {
                    await session.load()
                    window.overlayView.refreshWindowPickerAfterDetectionLoad()
                }
            }
        }
        // 让鼠标所在显示器的窗口成为 key window，使 ESC 与后续键盘交互生效。
        // `.nonactivatingPanel` 保证这不会激活本应用（P3 验收判据，需实测确认）。
        if let keyWindow = keyWindowCandidate(in: created) {
            keyWindow.makeKey()
            let accepted = keyWindow.makeFirstResponder(keyWindow.overlayView)
            // 首帧即按光标当前位置显示像素放大镜（窗体模式则显示候选提示），无需先晃动鼠标。
            keyWindow.overlayView.presentInitialLoupeAndHint()
            logger.notice("""
                key window setup: isKey=\(keyWindow.isKeyWindow, privacy: .public) \
                makeFirstResponder=\(accepted, privacy: .public) \
                firstResponder=\(String(describing: type(of: keyWindow.firstResponder ?? keyWindow)), privacy: .public)
                """)
        }
        let showEnd = clock.now
        windows = created

        syncSelectionFromEditor()

        // ── 分阶段耗时 ──
        // capture 与 windowBuild 并行发生，因此两者之和大于 total。
        // 各阶段独立记录，便于判断瓶颈出在抓取、建窗还是显示环节。
        logger.notice(
            """
            overlay session timing: capture=\(Self.milliseconds(captureStart, captureEnd), privacy: .public)ms \
            windowBuild=\(Self.milliseconds(captureStart, windowEnd), privacy: .public)ms \
            bind=\(Self.milliseconds(bindStart, bindEnd), privacy: .public)ms \
            show=\(Self.milliseconds(showStart, showEnd), privacy: .public)ms \
            total=\(Self.milliseconds(sessionStart, showEnd), privacy: .public)ms \
            displays=\(created.count, privacy: .public) \
            backdropBytes=\(Self.backdropBytes(backdrops), privacy: .public)
            """
        )
    }

    /// 并行抓取每块显示器的整屏底图。
    ///
    /// 单块显示器抓取失败**不**中断会话：该屏窗口显示黑底 + 遮罩，
    /// 用户仍可在其它屏完成操作。失败原因逐个记录，不静默吞掉。
    ///
    /// 标记 `nonisolated static`：要真正与主 actor 上的建窗并行，
    /// 抓取不能占用主 actor。因此只接受 `Sendable` 的显示器标识与捕获器，
    /// 不接收含 `NSScreen` 的目标描述。
    private nonisolated static func captureBackdrops(
        displayIDs: [CGDirectDisplayID],
        using capturer: any ScreenCapturing,
        clock: ContinuousClock
    ) async -> [CGDirectDisplayID: CGImage] {
        var result: [CGDirectDisplayID: CGImage] = [:]

        await withTaskGroup(of: (CGDirectDisplayID, CGImage?).self) { group in
            for displayID in displayIDs {
                group.addTask {
                    let start = clock.now
                    do {
                        let frame = try await capturer.captureFrame(scope: .display(displayID))
                        let elapsed = milliseconds(start, clock.now)
                        logger.debug("backdrop captured; display=\(displayID, privacy: .public) elapsed=\(elapsed, privacy: .public)ms")
                        return (displayID, frame.image)
                    } catch {
                        logger.error("backdrop capture failed; display=\(displayID, privacy: .public) error=\(String(describing: error), privacy: .public)")
                        return (displayID, nil)
                    }
                }
            }

            for await (displayID, image) in group {
                result[displayID] = image
            }
        }

        return result
    }

    /// 处理导出结果。
    ///
    /// 两个动作的失败处理不同：
    /// - 拷贝：成功就结束会话（用户已经拿到图了）；
    /// - 保存：**用户取消保存时保持会话**——他刚画完标注，
    ///   因为误触保存、又不想选路径就把整个会话关掉，等于白干。
    ///
    /// - Parameter window: 发起导出的那个窗口。错误提示要挂在它上面，
    ///   多显示器时 `windows.first` 可能根本不是用户正在看的那个。
    // MARK: - 滚动截图（M3-1）

    /// 滚动截图会话（手动滚动模式：用户自己滚，我们按帧变化自适应采样）。
    /// 不是 private：诊断扩展在另一文件读取/驱动（滚动截图入口验证）。
    var scrollshot: ScrollshotController?

    /// 长截图结果窗口。持有到用户关闭，期间覆盖层可以正常销毁。
    private var scrollshotResult: ScrollshotResultController?

    /// 长截图控制栏与预览卡。**按需懒建**：用户没做长截图时不存在这两个窗口，
    /// 会话结束（完成/取消/覆盖层收尾）立即隐藏、解绑回调并丢弃。
    private var scrollshotBarStorage: ScrollshotProgressBar?

    /// 滚动截图期间的选区框（按需懒建，与 `scrollshotBarStorage` 同生共死）。
    private var scrollshotRegionFrameStorage: RecordingRegionFrame?

    /// 诊断扩展读取的选区框访问器。
    ///
    /// 生产路径一律走 `scrollshotRegionFrameStorage`，避免「收尾时访问一次
    /// 访问器又建出一个新窗口」；这里保留非可选签名只为兼容既有诊断代码。
    var scrollshotRegionFrame: RecordingRegionFrame {
        ensureScrollshotRegionFrame()
    }

    /// 创建（或复用）长截图控制栏。
    private func ensureScrollshotBar() -> ScrollshotProgressBar {
        if let scrollshotBarStorage { return scrollshotBarStorage }
        let bar = ScrollshotProgressBar()
        scrollshotBarStorage = bar
        return bar
    }

    /// 创建（或复用）长截图选区框。
    private func ensureScrollshotRegionFrame() -> RecordingRegionFrame {
        if let scrollshotRegionFrameStorage { return scrollshotRegionFrameStorage }
        // 长截图抓帧是固定区域，无法按窗口排除：必须声明不可被捕获，
        // 否则选区那条蓝边会被逐帧拼进长图（见 `init(excludedFromCapture:)`）。
        let frame = RecordingRegionFrame(excludedFromCapture: true)
        scrollshotRegionFrameStorage = frame
        return frame
    }

    /// 丢弃长截图浮层：解绑回调、摘除窗口，并安排一次空闲堆回收。
    ///
    /// 窗口销毁延迟到当前调用栈退出之后：`onCancel` 等回调可能正从浮层
    /// 自己的按钮 action 里同步进来，立刻释放宿主会造成 use-after-free。
    private func discardScrollshotOverlays() {
        var released = false
        if let bar = scrollshotBarStorage {
            scrollshotBarStorage = nil
            released = true
            bar.updatePreview(nil)
            bar.hide()
            bar.clearCallbacksForTeardown()
            Task { @MainActor in bar.discard() }
        }
        if let frame = scrollshotRegionFrameStorage {
            scrollshotRegionFrameStorage = nil
            released = true
            frame.hide()
            Task { @MainActor in frame.discard() }
        }
        if released {
            IdleMemoryReclaimer.shared.schedule()
        }
    }

    /// 以当前选区开始长截图。
    ///
    /// 会话期间**必须隐藏截图覆盖层**：它盖住的正是用户要滚的那个窗口，
    /// 不隐藏就没法滚。进度浮层则留在屏幕上，落点优先选区之外；大选区时
    /// 预览卡可能被迫压进选区，此时靠两层保护不进长图：窗口声明
    /// `sharingType = .none`，以及把浮窗 ID 交给抓帧过滤器显式排除。
    /// 选区在**屏幕坐标**下的矩形。
    ///
    /// 两道换算容易写反：视图坐标要加上窗口原点（覆盖层是铺满一块屏的窗口）；
    /// 而视图是**左上**原点、AppKit 屏幕坐标是**左下**原点，y 必须翻。
    /// 选区框与浮层都靠这个矩形定位，所以只留这一处。
    static func screenRect(for selection: CGRect, in window: NSWindow) -> CGRect {
        let frame = window.frame
        return CGRect(
            x: frame.minX + selection.minX,
            y: frame.maxY - selection.maxY,
            width: selection.width,
            height: selection.height
        )
    }

    /// 不是 private：诊断扩展在另一文件读取/驱动（滚动截图入口验证）。
    func handleLongScreenshotRequest(
        _ rect: CGRect?,
        displayID: CGDirectDisplayID,
        overlayWindow: OverlayWindow,
        axis: ScrollAxis = .vertical
    ) {
        guard scrollshot == nil, let rect, rect.width >= 8, rect.height >= 8 else { return }
        let scale = DisplayGeometry.scaleFactor(for: displayID)
        let pixelRect = CoordinateConversion.pixelRect(fromLogical: rect, scaleFactor: scale)

        for window in windows {
            window.orderOut(nil)
            // 进入长截图后覆盖层不再重新展示，立即释放 5K 底图与合成缓存降低内存峰值。
            window.overlayView.releaseBackdropMemory()
        }

        // 选区在屏幕上的位置（AppKit 坐标）：覆盖层窗口 frame + 视图内偏移。
        let selectionScreenRect = Self.screenRect(for: rect, in: overlayWindow)
        let bar = ensureScrollshotBar()
        let regionFrame = ensureScrollshotRegionFrame()
        bar.onFinish = { [weak self] in
            Task { await self?.finishScrollshot(mode: .defaultResult) }
        }
        bar.onCancel = { [weak self] in self?.cancelScrollshot() }
        bar.onOCR = { [weak self] in
            Task { await self?.finishScrollshot(mode: .ocr) }
        }
        bar.onEdit = { [weak self] in
            Task { await self?.finishScrollshot(mode: .edit) }
        }
        bar.onUndo = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                let didUndo = await self.scrollshot?.undoLastSegment() ?? false
                if !didUndo {
                    NSSound.beep()
                }
            }
        }
        bar.onToggleAutoScroll = { [weak self] in
            self?.scrollshot?.toggleAutoScroll()
        }
        bar.onCycleAutoScrollSpeed = { [weak self] in
            guard let self, let controller = self.scrollshot else { return }
            let nextSpeed = controller.currentAutoScrollSpeed.next
            self.settings.setLongshotAutoScrollSpeed(nextSpeed)
            controller.setAutoScrollSpeed(nextSpeed)
        }
        bar.onRequestAccessibility = {
            // 先引导授予辅助功能权限，再打开对应设置页；仅打开设置页时用户
            // 往往不知道该勾选哪一项，授权后仍需手动回来重试。
            SystemElementDetector.requestAccessibilityPermissionAndOpenSettings()
        }
        bar.onHoverChanged = { [weak self] hovered in
            self?.scrollshot?.setControlBarHovered(hovered)
        }

        bar.updateDimensions(
            width: Int(pixelRect.size.width.rounded()),
            height: Int(pixelRect.size.height.rounded())
        )
        bar.updateUndoAvailability(false)
        bar.show(near: selectionScreenRect)
        // 选区框要的就是「覆盖层收起之后仍然看得见边界」。
        regionFrame.show(rect: selectionScreenRect, appearance: .scrollshot)

        // ScreenCaptureKit 级显式排除清单：主控制栏、预览卡与选区边框都浮在
        // 选区附近，除了各自声明 `sharingType = .none`，再让抓帧过滤器排除它们，
        // 系统忽略窗口声明时也不会把自家 UI 逐帧拼进长图。窗口 ID 只有
        // orderFront 之后才存在，所以必须在 `show(...)` 之后读取。
        var excludedWindowIDs: Set<CGWindowID> = []
        if let id = bar.windowID {
            excludedWindowIDs.insert(CGWindowID(id))
        }
        if let id = bar.previewWindowID {
            excludedWindowIDs.insert(CGWindowID(id))
        }
        if let id = regionFrame.windowID {
            excludedWindowIDs.insert(id)
        }

        let controller = ScrollshotController(
            capturer: ScrollshotFrameCapturer(capturer: capturer),
            selection: pixelRect,
            displayID: displayID,
            scaleFactor: scale,
            axis: axis,
            selectionScreenRect: selectionScreenRect,
            autoScrollEnabled: settings.longshotAutoScrollEnabled,
            autoScrollSpeed: settings.longshotAutoScrollSpeed,
            enableTransientHotKeys: !AppDelegate.isDiagnosticLaunch(),
            excludedWindowIDs: excludedWindowIDs
        )
        controller.onExternalCancel = { [weak self] in
            self?.cancelScrollshot()
        }
        controller.onReady = { [weak self] in
            guard let self else { return }
            if !self.settings.longshotAutoScrollEnabled {
                self.scrollshotBarStorage?.updateGuide(ScrollshotProgressBar.guideScrolling)
            }
        }
        controller.onAutoScrollStateChanged = { [weak self] state, speed in
            self?.scrollshotBarStorage?.updateAutoScrollState(state, speed: speed)
        }
        controller.onDimensionsChanged = { [weak self] width, height, canUndo in
            self?.scrollshotBarStorage?.updateDimensions(width: width, height: height)
            self?.scrollshotBarStorage?.updateUndoAvailability(canUndo)
        }
        // 预览：节流在控制器内，这里只负责把整幅导航图与定位框贴到浮层上。
        controller.onPreview = { [weak self] content in
            self?.scrollshotBarStorage?.updatePreview(content)
        }
        // 放大栏：浮层不持有长图，拖动定位框时按世界行区间向会话现取一段切片。
        bar.onDetailRequest = { [weak self] worldRows, targetWidth in
            self?.scrollshot?.detailImage(worldRows: worldRows, targetWidth: targetWidth)
        }
        controller.onFinish = { [weak self] outcome in
            self?.reportScrollshot(outcome)
        }
        // 跟丢时暂停收录；回到有重叠的内容后恢复，已采部分始终保留。
        controller.onStall = { [weak self] in
            self?.scrollshotBarStorage?.updateGuide(ScrollshotProgressBar.guideStalled, isWarning: true)
        }
        controller.onRecovery = { [weak self] in
            guard let self else { return }
            let state = self.scrollshot?.currentAutoScrollState ?? .idle
            let speed = self.scrollshot?.currentAutoScrollSpeed ?? self.settings.longshotAutoScrollSpeed
            if state == .idle {
                self.scrollshotBarStorage?.updateGuide(ScrollshotProgressBar.guideScrolling)
            } else {
                self.scrollshotBarStorage?.updateAutoScrollState(state, speed: speed)
            }
        }
        // 「上限」与「跟丢」必须说成不同的话：前者已经采够了（长图可用），
        // 后者暂停收录、等待回滚对齐。
        controller.onLimitReached = { [weak self] limit in
            switch limit {
            case .outputHeight:
                self?.scrollshotBarStorage?.updateGuide(ScrollshotProgressBar.guideHeightLimit, isWarning: true)
            case .frameCount:
                self?.scrollshotBarStorage?.updateGuide(ScrollshotProgressBar.guideFrameLimit, isWarning: true)
            }
        }
        controller.onNeedsAccessibilityAction = {
            SystemElementDetector.requestAccessibilityPermissionAndOpenSettings()
        }
        controller.start()
        scrollshot = controller
        logger.notice("""
            滚动截图会话开始：选区             \(Int(pixelRect.size.width), privacy: .public)x\(Int(pixelRect.size.height), privacy: .public)
            """)
    }

    // MARK: - OCR 与翻译（独立浮窗，脱离覆盖层生命周期）

    /// 独立 OCR 浮窗。**按需懒建**：从未识别过文字时不存在任何窗口；
    /// 用户关闭面板后彻底销毁，下次识别再重新创建。
    private var ocrPanelStorage: OCRResultPanel?

    /// 原位 OCR 覆盖浮窗。与卡片窗同级的懒建存储：二者同一时刻最多存在一个，
    /// 由呈现策略决定谁是本次结果的第一落点。
    private var inPlaceOCRWindowStorage: InPlaceOCROverlayWindow?

    /// 供测试与诊断读取的独立 OCR 浮窗实例。
    ///
    /// 保持非可选签名以兼容既有测试契约：面板不存在时按需创建；
    /// 「当前是否存在」用 `isOCRPanelCreatedForTesting` 判断。
    var ocrPanelForTesting: OCRResultPanel { ensureOCRPanel() }

    /// 测试/诊断用：是否已经创建过 OCR 浮窗（验证初始化期零窗口）。
    var isOCRPanelCreatedForTesting: Bool { ocrPanelStorage != nil }

    /// 测试/诊断用：当前是否持有原位覆盖浮窗。
    ///
    /// 使用可选而非「按需创建」，这样单测能区分「静默复制没有建窗」与
    /// 「窗口存在但不可见」两种状态。
    var inPlaceOCRWindowForTesting: InPlaceOCROverlayWindow? { inPlaceOCRWindowStorage }

    /// 测试/诊断用：是否已经创建过原位覆盖浮窗。
    var isInPlaceOCRWindowCreatedForTesting: Bool { inPlaceOCRWindowStorage != nil }

    /// 测试/诊断用：长截图浮层是否已经创建。
    var isScrollshotBarCreatedForTesting: Bool { scrollshotBarStorage != nil }

    /// 测试/诊断用：长截图选区框是否已经创建。
    var isScrollshotRegionFrameCreatedForTesting: Bool { scrollshotRegionFrameStorage != nil }

    /// 测试/诊断用：录制准备面板是否已经创建。
    var isSetupPanelCreatedForTesting: Bool { setupPanelStorage != nil }

    /// 测试/诊断用：录制预览框是否已经创建。
    var isSetupPreviewFrameCreatedForTesting: Bool { setupPreviewFrameStorage != nil }

    /// 创建（或复用）独立 OCR 浮窗，并在创建时绑定唯一的关闭回调。
    private func ensureOCRPanel() -> OCRResultPanel {
        if let ocrPanelStorage { return ocrPanelStorage }
        let panel = OCRResultPanel()
        // 用户主动关闭面板：取消全部文字请求，然后彻底销毁窗口。
        // 覆盖层退出**不会**走到这里——独立浮窗与覆盖层生命周期解耦。
        panel.onClose = { [weak self] in self?.handleOCRPanelClosed() }
        ocrPanelStorage = panel
        return panel
    }

    /// 用户关闭 OCR 浮窗后的收尾。
    ///
    /// 回调可能来自 `OCRResultPanel.hide()` 自身的方法栈，因此窗口销毁
    /// 延迟到当前调用栈退出之后，避免在宿主方法执行期间把它释放掉。
    private func handleOCRPanelClosed() {
        cancelTextRequests()
        guard let panel = ocrPanelStorage else { return }
        ocrPanelStorage = nil
        panel.onClose = nil
        Task { @MainActor in panel.discard() }
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 创建（或复用）原位覆盖浮窗，并在创建时绑定唯一的关闭回调。
    private func ensureInPlaceOCRWindow() -> InPlaceOCROverlayWindow {
        if let inPlaceOCRWindowStorage { return inPlaceOCRWindowStorage }
        let window = InPlaceOCROverlayWindow()
        window.onClose = { [weak self] in self?.handleInPlaceOCRWindowClosed() }
        inPlaceOCRWindowStorage = window
        bindInPlaceOCRCallbacks()
        return window
    }

    /// 用户关闭原位浮窗后的收尾：取消文字请求、销毁窗口、触发空闲回收。
    ///
    /// 与 `handleOCRPanelClosed` 同构：回调可能来自窗口自身的方法栈，
    /// 因此实际 `discard()` 延迟到当前调用栈退出之后。
    private func handleInPlaceOCRWindowClosed() {
        cancelTextRequests()
        guard let window = inPlaceOCRWindowStorage else { return }
        inPlaceOCRWindowStorage = nil
        window.onClose = nil
        Task { @MainActor in window.discard() }
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 静默销毁卡片窗，但**不**动进行中的请求与源图。
    ///
    /// 用途：本次结果确定改由原位浮窗呈现。卡片窗的 `onClose` 会取消请求
    /// 并释放源图，所以必须先摘掉回调再销毁。
    private func discardOCRResultPanelQuietly() {
        guard let panel = ocrPanelStorage else { return }
        ocrPanelStorage = nil
        panel.onClose = nil
        Task { @MainActor in panel.discard() }
    }

    /// 静默销毁原位浮窗，但保留源图与结果（用于切回文本卡片）。
    private func discardInPlaceOCRWindowQuietly() {
        guard let window = inPlaceOCRWindowStorage else { return }
        inPlaceOCRWindowStorage = nil
        window.onClose = nil
        Task { @MainActor in window.discard() }
    }

    /// 识别入口。它只负责选中 provider 并把活交出去（没有回退，理由见 `OCRService`）。
    private let ocrService = OCRService()

    /// 翻译入口。与 `ocrService` 一样只持有配置读取器，可安全地在任务里使用。
    private let translationService = TranslationService()

    /// 最近一次 OCR 结果：保留行结构与识别元数据。
    private var lastOCRResult: OCRResult?

    /// 当前 OCR 浮窗绑定的源图与定位矩形（供浮窗内切换 OCR 语言即时重识别；面板关闭时立刻置空释放）。
    private var lastOCRSourceImage: CGImage?
    private var lastOCRAnchorRect: CGRect = CGRect(x: 200, y: 200, width: 320, height: 180)

    /// 正在进行的 OCR / 翻译请求。
    private var ocrTask: Task<Void, Never>?
    private var ocrRequestID: UUID?
    private var translationTask: Task<Void, Never>?
    private var translationRequestID: UUID?

    /// 正在进行的翻译可用性查询。
    private var translationAvailabilityTask: Task<Void, Never>?

    /// 面板关闭或发起新识别时，使未完成的文字请求失效并释放源图引用。
    private func cancelTextRequests(releaseSourceImage: Bool = true) {
        ocrRequestID = nil
        translationRequestID = nil
        ocrTask?.cancel()
        ocrTask = nil
        translationTask?.cancel()
        translationTask = nil
        translationAvailabilityTask?.cancel()
        translationAvailabilityTask = nil
        lastOCRResult = nil
        if releaseSourceImage {
            lastOCRSourceImage = nil
        }
        // 用 storage 可选链：面板可能已被用户关闭并销毁，
        // 这里绝不能通过访问器把窗口重新建出来。
        ocrPanelStorage?.onCopyAll = nil
        ocrPanelStorage?.onTranslate = nil
        ocrPanelStorage?.onTargetLanguageChanged = nil
        ocrPanelStorage?.onOCRLanguageChanged = nil
        ocrPanelStorage?.onMergeLineBreaksChanged = nil
        ocrPanelStorage?.onRetryOCR = nil
        ocrPanelStorage?.onFallbackToSystemOCR = nil
        ocrPanelStorage?.onOpenOCRSettings = nil
        ocrPanelStorage?.onCancelOCR = nil
        ocrPanelStorage?.onShowInPlaceOverlay = nil
        // 原位浮窗的回调不在这里解绑：它的生命周期由自身的 close/discard
        // 路径管理（闭包全是 weak self，不会形成持有环）。
        inPlaceOCRWindowStorage?.setTranslating(false)
    }

    /// 固定截图（Pin）：它是全尺寸位图的唯一合法长驻点，因此由控制器统一持有，
    /// 数量上限与释放路径都在 `PinManager` 里。
    ///
    /// 不是 private：菜单栏（`AppDelegate`）要从这里取列表来建子菜单。
    let pinManager: PinManager

    /// 固定截图达到上限、无法再钉时的回调。
    ///
    /// 由 `AppDelegate` 接上非模态提示（本层不做任何界面）。
    var onPinLimitReached: ((Int) -> Void)?

    /// 所有显示器的底图都获取失败、会话已放弃时的回调。
    ///
    /// 本层不判断原因、也不做界面：权限状态与引导入口都在 `AppDelegate`。
    var onBackdropUnavailable: (() -> Void)?

    /// 一次交付产生的产物。
    ///
    /// 复制 / 保存 / 钉住 / 长截图都走这里，而不是只广播「保存成功」：
    /// 历史账本需要覆盖所有交付方式，否则用户复制过的图在历史里不存在，
    /// 剪贴板一被覆盖就永久丢失。本层只负责描述产物，不决定怎么记账或提示。
    var onArtifact: ((CaptureArtifact) -> Void)?

    /// 长截图结果窗口另存为文件后，将此前已写入历史缓存的条目原地升级为永久文件路径。
    var onPromoteLongScreenshotHistory: ((URL) -> Void)?

    /// 从长截图结果窗口告警卡一键打开长截图诊断日志窗口。
    var onOpenScrollshotLog: (() -> Void)?

    /// 从 OCR 结果面板一键跳转偏好设置的「文字识别」分页。
    var onOpenOCRSettings: (() -> Void)?

    /// 覆盖层/图片编辑器内触发 OCR：先同步取出目标位图，若来自全屏覆盖层则立即 `dismiss()`
    /// 收起全屏暗罩并释放所有显示器底图，随后在独立悬浮 `OCRResultPanel` 中展示与交互。
    private func handleRecognizeTextRequest(
        _ rect: CGRect?,
        displayID: CGDirectDisplayID,
        overlayWindow: OverlayWindow,
        autoTranslate: Bool
    ) {
        guard let rect, rect.width >= 8, rect.height >= 8 else {
            NSSound.beep()
            return
        }

        // 选区在屏幕上的位置（AppKit 坐标）——独立浮窗据此避让选区。
        let windowFrame = overlayWindow.frame
        let selectionScreenRect = CGRect(
            x: windowFrame.minX + rect.minX,
            y: windowFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )

        // 必须在收起全屏覆盖层前同步裁出目标位图。
        guard let image = overlayWindow.overlayView.recognitionImage(for: rect) else {
            NSSound.beep()
            return
        }

        // 全屏覆盖层点击 OCR 后立即收起暗罩释放内存，不锁死整个桌面；
        // 独立图片编辑窗口保留开启以便用户继续对照标注。
        if !overlayWindow.styleMask.contains(.titled) {
            dismiss()
        }

        presentOCR(for: image, near: selectionScreenRect, autoTranslate: autoTranslate)
    }

    /// 全场景统一的独立 OCR 入口（覆盖层、图片编辑、贴图、长截图结果、剪贴板/图片文件共用）。
    public func presentOCR(
        for image: CGImage,
        near anchorScreenRect: CGRect? = nil,
        autoTranslate: Bool = false
    ) {
        presentOCR(
            for: image,
            near: anchorScreenRect,
            autoTranslate: autoTranslate,
            forceSystemOCR: false
        )
    }

    /// 实际的 OCR 执行入口。
    ///
    /// - Parameter forceSystemOCR: 失败卡「改用本机识别」的单次兜底。只在本次调用内
    ///   直接走 Apple Vision，**不修改**用户持久化的 provider 偏好。
    private func presentOCR(
        for image: CGImage,
        near anchorScreenRect: CGRect?,
        autoTranslate: Bool,
        forceSystemOCR: Bool
    ) {
        let anchor = anchorScreenRect ?? Self.defaultOCRAnchorRect()
        cancelTextRequests(releaseSourceImage: true)
        lastOCRSourceImage = image
        lastOCRAnchorRect = anchor

        let requestID = UUID()
        ocrRequestID = requestID

        let loadingMessage: String
        if forceSystemOCR {
            loadingMessage = "正在用本机识别文字…"
        } else {
            loadingMessage = autoTranslate ? "正在识别文字并准备翻译…" : "正在识别文字…"
        }

        // 静默复制开启且非自动翻译时，识别期间不创建任何窗口：
        // 纯文本结果会在完成时直接进剪贴板；若结果含二维码或识别为空，
        // 再按 `InPlaceOCRSurfacePolicy` 回落到可见窗口。
        // 若当前云端引擎不产出精确坐标（OpenAI / Claude），识别期直接用文本卡片加载，
        // 避免先弹原位浮窗再闪切到文本卡片。
        let silentCandidate = inPlaceOCRPreferences.silentCopyEnabled && !autoTranslate
        let engineSupportsInPlace = forceSystemOCR || ocrService.selectedKind.coordinateCapability != .unavailable
        if silentCandidate {
            discardOCRResultPanelQuietly()
            discardInPlaceOCRWindowQuietly()
            ToastPresenter.show(loadingMessage, tone: .info)
        } else if inPlaceOCRPreferences.preferInPlaceOverlay && engineSupportsInPlace {
            // 带源图优先原位浮窗：识别中先让用户看清截了什么。
            discardOCRResultPanelQuietly()
            let window = ensureInPlaceOCRWindow()
            window.applyTargetLanguage(settings.translationTargetLanguage)
            window.showLoading(sourceImage: image, near: anchor, message: loadingMessage)
        } else {
            discardInPlaceOCRWindowQuietly()
            let panel = ensureOCRPanel()
            bindOCRPanelCallbacks()
            panel.applyPreferences(
                ocrLanguage: settings.ocrLanguage,
                mergeLineBreaks: settings.ocrMergeLineBreaks,
                targetLanguage: settings.translationTargetLanguage
            )
            // 识别还没有结果：此时切到原位浮窗只能看到空白画布。
            panel.setInPlaceOverlayAvailable(false)
            panel.showLoading(near: anchor, message: loadingMessage)
        }

        logger.notice("""
            OCR 开始：\(image.width, privacy: .public)x\(image.height, privacy: .public) \
            lang=\(self.settings.ocrLanguage.rawValue, privacy: .public) \
            autoTranslate=\(autoTranslate, privacy: .public) \
            forceSystem=\(forceSystemOCR, privacy: .public) \
            silentCandidate=\(silentCandidate, privacy: .public)
            """)

        let languagePref = settings.ocrLanguage
        let detectBarcodes = settings.ocrDetectBarcodes
        let service = ocrService

        ocrTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.ocrRequestID == requestID { self.ocrTask = nil }
            }

            let startedAt = Date()
            do {
                let result: OCRResult
                if forceSystemOCR {
                    // 单次强制本机：与用户长期偏好解耦，失败卡点一次只影响这一次。
                    result = try await AppleVisionOCRProvider().recognize(
                        in: image,
                        languagePreference: languagePref,
                        detectBarcodes: detectBarcodes
                    )
                } else {
                    result = try await service.recognize(
                        in: image,
                        languagePreference: languagePref,
                        detectBarcodes: detectBarcodes
                    )
                }
                guard !Task.isCancelled, self.ocrRequestID == requestID else { return }
                // 用户可能已关闭浮窗（请求随之取消），此时不得再通过访问器
                // 把窗口重新建出来。
                guard self.ocrPanelStorage != nil || self.inPlaceOCRWindowStorage != nil
                    || silentCandidate else { return }

                let recognizedAt = Date()
                self.lastOCRResult = result
                self.finishOCRSuccess(
                    result,
                    autoTranslate: autoTranslate,
                    anchor: anchor,
                    forceSystemOCR: forceSystemOCR
                )

                logger.notice("""
                    OCR 完成：\(result.lines.count, privacy: .public) 行 \
                    barcodes=\(result.barcodes.count, privacy: .public) \
                    \(Int(result.imagePixelSize.width), privacy: .public)x\(Int(result.imagePixelSize.height), privacy: .public) \
                    provider=\(forceSystemOCR ? OCRProviderKind.appleVision.rawValue : self.ocrService.selectedKind.rawValue, privacy: .public) \
                    识别=\(Int(recognizedAt.timeIntervalSince(startedAt) * 1000), privacy: .public)ms
                    """)
            } catch {
                guard !Task.isCancelled, self.ocrRequestID == requestID else { return }
                logger.error("OCR 失败：\(String(describing: error), privacy: .public)")
                self.finishOCRFailure(
                    error,
                    forceSystemOCR: forceSystemOCR,
                    anchor: anchor
                )
            }
        }
    }

    // MARK: - 识别收尾（呈现策略）

    /// 识别成功后的统一收尾：静默复制 / 原位浮窗 / 经典卡片。
    ///
    /// 三条路径的判定集中在 `InPlaceOCRSurfacePolicy`，此处只负责执行。
    private func finishOCRSuccess(
        _ result: OCRResult,
        autoTranslate: Bool,
        anchor: CGRect,
        forceSystemOCR: Bool
    ) {
        let surface = InPlaceOCRSurfacePolicy.surface(
            result: result,
            silentCopyEnabled: inPlaceOCRPreferences.silentCopyEnabled,
            preferInPlaceOverlay: inPlaceOCRPreferences.preferInPlaceOverlay,
            autoTranslate: autoTranslate,
            hasSourceImage: lastOCRSourceImage != nil
        )

        switch surface {
        case .silentCopy:
            // 直击「识别完还得关一个窗口」的高频抱怨：纯文本直接进剪贴板。
            let text = result.plainText
            lastOCRResult = nil
            cancelTextRequests(releaseSourceImage: true)
            copyRecognizedText(text)
            IdleMemoryReclaimer.shared.schedule()

        case .inPlaceOverlay:
            discardOCRResultPanelQuietly()
            let window = ensureInPlaceOCRWindow()
            window.applyTargetLanguage(settings.translationTargetLanguage)
            window.show(result: result, sourceImage: lastOCRSourceImage, near: anchor)
            if autoTranslate, !result.lines.isEmpty {
                translateInPlaceOCR(sourceOverride: nil, to: window.selectedTargetLanguage)
            }

        case .resultCard:
            discardInPlaceOCRWindowQuietly()
            let panel = ensureOCRPanel()
            bindOCRPanelCallbacks()
            panel.applyPreferences(
                ocrLanguage: settings.ocrLanguage,
                mergeLineBreaks: settings.ocrMergeLineBreaks,
                targetLanguage: settings.translationTargetLanguage
            )
            panel.applyTranslationAvailability(
                TranslationSupport.availability(
                    for: translationService.selectedStrategy,
                    isCloudConfigured: translationService.isCloudConfigured
                )
            )
            // 原位画布不承载二维码卡片，且需要精确文本框坐标：
            // 仅持有源图、无二维码且结果具备可定位坐标时提供「原位查看」。
            panel.setInPlaceOverlayAvailable(
                lastOCRSourceImage != nil
                    && result.barcodes.isEmpty
                    && InPlaceOCRSurfacePolicy.supportsInPlaceOverlay(for: result)
            )
            panel.show(result: result, near: anchor)
            if autoTranslate, !result.lines.isEmpty {
                translateRecognizedText(
                    sourceOverride: panel.selectedSourceLanguage,
                    to: panel.selectedTargetLanguage
                )
            }
        }
    }

    /// 识别失败的统一收尾。
    ///
    /// 失败必须可见且可恢复：原位浮窗在识别阶段被销毁，统一回落到
    /// 带「重试 / 改用本机识别 / 打开设置」的经典失败卡。
    private func finishOCRFailure(
        _ error: Error,
        forceSystemOCR: Bool,
        anchor: CGRect
    ) {
        lastOCRResult = nil
        discardInPlaceOCRWindowQuietly()
        let panel = ensureOCRPanel()
        bindOCRPanelCallbacks()
        panel.applyPreferences(
            ocrLanguage: settings.ocrLanguage,
            mergeLineBreaks: settings.ocrMergeLineBreaks,
            targetLanguage: settings.translationTargetLanguage
        )
        panel.setInPlaceOverlayAvailable(false)
        panel.showFailure(
            title: Self.ocrFailureTitle(for: error),
            detail: error.localizedDescription,
            // 已在本机识别、或原图已释放时，本机兜底没有意义。
            allowsSystemFallback: !forceSystemOCR
                && ocrService.selectedKind != .appleVision
                && lastOCRSourceImage != nil,
            near: anchor
        )
        NSSound.beep()
    }

    // MARK: - 测试接缝

    /// 测试入口：跳过真实识别，把一份结果交给与生产完全相同的收尾策略。
    ///
    /// 生产的识别任务成功分支同样调用 `finishOCRSuccess`，因此这里覆盖到的
    /// 就是静默复制 / 原位浮窗 / 经典卡片三条真实路径。
    func handleOCRResultForTesting(
        _ result: OCRResult,
        for image: CGImage,
        autoTranslate: Bool = false,
        near anchorScreenRect: CGRect? = nil
    ) {
        let anchor = anchorScreenRect ?? Self.defaultOCRAnchorRect()
        cancelTextRequests(releaseSourceImage: true)
        lastOCRResult = result
        lastOCRSourceImage = image
        lastOCRAnchorRect = anchor
        finishOCRSuccess(
            result,
            autoTranslate: autoTranslate,
            anchor: anchor,
            forceSystemOCR: false
        )
    }

    /// 失败卡的标题：按失败类型给出比「识别失败」更具体的一句话。
    private static func ocrFailureTitle(for error: Error) -> String {
        guard let failure = error as? OCRProviderFailure else {
            return "文字识别失败"
        }
        switch failure {
        case .missingAPIKey:
            return "云端识别尚未配置"
        case .keychain:
            return "云端识别不可用"
        case .http, .serviceError:
            return "云端识别失败"
        case .degenerateOutput, .truncatedResponse:
            return "云端识别结果异常"
        case .badResponse, .badEndpoint, .unsupportedImage:
            return "文字识别失败"
        }
    }

    /// 划词翻译入口（`⌥D` 或悬浮「译」按钮）：直接打开独立浮窗预填文本并自动翻译。
    public func presentTextTranslation(
        _ text: String,
        near anchorScreenRect: CGRect? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            NSSound.beep()
            return
        }
        let anchor = anchorScreenRect ?? Self.defaultOCRAnchorRect()
        cancelTextRequests(releaseSourceImage: true)
        // 划词翻译没有源图：原位画布无处可画，统一收进经典卡片。
        discardInPlaceOCRWindowQuietly()
        let panel = ensureOCRPanel()
        bindOCRPanelCallbacks()
        panel.applyPreferences(
            ocrLanguage: settings.ocrLanguage,
            mergeLineBreaks: settings.ocrMergeLineBreaks,
            targetLanguage: settings.translationTargetLanguage
        )
        panel.setInPlaceOverlayAvailable(false)
        panel.applyTranslationAvailability(
            TranslationSupport.availability(
                for: translationService.selectedStrategy,
                isCloudConfigured: translationService.isCloudConfigured
            )
        )
        panel.showSourceText(trimmed, near: anchor)
        translateRecognizedText(
            sourceOverride: panel.selectedSourceLanguage,
            to: panel.selectedTargetLanguage
        )
    }

    private func bindOCRPanelCallbacks() {
        guard let panel = ocrPanelStorage else { return }
        panel.onCopyAll = { [weak self] text in
            self?.copyRecognizedText(text)
        }
        panel.onTranslate = { [weak self] sourceOverride, target in
            self?.settings.setTranslationTargetLanguage(target)
            self?.translateRecognizedText(sourceOverride: sourceOverride, to: target)
        }
        panel.onTargetLanguageChanged = { [weak self] sourceOverride, target in
            self?.settings.setTranslationTargetLanguage(target)
            self?.refreshTranslationAvailability(sourceOverride: sourceOverride, target: target)
        }
        panel.onOCRLanguageChanged = { [weak self] language in
            guard let self else { return }
            self.settings.setOCRLanguage(language)
            if let sourceImage = self.lastOCRSourceImage {
                self.presentOCR(for: sourceImage, near: self.lastOCRAnchorRect, autoTranslate: false)
            }
        }
        panel.onMergeLineBreaksChanged = { [weak self] enabled in
            self?.settings.setOCRMergeLineBreaks(enabled)
        }
        panel.onRetryOCR = { [weak self] in
            guard let self else { return }
            guard let image = self.lastOCRSourceImage else {
                ToastPresenter.show("无法重试：原图已释放，请重新截图识别", tone: .warning)
                return
            }
            self.presentOCR(for: image, near: self.lastOCRAnchorRect, autoTranslate: false)
        }
        panel.onFallbackToSystemOCR = { [weak self] in
            guard let self else { return }
            guard let image = self.lastOCRSourceImage else {
                ToastPresenter.show("无法改用本机识别：原图已释放，请重新截图识别", tone: .warning)
                return
            }
            self.presentOCR(
                for: image,
                near: self.lastOCRAnchorRect,
                autoTranslate: false,
                forceSystemOCR: true
            )
        }
        panel.onOpenOCRSettings = { [weak self] in
            guard let self else { return }
            // 设置窗口是普通层级，常驻置顶的 OCR 面板会遮住内容：跳转前先收起。
            // 收起会触发 onClose，面板随之销毁；这里用 storage 避免多建一个。
            self.ocrPanelStorage?.hide()
            self.onOpenOCRSettings?()
        }
        panel.onCancelOCR = { [weak self] in
            guard let self else { return }
            self.cancelTextRequests()
            self.ocrPanelStorage?.hide()
        }
        panel.onShowInPlaceOverlay = { [weak self] in
            self?.switchOCRResultPanelToInPlaceOverlay()
        }
    }

    /// 绑定原位浮窗的全部回调。重复调用安全（每次覆盖同一组闭包）。
    private func bindInPlaceOCRCallbacks() {
        guard let window = inPlaceOCRWindowStorage else { return }
        window.onClose = { [weak self] in self?.handleInPlaceOCRWindowClosed() }
        window.onCopyText = { [weak self] text in
            self?.copyRecognizedText(text)
        }
        window.onRequestTranslation = { [weak self] sourceOverride, target in
            guard let self else { return }
            self.settings.setTranslationTargetLanguage(target)
            self.translateInPlaceOCR(sourceOverride: sourceOverride, to: target)
        }
        window.onTargetLanguageChanged = { [weak self, weak window] target in
            guard let self else { return }
            self.settings.setTranslationTargetLanguage(target)
            self.translateInPlaceOCR(sourceOverride: window?.selectedSourceLanguageOverride, to: target)
        }
        window.onTargetLanguagePreferenceChanged = { [weak self] target in
            self?.settings.setTranslationTargetLanguage(target)
        }
        window.onSwitchToTextCard = { [weak self] in
            self?.switchInPlaceOCRToTextCard()
        }
        window.onCancelRequest = { [weak self] isTranslating in
            guard let self else { return }
            if isTranslating {
                self.translationRequestID = nil
                self.translationTask?.cancel()
                self.translationTask = nil
                self.inPlaceOCRWindowStorage?.setTranslating(false)
            } else {
                self.cancelTextRequests()
                self.inPlaceOCRWindowStorage?.hide()
            }
        }
        window.onOpenOCRSettings = { [weak self] in
            guard let self else { return }
            self.inPlaceOCRWindowStorage?.hide()
            self.onOpenOCRSettings?()
        }
    }

    private static func defaultOCRAnchorRect() -> CGRect {
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x - 16, y: mouse.y - 16, width: 32, height: 32)
    }

    /// 解析自动检测源语言与可用性（带拉丁文本回落英语与系统自动检测兜底）。
    ///
    /// 规则：
    /// - 用户显式指定 `sourceOverride` 时严格尊重，不静默替换；
    /// - 自动检测给出不受支持的语言对时，先对拉丁字母为主的文本尝试回退英语 `en`，
    ///   若仍不可用且存在本机系统翻译桥接（支持 `source == nil` 由系统自检），则放行交由系统自检。
    private func resolveTranslationPlan(
        lines: [OCRTextLine],
        sourceOverride: String?,
        target: String
    ) async -> (source: String?, availability: TranslationAvailability) {
        let detected = sourceOverride ?? SourceLanguageDetector.detect(in: lines)
        let primaryAvailability = await translationService.availability(
            source: detected,
            target: target
        )
        guard sourceOverride == nil else {
            return (detected, primaryAvailability)
        }
        guard case .unsupportedLanguagePair = primaryAvailability else {
            return (detected, primaryAvailability)
        }

        // 兜底 1：拉丁文本自动检测误触小语种时，优先回退到英语（避免目标语言已是英语时循环）。
        if SourceLanguageDetector.isPredominantlyLatin(lines),
           !TranslationLanguage.isSameLanguage("en", target),
           !TranslationLanguage.isSameLanguage(detected, "en") {
            let englishAvailability = await translationService.availability(source: "en", target: target)
            if englishAvailability.isAvailable {
                logger.notice("translation: 自动检测源语言 \(detected ?? "nil", privacy: .public) 不受支持，拉丁文本回落为 en")
                return ("en", englishAvailability)
            }
        }

        // 兜底 2：若已注册系统翻译桥接（支持 `source == nil` 由系统自动识别），
        // 放行一次交由系统翻译框架自行判定，避免被前置检测误杀。
        if AppleTranslationBridgeRegistry.executor != nil {
            logger.notice("translation: 自动检测源语言 \(detected ?? "nil", privacy: .public) 不受支持，交由系统翻译自动检测兜底")
            return (nil, .available)
        }

        return (detected, primaryAvailability)
    }

    /// 翻译当前浮窗中的文字（支持编辑后重译与手动指定源语言）。
    private func translateRecognizedText(sourceOverride: String?, to target: String) {
        guard let panel = ocrPanelStorage else { return }
        let lines = panel.linesForTranslation()
        guard !lines.isEmpty else {
            NSSound.beep()
            return
        }

        translationAvailabilityTask?.cancel()
        translationTask?.cancel()
        let requestID = UUID()
        translationRequestID = requestID
        panel.setTranslating(true)

        translationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.translationRequestID == requestID {
                    self.translationTask = nil
                    self.ocrPanelStorage?.setTranslating(false)
                }
            }
            let plan = await self.resolveTranslationPlan(
                lines: lines,
                sourceOverride: sourceOverride,
                target: target
            )
            guard !Task.isCancelled, self.translationRequestID == requestID else { return }
            guard plan.availability.isAvailable else {
                logger.notice("translation: 不可用 → \(plan.availability.explanation, privacy: .public)")
                self.ocrPanelStorage?.showTranslationUnavailable(plan.availability)
                NSSound.beep()
                return
            }
            let execution = await self.translationService.translateWithDiagnostics(
                lines: lines,
                source: plan.source,
                target: target
            )
            guard !Task.isCancelled, self.translationRequestID == requestID else { return }
            self.ocrPanelStorage?.showTranslation(
                execution.result,
                diagnosticMessage: execution.errorMessage
            )
        }
    }

    /// 原位浮窗的翻译入口：结果只在浮窗内刷新，不切走界面。
    private func translateInPlaceOCR(sourceOverride: String?, to target: String) {
        guard let window = inPlaceOCRWindowStorage else { return }
        let lines = window.linesForTranslation()
        guard !lines.isEmpty else {
            NSSound.beep()
            return
        }

        translationAvailabilityTask?.cancel()
        translationTask?.cancel()
        let requestID = UUID()
        translationRequestID = requestID
        window.setTranslating(true)

        translationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.translationRequestID == requestID {
                    self.translationTask = nil
                    self.inPlaceOCRWindowStorage?.setTranslating(false)
                }
            }
            let plan = await self.resolveTranslationPlan(
                lines: lines,
                sourceOverride: sourceOverride,
                target: target
            )
            guard !Task.isCancelled, self.translationRequestID == requestID else { return }
            guard plan.availability.isAvailable else {
                logger.notice("in-place translation: 不可用 → \(plan.availability.explanation, privacy: .public)")
                self.inPlaceOCRWindowStorage?.showTranslationUnavailable(plan.availability)
                NSSound.beep()
                return
            }
            let execution = await self.translationService.translateWithDiagnostics(
                lines: lines,
                source: plan.source,
                target: target
            )
            guard !Task.isCancelled, self.translationRequestID == requestID else { return }
            self.inPlaceOCRWindowStorage?.showTranslation(
                execution.result,
                diagnosticMessage: execution.errorMessage
            )
        }
    }

    /// 原位浮窗 → 经典文本卡片：结果、译文、置顶状态与在途翻译一并无缝衔接，并尽量原地打开。
    private func switchInPlaceOCRToTextCard() {
        guard let window = inPlaceOCRWindowStorage,
              let result = window.currentOCRResultForTransfer else {
            return
        }
        let translation = window.currentTranslationResultForTransfer
        let previousFrame = window.currentFrameForTransfer
        let wasAlwaysOnTop = window.isAlwaysOnTop
        let targetLanguage = window.selectedTargetLanguage
        let wasTranslating = (translationTask != nil)
        let anchor = lastOCRAnchorRect

        // 若旧窗口有在途翻译，先取消再由新窗口接管，避免结果写向已销毁对象。
        if wasTranslating {
            translationRequestID = nil
            translationTask?.cancel()
            translationTask = nil
        }

        // 先摘回调再销毁：卡片窗的验收不能让源图/结果被窗口的 onClose 释放。
        inPlaceOCRWindowStorage = nil
        window.onClose = nil
        Task { @MainActor in window.discard() }

        let panel = ensureOCRPanel()
        bindOCRPanelCallbacks()
        panel.applyPreferences(
            ocrLanguage: settings.ocrLanguage,
            mergeLineBreaks: settings.ocrMergeLineBreaks,
            targetLanguage: targetLanguage
        )
        panel.setAlwaysOnTop(wasAlwaysOnTop)
        panel.applyTranslationAvailability(
            TranslationSupport.availability(
                for: translationService.selectedStrategy,
                isCloudConfigured: translationService.isCloudConfigured
            )
        )
        panel.setInPlaceOverlayAvailable(
            lastOCRSourceImage != nil
                && result.barcodes.isEmpty
                && InPlaceOCRSurfacePolicy.supportsInPlaceOverlay(for: result)
        )
        panel.show(result: result, near: anchor)
        if let previousFrame {
            panel.presentCentered(on: previousFrame)
        }
        if let translation {
            panel.showTranslation(translation)
        } else if wasTranslating {
            translateRecognizedText(sourceOverride: panel.selectedSourceLanguage, to: targetLanguage)
        }
    }

    /// 经典文本卡片 → 原位浮窗：结果、译文、置顶状态与在途翻译直接无缝渲染回截图。
    private func switchOCRResultPanelToInPlaceOverlay() {
        guard let panel = ocrPanelStorage,
              let result = panel.currentOCRResultForTransfer,
              result.barcodes.isEmpty,
              InPlaceOCRSurfacePolicy.supportsInPlaceOverlay(for: result),
              let image = lastOCRSourceImage else {
            return
        }
        let translation = panel.currentTranslationResultForTransfer
        let previousFrame = panel.currentFrameForTransfer
        let wasAlwaysOnTop = panel.isAlwaysOnTop
        let targetLanguage = panel.selectedTargetLanguage
        let wasTranslating = (translationTask != nil)
        let anchor = lastOCRAnchorRect

        if wasTranslating {
            translationRequestID = nil
            translationTask?.cancel()
            translationTask = nil
        }

        ocrPanelStorage = nil
        panel.onClose = nil
        Task { @MainActor in panel.discard() }

        let window = ensureInPlaceOCRWindow()
        window.applyTargetLanguage(targetLanguage)
        window.setAlwaysOnTop(wasAlwaysOnTop)
        window.show(result: result, sourceImage: image, near: anchor)
        if let previousFrame {
            window.presentCentered(on: previousFrame)
        }
        if let translation {
            window.showTranslation(translation)
        } else if wasTranslating {
            translateInPlaceOCR(sourceOverride: nil, to: targetLanguage)
        }
    }

    /// 源语言或目标语言改变后重新判定翻译入口可用性。
    private func refreshTranslationAvailability(sourceOverride: String?, target: String) {
        guard let panel = ocrPanelStorage else { return }
        let lines = panel.linesForTranslation()
        guard !lines.isEmpty else { return }

        translationRequestID = nil
        translationTask?.cancel()
        translationTask = nil
        panel.setTranslating(false)
        translationAvailabilityTask?.cancel()
        translationAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            let plan = await self.resolveTranslationPlan(
                lines: lines,
                sourceOverride: sourceOverride,
                target: target
            )
            guard !Task.isCancelled else { return }
            self.ocrPanelStorage?.applyTranslationAvailability(plan.availability)
        }
    }

    private func copyRecognizedText(_ text: String) {
        guard !text.isEmpty else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.setString(text, forType: .string)
        logger.notice("OCR 复制：\(text.count, privacy: .public) 字符 成功=\(ok, privacy: .public)")
        if ok {
            ToastPresenter.show("已复制到剪贴板")
        } else {
            NSSound.beep()
            ToastPresenter.show("复制失败")
        }
    }

    /// 用户点「完成」或触发快捷交付出口：拼接并交付。
    private func finishScrollshot(mode: ScrollshotController.FinishMode = .defaultResult) async {
        await scrollshot?.finish(mode: mode)
    }

    /// 用户点「取消」。
    /// 不是 private：诊断扩展在另一文件读取/驱动（滚动截图入口验证）。
    func cancelScrollshot() {
        scrollshot?.cancel()
        scrollshot = nil
        discardScrollshotOverlays()
        logger.notice("滚动截图已取消")
        dismiss()
    }

    /// 会话收尾：把长图交到剪贴板，然后结束截图会话。
    private func reportScrollshot(_ outcome: ScrollshotController.Outcome) {
        scrollshot = nil
        discardScrollshotOverlays()

        guard let image = outcome.image else {
            logger.error("滚动截图失败：\(outcome.failure ?? "未知", privacy: .public)")
            NSSound.beep()
            // 失败原因只写日志等于用户什么都没看到：覆盖层一消失，
            // 用户只知道「响了一声」。必须把可读原因摆到屏幕上，并完整收尾结束会话。
            presentScrollshotFailure(outcome.failure)
            dismiss()
            return
        }

        // PNG 只编码一次：这份数据既进剪贴板，也随产物交给历史缓存。
        let scrollBackingScale = selectionDisplayID.map { DisplayGeometry.scaleFactor(for: $0) }
            ?? NSScreen.main?.backingScaleFactor
            ?? 1.0
        let copyResult = SessionExporter.copyToPasteboardWithPNG(
            image,
            backingScale: scrollBackingScale,
            includeLazyTIFF: settings.pasteboardLazyTIFF,
            enableLosslessOptimization: settings.pngLosslessOptimize
        )
        let copied = copyResult?.didCopy ?? false

        // 先登记产物：复制失败时结果仍在结果窗口里，
        // 不会出现「会话关了、剪贴板里没有、历史里也没有」的三重丢失。
        // 即便写剪贴板失败，已编码的 PNG 仍然可用，历史缓存照样成立。
        onArtifact?(CaptureArtifact(
            kind: .longScreenshot,
            source: CurrentSource.longScreenshot,
            image: image,
            fileURL: nil,
            delivery: .longShot,
            pngData: copyResult?.pngData
        ))

        logger.notice("""
            滚动截图完成：\(image.width, privacy: .public)x\(image.height, privacy: .public) \
            采纳帧=\(outcome.capturedFrames, privacy: .public) \
            观测帧=\(outcome.observedFrames, privacy: .public) 复制=\(copied, privacy: .public) \
            mode=\(String(describing: outcome.finishMode), privacy: .public) \
            告警=\(outcome.plan?.warnings.joined(separator: " | ") ?? "-", privacy: .public)
            """)

        let finishMode = outcome.finishMode
        // 结果窗必须能回答「为什么到此为止」：跟丢收尾时补一条已自动结束的说明。
        // 归一化幂等——会话层通常已经产出未对齐提醒，这里只负责兜底、不重复。
        let warnings = ScrollshotController.warningsIncludingStallNotice(
            outcome.plan?.warnings ?? [],
            stalled: outcome.stalled
        )

        // 覆盖层在长截图开始时就已收起；先按出口分流并结束覆盖层会话。
        switch finishMode {
        case .defaultResult:
            presentScrollshotResult(image, warnings: warnings, copied: copied)
            dismiss()
        case .copy:
            ToastPresenter.show(copied ? "长截图已复制到剪贴板" : "复制失败")
            dismiss()
        case .save(let forceAsk):
            dismiss()
            if forceAsk {
                let outcome = SessionExporter.saveWithPanel(
                    image,
                    suggestedName: Exporter.defaultFileName(),
                    backingScale: scrollBackingScale,
                    initialFormat: settings.exportFormat,
                    initialQuality: settings.exportQuality,
                    enablePNGOptimization: settings.pngLosslessOptimize
                )
                if case .saved(let url) = outcome {
                    onPromoteLongScreenshotHistory?(url)
                    ToastPresenter.show("长截图已保存：\(url.lastPathComponent)", actionTitle: "在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } else if case .failed(let reason) = outcome {
                    ToastPresenter.show("保存失败：\(reason)")
                }
            } else {
                saveScrollshotResult(image, backingScale: scrollBackingScale)
            }
        case .edit:
            dismiss()
            present(image: image, scaleFactor: scrollBackingScale)
        case .ocr:
            dismiss()
            presentOCR(for: image, autoTranslate: false)
        }
    }

    /// 当前长截图的来源描述。当前实现只记录「长截图」这一层，
    /// 窗口/应用信息在会话收尾时已随覆盖层释放，不再猜。
    private enum CurrentSource {
        static let longScreenshot = HistorySource(mode: "longScreenshot")
    }

    /// 展示长截图结果，并把后续交付接到同一套导出/钉住路径上。
    private func presentScrollshotResult(
        _ image: CGImage,
        warnings: [String],
        copied: Bool
    ) {
        let screen = selectionDisplayID
            .flatMap { id in NSScreen.screens.first(where: { $0.displayID == id }) }
            ?? NSScreen.main
        let scale = selectionDisplayID.map { DisplayGeometry.scaleFactor(for: $0) } ?? 1

        let controller = ScrollshotResultController(
            image: image,
            warnings: warnings,
            copiedToPasteboard: copied,
            actions: .init(
                onSave: { [weak self] image in
                    self?.saveScrollshotResult(image, backingScale: scale)
                },
                onCopy: { [weak self] image in
                    let ok = SessionExporter.copyToPasteboard(
                        image,
                        backingScale: scale,
                        includeLazyTIFF: self?.settings.pasteboardLazyTIFF ?? true,
                        enableLosslessOptimization: self?.settings.pngLosslessOptimize ?? false
                    )
                    ToastPresenter.show(ok ? "长截图已复制到剪贴板" : "复制失败，图片仍在结果窗口里")
                },
                onPin: { [weak self] image in
                    guard let self else { return }
                    let result = self.pinManager.pin(
                        image: image,
                        screenScale: scale,
                        topLeft: nil
                    )
                    switch result {
                    case .created:
                        self.scrollshotResult?.close()
                    case .limitReached(let limit):
                        ToastPresenter.show("固定截图已达上限（\(limit) 张）")
                    }
                },
                onEdit: { [weak self] image in
                    // 继续编辑：把长图交给图片编辑会话（同一套标注/导出），透传真实缩放比。
                    // 先关结果窗口，避免两个窗口同时占着同一张位图。
                    self?.scrollshotResult?.close()
                    self?.present(image: image, scaleFactor: scale)
                },
                onOCR: { [weak self] image, anchorRect in
                    self?.presentOCR(for: image, near: anchorRect, autoTranslate: false)
                },
                onOpenLog: onOpenScrollshotLog,
                onClose: { [weak self] in
                    self?.scrollshotResult = nil
                }
            )
        )
        scrollshotResult = controller
        controller.show(on: screen)
        if copied {
            ToastPresenter.show("长截图已复制到剪贴板")
        } else {
            ToastPresenter.show("长截图已生成，复制失败，请从结果窗口保存")
        }
    }

    private func saveScrollshotResult(_ image: CGImage, backingScale: CGFloat) {
        let forceAsk = NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift)
        let destination: SaveDestination = forceAsk ? .ask : settings.saveDestination
        let outcome = SessionExporter.save(
            image,
            suggestedName: Exporter.defaultFileName(),
            destination: destination,
            backingScale: backingScale,
            formatOption: settings.exportFormat,
            quality: settings.exportQuality,
            enablePNGOptimization: settings.pngLosslessOptimize,
            fallbackToPanelWhenFolderMissing: true
        )
        switch outcome {
        case .saved(let url):
            onPromoteLongScreenshotHistory?(url)
            ToastPresenter.show(
                "长截图已保存：\(url.lastPathComponent)",
                actionTitle: "在访达中显示"
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            scrollshotResult?.close()
        case .cancelled:
            break
        case .failed(let reason):
            ToastPresenter.show("保存失败：\(reason)")
        }
    }

    /// 弹窗说明长截图失败的原因。
    private func presentScrollshotFailure(_ failure: String?) {
        // 覆盖层是非激活面板，不显式激活应用的话警告框可能显示在它下面。
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "长截图失败"
        alert.informativeText = Self.scrollshotFailureMessage(failure)
        alert.addButton(withTitle: "好")
        // 覆盖层窗口的层级是 `.screenSaver`，普通警告框会被它整个盖住。
        // 只激活应用还不够，弹窗必须压到覆盖层之上才看得见。
        alert.window.level = NSWindow.Level(
            rawValue: NSWindow.Level.screenSaver.rawValue + 1
        )
        alert.runModal()
    }

    /// 把长截图的失败串翻译成用户能理解的一句话。
    ///
    /// 失败串来自两层：`ScrollStitcher.Failure` 经 `String(describing:)` 得到的
    /// 英文枚举名，以及抓帧错误的 description。直接展示前者等于没有解释。
    private static func scrollshotFailureMessage(_ failure: String?) -> String {
        guard let failure, !failure.isEmpty else {
            return "未能生成长截图，请稍后重试。"
        }
        if failure.contains("emptyFirstFrame") {
            return "没有抓到第一帧画面。请确认屏幕录制权限有效，并让选区内有可见内容后重试。"
        }
        if failure.contains("notEnoughFrames") {
            return "滚动过程中没有识别到足够的画面变化，长截图未生成。请让内容多滚动一段距离后重试。"
        }
        if failure.contains("noAcceptedFrame") {
            return "滚动过程中没有可拼接的画面，长截图未生成。请确认选区内有可滚动的内容后重试。"
        }
        if failure.contains("首帧抓取失败") || failure.contains("capture") {
            return "抓取屏幕画面失败，长截图未生成。请确认屏幕录制权限后重试。"
        }
        return "长截图未生成：\(failure)"
    }

    /// 当前选区的左上角在**屏幕坐标**上的位置（AppKit 坐标）。
    ///
    /// 选区记在覆盖层视图里（左上原点、逻辑点），而窗口 `frame` 记的是左下原点，
    /// 所以 y 要做一次翻转——与会话内 OCR 面板避让用的是同一套换算。
    ///
    /// 取不到选区时返回 nil，由 `PinManager` 自己挑位置（不得因此不让钉）。
    private func pinTopLeft(in window: NSWindow?) -> CGPoint? {
        guard let window, let overlay = window as? OverlayWindow,
              let rect = overlay.overlayView.selectionRect else {
            return nil
        }
        return CGPoint(x: window.frame.minX + rect.minX, y: window.frame.maxY - rect.minY)
    }

    /// 当前选区对应的来源描述。
    ///
    /// 历史记录只有「时间 + 尺寸」时，用户在一屏缩略图里根本认不出哪张是哪个
    /// 应用的窗口。来源信息在会话里是现成的（识别目标），离开会话就拿不到了，
    /// 所以必须在交付这一刻一起带出去。
    private func currentSource(mode: String) -> HistorySource? {
        if let documentSource { return documentSource }
        guard let displayID = selectionDisplayID,
              let window = windows.first(where: { $0.displayID == displayID }) else {
            return HistorySource(mode: mode)
        }
        let target = window.overlayView.detectionTargetForIntent
        let appName = target?.processID.flatMap {
            NSRunningApplication(processIdentifier: $0)?.localizedName
        }
        return HistorySource(
            appName: appName,
            windowTitle: target?.title,
            mode: target.map { $0.layer.rawValue } ?? mode
        )
    }

    // MARK: - 导出忙碌反馈与重入守卫

    /// 导出进行中：重复的 Enter / 点击直接被忽略，避免同一张图被并发编码两次。
    private var isExporting = false

    /// 「正在导出」提示的延迟任务。
    ///
    /// 150ms 内完成的小图不弹任何提示，保持「按下即关窗」的零闪烁手感；
    /// 超过 150ms（6K Retina / WebP / 网络盘）才显示忙碌提示。
    private var exportBusyToastTask: Task<Void, Never>?

    /// 本轮导出是否真的展示过忙碌提示（决定完成后是否需要用成功提示接力替换）。
    private var didShowExportBusyToast = false

    /// 导出代次：用户取消会话后迟到的后台任务不得改动新会话的导出状态。
    private var exportGeneration: UInt64 = 0

    /// 进入一次导出；已有导出进行中时返回 nil。
    ///
    /// - Returns: 本次导出的代次令牌，收尾时原样传回 `finishExport(generation:successMessage:)`。
    private func beginExport(showsBusyFeedback: Bool) -> UInt64? {
        guard !isExporting else { return nil }
        isExporting = true
        didShowExportBusyToast = false
        exportGeneration &+= 1
        let generation = exportGeneration
        if showsBusyFeedback {
            exportBusyToastTask?.cancel()
            exportBusyToastTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, self.exportGeneration == generation else { return }
                self.didShowExportBusyToast = true
                ToastPresenter.show("正在导出图像…", duration: 15)
            }
        }
        return generation
    }

    /// 结束导出并清掉尚未触发的忙碌提示任务。
    ///
    /// 代次自增使所有在途的旧任务立即失效，避免它们回写新一轮导出的状态。
    private func endExport() {
        isExporting = false
        exportGeneration &+= 1
        exportBusyToastTask?.cancel()
        exportBusyToastTask = nil
    }

    /// 导出收尾：成功提示只在忙碌提示确实出现过之后接力，快路径保持无提示。
    private func finishExport(generation: UInt64, successMessage: String?) {
        guard generation == exportGeneration else { return }
        let shouldReplaceBusyToast = didShowExportBusyToast
        endExport()
        didShowExportBusyToast = false
        if let successMessage, shouldReplaceBusyToast {
            ToastPresenter.show(successMessage)
        }
    }

    private func handleExport(_ image: CGImage, action: ExportAction, in window: NSWindow?) {
        // 直达动作会话里，回车 / ⌘C 的语义是「就选这块，开始」，
        // 而不是「拷贝一张还没标注的截图」。工具栏此时是隐藏的，
        // 若仍按普通导出处理，用户会得到一张图却看不到录制/OCR 开始，
        // 只能以为热键坏了。
        if pendingIntent != .capture,
           let overlay = window as? OverlayWindow,
           let pixel = selection {
            performPendingIntent(pixel, displayID: overlay.displayID, window: overlay)
            return
        }

        // 贴图原地补画模式：完成导出直接原地替换目标贴图位图并恢复可见，绝不增加贴图计数。
        if let editingPin = inlineEditingPin {
            let scale = exportBackingScale(in: window)
            switch action {
            case .pin:
                inlineEditingPin = nil
                editingPin.updateImage(image, screenScale: scale)
                editingPin.showPin()
                dismiss()
                return
            case .copy:
                let copyResult = SessionExporter.copyToPasteboardWithPNG(
                    image,
                    backingScale: scale,
                    includeLazyTIFF: settings.pasteboardLazyTIFF,
                    enableLosslessOptimization: settings.pngLosslessOptimize
                )
                inlineEditingPin = nil
                editingPin.updateImage(image, screenScale: scale)
                editingPin.showPin()
                if copyResult?.didCopy == true {
                    ToastPresenter.show("已复制到剪贴板")
                }
                dismiss()
                return
            case .save, .saveAs:
                let overrideFormat: ExportFormatOption?
                let explicitAsk: Bool
                if case let .saveAs(format, forceAsk) = action {
                    overrideFormat = format
                    explicitAsk = forceAsk
                } else {
                    overrideFormat = nil
                    explicitAsk = false
                }
                let forceAsk = explicitAsk || NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift)
                let destination: SaveDestination = forceAsk ? .ask : settings.saveDestination
                let outcome = SessionExporter.save(
                    image,
                    suggestedName: Exporter.defaultFileName(),
                    destination: destination,
                    backingScale: scale,
                    formatOption: overrideFormat ?? settings.exportFormat,
                    quality: settings.exportQuality,
                    enablePNGOptimization: settings.pngLosslessOptimize,
                    fallbackToPanelWhenFolderMissing: true
                )
                switch outcome {
                case .saved(let url):
                    inlineEditingPin = nil
                    editingPin.updateImage(image, screenScale: scale)
                    editingPin.showPin()
                    onArtifact?(CaptureArtifact(
                        kind: .screenshot,
                        source: currentSource(mode: "pin"),
                        image: image,
                        fileURL: url,
                        delivery: .saved
                    ))
                    dismiss()
                case .cancelled:
                    break
                case .failed(let reason):
                    presentSaveFailure(reason, image: image, in: window)
                }
                return
            }
        }

        switch action {
        case .pin:
            // 窗口尺寸要按图像所在屏幕的缩放换算，否则 Pin 会大一倍或小一半。
            let scale = exportBackingScale(in: window)
            let result = pinManager.pin(
                image: image,
                screenScale: scale,
                topLeft: pinTopLeft(in: window),
                hasWindowShadow: !sessionImageHasEmbeddedShadow
            )
            // 在闭包外取值：多行日志里的属性访问会触发「显式 self」的编译要求，
            // 提前算好既避免它，也让这行日志更短。
            let pinCount = pinManager.pins.count
            let pinMegabytes = pinManager.estimatedBytes / 1024 / 1024
            switch result {
            case .created:
                logger.notice("""
                    pin: \(image.width, privacy: .public)x\(image.height, privacy: .public) \
                    scale=\(scale, privacy: .public) 当前共 \(pinCount, privacy: .public) 个 \
                    估算占用 \(pinMegabytes, privacy: .public)MB
                    """)
                onArtifact?(CaptureArtifact(
                    kind: .screenshot,
                    source: currentSource(mode: "region"),
                    image: image,
                    fileURL: nil,
                    delivery: .pinned
                ))
                dismiss()

            case .limitReached(let limit):
                // **不结束会话**：用户的标注还在，而且他接下来多半要去关掉几张
                // 再回来钉——把会话收掉等于逼他重截一张。
                logger.notice("""
                    pin 被拒绝：已达上限 \(limit, privacy: .public) 当前共 \(pinCount, privacy: .public) 个
                    """)
                NSSound.beep()
                onPinLimitReached?(limit)
            }

        case .copy:
            // 编码放进后台任务：小图在 150ms 内完成时连忙碌提示都不会出现，
            // 大图则会先看到「正在导出图像…」，完成后由成功/失败提示无缝接管。
            guard let exportToken = beginExport(showsBusyFeedback: true) else { return }
            let backingScale = exportBackingScale(in: window)
            let artifactSource = currentSource(mode: "region")
            let includeLazyTIFF = settings.pasteboardLazyTIFF
            let enableLosslessOptimization = settings.pngLosslessOptimize
            Task { [weak self] in
                guard let self else { return }
                // 编码一次：成功时那份 PNG 直接进历史缓存，不再二次编码。
                let copyResult = await SessionExporter.copyToPasteboardWithPNGAsync(
                    image,
                    backingScale: backingScale,
                    includeLazyTIFF: includeLazyTIFF,
                    enableLosslessOptimization: enableLosslessOptimization
                )
                let copied = copyResult?.didCopy ?? false
                logger.notice("""
                    export copy: success=\(copied, privacy: .public) \
                    size=\(image.width, privacy: .public)x\(image.height, privacy: .public)
                    """)
                if copied, let copyResult {
                    self.onArtifact?(CaptureArtifact(
                        kind: .screenshot,
                        source: artifactSource,
                        image: image,
                        fileURL: nil,
                        delivery: .copied,
                        pngData: copyResult.pngData
                    ))
                    self.finishExport(generation: exportToken, successMessage: "已复制到剪贴板")
                    self.dismiss()
                } else {
                    self.finishExport(generation: exportToken, successMessage: nil)
                    NSSound.beep()
                    // 静默 beep 不足以说明发生了什么：把可读原因摆到屏幕上。
                    ToastPresenter.show(
                        copyResult == nil ? "复制失败：无法编码图像" : "复制失败：无法写入剪贴板",
                        tone: .error
                    )
                }
            }

        case .save, .saveAs:
            let overrideFormat: ExportFormatOption?
            let explicitAsk: Bool
            if case let .saveAs(format, forceAsk) = action {
                overrideFormat = format
                explicitAsk = forceAsk
            } else {
                overrideFormat = nil
                explicitAsk = false
            }
            let backingScale = exportBackingScale(in: window)
            let forceAsk = explicitAsk || NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift)
            let rawDestination: SaveDestination = forceAsk ? .ask : settings.saveDestination
            // 检查目标目录是否有效：若为 `.ask` 或固定目录已失效需降级弹窗，先暂隐全屏 `.screenSaver` 覆盖层防遮挡。
            let willShowPanel: Bool
            switch rawDestination {
            case .ask:
                willShowPanel = true
            case .folder(let folder):
                var isDir: ObjCBool = false
                let valid = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue
                willShowPanel = !valid
            }
            // 保存面板本身就是反馈，不再叠加「正在导出」提示。
            guard let exportToken = beginExport(showsBusyFeedback: !willShowPanel) else { return }
            // 只捕获 `Int` 形式的窗口标识：NSWindow 不满足 Sendable，
            // 任务内再按标识取回宿主窗口，语义与直接捕获一致。
            let failureWindowNumber = window?.windowNumber
            let shouldSuspendOverlays = willShowPanel
            let suggestedName = Exporter.defaultFileName()
            let formatOption = overrideFormat ?? settings.exportFormat
            let quality = settings.exportQuality
            let enablePNGOptimization = settings.pngLosslessOptimize
            Task { [weak self] in
                guard let self else { return }
                // 暂隐全屏覆盖层必须发生在系统面板弹出之前；任务体同样是主 actor。
                let suspendedOverlays: SuspendedOverlays? = shouldSuspendOverlays
                    ? self.suspendFullScreenOverlaysForModal()
                    : nil
                let outcome = await SessionExporter.saveAsync(
                    image,
                    suggestedName: suggestedName,
                    destination: rawDestination,
                    backingScale: backingScale,
                    formatOption: formatOption,
                    quality: quality,
                    enablePNGOptimization: enablePNGOptimization,
                    fallbackToPanelWhenFolderMissing: true
                )
                switch outcome {
                case .saved(let url):
                    logger.notice("export save: \(url.path, privacy: .public)")
                    self.onArtifact?(CaptureArtifact(
                        kind: .screenshot,
                        source: self.currentSource(mode: "region"),
                        image: image,
                        fileURL: url,
                        delivery: .saved
                    ))
                    self.finishExport(generation: exportToken, successMessage: "已保存：\(url.lastPathComponent)")
                    self.dismiss()

                case .cancelled:
                    if let suspendedOverlays {
                        self.restoreFullScreenOverlaysAfterModal(suspendedOverlays)
                    }
                    self.finishExport(generation: exportToken, successMessage: nil)
                    logger.notice("export save: cancelled by user")

                case .failed(let reason):
                    if let suspendedOverlays {
                        self.restoreFullScreenOverlaysAfterModal(suspendedOverlays)
                    }
                    self.finishExport(generation: exportToken, successMessage: nil)
                    // 失败时保持会话：图还在，用户可以直接重试或改路径。
                    // 关掉会话才是真的把图弄丢了。
                    logger.error("export save failed: \(reason, privacy: .public)")
                    let host = failureWindowNumber.flatMap { number in
                        self.windows.first { $0.windowNumber == number }
                    }
                    self.presentSaveFailure(reason, image: image, in: host)
                }
            }
        }
    }

    /// 计算当前导出使用的物理缩放系数，用于写入 Retina DPI 元数据。
    private func exportBackingScale(in window: NSWindow?) -> CGFloat {
        if let sessionBackingScale {
            return max(1, sessionBackingScale)
        }
        if let windowScale = window?.backingScaleFactor, windowScale >= 1 {
            return windowScale
        }
        if let selectionDisplayID {
            return max(1, DisplayGeometry.scaleFactor(for: selectionDisplayID))
        }
        return max(1, NSScreen.main?.backingScaleFactor ?? 1)
    }

    /// 模态面板弹出期间被暂隐的全屏覆盖层快照。
    struct SuspendedOverlays {
        let visibleWindows: [OverlayWindow]
        let keyWindow: OverlayWindow?
    }

    /// 弹出系统模态面板（如 `NSSavePanel`）前暂隐 `.screenSaver` 全屏覆盖层。
    func suspendFullScreenOverlaysForModal() -> SuspendedOverlays {
        let key = windows.first(where: { $0.isKeyWindow })
        let fullScreenVisible = windows.filter { $0.isVisible && !$0.styleMask.contains(.titled) }
        for window in fullScreenVisible {
            window.orderOut(nil)
        }
        return SuspendedOverlays(visibleWindows: fullScreenVisible, keyWindow: key)
    }

    /// 模态面板取消或失败后恢复被暂隐的全屏覆盖层。
    func restoreFullScreenOverlaysAfterModal(_ snapshot: SuspendedOverlays) {
        guard isPresenting else { return }
        for window in snapshot.visibleWindows where windows.contains(where: { $0 === window }) {
            window.presentWithoutActivating()
        }
        if let key = snapshot.keyWindow, windows.contains(where: { $0 === key }) {
            key.makeKey()
        } else {
            windows.first?.makeKey()
        }
    }

    // MARK: - 录制准备

    /// 录制准备面板。**按需懒建**：用户从未进入录制准备时不存在这个窗口。
    /// 同一时刻只会有一次录制准备，因此每次会话复用同一实例，会话收尾即销毁。
    private var setupPanelStorage: RecordingSetupPanel?

    /// 准备阶段的**范围框预览**：面板一弹出就显示「将要录哪一块」，
    /// 而不是等开始后才让用户看到边界。与准备面板同生共死，按需创建。
    private var setupPreviewFrameStorage: RecordingRegionFrame?

    /// 准备阶段的实时悬浮摄像头自拍预览气泡（按需创建；点击开始录制时无缝移交给 AppDelegate）。
    private var setupCameraBubbleStorage: CameraPreviewBubbleController?

    /// 诊断扩展读取的准备面板访问器。
    ///
    /// 生产路径一律走 `setupPanelStorage`：收尾时绝不能因为读一次访问器
    /// 又建出一个新窗口。保留非可选签名只为兼容既有诊断代码。
    var setupPanel: RecordingSetupPanel {
        ensureSetupPanel()
    }

    /// 诊断扩展读取的预览框访问器（同 `setupPanel`，按需创建）。
    var setupPreviewFrame: RecordingRegionFrame {
        ensureSetupPreviewFrame()
    }

    private func ensureSetupPanel() -> RecordingSetupPanel {
        if let setupPanelStorage { return setupPanelStorage }
        let panel = RecordingSetupPanel()
        setupPanelStorage = panel
        return panel
    }

    private func ensureSetupPreviewFrame() -> RecordingRegionFrame {
        if let setupPreviewFrameStorage { return setupPreviewFrameStorage }
        let frame = RecordingRegionFrame()
        setupPreviewFrameStorage = frame
        return frame
    }

    /// 丢弃录制准备浮层：解绑回调、摘除窗口，并安排空闲堆回收。
    ///
    /// 面板的「开始录制」按钮会同步走到 `dismiss()` → `teardown()`，
    /// 因此窗口销毁必须延迟到当前 action 调用栈退出之后。
    private func discardRecordingSetupOverlays() {
        var released = false
        if let panel = setupPanelStorage {
            setupPanelStorage = nil
            released = true
            panel.close()
            Task { @MainActor in panel.discard() }
        }
        if let frame = setupPreviewFrameStorage {
            setupPreviewFrameStorage = nil
            released = true
            frame.hide()
            Task { @MainActor in frame.discard() }
        }
        if let bubble = setupCameraBubbleStorage {
            setupCameraBubbleStorage = nil
            released = true
            bubble.onUserClosed = nil
            bubble.dismissAndStopCamera()
        }
        if released {
            IdleMemoryReclaimer.shared.schedule()
        }
    }

    private var setupTargets: [RecordingScopeKind: SetupTarget] = [:]
    /// 供准备岛快捷列表直选的候选缓存（键为 `win:<windowID>` / `app:<pid>:<displayID>`）。
    private var setupAvailableWindowTargets: [String: (target: DetectionTarget, window: OverlayWindow)] = [:]
    private var setupAvailableAppTargets: [String: (target: DetectionTarget, window: OverlayWindow)] = [:]

    /// 准备阶段打开的选区与它所在的显示器（视图逻辑点坐标）。
    ///
    /// 与 `selection` 分开存：`selection` 会随撤销/重做、鼠标手势变化，
    /// 而准备面板一旦弹出，它该用的就是**打开那一刻**的那个选区。
    private var setupSelectionRect: CGRect?
    private var setupSelectionScreenRect: CGRect?
    private var setupSelectionDisplayID: CGDirectDisplayID?

    /// 正在进行的录制目标选取（窗口 / 应用）。
    /// 不是 private：诊断扩展在另一文件读它。
    var setupPickKind: RecordingScopeKind?

    /// 处理「以当前选区开始录制」。
    ///
    /// 覆盖层先弹出准备面板确认范围与音频，**确认后**才收起覆盖层并发出录制请求：
    /// 覆盖层是全屏的非激活面板并覆盖所有显示器，若留着不走，
    /// 录出来的第一帧就是覆盖层自己。
    ///
    /// 但**取消时不关闭覆盖层**：用户的截图与标注状态原样保留，可以继续编辑。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func handleRecordRequest(
        _ rect: CGRect?,
        detected: DetectionTarget?,
        displayID: CGDirectDisplayID,
        overlayWindow: OverlayWindow
    ) {
        // 坐标转换交给覆盖层窗口：它铺满目标显示器，知道自己的原点与高度。
        // 自己按主屏高度翻转在多显示器上会把矩形算到屏幕外。
        func screenRect(_ local: CGRect) -> CGRect {
            overlayWindow.appKitScreenRect(forLocalRect: local)
        }

        // 全屏范围就是覆盖层覆盖的整块显示器
        let fullScreenRect = overlayWindow.frame

        // 每次弹出都是一次全新的准备：上一轮锁定的目标与待选状态一律作废。
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        setupPickKind = nil
        setupSelectionDisplayID = displayID
        if let rect, rect.width >= 1, rect.height >= 1 {
            setupSelectionRect = rect
            setupSelectionScreenRect = screenRect(rect)
        } else {
            setupSelectionRect = nil
            setupSelectionScreenRect = nil
        }

        // 打开面板那一刻正好悬停在某个窗口/应用上时，**不**把它当作已选定。
        //
        // 悬停只是「指针恰好在那」，不是「用户要录它」。要预填就要求截图选区已经是
        // 用户明确确认过的（对话候选的单击、或手动框选），此时识别身份才代表一次选择。
        let selectionIsConfirmed = editorState?.isSelectionConfirmed ?? false
        if selectionIsConfirmed, let detected {
            switch detected.layer {
            case .window where detected.windowID != nil:
                setupTargets[.window] = SetupTarget(
                    target: detected,
                    screenRect: RecordingScopeComposer.captureScreenRect(for: detected) {
                        overlayWindow.appKitScreenRect(forLocalRect: $0)
                    }
                )
            case .application where detected.processID != nil:
                setupTargets[.application] = SetupTarget(
                    target: detected,
                    screenRect: RecordingScopeComposer.captureScreenRect(for: detected) {
                        overlayWindow.appKitScreenRect(forLocalRect: $0)
                    }
                )
            default:
                break
            }
        }

        // 区域要有选区，其余三个始终可选。
        var options: [RecordingSetupPanel.ScopeOption] = []
        if setupSelectionRect != nil {
            options.append(.init(kind: .region, title: "区域"))
        }
        options.append(.init(kind: .window, title: "窗口"))
        options.append(.init(kind: .application, title: "应用"))
        options.append(.init(kind: .display, title: "全屏"))

        // 面板跳转到选区附近；无选区时退回全屏区域
        let panelRect = setupSelectionScreenRect
            ?? setupTargets[.window]?.screenRect
            ?? fullScreenRect

        logger.notice("""
            录制准备：范围选项=\(options.count, privacy: .public) \
            识别层级=\(detected?.layer.rawValue ?? "无", privacy: .public)
            """)

        // 切换范围时预览框必须跟着变——否则用户点「全屏」却仍看到区域框，
        // 无从判断最终会不会录整屏。窗口/应用还要顺带进入目标选取。
        let panel = ensureSetupPanel()
        panel.onKindChanged = { [weak self] kind in
            self?.recordingScopeKindChanged(to: kind)
        }
        panel.onPickRequested = { [weak self] kind in
            self?.beginRecordingTargetPick(for: kind)
        }
        panel.onTargetPickedFromList = { [weak self] kind, targetID in
            self?.commitRecordingTargetFromList(kind: kind, targetID: targetID)
        }
        panel.onStart = { [weak self] outcome in
            self?.startRecordingRequested(
                kind: outcome.kind,
                audio: outcome.audio,
                output: outcome.output,
                launchOptions: outcome.launchOptions
            )
        }
        panel.onCancel = { [weak self] in
            self?.cancelRecordingSetup()
        }
        panel.onCameraPreviewChanged = { [weak self] enabled in
            self?.setSetupCameraPreview(enabled: enabled, referenceRect: panelRect)
        }

        // 默认选中：有选区就选「区域」，否则选「全屏」。
        // 不能图省事取第 0 项——没有选区时第 0 项是「窗口」，
        // 一开面板就进入目标选取是一件让人莫名其妙的事。
        let preferredKind: RecordingScopeKind = setupSelectionRect != nil ? .region : .display
        let preferredIndex = options.firstIndex { $0.kind == preferredKind } ?? 0
        panel.show(near: panelRect, options: options, preferredIndex: preferredIndex)

        // 面板自己会在 `show` 里清空所有目标状态（每次弹出都是全新的准备），
        // 因此预填的目标与可选窗口/应用列表必须**在 show 之后**同步回去。
        populateAvailableRecordingTargets(into: panel)
        for (kind, picked) in setupTargets {
            let tid = Self.targetIdentifier(for: picked.target, kind: kind)
            panel.setTarget(kind: kind, title: picked.target.title ?? kind.displayName, targetID: tid)
        }

        // 接管输入：准备阶段的截图侧交互全部暂停（详见 `isRecordSetupActive`）。
        beginRecordSetupInput()
        // `show` 后才有选中项：预览框与选取状态要按它初始化。
        recordingScopeKindChanged(to: panel.selectedKind ?? .display)
    }

    /// 把输入交给准备面板：截图识别、框选、标注、快捷键全部暂停。
    private func beginRecordSetupInput() {
        // 取色器是独立的高层窗口，准备期间它还能收点击——先收起来。
        windows.first?.overlayView.dismissColorPanel()
        for window in windows {
            window.overlayView.isRecordSetupActive = true
            window.overlayView.onRecordSetupCancel = { [weak self] in
                // ESC：优先取消正在进行的选取，否则取消整个准备。
                if self?.setupPickKind != nil {
                    self?.cancelRecordingTargetPick()
                } else {
                    self?.cancelRecordingSetupFromPanel()
                }
            }
            window.overlayView.onRecordSetupConfirm = { [weak self] in
                // 可用性只在面板一处判定，不在这里自行判断后绕过。
                self?.setupPanelStorage?.activateStart()
            }
            window.overlayView.onRecordSetupQuickStart = { [weak self] mode, isGIF in
                self?.setupPanelStorage?.activateQuickStart(mode: mode, isGIF: isGIF)
            }
            window.overlayView.onRecordSetupRegionChanged = { [weak self, weak window] localRect in
                guard let self, let window else { return }
                self.setupSelectionDisplayID = window.displayID
                self.setupSelectionRect = localRect
                self.setupSelectionScreenRect = window.appKitScreenRect(forLocalRect: localRect)
                self.updateSetupPreview()
            }
        }
    }

    /// 交回输入（准备结束：开始录制 / 取消 / 会话收尾）。
    private func endRecordSetupInput() {
        for window in windows {
            window.overlayView.isRecordSetupActive = false
            window.overlayView.recordSetupScopeKind = nil
            window.overlayView.onRecordSetupCancel = nil
            window.overlayView.onRecordSetupConfirm = nil
            window.overlayView.onRecordSetupQuickStart = nil
            window.overlayView.onRecordSetupRegionChanged = nil
        }
    }

    /// 取消整个录制准备（键盘 ESC 与面板取消按钮走同一条路）。
    private func cancelRecordingSetupFromPanel() {
        setupPanelStorage?.close()
        cancelRecordingSetup()
    }

    /// 用户切换了录制范围。
    private func recordingScopeKindChanged(to kind: RecordingScopeKind) {
        // 换范围即退出上一次的选取：候选与它所属的层级已经不同了。
        endRecordingTargetPick()

        if kind.requiresTarget, setupTargets[kind] == nil {
            // 没有已锁定的目标就直接进选取，少一次点击。
            beginRecordingTargetPick(for: kind)
        } else {
            updateSetupPreview()
        }
    }

    /// 进入录制目标选取（窗口 / 应用）。
    ///
    /// 重新选取（已有锁定目标）也走这里：**旧目标保留**，只是暂时不能用它开始，
    /// 用户按 ESC 就能退回去——这比先清空再让他重选安全。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func beginRecordingTargetPick(for kind: RecordingScopeKind) {
        guard kind.requiresTarget else { return }
        endRecordingTargetPick()
        setupPickKind = kind
        setupPanelStorage?.setPicking(true)
        // 进入选取后先重算预览框：此时该显示的是「已锁定的目标」或「什么都不显示」，
        // 而不是上一个范围留下的那个矩形。**必须在 refresh 之前**：
        // refresh 会带来候选，而候选应当覆盖这个回退值。
        updateSetupPreview()
        for window in windows {
            // 录制选取窗口/应用时必须关闭最大化窗口抑制，否则铺满屏幕的主应用窗口无法点中！
            window.overlayView.detectionSession?.suppressesMaximizedWindow = false
            window.overlayView.beginRecordingTargetPick(kind)
            // 鼠标所在的那块屏才需要立刻算一次候选：用户按下「窗口」时指针通常
            // 已经停在目标上，而他不动鼠标就不会有 `mouseMoved`。
            // 每屏都算会让别的屏也留下一个候选，跨屏时会多出一块框。
            if window.frame.contains(NSEvent.mouseLocation) || windows.count == 1 {
                window.overlayView.refreshRecordingTargetPick()
            }
        }
    }

    /// 退出录制目标选取（不论正常结束、取消还是会话收尾）。
    private func endRecordingTargetPick() {
        setupPickKind = nil
        // 用 storage 可选链：会话收尾时准备面板可能已经被销毁，
        // 不能因为一次清理又把窗口建出来。
        setupPanelStorage?.setPicking(false)
        setupPanelStorage?.setCandidateTitle(nil)
        for window in windows {
            window.overlayView.endRecordingTargetPick()
            window.overlayView.detectionSession?.suppressesMaximizedWindow = !window.overlayView.isWindowPickerMode
        }
    }

    /// 汇总各显示器上所有可见窗口与运行中应用，送入准备面板供「列表直选」。
    private func populateAvailableRecordingTargets(into panel: RecordingSetupPanel) {
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]

        var windowItems: [RecordingSetupPanel.PickableTarget] = []
        var appItems: [RecordingSetupPanel.PickableTarget] = []
        var seenWindowIDs: Set<CGWindowID> = []
        var seenAppKeys: Set<String> = []

        for win in windows {
            guard let session = win.overlayView.detectionSession else { continue }
            for target in session.allVisibleWindowTargets() {
                guard let wid = target.windowID, seenWindowIDs.insert(wid).inserted else { continue }
                let id = Self.targetIdentifier(for: target, kind: .window)
                setupAvailableWindowTargets[id] = (target, win)

                let appName = target.applicationName ?? ""
                let rawTitle = target.title ?? appName
                let title = rawTitle.isEmpty ? "未命名窗口" : rawTitle
                let rect = target.globalRect ?? target.rect
                let sizeText = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
                let subtitle = (!appName.isEmpty && appName != title) ? "\(appName) · \(sizeText)" : sizeText
                let icon = target.processID.flatMap { NSRunningApplication(processIdentifier: $0)?.icon }
                windowItems.append(.init(id: id, kind: .window, title: title, subtitle: subtitle, appIcon: icon))
            }

            for entry in session.allVisibleApplicationTargets() {
                let target = entry.target
                guard let pid = target.processID else { continue }
                let id = Self.targetIdentifier(for: target, kind: .application)
                guard seenAppKeys.insert(id).inserted else { continue }
                setupAvailableAppTargets[id] = (target, win)

                let title = target.title ?? target.applicationName ?? "应用"
                let subtitle = entry.windowCount > 1
                    ? "\(entry.windowCount) 个窗口 · 仅录此应用（屏蔽其他）"
                    : "仅录此应用窗口（屏蔽其他应用）"
                let icon = NSRunningApplication(processIdentifier: pid)?.icon
                appItems.append(.init(id: id, kind: .application, title: title, subtitle: subtitle, appIcon: icon))
            }
        }
        panel.setAvailableTargets(windows: windowItems, applications: appItems)
    }

    private static func targetIdentifier(for target: DetectionTarget, kind: RecordingScopeKind) -> String {
        switch kind {
        case .window:
            return "win:\(target.windowID ?? 0)"
        case .application:
            return "app:\(target.processID ?? 0):\(target.displayID)"
        default:
            return kind.rawValue
        }
    }

    /// 用户在准备岛的可见窗口/应用列表中直接选定某一目标（无需在屏幕上盲找）。
    private func commitRecordingTargetFromList(kind: RecordingScopeKind, targetID: String) {
        let entry: (target: DetectionTarget, window: OverlayWindow)?
        switch kind {
        case .window:
            entry = setupAvailableWindowTargets[targetID]
        case .application:
            entry = setupAvailableAppTargets[targetID]
        default:
            entry = nil
        }
        guard let (target, win) = entry else { return }
        let screenRect = RecordingScopeComposer.captureScreenRect(for: target) {
            win.appKitScreenRect(forLocalRect: $0)
        }
        setupTargets[kind] = SetupTarget(target: target, screenRect: screenRect)
        endRecordingTargetPick()
        setupPanelStorage?.setTarget(kind: kind, title: target.title ?? kind.displayName, targetID: targetID)
        updateSetupPreview()
    }

    /// 选取过程中鼠标移到了某个目标上（或移开了）。
    private func recordingPickHovered(_ target: DetectionTarget?, in window: OverlayWindow) {
        guard setupPickKind != nil else { return }
        setupPanelStorage?.setCandidateTitle(target?.title)

        guard let target else {
            // 指针到了没有目标的区域：退回「已锁定目标」或干脆收起预览框，
            // 而不是留在上一个候选上——那会让人以为鼠标下面就是它。
            updateSetupPreview()
            return
        }
        // 候选框画的是**指针下的那个对象**（应用层就是该应用的窗口范围），
        // 而锁定后画的是**实际录制范围**（应用层是整块显示器）。
        // 两者必须分开：用候选框当录制边界，用户会以为只录了那一小块。
        setupPreviewFrameStorage?.show(
            rect: window.appKitScreenRect(forLocalRect: target.rect),
            appearance: .candidate
        )
    }

    /// 用户单击锁定了录制目标。
    private func recordingPickCommitted(_ target: DetectionTarget, in window: OverlayWindow) {
        guard let kind = setupPickKind, kind.requiresTarget else { return }
        let screenRect = RecordingScopeComposer.captureScreenRect(for: target) {
            window.appKitScreenRect(forLocalRect: $0)
        }
        setupTargets[kind] = SetupTarget(target: target, screenRect: screenRect)
        endRecordingTargetPick()
        let tid = Self.targetIdentifier(for: target, kind: kind)
        setupPanelStorage?.setTarget(kind: kind, title: target.title ?? kind.displayName, targetID: tid)
        updateSetupPreview()
        logger.notice("""
            录制目标已选定：\(kind.rawValue, privacy: .public) \
            标题=\(target.title ?? "-", privacy: .public) \
            windowID=\(target.windowID.map(String.init) ?? "-", privacy: .public) \
            processID=\(target.processID.map(String.init) ?? "-", privacy: .public) \
            捕获矩形=\(NSStringFromRect(screenRect), privacy: .public)
            """)
    }

    /// 用户按 ESC 放弃了选取。
    private func cancelRecordingTargetPick() {
        endRecordingTargetPick()
        updateSetupPreview()
        logger.notice("录制目标选取已取消")
    }

    /// 范围组装与预览决策的输入（逻辑见 `RecordingScopeComposer`）。
    private var setupComposerState: RecordingScopeComposer.State {
        var state = RecordingScopeComposer.State()
        // 面板不存在（从未进入准备 / 已完成收尾）时等价于「没有选择任何范围」。
        if let panel = setupPanelStorage, panel.isVisible {
            state.kind = panel.selectedKind
        } else {
            state.kind = nil
        }
        state.targets = setupTargets
        state.selectionRect = setupSelectionRect
        state.selectionDisplayID = setupSelectionDisplayID
        state.selectionScreenRect = setupSelectionScreenRect
        state.displayScreenRect = fullScreenRectForSetup()
        return state
    }

    /// 按当前状态刷新预览范围框（决策点见 `RecordingScopeComposer.previewRect`）。
    private func updateSetupPreview() {
        let activeKind = (setupPanelStorage?.isVisible == true) ? setupPanelStorage?.selectedKind : nil
        for window in windows {
            window.overlayView.recordSetupScopeKind = activeKind
        }
        guard let rect = RecordingScopeComposer.previewRect(setupComposerState) else {
            setupPreviewFrameStorage?.hide()
            setupPanelStorage?.updatePreviewRect(nil)
            return
        }
        ensureSetupPreviewFrame().show(rect: rect, appearance: .preview)
        setupPanelStorage?.updatePreviewRect(rect)
    }

    /// 准备阶段开关摄像头实时预览气泡。
    private func setSetupCameraPreview(enabled: Bool, referenceRect: CGRect?) {
        if enabled {
            let bubble: CameraPreviewBubbleController
            if let existing = setupCameraBubbleStorage {
                bubble = existing
            } else {
                let created = CameraPreviewBubbleController(persistsPreferences: true)
                created.onUserClosed = { [weak self] in
                    self?.setupCameraBubbleStorage = nil
                    self?.setupPanelStorage?.syncCameraToggleFromBubble(enabled: false)
                }
                setupCameraBubbleStorage = created
                bubble = created
            }
            let targetRect = RecordingScopeComposer.previewRect(setupComposerState) ?? referenceRect
            bubble.show(near: targetRect)
        } else {
            if let bubble = setupCameraBubbleStorage {
                setupCameraBubbleStorage = nil
                bubble.onUserClosed = nil
                bubble.dismissAndStopCamera()
            }
        }
    }

    /// 准备阶段所属显示器的整屏矩形（AppKit 屏幕坐标）。
    private func fullScreenRectForSetup() -> CGRect? {
        if let displayID = setupSelectionDisplayID,
           let window = windows.first(where: { $0.displayID == displayID }) {
            return window.frame
        }
        return windows.first?.frame
    }

    /// 组装录制范围与它的屏幕矩形（**范围与矩形同源**，见 `RecordingScopeComposer`）。
    ///
    /// 传入的 `kind` 覆盖面板当前选择：诊断会用它验证「切到某范围后的最终请求」，
    /// 而不必真的去点面板。
    /// 不是 private：诊断扩展在另一文件调用（合成请求与组装范围）。
    func composeRecordingScope(
        kind: RecordingScopeKind
    ) -> (scope: CaptureScope, screenRect: CGRect)? {
        var state = setupComposerState
        state.kind = kind
        return RecordingScopeComposer.compose(state)
    }

    /// 用户确认开始录制。
    private func startRecordingRequested(
        kind: RecordingScopeKind,
        audio: AudioSettings,
        output: RecordingOutputChoice,
        launchOptions: RecordingLaunchOptions = RecordingLaunchOptions()
    ) {
        guard let composed = composeRecordingScope(kind: kind) else {
            // 范围不成立（例如目标只有矩形没有身份）：不发出请求，
            // 也不收起会话——用户的截图与标注还在。
            logger.error("录制范围不可用，忽略开始请求：\(kind.rawValue, privacy: .public)")
            NSSound.beep()
            return
        }
        logger.notice(
            "开始录制：\(composed.scope.displayName, privacy: .public) 模式=\(launchOptions.mode.rawValue, privacy: .public)"
        )
        // 在 `dismiss()` 释放准备浮层之前摘出实时摄像头气泡：
        // 若本次需要摄像头且非 GIF，零闪断移交给 AppDelegate 贯穿录制全程；否则立即关闭熄灯。
        let handedOffBubble = setupCameraBubbleStorage
        setupCameraBubbleStorage = nil
        handedOffBubble?.onUserClosed = nil
        let effectiveIsGIF = (launchOptions.mode == .quick && output.isGIF)
        let bubbleForRecording: CameraPreviewBubbleController?
        if launchOptions.capturesCamera && !effectiveIsGIF {
            bubbleForRecording = handedOffBubble
        } else {
            handedOffBubble?.dismissAndStopCamera()
            bubbleForRecording = nil
        }

        // 交给 AppDelegate 显示正式的录制范围框（红色），预览框先撤
        setupPreviewFrameStorage?.hide()
        endRecordingTargetPick()
        // 交回输入：会话即将结束，面板回调与键盘接管都要拆掉，
        // 否则 `dismiss` 之后还留着一套指向已释放视图的闭包。
        endRecordSetupInput()
        dismiss()
        // 用通知而不是直接持有录制控制器：覆盖层只负责「捕获意图」，
        // 谁来执行属于装配层（AppDelegate）的决定，两者不应相互依赖。
        var userInfo: [AnyHashable: Any] = [
            NotificationUserInfoKey.captureScope: composed.scope,
            NotificationUserInfoKey.recordingRect: composed.screenRect as Any,
            NotificationUserInfoKey.audioSettings: audio,
            NotificationUserInfoKey.outputChoice: output,
            NotificationUserInfoKey.launchOptions: launchOptions
        ]
        if let bubbleForRecording {
            userInfo[NotificationUserInfoKey.cameraPreviewBubble] = bubbleForRecording
        }
        NotificationCenter.default.post(
            name: .anShotStartRecording,
            object: nil,
            userInfo: userInfo
        )
    }

    /// 用户取消了录制准备。
    private func cancelRecordingSetup() {
        // 只关面板与预览框：覆盖层与标注状态保持原样，用户继续截图编辑。
        endRecordingTargetPick()
        setupPreviewFrameStorage?.hide()
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        // 交回输入：截图识别、框选、标注、快捷键全部恢复。
        endRecordSetupInput()
        // 准备已经结束：把两个浮窗彻底释放，空闲期不保留任何隐藏窗口。
        // 下次打开准备面板会重新创建，音频/输出偏好由 `RecordingPreferencesStore` 恢复。
        discardRecordingSetupOverlays()
        logger.notice("取消录制准备，返回截图编辑")
    }

    private func presentSaveFailure(_ reason: String, image: CGImage, in window: NSWindow?) {
        // 「好」只是关掉提示——如果失败原因是「固定文件夹已失效」，
        // 用户关掉后再试一次还是同样的失败，他会陷入循环。
        // 所以把「另存为…」摆在第一颗按钮：它绕开坏掉的设置直接走保存面板，
        // 无论配置成什么都能把图存下来。
        NSSound.beep()
        // 告警框可能因宿主窗口已关闭而无法展示；Toast 保证失败原因至少被看见一次。
        ToastPresenter.show("保存失败：\(reason)", tone: .error)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存失败"
        alert.informativeText = reason + "\n\n截图仍保留在当前会话中。"
        alert.addButton(withTitle: "另存为…")
        alert.addButton(withTitle: "好")

        // 优先挂在发起导出的窗口：多显示器时错误提示应当出现在
        // 用户正在操作的那一块屏上。
        let host = window ?? windows.first
        guard let host else { return }

        alert.beginSheetModal(for: host) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                self?.saveWithPanelKeepingSession(image)
            }
        }
    }

    /// 走系统保存面板。取消则保留会话，成功则结束会话。
    private func saveWithPanelKeepingSession(_ image: CGImage) {
        let backingScale = exportBackingScale(in: windows.first)
        let suspended = suspendFullScreenOverlaysForModal()
        let outcome = SessionExporter.saveWithPanel(
            image,
            suggestedName: Exporter.defaultFileName(),
            backingScale: backingScale,
            initialFormat: settings.exportFormat,
            initialQuality: settings.exportQuality,
            enablePNGOptimization: settings.pngLosslessOptimize
        )
        switch outcome {
        case .saved(let url):
            logger.notice("export save (panel): \(url.path, privacy: .public)")
            onArtifact?(CaptureArtifact(
                kind: .screenshot,
                source: currentSource(mode: "region"),
                image: image,
                fileURL: url,
                delivery: .saved
            ))
            dismiss()
        case .cancelled:
            restoreFullScreenOverlaysAfterModal(suspended)
            logger.notice("export save (panel): cancelled by user")
        case .failed(let reason):
            restoreFullScreenOverlaysAfterModal(suspended)
            logger.error("export save (panel) failed: \(reason, privacy: .public)")
            NSSound.beep()
        }
    }

    /// 关闭全部窗口并释放底图。不做任何延迟回收。
    private func teardown() {
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }

        // 导出仍在后台进行时用户直接取消会话：收掉可能滞留的「正在导出」提示。
        // 正常成功路径会先 `finishExport` 再 `dismiss`，不会误伤成功 Toast。
        if isExporting {
            endExport()
            didShowExportBusyToast = false
            ToastPresenter.dismissImmediately()
        }

        sessionID = nil
        sessionImageHasEmbeddedShadow = false
        // 若处于贴图原地补画态且用户取消/关闭窗口，无损恢复原贴图显示。
        if let editingPin = inlineEditingPin {
            inlineEditingPin = nil
            editingPin.showPin()
        }
        // OCR 浮窗与覆盖层生命周期解耦：覆盖层退出不关闭独立 OCR 面板，仅终止长截图会话。
        scrollshot?.cancel()
        scrollshot = nil
        // 准备面板与预览框：用户完全可能在正在选取录制目标时直接按 ESC
        // 退出会话，那时它们还开着。会话结束就不再需要——连同窗口一起销毁，
        // 而不是留着一个隐藏面板等下一次录制（下一次会按需重建）。
        endRecordingTargetPick()
        // 滚动截图的选区框与浮层同理：会话可能以任何方式终止
        //（ESC、切屏、切回应用），结束时它们必须离开屏幕并释放。
        discardScrollshotOverlays()
        discardRecordingSetupOverlays()
        endRecordSetupInput()
        setupTargets = [:]
        setupAvailableWindowTargets = [:]
        setupAvailableAppTargets = [:]
        setupSelectionRect = nil
        setupSelectionScreenRect = nil
        setupSelectionDisplayID = nil

        // 取色器是共享窗口：会话结束必须收起并还原它的层级，
        // 否则本会话为了压住覆盖层提到的最高层会一直留在系统里。
        // 面板全局只有一个，收起一次即可。
        windows.first?.overlayView.dismissColorPanel()

        for window in windows {
            window.onWindowWillClose = nil
            // 显式释放底图，不依赖 ARC 的释放时机。
            window.overlayView.releaseBackdropMemory()
            window.overlayView.editorState = nil
            window.overlayView.onCancel = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        selection = nil
        onSelectionChanged?(nil)
        // 样式在会话结束落盘：不在 `style.didSet` 里写，是因为拖动
        // 线宽滑块会在一秒内产生几十次变更，每次都写 UserDefaults
        // 既慢又没有必要。用户真正在意的是「下一次还是这个样式」。
        if let editorState {
            EditorStyleStore.shared.save(editorState.style)
        }
        editorState = nil
        pendingIntent = .capture
        documentSource = nil
        sessionBackingScale = nil
        isPresenting = false
        // 覆盖层的 crosshair / 对角光标不是系统光标，
        // 窗口关闭后系统不会自动恢复。
        NSCursor.arrow.set()
        onSessionStateChanged?()
        // 一次会话释放了底图、合成缓存与若干浮窗：等当前事件栈清空后
        // 统一把这些空闲堆页归还给系统，空闲态内存才能真正回落。
        IdleMemoryReclaimer.shared.schedule()
    }

    // MARK: - 辅助

    /// 键盘输入的目标窗口：鼠标所在显示器的窗口，回退到主显示器。
    /// 默认选区所属的显示器。
    private static func defaultSelectionDisplayID(in targets: [ScreenTarget]) -> CGDirectDisplayID? {
        defaultSelectionTarget(in: targets)?.displayID
    }

    /// 会话是否仍在展示（诊断用）。
    var isPresentingForDiagnostics: Bool { !windows.isEmpty }

    /// 鼠标所在显示器的整屏像素矩形；取不到时返回 `nil`（即无默认选区）。
    private static func defaultSelectionPixelRect(in targets: [ScreenTarget]) -> PixelRect? {
        guard let target = defaultSelectionTarget(in: targets) else { return nil }

        let scale = DisplayGeometry.scaleFactor(for: target.displayID)
        let bounds = DisplayGeometry.bounds(for: target.displayID)
        // `bounds` 是**全局**显示坐标（原点在主屏左上），而编辑器与视图的
        // 像素坐标是**本显示器局部**的。副屏直接拿全局原点乘 scale，会把
        // 整屏选区整体平移到本屏之外：右侧副屏导出宽度为 0（只剩一声响），
        // 左侧副屏则只截到残缺一角。
        //
        // 与 `DetectionSession.displayTarget` 一致，先把全局矩形平移成本屏
        // 局部坐标再换像素。`CGDisplayBounds` 与视图坐标同为左上原点、y 向下，
        // 因此只需平移，不需要 AppKit 的上下翻转。
        let local = DetectionGeometry.localRect(fromGlobal: bounds, displayBounds: bounds)
        let pixel = CoordinateConversion.pixelRect(fromLogical: local, scaleFactor: scale)
        return pixel.isNonEmpty ? pixel : nil
    }

    /// 默认选区落在哪块显示器：鼠标所在的那块，退到主屏，再退到第一块。
    private static func defaultSelectionTarget(in targets: [ScreenTarget]) -> ScreenTarget? {
        let mouseLocation = NSEvent.mouseLocation
        return targets.first { $0.screen.frame.contains(mouseLocation) }
            ?? targets.first { $0.displayID == DisplayGeometry.mainDisplay() }
            ?? targets.first
    }

    /// 把键盘焦点交给某块显示器的覆盖层窗口。
    ///
    /// 会话开始时只让鼠标所在屏成为 key；之后选区归属会随识别悬停、
    /// 选区提交、撤销/重做切到另一块屏。不跟着切换的话，回车 / ⌘C 仍由
    /// 旧窗口处理，而 `performExport` 用的是**旧窗口的底图**去裁**新屏的
    /// 像素矩形**——用户得到的是另一块屏的画面。这是多显示器键盘导出的根因。
    private func focusOverlayWindow(for displayID: CGDirectDisplayID) {
        guard let window = windows.first(where: { $0.displayID == displayID }) else { return }
        // 已经是 key 就不打扰：文字编辑期间 firstResponder 是输入控件，
        // 无条件 makeFirstResponder 会把输入焦点抢走。
        guard !window.isKeyWindow else { return }
        window.makeKey()
        _ = window.makeFirstResponder(window.overlayView)
    }

    private func keyWindowCandidate(in candidates: [OverlayWindow]) -> OverlayWindow? {
        let mouseLocation = NSEvent.mouseLocation
        if let underPointer = Self.screenTargets().first(where: { $0.screen.frame.contains(mouseLocation) }),
           let match = candidates.first(where: { $0.displayID == underPointer.displayID }) {
            return match
        }
        let mainDisplayID = DisplayGeometry.mainDisplay()
        return candidates.first { $0.displayID == mainDisplayID } ?? candidates.first
    }

    private struct ScreenTarget {
        let screen: NSScreen
        let displayID: CGDirectDisplayID
    }

    /// 当前连接的全部显示器。
    ///
    /// 以 `NSScreen.screens` 为准而非 `DisplayGeometry.activeDisplays()`：
    /// 建窗需要 `NSScreen`（提供 frame），两处数据源混用会产生对不上的风险。
    private static func screenTargets() -> [ScreenTarget] {
        NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else {
                logger.error("screen without NSScreenNumber ignored; frame=\(NSStringFromRect(screen.frame), privacy: .public)")
                return nil
            }
            return ScreenTarget(screen: screen, displayID: displayID)
        }
    }

    /// 底图总字节数（BGRA8 估算），用于核对内存预算。
    private static func backdropBytes(_ backdrops: [CGDirectDisplayID: CGImage]) -> Int {
        backdrops.values.reduce(0) { total, image in
            total + image.bytesPerRow * image.height
        }
    }

    /// 单调时钟的时间差，单位毫秒。
    ///
    /// 标记 `nonisolated`：会在 `withTaskGroup` 的 Sendable 子任务里调用，
    /// 那里不在主 actor 上，而本方法不访问任何隔离状态。
    private nonisolated static func milliseconds(
        _ from: ContinuousClock.Instant,
        _ to: ContinuousClock.Instant
    ) -> String {
        let duration = from.duration(to: to)
        let components = duration.components
        let value = Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }
}

extension NSScreen {
    /// `NSScreen` 对应的 `CGDirectDisplayID`。
    ///
    /// AppKit 不直接暴露该标识，只能从 `deviceDescription` 取。
    var displayID: CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = deviceDescription[key] as? NSNumber else { return nil }
        return CGDirectDisplayID(number.uint32Value)
    }
}
