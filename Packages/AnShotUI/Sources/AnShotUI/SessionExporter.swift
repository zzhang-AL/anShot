//
//  SessionExporter.swift
//  AnShotUI
//
//  会话导出：把当前编辑状态变成剪贴板内容或磁盘上的 PNG / JPEG / HEIC / WebP。
//
//  Phase 5.1 升级：
//    - 全面支持 PNG / JPEG / HEIC / 纯 Swift 无损 WebP 多格式编码与 Retina 物理 DPI；
//    - `NSSavePanel` 挂载格式选择与质量滑块 AccessoryView，切换格式即时联动文件名后缀；
//    - PNG 落盘与剪贴板接入 MIT `oxipng -o 4 --strip safe` 两阶段后台无损精压；
//    - 剪贴板按需 TIFF 支持通过设置开关按需启闭（默认开启）；
//    - 固定目录失效时在交互路径自动降级弹出保存面板，确保永不丢图。
//

import AnShotCapture
import AnShotCore
import AppKit
import UniformTypeIdentifiers

@MainActor
enum SessionExporter {
    // MARK: - 导出前的收尾

    static func finishEditing(_ editor: AnnotationEditorState, scaleFactor: CGFloat) {
        if editor.isEditingText {
            editor.commitTextDraft(scaleFactor: scaleFactor)
        }
        if editor.hasDraft {
            editor.discardDraft()
        }
    }

    // MARK: - 导出圆角

    /// 给最终导出图应用 Apple G2 连续曲率圆角（透明四角）。
    ///
    /// - Parameters:
    ///   - image: 已合成好的选区原像素图。
    ///   - exportCornerRadius: 逻辑点半径（界面单位）。
    ///   - pixelsPerPoint: 底图像素 ÷ 逻辑点，用来换算成物理像素半径。
    /// - Returns: 圆角裁切后的图像；半径为 0 或缩放非法时**原样返回同一对象**，
    ///   不创建上下文、不拷贝像素，保证默认路径零开销。
    static func applyExportCornerRadius(
        _ image: CGImage,
        exportCornerRadius: Double,
        pixelsPerPoint: CGFloat
    ) -> CGImage {
        guard exportCornerRadius.isFinite, exportCornerRadius > 0,
              pixelsPerPoint.isFinite, pixelsPerPoint > 0 else {
            return image
        }
        let radiusPixels = CGFloat(exportCornerRadius) * pixelsPerPoint
        return ContinuousCornerClip.applyContinuousCornerClip(
            to: image,
            cornerRadius: radiusPixels
        ) ?? image
    }

    // MARK: - 合成

    static func compose(
        editor: AnnotationEditorState,
        backdrop: CGImage,
        scaleFactor: CGFloat,
        exportCornerRadius: Double = 0
    ) -> CGImage? {
        finishEditing(editor, scaleFactor: scaleFactor)
        guard let composed = Exporter.compose(
            backdrop: backdrop,
            selection: editor.selection,
            annotations: editor.annotations
        ) else {
            return nil
        }
        return applyExportCornerRadius(
            composed,
            exportCornerRadius: exportCornerRadius,
            pixelsPerPoint: scaleFactor
        )
    }

    // MARK: - 剪贴板

    struct PasteboardCopyResult {
        let pngData: Data
        let didCopy: Bool
    }

