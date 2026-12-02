//
//  ImageStudioViewModel.swift
//  AnShotUI
//
//  轻量图片工作室的状态模型与异步合成引擎（P1 · Wave 2）。
//
//  ── 它是什么 ─────────────────────────────────────────────────
//
//  一个「创造拼图 / 合并 PDF」双模式的纯状态模型：持有素材列表、拼图与
//  PDF 参数、预览图，并把所有重活（解码、拼图、PDF 合并）丢到后台。
//  界面层只读属性、调用 update 方法，不直接碰 CoreGraphics。
//
//  ── 为什么素材要拆成「缩略图 + 来源」 ───────────────────────
//
//  一次拼图可能导入几十张 6K 截图，若每张都常驻一份全分辨率位图，
//  仅像素就轻松超过 1 GB。这里素材只保存：
//
//  - 一张 ≤ 240px 的缩略图（素材条带用，几十张也只有几 MB）；
//  - 原始像素尺寸（排版计算用，来自 ImageIO 元数据，不触发解码）；
//  - 来源：磁盘 URL，或调用方传入的 `CGImage`（此时所有权已在调用方，
//    本模型不再额外复制）。
//
//  预合成时才按「预览分辨率」临时解码 URL 素材，合成结束随局部变量释放；
//  只有用户真正复制 / 保存 / 导出时才以全分辨率重新解码。
//
//  ── 防抖与取消 ──────────────────────────────────────────────
//
//  拖动滑块的每一帧都重新合成会导致明显掉帧，所以参数变化统一进入
//  120ms 防抖队列；新的变化会立即取消上一个 `Task`，合成完成后还要
//  再次比对 generation，确保乱序返回的旧结果不会覆盖新预览。
//
//  ── 内存纪律 ────────────────────────────────────────────────
//
//  `discard()` 必须能一次性清空素材、预览、回调与挂起任务，配合窗口
//  控制器的 `windowWillClose` 达成「关窗即释放 + 触发空闲回收」。
//

import AnShotCapture
import AnShotCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 模式

/// 图片工作室的两种工作模式。
///
/// 独立成顶层类型而不是嵌在窗口控制器里：视图模型与测试都不需要为了
/// 一个枚举去依赖 AppKit 窗口，窗口控制器再用 `Mode` 别名对外暴露。
public enum ImageStudioMode: Equatable, Sendable {
    /// 创造拼图：纵拼 / 横拼 / 网格，输出 PNG / JPEG / WebP。
    case collage

    /// 合并 PDF：每张图一页，按原图或 A4 页面导出。
    case mergePDF
}

// MARK: - 素材模型

/// 一张已导入素材。
///
/// `thumbnail` 只用于素材条带显示；真正合成时按需从 `source` 重新解码，
/// 避免几十张原图同时驻留内存。
struct ImageStudioItem: Identifiable {
    /// 素材来源。
    enum Source {
        /// 磁盘文件：合成时按目标分辨率重新解码，不长期持有位图。
        case fileURL(URL)

        /// 调用方直接传入的位图（例如历史记录里的内存图）。
        case image(CGImage)
    }

    let id: UUID
    let source: Source
    /// 低分辨率缩略图（长边 ≤ 240px），仅用于素材条带。
    let thumbnail: CGImage
    /// 原始像素宽（已按 EXIF 方向校正）。
    let pixelWidth: Int
    /// 原始像素高（已按 EXIF 方向校正）。
    let pixelHeight: Int
    /// 展示名（文件名，或「图片 N」）。
    let displayName: String

    var pixelSize: CGSize {
        CGSize(width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
    }

    /// 转换为后台合成引擎可安全跨线程携带的来源。
    var renderSource: ImageStudioRenderEngine.Source {
        switch source {
        case let .fileURL(url):
            return .fileURL(url)
        case let .image(image):
            return .image(image)
        }
    }
}

// MARK: - 参数枚举

extension ImageStudioViewModel {

    /// 拼图布局预设（界面上的五个胶囊选项）。
    enum CollageLayoutPreset: String, CaseIterable, Sendable {
        case vertical
        case horizontal
        case twoColumns
        case threeColumns
        case custom

        var displayName: String {
            switch self {
            case .vertical: return "纵拼"
            case .horizontal: return "横拼"
            case .twoColumns: return "2 列"
            case .threeColumns: return "3 列"
            case .custom: return "自定义"
            }
        }

