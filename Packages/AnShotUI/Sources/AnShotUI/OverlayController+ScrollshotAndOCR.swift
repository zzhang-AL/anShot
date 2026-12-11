//
//  OverlayController+ScrollshotAndOCR.swift
//  AnShotUI
//
//  覆盖层会话控制器：滚动截图、OCR 与翻译识别呈现策略。
//

import AppKit
import AnShotCapture
import AnShotCore
import Foundation

private let logger = AnShotLog.overlay

@MainActor
extension OverlayController {

    // MARK: - 滚动截图（M3-1）


    /// 诊断扩展读取的选区框访问器。
    ///
    /// 生产路径一律走 `scrollshotRegionFrameStorage`，避免「收尾时访问一次
    /// 访问器又建出一个新窗口」；这里保留非可选签名只为兼容既有诊断代码。
    var scrollshotRegionFrame: RecordingRegionFrame {
        ensureScrollshotRegionFrame()
    }

    /// 创建（或复用）长截图控制栏。
    func ensureScrollshotBar() -> ScrollshotProgressBar {
        if let scrollshotBarStorage { return scrollshotBarStorage }
        let bar = ScrollshotProgressBar()
        scrollshotBarStorage = bar
        return bar
    }

    /// 创建（或复用）长截图选区框。
    func ensureScrollshotRegionFrame() -> RecordingRegionFrame {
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
    func discardScrollshotOverlays() {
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


    #if DEBUG
    /// 供测试读取的独立 OCR 浮窗实例。
    ///
    /// 保持非可选签名以兼容既有测试契约：面板不存在时按需创建；
    /// 「当前是否存在」用 `isOCRPanelCreatedForTesting` 判断。
    var ocrPanelForTesting: OCRResultPanel { ensureOCRPanel() }

    /// 测试用：是否已经创建过 OCR 浮窗（验证初始化期零窗口）。
    var isOCRPanelCreatedForTesting: Bool { ocrPanelStorage != nil }

    /// 测试用：当前是否持有原位覆盖浮窗。
    ///
    /// 使用可选而非「按需创建」，这样单测能区分「静默复制没有建窗」与
    /// 「窗口存在但不可见」两种状态。
    var inPlaceOCRWindowForTesting: InPlaceOCROverlayWindow? { inPlaceOCRWindowStorage }

    /// 测试用：是否已经创建过原位覆盖浮窗。
    var isInPlaceOCRWindowCreatedForTesting: Bool { inPlaceOCRWindowStorage != nil }

    /// 测试用：长截图浮层是否已经创建。
    var isScrollshotBarCreatedForTesting: Bool { scrollshotBarStorage != nil }

    /// 测试用：长截图选区框是否已经创建。
    var isScrollshotRegionFrameCreatedForTesting: Bool { scrollshotRegionFrameStorage != nil }

    /// 测试用：录制准备面板是否已经创建。
    var isSetupPanelCreatedForTesting: Bool { setupPanelStorage != nil }

    /// 测试用：录制预览框是否已经创建。
    var isSetupPreviewFrameCreatedForTesting: Bool { setupPreviewFrameStorage != nil }
    #endif

    /// 创建（或复用）独立 OCR 浮窗，并在创建时绑定唯一的关闭回调。
    func ensureOCRPanel() -> OCRResultPanel {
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
    func handleOCRPanelClosed() {
        cancelTextRequests()
        guard let panel = ocrPanelStorage else { return }
        ocrPanelStorage = nil
        panel.onClose = nil
        Task { @MainActor in panel.discard() }
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 创建（或复用）原位覆盖浮窗，并在创建时绑定唯一的关闭回调。
    func ensureInPlaceOCRWindow() -> InPlaceOCROverlayWindow {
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
    func handleInPlaceOCRWindowClosed() {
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
    func discardOCRResultPanelQuietly() {
        guard let panel = ocrPanelStorage else { return }
        ocrPanelStorage = nil
        panel.onClose = nil
        Task { @MainActor in panel.discard() }
    }

    /// 静默销毁原位浮窗，但保留源图与结果（用于切回文本卡片）。
    func discardInPlaceOCRWindowQuietly() {
        guard let window = inPlaceOCRWindowStorage else { return }
        inPlaceOCRWindowStorage = nil
        window.onClose = nil
        Task { @MainActor in window.discard() }
    }


    /// 面板关闭或发起新识别时，使未完成的文字请求失效并释放源图引用。
    func cancelTextRequests(releaseSourceImage: Bool = true) {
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


    /// 覆盖层/图片编辑器内触发 OCR：先同步取出目标位图，若来自全屏覆盖层则立即 `dismiss()`
    /// 收起全屏暗罩并释放所有显示器底图，随后在独立悬浮 `OCRResultPanel` 中展示与交互。
    func handleRecognizeTextRequest(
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
    func presentOCR(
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
    func finishOCRSuccess(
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
    func finishOCRFailure(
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

}