    /// 拷贝到系统剪贴板，并把**编码好的 PNG**一起交还给调用方。
    ///
    /// - Parameters:
    ///   - image: 待复制图像。
    ///   - backingScale: 屏幕物理缩放系数（2x Retina 写 144 DPI）。
    ///   - includeLazyTIFF: 是否附带按需 TIFF 兼容老应用（默认开启，可由设置关闭以降低第三方剪贴板工具内存尖峰）。
    ///   - enableLosslessOptimization: 是否在后台触发 MIT `oxipng` 精压并在 `changeCount` 未变时回写剪贴板。
    ///   - pasteboard: 目标剪贴板（测试注入私有剪贴板避免污染系统剪贴板）。
    static func copyToPasteboardWithPNG(
        _ image: CGImage,
        backingScale: CGFloat = 1.0,
        includeLazyTIFF: Bool = true,
        enableLosslessOptimization: Bool = false,
        to pasteboard: NSPasteboard = .general,
        exportCornerRadius: Double = 0
    ) -> PasteboardCopyResult? {
        let image = applyExportCornerRadius(
            image,
            exportCornerRadius: exportCornerRadius,
            pixelsPerPoint: backingScale
        )
        guard let png = Exporter.pngData(from: image, backingScale: backingScale) else {
            return nil
        }
        return installPNGOnPasteboard(
            png,
            includeLazyTIFF: includeLazyTIFF,
            enableLosslessOptimization: enableLosslessOptimization,
            to: pasteboard
        )
    }

    /// 把已编码好的 PNG 写入剪贴板（同步路径与后台路径共用）。
    ///
    /// 拆出来是为了让 `copyToPasteboardWithPNGAsync` 复用**完全相同**的
    /// 写入行为：按需 TIFF、可选后台精压、changeCount 守卫都不能出现两套实现。
    private static func installPNGOnPasteboard(
        _ png: Data,
        includeLazyTIFF: Bool,
        enableLosslessOptimization: Bool,
        to pasteboard: NSPasteboard
    ) -> PasteboardCopyResult {
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        var provider: LazyTIFFProvider?
        if includeLazyTIFF {
            let lazy = LazyTIFFProvider(png: png, pasteboard: pasteboard)
            item.setDataProvider(lazy, forTypes: [.tiff])
            provider = lazy
        }

        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            return PasteboardCopyResult(pngData: png, didCopy: false)
        }
        provider?.arm(changeCount: pasteboard.changeCount)
        LazyTIFFProvider.installCurrent(provider)

        // Phase 1：后台两阶段精压（仅当剪贴板期间未被用户改写才静默替换为更小无损 PNG）。
        if enableLosslessOptimization, PNGOptimizer.locateExecutable() != nil {
            let expectedChangeCount = pasteboard.changeCount
            let isGeneral = (pasteboard === NSPasteboard.general)
            if isGeneral {
                Task.detached(priority: .utility) {
                    guard let optimized = await PNGOptimizer.optimizeDataAsync(png) else { return }
                    await MainActor.run {
                        let pb = NSPasteboard.general
                        guard pb.changeCount == expectedChangeCount else { return }
                        let replacement = NSPasteboardItem()
                        replacement.setData(optimized, forType: .png)
                        var replacementProvider: LazyTIFFProvider?
                        if includeLazyTIFF {
                            let lazy = LazyTIFFProvider(png: optimized, pasteboard: pb)
                            replacement.setDataProvider(lazy, forTypes: [.tiff])
                            replacementProvider = lazy
                        }
                        pb.clearContents()
                        if pb.writeObjects([replacement]) {
                            replacementProvider?.arm(changeCount: pb.changeCount)
                            LazyTIFFProvider.installCurrent(replacementProvider)
                            // 通知暂存坞对齐剪贴板计数，避免后台无损精压替换触发二次采集制造重复图片卡片。
                            NotificationCenter.default.post(
                                name: ClipboardHistoryStore.didSilentlyReplacePasteboardNotification,
                                object: nil
                            )
                        }
                    }
                }
            }
        }

