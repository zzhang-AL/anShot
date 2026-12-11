//
//  ClipboardDomain.swift
//  AnShotCore
//
//  剪贴板与灵动暂存坞的纯领域模型、色值/链接分类器、隐私黑名单匹配与图片指纹。
//  零 AppKit / UI 依赖，可供 AnShotCore、AnShotCapture、AnShotAutomation 与 AnShotUI 共享。
//

import Foundation

// MARK: - 条目类型

/// 暂存坞 / 剪贴板历史里的资产类型。
public enum ClipboardItemKind: String, Codable, Equatable, Sendable, CaseIterable {
    /// 截图或剪贴板图片：只索引磁盘路径。
    case image
    /// 纯文本。
    case text
    /// `http://` / `https://` 链接。
    case link
    /// `#RGB` / `#RRGGBB` / `#RRGGBBAA` / `rgb(r,g,b)` 色值。
    case color
    /// 本地文件 URL 列表（只记路径，不拷贝文件）。
    case file
    /// 用户在暂存坞里手写的快速便签。
    case note


    /// 卡片上的 SF Symbol 小图标。
    public var symbolName: String {
        switch self {
        case .image: return "photo"
        case .text: return "text.alignleft"
        case .link: return "link"
        case .color: return "paintpalette"
        case .file: return "doc"
        case .note: return "note.text"
        }
    }
}

// MARK: - 自定义分组收藏

/// 暂存坞自定义收藏分组。
public struct ShelfCollection: Codable, Equatable, Sendable, Identifiable {

    /// 预设色板（清透易读，适配浅深两套主题）。
    public static let presetColors: [(name: String, hex: String)] = [
        ("晴空蓝", "#3B82F6"),
        ("翡翠绿", "#10B981"),
        ("琥珀橙", "#F59E0B"),
        ("紫罗兰", "#8B5CF6"),
        ("珊瑚红", "#EF4444"),
        ("清澈青", "#06B6D4"),
        ("樱花粉", "#EC4899"),
        ("石板灰", "#64748B"),
    ]

    public var id: UUID
    public var name: String
    /// 分组色标 HEX（如 `#3B82F6`）。
    public var colorHex: String
    /// 分组图标名（SF Symbols）。
    public var symbolName: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        colorHex: String = "#3B82F6",
        symbolName: String = "folder.fill",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.symbolName = symbolName
        self.createdAt = createdAt
    }

    public var rgbaColor: RGBAColor? {
        ClipboardColorParser.color(fromHex: colorHex)
    }
}

// MARK: - 存储保留策略与自检统计

/// 暂存坞历史保留与空间治理策略。
public struct ShelfRetentionPolicy: Equatable, Sendable {
    /// 历史保留时长（天）；`0` 表示永久保留。
    public var retentionDays: Int
    /// 最大存储条目数；`0` 表示不限。
    public var maximumEntries: Int
    /// 最大磁盘占用空间（字节）；`0` 表示不限。
    public var maximumStorageBytes: Int64
    /// 单张剪贴板图片缓存大小上限（字节）；`0` 表示不限。
    public var maximumImageBytes: Int64
    /// 自动清理与淘汰时是否保护置顶、收藏、已分组条目与便签。
    public var protectPinnedAndFavorites: Bool

    public static let defaultRetentionDays = 30
    public static let defaultMaximumEntries = 100
    public static let defaultMaximumStorageMB = 500
    public static let defaultMaximumImageSizeMB = 20

    public init(
        retentionDays: Int = ShelfRetentionPolicy.defaultRetentionDays,
        maximumEntries: Int = ShelfRetentionPolicy.defaultMaximumEntries,
        maximumStorageBytes: Int64 = Int64(ShelfRetentionPolicy.defaultMaximumStorageMB) * 1024 * 1024,
        maximumImageBytes: Int64 = Int64(ShelfRetentionPolicy.defaultMaximumImageSizeMB) * 1024 * 1024,
        protectPinnedAndFavorites: Bool = true
    ) {
        self.retentionDays = max(0, retentionDays)
        self.maximumEntries = max(0, maximumEntries)
        self.maximumStorageBytes = max(0, maximumStorageBytes)
        self.maximumImageBytes = max(0, maximumImageBytes)
        self.protectPinnedAndFavorites = protectPinnedAndFavorites
    }
}