        /// 映射到 `ImageCollageComposer` 的布局描述。
        func resolvedLayout(customColumns: Int) -> ImageCollageComposer.Layout {
            switch self {
            case .vertical: return .vertical
            case .horizontal: return .horizontal
            case .twoColumns: return .grid(columns: 2)
            case .threeColumns: return .grid(columns: 3)
            case .custom: return .grid(columns: max(1, customColumns))
            }
        }
    }

    /// 单元格填充模式。
    enum CollageFillMode: String, CaseIterable, Sendable {
        /// 等比填满单元格，超出裁切。
        case fill
        /// 等比完整放入单元格，不足留白。
        case fit

        var displayName: String {
            switch self {
            case .fill: return "填满裁切"
            case .fit: return "完整适应"
            }
        }

        var composerFillMode: ImageCollageComposer.FillMode {
            switch self {
            case .fill: return .aspectFill
            case .fit: return .aspectFit
            }
        }
    }

    /// 拼图背景色预设。
    enum CollageBackground: Equatable, Sendable {
        /// 透明底（预览用棋盘格表示）。
        case transparent
        /// 柔白。
        case softWhite
        /// 炭黑。
        case charcoal
        /// 浅灰。
        case lightGray
        /// 暖米。
        case warmBeige
        /// 系统自定义色。
        case custom(RGBAColor)

        /// 合成用颜色；`nil` 表示透明。
        var rgba: RGBAColor? {
            switch self {
            case .transparent:
                return nil
            case .softWhite:
                return RGBAColor(r: 0.98, g: 0.98, b: 0.99, a: 1)
            case .charcoal:
                return RGBAColor(r: 0.11, g: 0.115, b: 0.13, a: 1)
            case .lightGray:
                return RGBAColor(r: 0.91, g: 0.915, b: 0.93, a: 1)
            case .warmBeige:
                return RGBAColor(r: 0.965, g: 0.945, b: 0.905, a: 1)
            case let .custom(color):
                return color
            }
        }

        var displayName: String {
            switch self {
            case .transparent: return "透明"
            case .softWhite: return "柔白"
            case .charcoal: return "炭黑"
            case .lightGray: return "浅灰"
            case .warmBeige: return "暖米"
            case .custom: return "自定义"
            }
        }

        /// 素材面板按顺序展示的固定预设（自定义色单独用取色器呈现）。
        static let presets: [CollageBackground] = [
            .transparent, .softWhite, .charcoal, .lightGray, .warmBeige,
        ]
    }

    /// PDF 图片质量预设。
    enum PDFQualityPreset: String, CaseIterable, Sendable {
        /// 无损嵌入（PDF 体积最大）。
        case lossless
        /// 高质量 JPEG 90%。
        case high
        /// 均衡 JPEG 75%。
        case balanced
        /// 轻量 JPEG 55%。
        case light

        var displayName: String {
            switch self {
            case .lossless: return "无损"
            case .high: return "高 90%"
            case .balanced: return "均衡 75%"
            case .light: return "轻量 55%"
            }
        }

        /// 分段胶囊内的短标签。
        ///
        /// 面板宽度只有 240pt，四个长标签（「均衡 75%」等）会在 60pt 的
        /// 单段里溢出压到相邻段；百分比统一移到下方说明行里展示。
        var shortDisplayName: String {
            switch self {
            case .lossless: return "无损"
            case .high: return "高 90%"
            case .balanced: return "均衡"
            case .light: return "轻量"
            }
        }

        /// 分段胶囊下方的质量说明。
        var detailText: String {
            switch self {
            case .lossless: return "原始画质 · 体积最大"
            case .high: return "JPEG 90% · 接近无损"
            case .balanced: return "JPEG 75% · 体积与清晰度均衡"
            case .light: return "JPEG 55% · 体积最小"
            }
        }

        /// `PDFMergeExporter` 的 JPEG 质量；`nil` 表示无损。
        var jpegQuality: Double? {
            switch self {
            case .lossless: return nil
            case .high: return 0.90
            case .balanced: return 0.75
            case .light: return 0.55
            }
        }
    }

    /// 拼图保存格式（P1 只开放 PNG / JPEG / WebP）。
    enum CollageExportFormat: String, CaseIterable, Sendable {
        case png
        case jpeg
        case webp

        var displayName: String {
            switch self {
            case .png: return "PNG（无损）"
            case .jpeg: return "JPEG"
            case .webp: return "WebP（无损）"
            }
        }

        var fileExtension: String {
            switch self {
            case .png: return "png"
            case .jpeg: return "jpg"
            case .webp: return "webp"
            }
        }