        return PasteboardCopyResult(pngData: png, didCopy: true)
    }

    // MARK: - 后台编码（不阻塞主线程）

    /// 在后台线程把图像编码为 PNG 数据。
    ///
    /// 6K Retina 选区 + WebP / 网络盘场景下，`CGImageDestinationFinalize`
    /// 可能占用主线程数百毫秒，把原本「按下即关窗」的手感拖成卡顿。
    /// 编码本身是纯函数式的，放到 `Task.detached` 不会碰任何 UI 状态；
    /// 写剪贴板与 Toast 仍由调用方回到主 actor 执行。
    static func encodePNGDataAsync(
        from image: CGImage,
        backingScale: CGFloat = 1.0
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            Exporter.pngData(from: image, backingScale: backingScale)
        }.value
    }

    /// 后台编码 PNG，再回主 actor 写入剪贴板（含按需 TIFF 与可选无损精压）。
    ///
    /// 与同步的 `copyToPasteboardWithPNG` 行为一致，只是把耗时编码挪出主线程。
    static func copyToPasteboardWithPNGAsync(
        _ image: CGImage,
        backingScale: CGFloat = 1.0,
        includeLazyTIFF: Bool = true,
        enableLosslessOptimization: Bool = false,
        to pasteboard: NSPasteboard = .general,
        exportCornerRadius: Double = 0
    ) async -> PasteboardCopyResult? {
        // 圆角在进入后台编码之前同步裁好：`CGImage` 是线程安全的不可变对象，
        // 后续编码任务只读它，不会与主线程状态产生竞争。
        let image = applyExportCornerRadius(
            image,
            exportCornerRadius: exportCornerRadius,
            pixelsPerPoint: backingScale
        )
        guard let png = await encodePNGDataAsync(from: image, backingScale: backingScale) else {
            return nil
        }
        return installPNGOnPasteboard(
            png,
            includeLazyTIFF: includeLazyTIFF,
            enableLosslessOptimization: enableLosslessOptimization,
            to: pasteboard
        )
    }

    /// 拷贝到系统剪贴板。
    @discardableResult
    static func copyToPasteboard(
        _ image: CGImage,
        backingScale: CGFloat = 1.0,
        includeLazyTIFF: Bool = true,
        enableLosslessOptimization: Bool = false,
        to pasteboard: NSPasteboard = .general,
        exportCornerRadius: Double = 0
    ) -> Bool {
        copyToPasteboardWithPNG(
            image,
            backingScale: backingScale,
            includeLazyTIFF: includeLazyTIFF,
            enableLosslessOptimization: enableLosslessOptimization,
            to: pasteboard,
            exportCornerRadius: exportCornerRadius
        )?.didCopy ?? false
    }

    // MARK: - 保存

    enum SaveOutcome {
        case saved(URL)
        case cancelled
        case failed(String)
    }

    /// 将建议文件名中的扩展名替换为指定格式对应的扩展名。
    static func filename(_ suggestedName: String, for format: ImageFormat) -> String {
        let ns = suggestedName as NSString
        let base = ns.deletingPathExtension
        let stem = base.isEmpty ? suggestedName : base
        return "\(stem).\(format.fileExtension)"
    }

    /// 按当前设置保存（支持 PNG / JPEG / HEIC / WebP、后台 MIT `oxipng` 精压与目录失效降级弹窗）。
    static func save(
        _ image: CGImage,
        suggestedName: String,
        destination: SaveDestination,
        backingScale: CGFloat = 1.0,
        formatOption: ExportFormatOption = .png,
        quality: Double = 0.88,
        enablePNGOptimization: Bool = false,
        fallbackToPanelWhenFolderMissing: Bool = false,
        exportCornerRadius: Double = 0
    ) -> SaveOutcome {
        let image = applyExportCornerRadius(
            image,
            exportCornerRadius: exportCornerRadius,
            pixelsPerPoint: backingScale
        )
        switch destination {
        case .ask:
            return saveWithPanel(
                image,
                suggestedName: suggestedName,
                backingScale: backingScale,
                initialFormat: formatOption,
                initialQuality: quality,
                enablePNGOptimization: enablePNGOptimization
            )
        case .folder(let folder):
            let outcome = saveToFolder(
                image,
                suggestedName: suggestedName,
                folder: folder,
                backingScale: backingScale,
                formatOption: formatOption,
                quality: quality,
                enablePNGOptimization: enablePNGOptimization
            )
            if case .failed = outcome, fallbackToPanelWhenFolderMissing {
                var isDir: ObjCBool = false
                let folderValid = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue
                if !folderValid {
                    return saveWithPanel(
                        image,
                        suggestedName: suggestedName,
                        backingScale: backingScale,
                        initialFormat: formatOption,
                        initialQuality: quality,
                        enablePNGOptimization: enablePNGOptimization
                    )
                }
            }
            return outcome
        }
    }

    /// 弹出保存面板（挂载多格式与质量 AccessoryView）并写入目标文件。
    static func saveWithPanel(
        _ image: CGImage,
        suggestedName: String,
        backingScale: CGFloat = 1.0,
        initialFormat: ExportFormatOption = .png,
        initialQuality: Double = 0.88,
        enablePNGOptimization: Bool = false
    ) -> SaveOutcome {
        guard let selection = runSavePanel(
            image,
            suggestedName: suggestedName,
            backingScale: backingScale,
            initialFormat: initialFormat,
            initialQuality: initialQuality
        ) else {
            return .cancelled
        }

        do {
            try writeEncoded(
                image,
                to: selection.url,
                format: selection.format,
                backingScale: backingScale,
                enablePNGOptimization: enablePNGOptimization
            )
            return .saved(selection.url)
        } catch {
            return .failed("无法写入文件：\(selection.url.path)")
        }
    }

    /// 保存面板选中的目标（URL 与最终格式）。
    private struct SavePanelSelection {
        let url: URL
        let format: ImageFormat
    }

    /// 展示系统保存面板并返回用户选中的目标；取消时为 nil。
    ///
    /// 面板本身必须在主线程同步 `runModal`，因此同步 / 异步两条保存路径
    /// 共用这段交互代码，只有「落盘编码」一步不同。
    private static func runSavePanel(
        _ image: CGImage,
        suggestedName: String,
        backingScale: CGFloat,
        initialFormat: ExportFormatOption,
        initialQuality: Double
    ) -> SavePanelSelection? {
        let initialResolved = ImageEncoding.effectiveFormat(
            for: image,
            requested: initialFormat.imageFormat(quality: initialQuality)
        )
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename(suggestedName, for: initialResolved)
        panel.allowedContentTypes = [initialResolved.utType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = "保存截图"

        let accessory = SavePanelFormatAccessoryView(
            initialFormat: initialFormat,
            initialQuality: initialQuality,
            onSelectionChanged: { [weak panel] option, quality in
                guard let panel else { return }
                let resolved = ImageEncoding.effectiveFormat(
                    for: image,
                    requested: option.imageFormat(quality: quality)
                )
                panel.allowedContentTypes = [resolved.utType]
                panel.nameFieldStringValue = Self.filename(panel.nameFieldStringValue, for: resolved)
            }
        )
        panel.accessoryView = accessory

        NSApp.activate(ignoringOtherApps: true)

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        let chosenFormat = ImageEncoding.effectiveFormat(
            for: image,
            requested: accessory.selectedFormat.imageFormat(quality: accessory.selectedQuality)
        )
        return SavePanelSelection(url: url, format: chosenFormat)
    }

    /// 直接写入固定文件夹（原子占位不覆盖，超 16384px WebP 自动降级 PNG）。
    private static func saveToFolder(
        _ image: CGImage,
        suggestedName: String,
        folder: URL,
        backingScale: CGFloat = 1.0,
        formatOption: ExportFormatOption = .png,
        quality: Double = 0.88,
        enablePNGOptimization: Bool = false
    ) -> SaveOutcome {
        let target: FolderWriteTargetReady
        switch folderWriteTarget(
            image,
            suggestedName: suggestedName,
            folder: folder,
            formatOption: formatOption,
            quality: quality
        ) {
        case .failed(let reason):
            return .failed(reason)
        case .ready(let ready):
            target = ready
        }

        do {
            try writeEncoded(
                image,
                to: target.url,
                format: target.format,
                backingScale: backingScale,
                enablePNGOptimization: enablePNGOptimization
            )
            return .saved(target.url)
        } catch {
            try? FileManager.default.removeItem(at: target.url)
            return .failed("无法写入文件：\(target.url.path)")
        }
    }

    /// 固定文件夹的写盘目标（已占位的唯一 URL 与最终格式）。
    private struct FolderWriteTargetReady {
        let url: URL
        let format: ImageFormat
    }

    private enum FolderWriteTarget {
        case ready(FolderWriteTargetReady)
        case failed(String)
    }

    /// 校验固定目录并原子占位一个不覆盖已有文件的唯一 URL。
    ///
    /// 同步与异步保存共用，保证「文件已存在就顺延编号」的语义只有一份实现。
    private static func folderWriteTarget(
        _ image: CGImage,
        suggestedName: String,
        folder: URL,
        formatOption: ExportFormatOption,
        quality: Double
    ) -> FolderWriteTarget {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .failed("保存文件夹不存在或已被移动：\(folder.path)")
        }

        let effective = ImageEncoding.effectiveFormat(
            for: image,
            requested: formatOption.imageFormat(quality: quality)
        )
        let targetName = filename(suggestedName, for: effective)
        guard let url = reserveUniqueURL(in: folder, fileName: targetName) else {
            return .failed("无法在所选文件夹中创建文件：\(folder.path)")
        }
        return .ready(FolderWriteTargetReady(url: url, format: effective))
    }

    // MARK: - 后台保存（不阻塞主线程）

    /// 异步保存：面板交互留在主线程，编码与落盘放进后台任务。
    ///
    /// 与同步 `save` 的语义完全一致（含固定目录失效时降级弹窗）；
    /// 只在「写文件」这一步把 `CGImageDestinationFinalize` / WebP 编码挪出主 actor。
    static func saveAsync(
        _ image: CGImage,
        suggestedName: String,
        destination: SaveDestination,
        backingScale: CGFloat = 1.0,
        formatOption: ExportFormatOption = .png,
        quality: Double = 0.88,
        enablePNGOptimization: Bool = false,
        fallbackToPanelWhenFolderMissing: Bool = false,
        exportCornerRadius: Double = 0
    ) async -> SaveOutcome {
        let image = applyExportCornerRadius(
            image,
            exportCornerRadius: exportCornerRadius,
            pixelsPerPoint: backingScale
        )
        switch destination {
        case .ask:
            return await saveWithPanelAsync(
                image,
                suggestedName: suggestedName,
                backingScale: backingScale,
                initialFormat: formatOption,
                initialQuality: quality,
                enablePNGOptimization: enablePNGOptimization
            )
        case .folder(let folder):
            let outcome = await saveToFolderAsync(
                image,
                suggestedName: suggestedName,
                folder: folder,
                backingScale: backingScale,
                formatOption: formatOption,
                quality: quality,
                enablePNGOptimization: enablePNGOptimization
            )
            if case .failed = outcome, fallbackToPanelWhenFolderMissing {
                var isDir: ObjCBool = false
                let folderValid = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue
                if !folderValid {
                    return await saveWithPanelAsync(
                        image,
                        suggestedName: suggestedName,
                        backingScale: backingScale,
                        initialFormat: formatOption,
                        initialQuality: quality,
                        enablePNGOptimization: enablePNGOptimization
                    )
                }
            }
            return outcome
        }
    }

    private static func saveWithPanelAsync(
        _ image: CGImage,
        suggestedName: String,
        backingScale: CGFloat,
        initialFormat: ExportFormatOption,
        initialQuality: Double,
        enablePNGOptimization: Bool
    ) async -> SaveOutcome {
        guard let selection = runSavePanel(
            image,
            suggestedName: suggestedName,
            backingScale: backingScale,
            initialFormat: initialFormat,
            initialQuality: initialQuality
        ) else {
            return .cancelled
        }

        do {
            try await writeEncodedAsync(
                image,
                to: selection.url,
                format: selection.format,
                backingScale: backingScale,
                enablePNGOptimization: enablePNGOptimization
            )
            return .saved(selection.url)
        } catch {
            return .failed("无法写入文件：\(selection.url.path)")
        }
    }

    private static func saveToFolderAsync(
        _ image: CGImage,
        suggestedName: String,
        folder: URL,
        backingScale: CGFloat,
        formatOption: ExportFormatOption,
        quality: Double,
        enablePNGOptimization: Bool
    ) async -> SaveOutcome {
        let target: FolderWriteTargetReady
        switch folderWriteTarget(
            image,
            suggestedName: suggestedName,
            folder: folder,
            formatOption: formatOption,
            quality: quality
        ) {
        case .failed(let reason):
            return .failed(reason)
        case .ready(let ready):
            target = ready
        }

        do {
            try await writeEncodedAsync(
                image,
                to: target.url,
                format: target.format,
                backingScale: backingScale,
                enablePNGOptimization: enablePNGOptimization
            )
            return .saved(target.url)
        } catch {
            try? FileManager.default.removeItem(at: target.url)
            return .failed("无法写入文件：\(target.url.path)")
        }
    }

    /// 后台编码并落盘；PNG 的后台精压调度回到主 actor 之后再做。
    private static func writeEncodedAsync(
        _ image: CGImage,
        to url: URL,
        format: ImageFormat,
        backingScale: CGFloat,
        enablePNGOptimization: Bool
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            if case .png = format {
                try Exporter.writePNG(image, to: url, backingScale: backingScale)
            } else {
                try ImageEncoding.write(image, to: url, format: format, backingScale: backingScale)
            }
        }.value

        if case .png = format {
            PNGOptimizer.scheduleBackgroundOptimization(for: url, enabled: enablePNGOptimization)
        }
    }

    /// 统一落盘入口：PNG 同步写出后可选调度后台 `oxipng` 无损精压，其余格式经 `ImageEncoding` 写出。
    private static func writeEncoded(
        _ image: CGImage,
        to url: URL,
        format: ImageFormat,
        backingScale: CGFloat,
        enablePNGOptimization: Bool
    ) throws {
        if case .png = format {
            try Exporter.writePNG(image, to: url, backingScale: backingScale)
            PNGOptimizer.scheduleBackgroundOptimization(for: url, enabled: enablePNGOptimization)
        } else {
            try ImageEncoding.write(image, to: url, format: format, backingScale: backingScale)
        }
    }

    /// 直接写入指定路径（诊断专用）。
    static func save(_ image: CGImage, to url: URL, backingScale: CGFloat = 1.0) throws {
        try Exporter.writePNG(image, to: url, backingScale: backingScale)
    }

    private static func reserveUniqueURL(in folder: URL, fileName: String) -> URL? {
        let desired = folder.appendingPathComponent(fileName)
        for attempt in 0...OutputPath.maximumAttempts {
            let url = OutputPath.candidate(for: desired, attempt: attempt)
            let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if descriptor >= 0 {
                close(descriptor)
                return url
            }
            if errno != EEXIST {
                return nil
            }
        }
        return nil
    }
}