/// 暂存坞存储健康度与磁盘占用统计。
public struct ShelfStorageStats: Equatable, Sendable {
    public let activeItemCount: Int
    public let pinnedCount: Int
    public let favoriteCount: Int
    public let collectionCount: Int
    public let trashCount: Int
    public let totalBytes: Int64
    public let orphanImageCount: Int
    public let missingFileItemCount: Int
    public let directory: URL

    public init(
        activeItemCount: Int,
        pinnedCount: Int,
        favoriteCount: Int,
        collectionCount: Int,
        trashCount: Int,
        totalBytes: Int64,
        orphanImageCount: Int,
        missingFileItemCount: Int,
        directory: URL
    ) {
        self.activeItemCount = activeItemCount
        self.pinnedCount = pinnedCount
        self.favoriteCount = favoriteCount
        self.collectionCount = collectionCount
        self.trashCount = trashCount
        self.totalBytes = totalBytes
        self.orphanImageCount = orphanImageCount
        self.missingFileItemCount = missingFileItemCount
        self.directory = directory
    }

    public static func formattedByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        return formatter.string(fromByteCount: max(0, bytes))
    }
}

/// 一键整理与自检的执行报告。
public struct ShelfOrganizeReport: Equatable, Sendable {
    public let expiredRemovedCount: Int
    public let limitEvictedCount: Int
    public let missingRemovedCount: Int
    public let orphanFilesRemovedCount: Int
    public let reclaimedBytes: Int64
    public let snapshotExpiresAt: Date

    /// 一键整理中合并移除的重复条目数。
    public let deduplicatedCount: Int

    public var totalCleanedItems: Int {
        expiredRemovedCount + limitEvictedCount + missingRemovedCount + deduplicatedCount
    }

    public init(
        expiredRemovedCount: Int,
        limitEvictedCount: Int,
        missingRemovedCount: Int,
        orphanFilesRemovedCount: Int,
        reclaimedBytes: Int64,
        snapshotExpiresAt: Date,
        deduplicatedCount: Int = 0
    ) {
        self.expiredRemovedCount = expiredRemovedCount
        self.limitEvictedCount = limitEvictedCount
        self.missingRemovedCount = missingRemovedCount
        self.orphanFilesRemovedCount = orphanFilesRemovedCount
        self.reclaimedBytes = reclaimedBytes
        self.snapshotExpiresAt = snapshotExpiresAt
        self.deduplicatedCount = deduplicatedCount
    }

    public var didCleanAnything: Bool {
        totalCleanedItems > 0 || orphanFilesRemovedCount > 0 || reclaimedBytes > 0
    }
}

// MARK: - 数据模型

/// 暂存坞中的一条剪贴板资产。
///
/// 纯值类型 + `Codable`：既能无损写进 JSON 索引，也能直接跨 actor 传递。
/// 模型里不出现 `CGImage` / `Data` 等重资产，图片只留 `imagePath`。
public struct ShelfClipboardItem: Codable, Equatable, Sendable, Identifiable {

    /// 稳定标识（去重置顶时保持不变，视图层可以放心拿它做选中态）。
    public var id: UUID

    /// 资产类型。
    public var kind: ClipboardItemKind

    /// 采集时间；重复复制同一内容时会刷新，用来把旧条目重新顶到最前。
    public var createdAt: Date

    /// 最近一次在暂存坞点击使用（粘贴/复制/拖出）的时间；用于「最近使用置前」排序。
    public var lastUsedAt: Date?

    /// 累计在暂存坞点击使用次数。
    public var useCount: Int

    /// 标题：文本是截断预览，链接是域名，色值是规范化 HEX，图片/文件是名称。
    public var title: String