        var utType: UTType {
            switch self {
            case .png: return .png
            case .jpeg: return .jpeg
            case .webp: return .webP
            }
        }

        /// 映射为编码层的格式；JPEG 固定 90% 质量。
        var imageFormat: ImageFormat {
            switch self {
            case .png: return .png
            case .jpeg: return .jpeg(quality: 0.90)
            case .webp: return .webpLossless
            }
        }
    }
}

// MARK: - 视图模型

/// 图片工作室状态模型。
///
/// 所有属性与入口都限定在主 actor：素材列表与回调由 AppKit 视图读写，
/// 后台只接收一份不可变的 `RenderRequest` 快照，二者没有共享可变状态。
@MainActor
final class ImageStudioViewModel {

    // MARK: 常量

    /// 单个工作室最多容纳的素材数。
    static let maximumItemCount = 60

    /// 自定义网格列数上限。再多每格不足 1px，也没有可用性。
    static let maximumCustomColumns = 8

    /// 素材缩略图长边像素。
    static let thumbnailMaxPixelSize = 240

    /// 预览合成允许的最大宽度（像素）。
    static let previewMaxWidth = 1600

    /// 预览合成允许的最大高度（像素）。长截图纵拼时按比例收敛宽度。
    static let previewMaxHeight = 2600

    /// 预览时单张素材的解码长边。比最终预览尺寸略大，保证缩放后仍清晰。
    static let previewDecodeMaxPixelSize = 1800

    /// 预览防抖默认延迟（毫秒）。
    static let defaultPreviewDebounceMilliseconds = 120

    // MARK: 回调

    /// 素材增删或调序后回调（界面重建素材条带）。
    var onItemsChanged: (() -> Void)?

    /// 新预览合成完成（`nil` 表示空态或合成失败）。
    var onPreviewChanged: ((CGImage?) -> Void)?

    /// 后台合成开始 / 结束，界面据此显示进度状态。
    var onComposingChanged: ((Bool) -> Void)?

    // MARK: 状态

    private(set) var mode: ImageStudioMode

    private(set) var items: [ImageStudioItem] = []

    private(set) var previewImage: CGImage?

    private(set) var isComposingPreview = false

    // 拼图参数
    private(set) var layoutPreset: CollageLayoutPreset = .vertical
    private(set) var customColumnCount = 2
    private(set) var fillMode: CollageFillMode = .fill
    private(set) var outerPadding: Double = 24
    private(set) var spacing: Double = 8
    private(set) var cornerRadius: Double = 12
    private(set) var background: CollageBackground = .transparent

    // PDF 参数
    private(set) var pdfPageMode: PDFPageMode = .fitImage
    private(set) var pdfMargin: Double = 18
    private(set) var pdfQuality: PDFQualityPreset = .balanced

    // 私有状态
    private let previewDebounceMilliseconds: Int
    private var previewTask: Task<Void, Never>?
    private var previewGeneration: UInt64 = 0
    /// 素材展示序号：给直接传入的 `CGImage` 生成「图片 1/2/3…」。
    private var imageImportSequence = 0

    init(
        initialMode: ImageStudioMode = .collage,
        previewDebounceMilliseconds: Int = ImageStudioViewModel.defaultPreviewDebounceMilliseconds
    ) {
        self.mode = initialMode
        // 负数与 0 都表示「立即合成」，测试可注入极短延迟。
        self.previewDebounceMilliseconds = max(0, previewDebounceMilliseconds)
    }

    // MARK: - 素材增删

    /// 追加磁盘图片；返回实际导入数量。
    ///
    /// 缩略图在调用线程同步生成：导入动作发生在用户显式点击或拖拽之后，
    /// 这里只解码 ≤240px 的缩略图，耗时通常在毫秒级；真正的全图解码
    /// 全部推迟到预览 / 导出阶段。
    @discardableResult
    func addImageURLs(_ urls: [URL]) -> Int {
        guard items.count < Self.maximumItemCount else { return 0 }
        var added = 0
        for url in urls {
            guard items.count < Self.maximumItemCount else { break }
            guard let item = Self.makeItem(fromFileURL: url) else { continue }
            items.append(item)
            added += 1
        }
        if added > 0 {
            onItemsChanged?()
            schedulePreview()
        }
        return added
    }

