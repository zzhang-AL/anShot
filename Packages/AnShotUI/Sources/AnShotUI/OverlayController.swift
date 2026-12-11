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
    public internal(set) var selection: PixelRect?

    /// 选区变化回调（像素坐标），供后续阶段的导出 UI 与诊断使用。
    public var onSelectionChanged: ((PixelRect?) -> Void)?

    /// 当前是否正在展示覆盖层。
    public internal(set) var isPresenting = false

    /// 本次会话的意图。只影响「选区确定后做什么」，不影响选区本身。
    var pendingIntent: OverlaySessionIntent = .capture

    /// 图片编辑会话的来源。普通截图会话为 nil。
    var documentSource: HistorySource?

    /// 独立图片编辑会话绑定的物理缩放系数（用于导出与剪贴板写入 Retina DPI）。
    var sessionBackingScale: CGFloat?

    /// 当前编辑图像是否已内置独立窗体柔和外阴影（贴图时用于避免叠加双阴影）。
    var sessionImageHasEmbeddedShadow = false

    /// 贴图原地补画模式所绑定的目标贴图（导出完成原地替换，取消则无损恢复显示）。
    weak var inlineEditingPin: PinWindow?

    /// 正在后台抓取一个窗口。防止连点菜单叠出多个会话。
    var pendingWindowCapture = false

    /// `teardown()` 重入守卫，防止系统关窗通知 `windowWillClose` 递归调用 `dismiss()`。
    var isTearingDown = false

    /// 标注编辑器状态（仅会话期间存在，随 `teardown` 释放）。
    ///
    /// 它是标注的唯一权威：工具、样式、已提交标注、草稿、撤销历史全在这里。
    /// 覆盖层视图只读它。当前仅供模块内（含诊断）使用。
    var editorState: AnnotationEditorState?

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
    var selectionDisplayHistory: [(selection: PixelRect, displayID: CGDirectDisplayID)] = []
    static let selectionDisplayHistoryLimit = 128

    /// 是否正在执行撤销 / 重做。
    ///
    /// 历史回退是唯一需要「按快照找回显示器」的时机；
    /// 识别预览等其它同步不能查表，否则同尺寸的另一块屏会把
    /// 一个恰好相同的局部矩形误判成历史快照。
    var isRestoringHistory = false

    let capturer: ScreenCapturing

    /// 应用设置。保存位置从这里读——导出时**即时读**而不是缓存，
    /// 这样用户改完设置立即生效，不需要重新开会话。
    let settings: AppSettings

    /// 原位 OCR 的两项呈现偏好（静默复制 / 优先原位浮窗）。
    /// 注入以便单测用独立 suite，绝不污染真实用户配置。
    let inPlaceOCRPreferences: InPlaceOCRPreferences

    /// 各屏覆盖层（不是 private：诊断扩展在另一文件读它）。
    var windows: [OverlayWindow] = []
    var sessionTask: Task<Void, Never>?
    var sessionID: UUID?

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
    func handleWindowPickerCommit(_ target: DetectionTarget, toggleNoShadow: Bool) {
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

    /// 手势过程中的选区变化。
    ///
    /// - Parameter pixelsPerPoint: 「逻辑点 → 底图像素」的比例，**必须由发起手势的
    ///   那个视图提供**（即 `OverlayView.pixelsPerPoint`）。不要在这里改查
    ///   `DisplayGeometry.scaleFactor(for:)`：那是实时查询显示器 mode，
    ///   与「这张底图实际有多大」是两回事，两者不一致时提交给模型的选区
    ///   会与底图错位——用户看到的现象是「框选一大片，导出只有左上角一小块」。
    func selectionDidChange(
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
    static let emptyPixelRect = PixelRect(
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
    func refreshAnnotationDisplay() {
        syncSelectionFromEditor()

        for window in windows {
            window.overlayView.needsDisplay = true
            window.overlayView.refreshToolbar()
        }
    }

    /// 把编辑器里的选区同步到视图与控制器状态。
    func syncSelectionFromEditor() {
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
    func resetOverlaySelections(except displayID: CGDirectDisplayID?) {
        for window in windows where window.displayID != displayID {
            guard !window.overlayView.isInteracting else { continue }
            window.overlayView.resetSelection(notifying: false)
        }
    }

    /// 手势结束后提交选区。
    ///
    /// - Parameter pixelsPerPoint: 同 `selectionDidChange`——比例必须来自
    ///   发起手势的视图，而不是实时查询的显示器 mode。
    func selectionDidCommit(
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
    func performPendingIntent(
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
    func rememberSelectionDisplay(_ pixel: PixelRect, displayID: CGDirectDisplayID) {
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
    func undoEditing() {
        guard let editor = editorState else { return }
        isRestoringHistory = true
        editor.undo()
        isRestoringHistory = false
        // 撤销后可能切换了显示器，焦点与选区一起由同步流程处理；
        // 这里不主动 dismiss，会话保持打开（用户可能继续编辑）。
    }

    /// 执行一次重做。同 `undoEditing`。
    func redoEditing() {
        guard let editor = editorState else { return }
        isRestoringHistory = true
        editor.redo()
        isRestoringHistory = false
    }

    // MARK: - 会话执行

    func runSession(id: UUID) async {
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
    nonisolated static func captureBackdrops(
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

    // MARK: - 子模块会话状态与回调

    /// 滚动截图会话（手动滚动模式：用户自己滚，我们按帧变化自适应采样）。
    /// 不是 private：诊断扩展在另一文件读取/驱动（滚动截图入口验证）。
    var scrollshot: ScrollshotController?

    /// 长截图结果窗口。持有到用户关闭，期间覆盖层可以正常销毁。
    var scrollshotResult: ScrollshotResultController?

    /// 长截图控制栏与预览卡。**按需懒建**：用户没做长截图时不存在这两个窗口，
    /// 会话结束（完成/取消/覆盖层收尾）立即隐藏、解绑回调并丢弃。
    var scrollshotBarStorage: ScrollshotProgressBar?

    /// 滚动截图期间的选区框（按需懒建，与 `scrollshotBarStorage` 同生共死）。
    var scrollshotRegionFrameStorage: RecordingRegionFrame?

    /// 独立 OCR 浮窗。**按需懒建**：从未识别过文字时不存在任何窗口；
    /// 用户关闭面板后彻底销毁，下次识别再重新创建。
    var ocrPanelStorage: OCRResultPanel?

    /// 原位 OCR 覆盖浮窗。与卡片窗同级的懒建存储：二者同一时刻最多存在一个，
    /// 由呈现策略决定谁是本次结果的第一落点。
    var inPlaceOCRWindowStorage: InPlaceOCROverlayWindow?

    /// 识别入口。它只负责选中 provider 并把活交出去（没有回退，理由见 `OCRService`）。
    let ocrService = OCRService()

    /// 翻译入口。与 `ocrService` 一样只持有配置读取器，可安全地在任务里使用。
    let translationService = TranslationService()

    /// 最近一次 OCR 结果：保留行结构与识别元数据。
    var lastOCRResult: OCRResult?

    /// 当前 OCR 浮窗绑定的源图与定位矩形（供浮窗内切换 OCR 语言即时重识别；面板关闭时立刻置空释放）。
    var lastOCRSourceImage: CGImage?
    var lastOCRAnchorRect: CGRect = CGRect(x: 200, y: 200, width: 320, height: 180)

    /// 正在进行的 OCR / 翻译请求。
    var ocrTask: Task<Void, Never>?
    var ocrRequestID: UUID?
    var translationTask: Task<Void, Never>?
    var translationRequestID: UUID?

    /// 正在进行的翻译可用性查询。
    var translationAvailabilityTask: Task<Void, Never>?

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

    /// 导出进行中：重复的 Enter / 点击直接被忽略，避免同一张图被并发编码两次。
    var isExporting = false

    /// 「正在导出」提示的延迟任务。
    ///
    /// 150ms 内完成的小图不弹任何提示，保持「按下即关窗」的零闪烁手感；
    /// 超过 150ms（6K Retina / WebP / 网络盘）才显示忙碌提示。
    var exportBusyToastTask: Task<Void, Never>?

    /// 本轮导出是否真的展示过忙碌提示（决定完成后是否需要用成功提示接力替换）。
    var didShowExportBusyToast = false

    /// 导出代次：用户取消会话后迟到的后台任务不得改动新会话的导出状态。
    var exportGeneration: UInt64 = 0

    /// 录制准备面板。**按需懒建**：用户从未进入录制准备时不存在这个窗口。
    /// 同一时刻只会有一次录制准备，因此每次会话复用同一实例，会话收尾即销毁。
    var setupPanelStorage: RecordingSetupPanel?

    /// 准备阶段的**范围框预览**：面板一弹出就显示「将要录哪一块」，
    /// 而不是等开始后才让用户看到边界。与准备面板同生共死，按需创建。
    var setupPreviewFrameStorage: RecordingRegionFrame?

    /// 准备阶段的实时悬浮摄像头自拍预览气泡（按需创建；点击开始录制时无缝移交给 AppDelegate）。
    var setupCameraBubbleStorage: CameraPreviewBubbleController?

    var setupTargets: [RecordingScopeKind: SetupTarget] = [:]
    /// 供准备岛快捷列表直选的候选缓存（键为 `win:<windowID>` / `app:<pid>:<displayID>`）。
    var setupAvailableWindowTargets: [String: (target: DetectionTarget, window: OverlayWindow)] = [:]
    var setupAvailableAppTargets: [String: (target: DetectionTarget, window: OverlayWindow)] = [:]

    /// 准备阶段打开的选区与它所在的显示器（视图逻辑点坐标）。
    ///
    /// 与 `selection` 分开存：`selection` 会随撤销/重做、鼠标手势变化，
    /// 而准备面板一旦弹出，它该用的就是**打开那一刻**的那个选区。
    var setupSelectionRect: CGRect?
    var setupSelectionScreenRect: CGRect?
    var setupSelectionDisplayID: CGDirectDisplayID?

    /// 正在进行的录制目标选取（窗口 / 应用）。
    /// 不是 private：诊断扩展在另一文件读它。
    var setupPickKind: RecordingScopeKind?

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