    /// 纯文本正文（文本/链接/色值的原始字符串、便签全文）。
    public var textContent: String?

    /// 文件 URL 的绝对路径列表（只记路径）。
    public var fileURLs: [String]

    /// 图片文件的绝对路径（绝不内嵌图片数据）。
    public var imagePath: String?

    /// 图片原始字节的 SHA-256 指纹（小写 hex；入库时计算一次，用于精确内容去重）。
    public var imageContentHash: String?

    /// 图片 8×8 差值感知哈希（dHash；仅用于跨端同步重编码回环去重，不用于本地不同截图去重）。
    public var imagePerceptualHash: UInt64?

    /// 图片像素宽度（仅元数据，用于生成可读标题与跨端宽高比校验）。
    public var imagePixelWidth: Int?

    /// 图片像素高度（仅元数据，用于生成可读标题与跨端宽高比校验）。
    public var imagePixelHeight: Int?

    /// 规范化后的色值（`#RRGGBB` 或 `#RRGGBBAA`）。
    public var colorHex: String?

    /// 采集时前台应用名（可为空）。
    public var sourceAppName: String?

    /// 用户自定义标签。
    public var tags: [String]

    /// 是否置顶（置顶条目始终排在最前，且默认不被容量上限淘汰）。
    public var isPinned: Bool

    /// 是否已收藏（星标，支持按收藏筛选，且默认受自动清理保护）。
    public var isFavorite: Bool

    /// 所属自定义收藏分组的 ID 列表（一条内容可归属多个分组）。
    public var collectionIDs: [UUID]

    /// 是否位于回收站队列。
    public var isTrash: Bool

    public init(
        id: UUID = UUID(),
        kind: ClipboardItemKind,
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        useCount: Int = 0,
        title: String,
        textContent: String? = nil,
        fileURLs: [String] = [],
        imagePath: String? = nil,
        imageContentHash: String? = nil,
        imagePerceptualHash: UInt64? = nil,
        imagePixelWidth: Int? = nil,
        imagePixelHeight: Int? = nil,
        colorHex: String? = nil,
        sourceAppName: String? = nil,
        tags: [String] = [],
        isPinned: Bool = false,
        isFavorite: Bool = false,
        collectionIDs: [UUID] = [],
        isTrash: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.useCount = max(0, useCount)
        self.title = title
        self.textContent = textContent
        self.fileURLs = fileURLs
        self.imagePath = imagePath
        self.imageContentHash = imageContentHash
        self.imagePerceptualHash = imagePerceptualHash
        self.imagePixelWidth = imagePixelWidth
        self.imagePixelHeight = imagePixelHeight
        self.colorHex = colorHex
        self.sourceAppName = sourceAppName
        self.tags = tags
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.collectionIDs = collectionIDs
        self.isTrash = isTrash
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case createdAt
        case lastUsedAt
        case useCount
        case title
        case textContent
        case fileURLs
        case imagePath
        case imageContentHash
        case imagePerceptualHash
        case imagePixelWidth
        case imagePixelHeight
        case colorHex
        case sourceAppName
        case tags
        case isPinned
        case isFavorite
        case collectionIDs
        case isTrash
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(ClipboardItemKind.self, forKey: .kind)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        title = try container.decode(String.self, forKey: .title)
        textContent = try container.decodeIfPresent(String.self, forKey: .textContent)
        fileURLs = try container.decodeIfPresent([String].self, forKey: .fileURLs) ?? []
        imagePath = try container.decodeIfPresent(String.self, forKey: .imagePath)
        imageContentHash = try container.decodeIfPresent(String.self, forKey: .imageContentHash)
        imagePerceptualHash = try container.decodeIfPresent(UInt64.self, forKey: .imagePerceptualHash)
        imagePixelWidth = try container.decodeIfPresent(Int.self, forKey: .imagePixelWidth)
        imagePixelHeight = try container.decodeIfPresent(Int.self, forKey: .imagePixelHeight)
        colorHex = try container.decodeIfPresent(String.self, forKey: .colorHex)
        sourceAppName = try container.decodeIfPresent(String.self, forKey: .sourceAppName)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        collectionIDs = try container.decodeIfPresent([UUID].self, forKey: .collectionIDs) ?? []
        isTrash = try container.decodeIfPresent(Bool.self, forKey: .isTrash) ?? false
    }