    /// 追加内存位图；返回实际导入数量。
    @discardableResult
    func addImages(_ images: [CGImage]) -> Int {
        guard items.count < Self.maximumItemCount else { return 0 }
        var added = 0
        for image in images {
            guard items.count < Self.maximumItemCount else { break }
            guard image.width > 0, image.height > 0 else { continue }
            imageImportSequence += 1
            guard let thumbnail = Self.makeThumbnail(
                from: image,
                maxPixelSize: Self.thumbnailMaxPixelSize
            ) else {
                continue
            }
            items.append(ImageStudioItem(
                id: UUID(),
                source: .image(image),
                thumbnail: thumbnail,
                pixelWidth: image.width,
                pixelHeight: image.height,
                displayName: "图片 \(imageImportSequence)"
            ))
            added += 1
        }
        if added > 0 {
            onItemsChanged?()
            schedulePreview()
        }
        return added
    }

    /// 删除单张素材；越界索引安全忽略。
    func removeItem(at index: Int) {
        guard items.indices.contains(index) else { return }
        items.remove(at: index)
        onItemsChanged?()
        schedulePreview()
    }

    /// 按 id 删除素材。
    func removeItem(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        removeItem(at: index)
    }

    /// 清空全部素材。
    func clearItems() {
        guard !items.isEmpty else { return }
        items.removeAll()
        onItemsChanged?()
        schedulePreview()
    }

    /// 将素材从 `source` 移到 `destination`（越界自动收敛）。
    @discardableResult
    func moveItem(from source: Int, to destination: Int) -> Bool {
        guard items.indices.contains(source) else { return false }
        let clamped = min(max(destination, 0), items.count - 1)
        guard clamped != source else { return false }
        let item = items.remove(at: source)
        items.insert(item, at: clamped)
        onItemsChanged?()
        schedulePreview()
        return true
    }

    /// 按 id 前后移动 `offset` 位（负值前移）。
    @discardableResult
    func moveItem(id: UUID, by offset: Int) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        return moveItem(from: index, to: index + offset)
    }

    /// 素材在列表中的索引。
    func index(ofItem id: UUID) -> Int? {
        items.firstIndex(where: { $0.id == id })
    }

    // MARK: - 参数更新

    func setMode(_ newMode: ImageStudioMode) {
        guard mode != newMode else { return }
        mode = newMode
        schedulePreview()
    }

    func updateLayoutPreset(_ preset: CollageLayoutPreset) {
        guard layoutPreset != preset else { return }
        layoutPreset = preset
        schedulePreview()
    }

    func updateCustomColumnCount(_ count: Int) {
        let clamped = min(max(count, 1), Self.maximumCustomColumns)
        guard customColumnCount != clamped else { return }
        customColumnCount = clamped
        // 只有当前确实处于自定义布局时才需要重新合成。
        if layoutPreset == .custom {
            schedulePreview()
        }
    }

    func updateFillMode(_ newMode: CollageFillMode) {
        guard fillMode != newMode else { return }
        fillMode = newMode
        schedulePreview()
    }

    func updateOuterPadding(_ value: Double) {
        let clamped = Self.clamp(value, lower: 0, upper: 120)
        guard outerPadding != clamped else { return }
        outerPadding = clamped
        schedulePreview()
    }

    func updateSpacing(_ value: Double) {
        let clamped = Self.clamp(value, lower: 0, upper: 80)
        guard spacing != clamped else { return }
        spacing = clamped
        schedulePreview()
    }

    func updateCornerRadius(_ value: Double) {
        let clamped = Self.clamp(value, lower: 0, upper: 80)
        guard cornerRadius != clamped else { return }
        cornerRadius = clamped
        schedulePreview()
    }

    func updateBackground(_ newBackground: CollageBackground) {
        guard background != newBackground else { return }
        background = newBackground
        schedulePreview()
    }

    func updatePDFPageMode(_ newMode: PDFPageMode) {
        guard pdfPageMode != newMode else { return }
        pdfPageMode = newMode
        schedulePreview()
    }

    func updatePDFMargin(_ value: Double) {
        let clamped = Self.clamp(value, lower: 0, upper: 96)
        guard pdfMargin != clamped else { return }
        pdfMargin = clamped
        schedulePreview()
    }

    func updatePDFQuality(_ preset: PDFQualityPreset) {
        // 质量只影响导出编码，与预览画面无关，不触发重新合成。
        pdfQuality = preset
    }

    // MARK: - 派生信息

    /// 预计页数 / 拼图张数。
    var itemCount: Int { items.count }

    /// 是否有可导出的素材。
    var hasItems: Bool { !items.isEmpty }

    /// 素材清单名称（PDF 面板展示）。
    var itemDisplayNames: [String] { items.map(\.displayName) }