// MARK: - 保存面板格式与质量附件视图

@MainActor
private final class SavePanelFormatAccessoryView: NSView {
    private let formatPopup = NSPopUpButton()
    private let qualityTitle = NSTextField(labelWithString: "质量")
    private let qualitySlider = NSSlider(value: 0.88, minValue: 0.1, maxValue: 1.0, target: nil, action: nil)
    private let qualityValueLabel = NSTextField(labelWithString: "88%")
    private let onSelectionChanged: (ExportFormatOption, Double) -> Void

    var selectedFormat: ExportFormatOption {
        let index = max(0, min(ExportFormatOption.allCases.count - 1, formatPopup.indexOfSelectedItem))
        return ExportFormatOption.allCases[index]
    }

    var selectedQuality: Double {
        min(1.0, max(0.1, qualitySlider.doubleValue))
    }

    init(
        initialFormat: ExportFormatOption,
        initialQuality: Double,
        onSelectionChanged: @escaping (ExportFormatOption, Double) -> Void
    ) {
        self.onSelectionChanged = onSelectionChanged
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 48))

        let formatLabel = NSTextField(labelWithString: "格式")
        formatLabel.font = .systemFont(ofSize: 12, weight: .medium)
        formatLabel.textColor = .secondaryLabelColor

        for option in ExportFormatOption.allCases {
            formatPopup.addItem(withTitle: option.displayName)
        }
        if let idx = ExportFormatOption.allCases.firstIndex(of: initialFormat) {
            formatPopup.selectItem(at: idx)
        }
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)

        qualityTitle.font = .systemFont(ofSize: 12, weight: .medium)
        qualityTitle.textColor = .secondaryLabelColor

        qualitySlider.doubleValue = min(1.0, max(0.1, initialQuality))
        qualitySlider.isContinuous = true
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged)

        qualityValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        qualityValueLabel.textColor = .secondaryLabelColor

        let row = NSStackView(views: [formatLabel, formatPopup, qualityTitle, qualitySlider, qualityValueLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            qualitySlider.widthAnchor.constraint(equalToConstant: 96),
            qualityValueLabel.widthAnchor.constraint(equalToConstant: 36),
        ])

        refreshQualityControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    private func refreshQualityControls() {
        let supports = selectedFormat.supportsQuality
        qualityTitle.isHidden = !supports
        qualitySlider.isHidden = !supports
        qualityValueLabel.isHidden = !supports
        qualityValueLabel.stringValue = "\(Int((selectedQuality * 100).rounded()))%"
    }

    @objc private func formatChanged() {
        refreshQualityControls()
        onSelectionChanged(selectedFormat, selectedQuality)
    }

    @objc private func qualityChanged() {
        refreshQualityControls()
        onSelectionChanged(selectedFormat, selectedQuality)
    }
}