    /// 有效排序活动时间：最近点击使用时间与采集时间取较新者，确保最近点击或刚复制的内容始终排在前面。
    public var lastActivityAt: Date {
        if let lastUsedAt, lastUsedAt > createdAt {
            return lastUsedAt
        }
        return createdAt
    }

    // MARK: 派生信息

    /// 卡片标题：优先使用显式标题，缺失时按类型兜底。
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch kind {
        case .image: return "图片"
        case .file:
            return fileURLs.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "文件"
        case .color: return colorHex ?? "色值"
        case .link: return linkDomain ?? "链接"
        case .text, .note: return Self.previewTitle(for: textContent ?? "")
        }
    }

    /// 链接的域名副标题（去掉 `www.`）。
    public var linkDomain: String? {
        guard kind == .link else { return nil }
        let raw = textContent ?? title
        return ClipboardTextClassifier.domain(from: raw)
    }

    /// 色值解析结果，供色卡渲染真实颜色。
    public var colorValue: RGBAColor? {
        guard let colorHex else { return nil }
        return ClipboardColorParser.color(fromHex: colorHex)
    }

    /// 文件名列表（不含完整路径）。
    public var fileNames: [String] {
        fileURLs.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    /// 图片文件 URL。
    public var imageURL: URL? {
        imagePath.map { URL(fileURLWithPath: $0) }
    }

    /// 统一换行符并裁剪首尾空白，确保跨 macOS / Android / iOS 文本去重口径一致。
    public static func normalizedText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 判断标题是否为自动落盘生成的 UUID 文件名（如 `1A270B71-...png` 或 `sync-...jpg`）。
    public static func isGeneratedUUIDImageTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let stem = URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
        let candidate = stem.hasPrefix("sync-") ? String(stem.dropFirst(5)) : stem
        return UUID(uuidString: candidate) != nil
    }

    /// 判断两张图片在跨端重编码（如 PNG ↔ JPEG 压缩）后是否仍为同一张图片。
    ///
    /// 仅在跨端同步入库时调用，要求宽高比差异 ≤ 5% 且 64-bit dHash 汉明距离 ≤ 阈值，
    /// 避免误伤本地连续截取的两张相似界面截图。
    public static func isPerceptuallySameImage(
        hash1: UInt64?,
        width1: Int?,
        height1: Int?,
        hash2: UInt64?,
        width2: Int?,
        height2: Int?,
        maxHammingDistance: Int = 2
    ) -> Bool {
        guard let h1 = hash1, let h2 = hash2 else { return false }
        if let w1 = width1, let ht1 = height1, let w2 = width2, let ht2 = height2,
           w1 > 0, ht1 > 0, w2 > 0, ht2 > 0
        {
            let r1 = Double(w1) / Double(ht1)
            let r2 = Double(w2) / Double(ht2)
            let maxR = max(r1, r2)
            if maxR > 0, abs(r1 - r2) / maxR > 0.05 {
                return false
            }
        }
        return (h1 ^ h2).nonzeroBitCount <= maxHammingDistance
    }

    /// 内容指纹：用于「相同内容去重置顶」与跨端同步二次去重。
    ///
    /// 图片优先按入库时一次性算好的内容 SHA-256 区分（无盘 I/O，彻底消除同图不同路径导致的双份），
    /// 缺失哈希的旧条目回退到路径；文本类统一规范化换行与首尾空白。
    public var contentSignature: String {
        switch kind {
        case .image:
            if let hash = imageContentHash, !hash.isEmpty {
                return "image-sha256:" + hash
            }
            return "image:" + (imagePath ?? id.uuidString)
        case .file:
            return "file:" + fileURLs.joined(separator: "\u{1F}")
        case .color:
            let raw = colorHex ?? textContent ?? title
            return "color:" + Self.normalizedText(raw).uppercased()
        case .link:
            return "link:" + Self.normalizedText(textContent ?? title)
        case .note:
            return "note:" + Self.normalizedText(textContent ?? "")
        case .text:
            return "text:" + Self.normalizedText(textContent ?? title)
        }
    }

    /// 实时筛选用的可搜索文本（标题 / 正文 / 色值 / 域名 / 文件名 / 标签 / 来源）。
    public var searchableText: String {
        var parts: [String] = [title]
        if let textContent { parts.append(textContent) }
        if let colorHex { parts.append(colorHex) }
        if let linkDomain { parts.append(linkDomain) }
        if let sourceAppName { parts.append(sourceAppName) }
        parts.append(contentsOf: fileNames)
        parts.append(contentsOf: tags)
        return parts.joined(separator: "\n").lowercased()
    }

    /// 把多行文本折叠成单行预览并截断。
    ///
    /// 正文永远保留全文，只有 `title` 截断——列表一眼扫过需要的是
    /// 「这是哪一条」，不是「完整内容」。
    public static func previewTitle(for text: String, maxLength: Int = 80) -> String {
        let collapsed =
            text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}