    // MARK: - 预览合成

    /// 立即排一次预览合成（用于素材导入完成后的首帧）。
    func refreshPreview() {
        schedulePreview()
    }

    /// 等待当前挂起的预览任务结束（测试与调试用）。
    func waitForPendingPreview() async {
        let task = previewTask
        await task?.value
    }

    private func schedulePreview() {
        previewGeneration &+= 1
        let generation = previewGeneration
        previewTask?.cancel()

        guard !items.isEmpty else {
            previewTask = nil
            setComposing(false)
            publishPreview(nil)
            return
        }

        let request = makePreviewRequest()
        setComposing(true)

        let debounce = previewImage == nil ? 0 : previewDebounceMilliseconds
        previewTask = Task { @MainActor [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce) * 1_000_000)
            }
            guard !Task.isCancelled else { return }

            // 纯计算放到后台：解码 + 合成在 6K 长图下可能占用数十毫秒，
            // 留在主线程会直接卡住滑块。
            let image = await Task.detached(priority: .userInitiated) {
                ImageStudioRenderEngine.render(request)
            }.value

            guard let self, !Task.isCancelled, self.previewGeneration == generation else {
                return
            }
            self.previewTask = nil
            self.setComposing(false)
            self.publishPreview(image)
        }
    }

    private func setComposing(_ composing: Bool) {
        guard isComposingPreview != composing else { return }
        isComposingPreview = composing
        onComposingChanged?(composing)
    }

    private func publishPreview(_ image: CGImage?) {
        previewImage = image
        onPreviewChanged?(image)
    }

    /// 生成预览请求：把布局参数与「按预览分辨率收敛后的目标宽度」固定下来。
    private func makePreviewRequest() -> ImageStudioRenderEngine.Request {
        switch mode {
        case .collage:
            let layout = resolvedLayout()
            let options = ImageCollageComposer.Options(
                layout: layout,
                outerPadding: outerPadding,
                spacing: spacing,
                itemCornerRadius: cornerRadius,
                backgroundColor: background.rgba,
                targetWidth: previewTargetWidth(for: layout),
                fillMode: fillMode.composerFillMode
            )
            return .collage(
                sources: items.map(\.renderSource),
                options: options,
                decodeMaxPixelSize: Self.previewDecodeMaxPixelSize
            )
        case .mergePDF:
            return .pdfFirstPage(
                source: items[0].renderSource,
                options: .init(
                    pageMode: pdfPageMode,
                    marginPoints: pdfMargin,
                    imageDPI: 144,
                    maxPixelSize: Self.previewMaxWidth
                )
            )
        }
    }

    /// 当前布局预设解析成合成器布局。
    private func resolvedLayout() -> ImageCollageComposer.Layout {
        layoutPreset.resolvedLayout(customColumns: customColumnCount)
    }

    /// 预览目标宽度：按自然尺寸等比收敛到预览上限，避免长截图纵拼把
    /// 输出撑到数万像素。返回 `nil` 表示无需指定（让合成器用自然宽度）。
    private func previewTargetWidth(for layout: ImageCollageComposer.Layout) -> Int? {
        guard let natural = naturalCanvasSize(for: layout) else { return nil }
        guard natural.width > 0, natural.height > 0 else { return nil }

        let widthFactor = CGFloat(Self.previewMaxWidth) / natural.width
        let heightFactor = CGFloat(Self.previewMaxHeight) / natural.height
        let factor = min(1, min(widthFactor, heightFactor))
        // 缩放幅度小于 0.5% 时不传 targetWidth，保留合成器的自然取整逻辑。
        guard factor < 0.995 else { return nil }
        return max(1, Int((natural.width * factor).rounded()))
    }

    /// 按当前参数估算「未缩放时」的画布尺寸（像素）。
    private func naturalCanvasSize(for layout: ImageCollageComposer.Layout) -> CGSize? {
        guard !items.isEmpty else { return nil }
        let padding = max(0, outerPadding)
        let gap = max(0, spacing)

        switch layout {
        case .vertical:
            guard let maxWidth = items.map(\.pixelWidth).max(), maxWidth > 0 else {
                return nil
            }
            let contentWidth = CGFloat(maxWidth)
            var height = padding * 2 + gap * CGFloat(max(0, items.count - 1))
            for item in items {
                guard item.pixelWidth > 0, item.pixelHeight > 0 else { return nil }
                let scaled = contentWidth * CGFloat(item.pixelHeight) / CGFloat(item.pixelWidth)
                height += max(1, scaled.rounded())
            }
            return CGSize(width: contentWidth + padding * 2, height: height)

        case .horizontal:
            guard let commonHeight = items.map(\.pixelHeight).max(), commonHeight > 0 else {
                return nil
            }
            var contentWidth: CGFloat = gap * CGFloat(max(0, items.count - 1))
            for item in items {
                guard item.pixelWidth > 0, item.pixelHeight > 0 else { return nil }
                let scaled = CGFloat(commonHeight) * CGFloat(item.pixelWidth) / CGFloat(item.pixelHeight)
                contentWidth += max(1, scaled.rounded())
            }
            return CGSize(
                width: contentWidth + padding * 2,
                height: CGFloat(commonHeight) + padding * 2
            )

        case let .grid(columns):
            guard columns >= 1,
                  let maxWidth = items.map(\.pixelWidth).max(),
                  maxWidth > 0 else {
                return nil
            }
            let cellWidth = CGFloat(maxWidth)
            var cellHeight: CGFloat = 1
            for item in items {
                guard item.pixelWidth > 0, item.pixelHeight > 0 else { return nil }
                let scaled = cellWidth * CGFloat(item.pixelHeight) / CGFloat(item.pixelWidth)
                cellHeight = max(cellHeight, max(1, scaled.rounded()))
            }
            let rows = (items.count + columns - 1) / columns
            let width = cellWidth * CGFloat(columns)
                + gap * CGFloat(columns - 1)
                + padding * 2
            let height = cellHeight * CGFloat(rows)
                + gap * CGFloat(max(0, rows - 1))
                + padding * 2
            return CGSize(width: width, height: height)
        }
    }

    // MARK: - 全分辨率输出

    /// 以原始分辨率合成当前拼图；空态或任一素材读取失败时返回 `nil`。
    ///
    /// 全分辨率合成只在「复制 / 保存」时发生。它会短暂地把所有原图解码
    /// 进内存，因此不做缓存，用完即释放。
    func composeFullResolutionCollage() async -> CGImage? {
        guard mode == .collage, !items.isEmpty else { return nil }
        let sources = items.map(\.renderSource)
        let options = ImageCollageComposer.Options(
            layout: resolvedLayout(),
            outerPadding: outerPadding,
            spacing: spacing,
            itemCornerRadius: cornerRadius,
            backgroundColor: background.rgba,
            targetWidth: nil,
            fillMode: fillMode.composerFillMode
        )
        return await Task.detached(priority: .userInitiated) {
            ImageStudioRenderEngine.render(.collage(
                sources: sources,
                options: options,
                decodeMaxPixelSize: nil
            ))
        }.value
    }

    /// 复制拼图到系统剪贴板（PNG）；空态或失败返回 `false`。
    ///
    /// 编码走 `SessionExporter` 的异步入口：先把全分辨率图编码成 PNG，
    /// 再回主线程写剪贴板，避免 6K 拼图在按钮回调里冻结界面。
    func copyCollageToPasteboard(backingScale: CGFloat = 2) async -> Bool {
        guard mode == .collage, !items.isEmpty else { return false }
        guard let image = await composeFullResolutionCollage() else { return false }
        guard !Task.isCancelled else { return false }
        let result = await SessionExporter.copyToPasteboardWithPNGAsync(
            image,
            backingScale: backingScale,
            includeLazyTIFF: true,
            enableLosslessOptimization: false
        )
        return result?.didCopy ?? false
    }

    /// 把拼图编码为指定格式的数据；空态或失败返回 `nil`。
    func encodeCollage(format: CollageExportFormat, backingScale: CGFloat = 2) async -> Data? {
        guard mode == .collage, !items.isEmpty else { return nil }
        guard let image = await composeFullResolutionCollage() else { return nil }
        let imageFormat = format.imageFormat
        let scale = backingScale
        return await Task.detached(priority: .userInitiated) {
            try? ImageEncoding.data(from: image, format: imageFormat, backingScale: scale)
        }.value
    }

    /// 把当前素材合并为多页 PDF；空态或任一步失败返回 `false`。
    ///
    /// 每张图一页，页序即素材顺序；页面模式、边距与压缩质量来自右侧面板。
    func exportPDF(to url: URL, imageDPI: Double = 144) async -> Bool {
        guard mode == .mergePDF, !items.isEmpty else { return false }
        let sources = items.map(\.renderSource)
        let options = PDFMergeOptions(
            pageMode: pdfPageMode,
            marginPoints: pdfMargin,
            imageDPI: imageDPI,
            jpegQuality: pdfQuality.jpegQuality
        )
        return await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return false }
            let images = sources.compactMap { ImageStudioRenderEngine.decodeFullImage($0) }
            // 任何一张读不出来都整体拒绝：静默少页比失败更糟。
            guard images.count == sources.count, !images.isEmpty else { return false }
            do {
                try PDFMergeExporter.exportPDF(images: images, to: url, options: options)
                return true
            } catch {
                return false
            }
        }.value
    }

    // MARK: - 释放

    /// 取消挂起任务并清空素材、预览与回调。
    ///
    /// 窗口关闭或面板 discard 时调用；调用后本对象不再持有任何位图，
    /// 配合 `IdleMemoryReclaimer` 可把空闲内存还给系统。
    func discard() {
        previewTask?.cancel()
        previewTask = nil
        previewGeneration &+= 1
        isComposingPreview = false
        items.removeAll()
        previewImage = nil
        onItemsChanged = nil
        onPreviewChanged = nil
        onComposingChanged = nil
    }

    // MARK: - 素材构造

    private static func makeItem(fromFileURL url: URL) -> ImageStudioItem? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }

        // 先从元数据读原始像素尺寸：不触发全图解码。
        var pixelWidth = 0
        var pixelHeight = 0
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any] {
            pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            // 方向 5...8 表示旋转 90°，宽高互换才是视觉尺寸。
            if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
               (5 ... 8).contains(orientation) {
                swap(&pixelWidth, &pixelHeight)
            }
        }

        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions
        ) else {
            return nil
        }
        if pixelWidth <= 0 || pixelHeight <= 0 {
            pixelWidth = thumbnail.width
            pixelHeight = thumbnail.height
        }

        let name = url.lastPathComponent
        return ImageStudioItem(
            id: UUID(),
            source: .fileURL(url),
            thumbnail: thumbnail,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            displayName: name.isEmpty ? "未命名图片" : name
        )
    }

    /// 把任意位图按长边等比缩到缩略图尺寸。
    ///
    /// `nonisolated`：后台合成引擎也需要在缩略解码路径复用它，
    /// 而本类型整体是 `@MainActor`。
    nonisolated static func makeThumbnail(from image: CGImage, maxPixelSize: Int) -> CGImage? {
        guard maxPixelSize > 0, image.width > 0, image.height > 0 else { return nil }
        let scale = min(
            1,
            CGFloat(maxPixelSize) / CGFloat(max(image.width, image.height))
        )
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard width != image.width || height != image.height else { return image }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ImageColorSpace.sRGB,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func clamp(_ value: Double, lower: Double, upper: Double) -> Double {
        guard value.isFinite else { return lower }
        return min(max(value, lower), upper)
    }
}