// MARK: - 按需 TIFF

@MainActor
private final class LazyTIFFProvider: NSObject, NSPasteboardItemDataProvider {

    static var current: LazyTIFFProvider?
    private static var expiryTask: Task<Void, Never>?

    private let png: Data
    private weak var pasteboard: NSPasteboard?
    private var expectedChangeCount: Int = -1

    init(png: Data, pasteboard: NSPasteboard) {
        self.png = png
        self.pasteboard = pasteboard
    }

    func arm(changeCount: Int) {
        self.expectedChangeCount = changeCount
    }

    static func installCurrent(_ provider: LazyTIFFProvider?) {
        current = provider
        expiryTask?.cancel()
        expiryTask = nil
        guard let provider else { return }
        // 兜底防泄漏：若剪贴板被外部应用覆盖但 macOS 未触发 pasteboardFinishedWithDataProvider，
        // 定期检查 changeCount 变化并在失效后立即释放数十 MB 的 PNG 字节。
        expiryTask = Task { @MainActor [weak provider] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let provider, Self.current === provider else { return }
                if let pb = provider.pasteboard, pb.changeCount != provider.expectedChangeCount {
                    Self.current = nil
                    Self.expiryTask = nil
                    return
                }
            }
        }
    }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .tiff,
              let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation else {
            return
        }
        item.setData(tiff, forType: .tiff)
    }

    nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        Task { @MainActor in
            if Self.current === self {
                Self.installCurrent(nil)
            }
        }
    }
}