// MARK: - 色值解析

/// 一次成功的色值识别结果。
public struct ClipboardColorMatch: Equatable, Sendable {
    /// 规范化 HEX：不透明为 `#RRGGBB`，带透明度为 `#RRGGBBAA`（大写）。
    public let hex: String
    /// 解析后的 sRGB 分量（0…1）。
    public let color: RGBAColor

    public init(hex: String, color: RGBAColor) {
        self.hex = hex
        self.color = color
    }
}

/// 剪贴板色值解析器。
///
/// 只接受**整串恰好是色值**的文本（前后允许空白），避免把「见 #FF0000
/// 那一行」之类的正文误判成色值。
public enum ClipboardColorParser {

    /// 解析 `#RGB` / `#RGBA` / `#RRGGBB` / `#RRGGBBAA` / `rgb(r,g,b)` / `rgba(r,g,b,a)`。
    public static func parse(_ raw: String) -> ClipboardColorMatch? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") {
            return parseHex(trimmed)
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(") {
            return parseRGBFunction(trimmed)
        }
        return nil
    }

    /// 从已规范化的 HEX 还原 `RGBAColor`（色卡渲染用）。
    public static func color(fromHex hex: String) -> RGBAColor? {
        guard let match = parse(hex.hasPrefix("#") ? hex : "#" + hex) else { return nil }
        // 只信任 6 / 8 位的规范化结果；3 / 4 位会在 parse 内部展开。
        return match.color
    }

    /// 把 `RGBAColor` 写成 HEX 字符串。
    ///
    /// - Parameter includeAlpha: 传 `nil` 时仅在 alpha < 1 时附加两位透明度。
    public static func hexString(from color: RGBAColor, includeAlpha: Bool? = nil) -> String {
        let byte: (Double) -> Int = { value in
            Int((min(max(value, 0), 1) * 255).rounded())
        }
        let r = byte(color.r)
        let g = byte(color.g)
        let b = byte(color.b)
        let a = byte(color.a)
        let showsAlpha = includeAlpha ?? (color.a < 1)
        let base = String(format: "#%02X%02X%02X", r, g, b)
        return showsAlpha ? base + String(format: "%02X", a) : base
    }

    // MARK: 内部解析

    private static func parseHex(_ text: String) -> ClipboardColorMatch? {
        let body = Array(text.dropFirst())
        guard !body.isEmpty, body.count == 3 || body.count == 4 || body.count == 6 || body.count == 8 else {
            return nil
        }
        var nibbles: [UInt8] = []
        nibbles.reserveCapacity(body.count)
        for character in body {
            guard let value = nibbleValue(character) else { return nil }
            nibbles.append(value)
        }

        let hasAlpha = body.count == 4 || body.count == 8
        let bytes: [UInt8]
        if body.count == 3 || body.count == 4 {
            // 简写逐位复制：`#34C` → `0x33 0x44 0xCC`。
            bytes = nibbles.map { $0 * 17 }
        } else {
            bytes = stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] * 16 + nibbles[$0 + 1] }
        }

        return makeMatch(red: bytes[0], green: bytes[1], blue: bytes[2], alpha: hasAlpha ? bytes[3] : 255)
    }

    private static func parseRGBFunction(_ text: String) -> ClipboardColorMatch? {
        guard let open = text.firstIndex(of: "("),
            let close = text.lastIndex(of: ")"),
            close > open
        else { return nil }
        let tail = text[text.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard tail.isEmpty else { return nil }

        let inner = text[text.index(after: open)..<close]
        let parts =
            inner
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3 || parts.count == 4 else { return nil }

        guard let red = rgbComponent(parts[0]),
            let green = rgbComponent(parts[1]),
            let blue = rgbComponent(parts[2])
        else { return nil }

        var alpha: UInt8 = 255
        if parts.count == 4 {
            guard let value = alphaComponent(parts[3]) else { return nil }
            alpha = value
        }
        return makeMatch(red: red, green: green, blue: blue, alpha: alpha)
    }

    private static func makeMatch(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) -> ClipboardColorMatch {
        let hex =
            String(format: "#%02X%02X%02X", red, green, blue)
            + (alpha < 255 ? String(format: "%02X", alpha) : "")
        return ClipboardColorMatch(
            hex: hex,
            color: RGBAColor(
                r: Double(red) / 255,
                g: Double(green) / 255,
                b: Double(blue) / 255,
                a: Double(alpha) / 255
            )
        )
    }

    /// 解析 0…255 的整数或 0…100% 的百分比分量。
    private static func rgbComponent(_ raw: String) -> UInt8? {
        if raw.hasSuffix("%") {
            guard let percent = Double(raw.dropLast()), percent.isFinite,
                percent >= 0, percent <= 100
            else { return nil }
            return UInt8((percent / 100 * 255).rounded())
        }
        guard let value = Double(raw), value.isFinite, value >= 0, value <= 255 else { return nil }
        return UInt8(value.rounded())
    }

    /// alpha 分量：`0.5` / `50%` / 整数 0…255 三种写法都接受。
    private static func alphaComponent(_ raw: String) -> UInt8? {
        if raw.hasSuffix("%") {
            guard let percent = Double(raw.dropLast()), percent.isFinite,
                percent >= 0, percent <= 100
            else { return nil }
            return UInt8((percent / 100 * 255).rounded())
        }
        guard let value = Double(raw), value.isFinite, value >= 0 else { return nil }
        if value <= 1 {
            return UInt8((value * 255).rounded())
        }
        guard value <= 255 else { return nil }
        return UInt8(value.rounded())
    }

    private static func nibbleValue(_ character: Character) -> UInt8? {
        guard let scalar = character.unicodeScalars.first,
            character.unicodeScalars.count == 1
        else { return nil }
        switch scalar.value {
        case 48...57: return UInt8(scalar.value - 48)  // 0-9
        case 65...70: return UInt8(scalar.value - 55)  // A-F
        case 97...102: return UInt8(scalar.value - 87)  // a-f
        default: return nil
        }
    }
}