// MARK: - 后台合成引擎

/// 纯函数式合成引擎：只接收不可变请求快照，不接触任何界面状态。
///
/// 所有方法都可以在任意线程调用；请求本身是 `Sendable` 值类型，
/// 因此 `Task.detached` 不需要额外加锁或 actor 跳转。
enum ImageStudioRenderEngine {

    /// 一张源图：磁盘 URL 或内存位图。
    enum Source: Sendable {
        case fileURL(URL)
        case image(CGImage)
    }

    /// PDF 首屏模拟参数（用于右侧切到合并模式时的实时预览）。
    struct PDFPagePreviewOptions: Sendable {
        let pageMode: PDFPageMode
        let marginPoints: Double
        let imageDPI: Double
        let maxPixelSize: Int
    }

    /// 一次合成请求。
    enum Request: Sendable {
        /// 拼图：`decodeMaxPixelSize` 为 `nil` 时按原分辨率解码。
        case collage(
            sources: [Source],
            options: ImageCollageComposer.Options,
            decodeMaxPixelSize: Int?
        )

        /// 合并 PDF 的首页模拟：白纸 + 等比居中的第一张图。
        case pdfFirstPage(source: Source, options: PDFPagePreviewOptions)
    }

    /// 执行请求；任一素材无法解码时返回 `nil`（宁可提示失败也不静默少图）。
    static func render(_ request: Request) -> CGImage? {
        switch request {
        case let .collage(sources, options, decodeMaxPixelSize):
            guard !sources.isEmpty else { return nil }
            var images: [CGImage] = []
            images.reserveCapacity(sources.count)
            for source in sources {
                guard let image = decode(source, maxPixelSize: decodeMaxPixelSize) else {
                    return nil
                }
                images.append(image)
            }
            return ImageCollageComposer.compose(images: images, options: options)

        case let .pdfFirstPage(source, options):
            guard let image = decode(source, maxPixelSize: options.maxPixelSize) else {
                return nil
            }
            return renderPDFFirstPage(image: image, options: options)
        }
    }

