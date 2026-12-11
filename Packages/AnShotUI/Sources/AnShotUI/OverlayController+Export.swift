//
//  OverlayController+Export.swift
//  AnShotUI
//
//  覆盖层会话控制器：测试接缝（#if DEBUG）与导出忙碌守卫/拷贝保存交付管线。
//

import AppKit
import AnShotCapture
import AnShotCore
import Foundation

private let logger = AnShotLog.overlay

@MainActor
extension OverlayController {

    // MARK: - 测试接缝

    #if DEBUG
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
    #endif

    /// 失败卡的标题：按失败类型给出比「识别失败」更具体的一句话。
    static func ocrFailureTitle(for error: Error) -> String {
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

    func bindOCRPanelCallbacks() {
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
    func bindInPlaceOCRCallbacks() {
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

    static func defaultOCRAnchorRect() -> CGRect {
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x - 16, y: mouse.y - 16, width: 32, height: 32)
    }

    /// 解析自动检测源语言与可用性（带拉丁文本回落英语与系统自动检测兜底）。
    ///
    /// 规则：
    /// - 用户显式指定 `sourceOverride` 时严格尊重，不静默替换；
    /// - 自动检测给出不受支持的语言对时，先对拉丁字母为主的文本尝试回退英语 `en`，
    ///   若仍不可用且存在本机系统翻译桥接（支持 `source == nil` 由系统自检），则放行交由系统自检。
    func resolveTranslationPlan(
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
    func translateRecognizedText(sourceOverride: String?, to target: String) {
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
    func translateInPlaceOCR(sourceOverride: String?, to target: String) {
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
    func switchInPlaceOCRToTextCard() {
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
    func switchOCRResultPanelToInPlaceOverlay() {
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
    func refreshTranslationAvailability(sourceOverride: String?, target: String) {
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

    func copyRecognizedText(_ text: String) {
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
    func finishScrollshot(mode: ScrollshotController.FinishMode = .defaultResult) async {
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
    func reportScrollshot(_ outcome: ScrollshotController.Outcome) {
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
    enum CurrentSource {
        static let longScreenshot = HistorySource(mode: "longScreenshot")
    }

    /// 展示长截图结果，并把后续交付接到同一套导出/钉住路径上。
    func presentScrollshotResult(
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

    func saveScrollshotResult(_ image: CGImage, backingScale: CGFloat) {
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
    func presentScrollshotFailure(_ failure: String?) {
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
    static func scrollshotFailureMessage(_ failure: String?) -> String {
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
    func pinTopLeft(in window: NSWindow?) -> CGPoint? {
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
    func currentSource(mode: String) -> HistorySource? {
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


    /// 进入一次导出；已有导出进行中时返回 nil。
    ///
    /// - Returns: 本次导出的代次令牌，收尾时原样传回 `finishExport(generation:successMessage:)`。
    func beginExport(showsBusyFeedback: Bool) -> UInt64? {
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
    func endExport() {
        isExporting = false
        exportGeneration &+= 1
        exportBusyToastTask?.cancel()
        exportBusyToastTask = nil
    }

    /// 导出收尾：成功提示只在忙碌提示确实出现过之后接力，快路径保持无提示。
    func finishExport(generation: UInt64, successMessage: String?) {
        guard generation == exportGeneration else { return }
        let shouldReplaceBusyToast = didShowExportBusyToast
        endExport()
        didShowExportBusyToast = false
        if let successMessage, shouldReplaceBusyToast {
            ToastPresenter.show(successMessage)
        }
    }

    func handleExport(_ image: CGImage, action: ExportAction, in window: NSWindow?) {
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
    func exportBackingScale(in window: NSWindow?) -> CGFloat {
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

}