// MARK: - 链接识别

/// 一次成功的链接识别结果。
public struct ClipboardLinkMatch: Equatable, Sendable {
    public let url: URL
    public let absoluteString: String
    /// 去掉 `www.` 的域名副标题。
    public let domain: String

    public init(url: URL, absoluteString: String, domain: String) {
        self.url = url
        self.absoluteString = absoluteString
        self.domain = domain
    }
}

/// 剪贴板文本分类器（链接 / 色值 / 纯文本）。
public enum ClipboardTextClassifier {

    /// 仅在整串是 `http(s)://` 链接时返回匹配。
    public static func linkMatch(in raw: String) -> ClipboardLinkMatch? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
        else { return nil }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        guard let url = URL(string: trimmed),
            let host = url.host,
            !host.isEmpty,
            host.contains(".")
        else { return nil }
        return ClipboardLinkMatch(
            url: url,
            absoluteString: trimmed,
            domain: domain(fromHost: host)
        )
    }

    /// 从任意文本里提取链接域名（失配返回 nil）。
    public static func domain(from raw: String) -> String? {
        linkMatch(in: raw)?.domain
    }

    /// 规整主机名：小写、去掉 `www.` 前缀与末尾的点。
    public static func domain(fromHost host: String) -> String {
        var result = host.lowercased()
        if result.hasPrefix("www.") {
            result.removeFirst(4)
        }
        if result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }
}