    /// 全分辨率解码（导出路径使用）。
    static func decodeFullImage(_ source: Source) -> CGImage? {
        decode(source, maxPixelSize: nil)
    }

    // MARK: - 解码

    private static func decode(_ source: Source, maxPixelSize: Int?) -> CGImage? {
        switch source {
        case let .fileURL(url):
            return decodeFile(at: url, maxPixelSize: maxPixelSize)
        case let .image(image):
            guard let maxPixelSize,
                  max(image.width, image.height) > maxPixelSize else {
                return image
            }
            return ImageStudioViewModel.makeThumbnail(from: image, maxPixelSize: maxPixelSize)
        }
    }

    private static func decodeFile(at url: URL, maxPixelSize: Int?) -> CGImage? {
        // 与标注入口保持一致：安全作用域在本次读取内配平，
        // 并强制立即解码，避免作用域收回后拿到空白图。
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        if let maxPixelSize, maxPixelSize > 0 {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                return thumbnail
            }
        }

        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    // MARK: - PDF 首页预览

    /// 把第一张图铺到一张按 PDF 页面比例缩放的「白纸」上。
    ///
    /// 这不是导出结果本身，只是让用户在合并模式下看到「页面长什么样」：
    /// A4 模式固定 210×297 比例，原图模式按像素 ÷ DPI 还原物理页面。
    private static func renderPDFFirstPage(
        image: CGImage,
        options: PDFPagePreviewOptions
    ) -> CGImage? {
        let dpi = (options.imageDPI.isFinite && options.imageDPI > 0) ? options.imageDPI : 144
        let margin = (options.marginPoints.isFinite && options.marginPoints > 0)
            ? options.marginPoints
            : 0
        let pointScale = 72.0 / dpi
        let imageSize = CGSize(
            width: Double(image.width) * pointScale,
            height: Double(image.height) * pointScale
        )
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }

        let pageSize: CGSize
        let imageRectInPoints: CGRect
        switch options.pageMode {
        case .fitImage:
            pageSize = CGSize(
                width: imageSize.width + margin * 2,
                height: imageSize.height + margin * 2
            )
            imageRectInPoints = CGRect(
                x: margin,
                y: margin,
                width: imageSize.width,
                height: imageSize.height
            )
        case .a4Portrait, .a4Landscape:
            pageSize = options.pageMode == .a4Portrait
                ? PDFMergeExporter.a4PortraitSize
                : PDFMergeExporter.a4LandscapeSize
            let maxMargin = max(0, Double(min(pageSize.width, pageSize.height)) / 2 - 0.5)
            let effectiveMargin = min(margin, maxMargin)
            let contentWidth = Double(pageSize.width) - effectiveMargin * 2
            let contentHeight = Double(pageSize.height) - effectiveMargin * 2
            guard contentWidth > 0, contentHeight > 0 else { return nil }
            let scale = min(contentWidth / imageSize.width, contentHeight / imageSize.height)
            let drawWidth = imageSize.width * scale
            let drawHeight = imageSize.height * scale
            imageRectInPoints = CGRect(
                x: (Double(pageSize.width) - drawWidth) / 2,
                y: (Double(pageSize.height) - drawHeight) / 2,
                width: drawWidth,
                height: drawHeight
            )
        }

        guard pageSize.width > 0, pageSize.height > 0 else { return nil }

        // 页面等比缩到预览上限，长边不超过 maxPixelSize。
        let maxPixelSize = max(64, options.maxPixelSize)
        let previewScale = min(
            Double(maxPixelSize) / pageSize.width,
            Double(maxPixelSize) / pageSize.height
        )
        let canvasWidth = max(1, Int((pageSize.width * previewScale).rounded()))
        let canvasHeight = max(1, Int((pageSize.height * previewScale).rounded()))

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: ImageColorSpace.sRGB,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // PDF 页面按白纸显示，预览也铺白：透明 PNG 不会被误读成黑底。
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        context.interpolationQuality = .high
        let drawRect = CGRect(
            x: imageRectInPoints.minX * previewScale,
            y: imageRectInPoints.minY * previewScale,
            width: imageRectInPoints.width * previewScale,
            height: imageRectInPoints.height * previewScale
        )
        context.draw(image, in: drawRect)
        return context.makeImage()
    }
}