// MARK: - 前台应用上下文与隐私黑名单

/// 采集瞬间的前台应用信息（隐私黑名单的匹配输入）。
public struct ClipboardForegroundContext: Equatable, Sendable {
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?

    public init(appName: String? = nil, bundleIdentifier: String? = nil, windowTitle: String? = nil) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
    }

    public static let empty = ClipboardForegroundContext()

}

/// 隐私窗口黑名单匹配器。
///
/// 默认内置主流密码管理器的关键词，用户可追加自定义关键词（例如 `Adobe`
/// 屏蔽全家桶）。匹配是**大小写不敏感的子串匹配**，作用于前台应用名、
/// BundleID 与窗口标题三者；任一命中即拒绝记录。
public struct ClipboardBlacklistMatcher: Equatable, Sendable {

    /// 内置敏感应用关键词。
    public static let defaultKeywords: [String] = [
        "1Password",
        "Bitwarden",
        "KeePassXC",
        "Passwords",
        "密码",
        "Keychain Access",
        "钥匙串访问",
    ]

    /// 用户自定义关键词（会在默认列表之后参与匹配）。
    public let customKeywords: [String]

    public init(customKeywords: [String] = []) {
        self.customKeywords = customKeywords
    }

    /// 实际参与匹配的关键词：默认列表 + 自定义，去空白、大小写去重。
    public var keywords: [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(Self.defaultKeywords.count + customKeywords.count)
        for keyword in Self.defaultKeywords + customKeywords {
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// 返回命中的关键词（用于诊断）；未命中返回 nil。
    public func firstMatchedKeyword(
        appName: String?,
        bundleIdentifier: String?,
        windowTitle: String?
    ) -> String? {
        let candidates = [appName, bundleIdentifier, windowTitle]
            .compactMap { $0?.lowercased() }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return nil }
        for keyword in keywords {
            let lowered = keyword.lowercased()
            if candidates.contains(where: { $0.contains(lowered) }) {
                return keyword
            }
        }
        return nil
    }

    /// 是否命中黑名单。
    public func isBlocked(
        appName: String?,
        bundleIdentifier: String?,
        windowTitle: String?
    ) -> Bool {
        firstMatchedKeyword(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle
        ) != nil
    }
}

// MARK: - 图片内容指纹

/// 图片内容指纹（入库时一次性计算，不驻留图片字节）。
public struct ShelfImageFingerprint: Equatable, Sendable {
    /// 原始文件字节的 SHA-256（小写 hex，用于精确去重）。
    public let sha256: String
    /// 9×8 灰度差值感知哈希（64-bit dHash，仅用于跨端同步重编码回环去重）。
    public let perceptualHash: UInt64?
    /// 像素宽度（已考虑 EXIF 方向）。
    public let pixelWidth: Int
    /// 像素高度（已考虑 EXIF 方向）。
    public let pixelHeight: Int

    public init(sha256: String, perceptualHash: UInt64?, pixelWidth: Int, pixelHeight: Int) {
        self.sha256 = sha256
        self.perceptualHash = perceptualHash
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}
