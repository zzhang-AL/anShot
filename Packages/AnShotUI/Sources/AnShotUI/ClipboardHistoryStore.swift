//
//  ClipboardHistoryStore.swift
//  AnShotUI
//
//  轻量剪贴板历史：资产分类、索引持久化、隐私窗口黑名单与一键回写。
//
//  ── 为什么不保存图片本体 ─────────────────────────────────────
//
//  剪贴板历史最容易失控的地方不是条目数量，而是像素体积：一张 6K 截图
//  的 PNG 动辄二十多 MB，一百条就是几个 GB，全部塞进 JSON 更是灾难——
//  索引文件会被撑到无法增量读写，解码一次就制造一次内存尖峰。
//
//  因此本存储只做「索引」：
//    * 图片类条目仅保存**磁盘文件路径**（剪贴板里的像素会先落成
//      `images/<uuid>.png` 小副本），JSON 里永远只有几十字节的路径；
//    * 文件类条目只记录路径与文件名，绝不复制用户的大文件；
//    * 文本超过预览长度时，`title` 截断成预览，`textContent` 保留全文。
//
//  ── 低功耗轮询纪律 ──────────────────────────────────────────
//
//  `NSPasteboard` 没有变更通知，只能轮询 `changeCount`。真正的成本不在
//  读计数器，而在「读内容」：`data(forType:)`、`readObjects` 会触发跨进程
//  取数与解码。因此 `pollNow()` 的第一行永远是比较 `changeCount`，
//  未变化时直接返回——0 分配、0 I/O、0% CPU；只有计数器变了才碰内容。
//
//  ── 隐私窗口黑名单 ──────────────────────────────────────────
//
//  密码管理器复制的主密码、验证码是剪贴板历史里最敏感的数据。默认内置
//  主流密码管理器（1Password / Bitwarden / KeePassXC / 系统密码 / 钥匙串）
//  的关键词，并支持用户自定义关键词（大小写不敏感的子串匹配，作用于前台
//  应用名 / BundleID / 窗口标题）。命中黑名单时**连剪贴板内容都不读**，
//  直接静默跳过，确保敏感数据不进入内存、不落盘。
//
//  ── 自触发防护 ──────────────────────────────────────────────
//
//  从暂存坞点「复制」会改写剪贴板，轮询随后会把它当成一次新的复制。
//  写完后立即把 `lastChangeCount` 对齐到新的 `changeCount`，这条回路
//  就被彻底切断；去重置顶则是第二道保险。
//

import AnShotCore
import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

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

    /// 顶栏筛选胶囊与卡片角标使用的中文名。
    @MainActor
    public var displayName: String {
        switch self {
        case .image: return L("shelf.kind.image", fallback: "图片")
        case .text: return L("shelf.kind.text", fallback: "文本")
        case .link: return L("shelf.kind.link", fallback: "链接")
        case .color: return L("shelf.kind.color", fallback: "色值")
        case .file: return L("shelf.kind.file", fallback: "文件")
        case .note: return L("shelf.kind.note", fallback: "便签")
        }
    }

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

    /// 当前前台应用。窗口标题依赖辅助功能权限，默认留空；
    /// 调用方可通过 `foregroundProvider` 注入更完整的信息。
    @MainActor
    public static var current: ClipboardForegroundContext {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .empty }
        return ClipboardForegroundContext(
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )
    }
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

// MARK: - 剪贴板历史存储

/// 轻量剪贴板历史存储（主线程独占）。
///
/// 设计约束：
/// * 轮询只比较 `changeCount`，未变化时不碰剪贴板内容、不碰磁盘；
/// * 任何变更都同步写索引（上限 100 条，单次写入 < 几十 KB）；
/// * 图片只索引路径，绝不把像素塞进 JSON。
@MainActor
public final class ClipboardHistoryStore {

    // MARK: 常量

    public static let defaultMaximumEntries = 100
    public static let defaultMaximumTrashEntries = 40
    public static let defaultPollInterval: TimeInterval = 0.8
    public static let maximumPreviewLength = 80

    private static let indexFileName = "index.json"
    private static let imagesDirectoryName = "images"
    private static let thumbnailsDirectoryName = "thumbs"
    private static let undoSnapshotDirectoryName = ".undo-snapshot"
    private static let undoSnapshotLifetime: TimeInterval = 300
    private static let knownTagsDefaultsKey = "clipboardHistory.knownTags"

    /// 内部静默替换系统剪贴板内容（例如后台无损 PNG 精压替换）时发出的通知，
    /// 供正在轮询系统剪贴板的存储实例立即对齐 `lastChangeCount`，切断二次采集回环。
    public static let didSilentlyReplacePasteboardNotification = Notification.Name(
        "com.anshot.pasteboardDidSilentlyReplace"
    )

    // MARK: 配置

    /// 索引与图片副本的根目录（支持通过 `migrateStorage(to:)` 动态迁移）。
    public private(set) var directory: URL

    /// 历史保留、条目数量、磁盘空间与单图上限策略（可由设置页动态更新）。
    public var policy: ShelfRetentionPolicy {
        didSet {
            maximumEntries = policy.maximumEntries
        }
    }

    /// 条目上限：置顶、收藏、分组与便签优先保留，其余按时间淘汰进回收站（`0` 表示不限）。
    public private(set) var maximumEntries: Int

    /// 回收站上限。
    public let maximumTrashEntries: Int

    private let defaults: UserDefaults
    private let pasteboard: NSPasteboard
    private let fileManager: FileManager
    private let foregroundProvider: @MainActor () -> ClipboardForegroundContext
    private let clock: @MainActor () -> Date
    private var pollInterval: TimeInterval

    private var imagesDirectory: URL {
        directory.appendingPathComponent(Self.imagesDirectoryName, isDirectory: true)
    }

    /// 暂存坞轻量磁盘缩略图目录（320px JPEG，每张约 15–25 KB；避免每次展开重新解码数 MB 原图）。
    public var thumbnailsDirectory: URL {
        directory.appendingPathComponent(Self.thumbnailsDirectoryName, isDirectory: true)
    }

    /// 返回指定条目对应的磁盘缩略图缓存路径。
    public func diskThumbnailURL(for itemID: UUID) -> URL {
        thumbnailsDirectory.appendingPathComponent("\(itemID.uuidString).jpg")
    }

    private var indexURL: URL {
        directory.appendingPathComponent(Self.indexFileName)
    }

    private var undoSnapshotRootURL: URL {
        directory.appendingPathComponent(Self.undoSnapshotDirectoryName, isDirectory: true)
    }

    // MARK: 状态

    /// 当前条目，按最近活动时间倒序（最新使用/最新采集在前）。
    public private(set) var items: [ShelfClipboardItem] = []

    /// 回收站队列（`isTrash == true`）。
    public private(set) var trash: [ShelfClipboardItem] = []

    /// 用户自定义收藏分组目录。
    public private(set) var collections: [ShelfCollection] = []

    /// 最近一次读写错误（界面用于提示，不打断流程）。
    public private(set) var lastError: String?

    /// 用户自定义标签目录（跨清空保留，存于注入的 `UserDefaults`）。
    public private(set) var knownTags: [String] = []

    /// 一键整理 5 分钟撤回快照。
    private struct OrganizeUndoSnapshot {
        let items: [ShelfClipboardItem]
        let trash: [ShelfClipboardItem]
        let collections: [ShelfCollection]
        let knownTags: [String]
        let stagedFiles: [(original: URL, backup: URL)]
        let backupDirectory: URL
        let expiresAt: Date
    }

    private var lastOrganizeUndoSnapshot: OrganizeUndoSnapshot?

    /// 当前是否存在仍处于 5 分钟有效期内的整理撤回快照。
    public var canUndoLastOrganize: Bool {
        guard let snapshot = lastOrganizeUndoSnapshot else { return false }
        return clock() < snapshot.expiresAt
    }

    /// 整理撤回快照到期时间（无效时为 nil）。
    public var undoOrganizeExpiresAt: Date? {
        guard canUndoLastOrganize else { return nil }
        return lastOrganizeUndoSnapshot?.expiresAt
    }

    /// 隐私黑名单匹配器；控制器会按偏好实时替换。
    public var blacklistMatcher: ClipboardBlacklistMatcher

    /// 数据变化回调（控制器据此刷新暂存坞卡片）。
    public var onChange: (@MainActor () -> Void)?

    /// 本地新增或更新条目回调（专供多端同步引擎实时上行推送，远端同步入库绝不触发）。
    public var onLocalItemUpserted: (@MainActor (ShelfClipboardItem) -> Void)?

    /// 本地删除条目回调（专供多端同步引擎同步删除，远端删除绝不触发）。
    public var onLocalItemDeleted: (@MainActor (UUID) -> Void)?

    /// 是否正在轮询剪贴板。
    public private(set) var isMonitoring = false

    /// 上次读到的 `changeCount`；写入剪贴板后立即对齐，切断自触发回路。
    public private(set) var lastChangeCount: Int = 0

    /// 数据变更单调递增版本号（供 UI 视图 O(1) 判断是否需要重建卡片树，替代全量拼接 contentSignature）。
    public private(set) var revision: UInt64 = 0

    /// 单条文本内容持久化体积上限（512 KiB），防止复制超大日志导致 index.json 膨胀。
    public static let maximumStoredTextBytes = 512 * 1024

    /// 受管图片目录字节数与索引体积的增量缓存（nil 表示尚未扫描或已失效）。
    private var cachedManagedImageBytes: Int64?
    private var cachedIndexBytes: Int64?

    /// 复制图片回剪贴板时的零内存按需 TIFF 提供器。
    private var lazyTIFFProvider: ClipboardLazyTIFFProvider?

    private var pollTimer: Timer?
    private var silentPasteboardObserver: NSObjectProtocol?

    // MARK: 初始化

    /// - Parameters:
    ///   - directory: 索引与图片副本周转目录（测试注入独立临时目录）。
    ///   - maximumEntries: 条目上限（默认 100；传 0 表示不限）。
    ///   - maximumTrashEntries: 回收站上限。
    ///   - policy: 完整保留与容量策略（为 nil 时按 `maximumEntries` 构造默认策略）。
    ///   - userDefaults: 标签目录等偏好载体（测试注入独立 suite）。
    ///   - pasteboard: 目标剪贴板（测试注入私有剪贴板，避免污染系统剪贴板）。
    ///   - pollInterval: 轮询节拍（默认 0.8s）。
    ///   - blacklistKeywords: 额外的隐私黑名单关键词。
    ///   - fileManager: 便于测试注入。
    ///   - foregroundProvider: 前台应用信息提供者（测试注入固定上下文）。
    ///   - clock: 时间源（测试注入固定时间，保证去重与排序可断言）。
    ///   - automaticallyStartsMonitoring: 是否在初始化后立即开始轮询。
    public init(
        directory: URL = ClipboardHistoryStore.defaultDirectory(),
        maximumEntries: Int = ClipboardHistoryStore.defaultMaximumEntries,
        maximumTrashEntries: Int = ClipboardHistoryStore.defaultMaximumTrashEntries,
        policy: ShelfRetentionPolicy? = nil,
        userDefaults: UserDefaults = .standard,
        pasteboard: NSPasteboard = .general,
        pollInterval: TimeInterval = ClipboardHistoryStore.defaultPollInterval,
        blacklistKeywords: [String] = [],
        fileManager: FileManager = .default,
        foregroundProvider: @escaping @MainActor () -> ClipboardForegroundContext = { .current },
        clock: @escaping @MainActor () -> Date = { Date() },
        automaticallyStartsMonitoring: Bool = false
    ) {
        self.directory = directory
        let resolvedPolicy = policy ?? ShelfRetentionPolicy(maximumEntries: max(0, maximumEntries))
        self.policy = resolvedPolicy
        self.maximumEntries = resolvedPolicy.maximumEntries
        self.maximumTrashEntries = max(0, maximumTrashEntries)
        self.defaults = userDefaults
        self.pasteboard = pasteboard
        self.pollInterval = max(0.1, pollInterval)
        self.blacklistMatcher = ClipboardBlacklistMatcher(customKeywords: blacklistKeywords)
        self.fileManager = fileManager
        self.foregroundProvider = foregroundProvider
        self.clock = clock
        self.lastChangeCount = pasteboard.changeCount
        self.knownTags = Self.normalizedTags(userDefaults.stringArray(forKey: Self.knownTagsDefaultsKey) ?? [])
        reloadFromDisk()
        cleanupExpiredUndoSnapshots()
        if automaticallyStartsMonitoring {
            startMonitoring()
        }
    }

    isolated deinit {
        pollTimer?.invalidate()
        lazyTIFFProvider = nil
        if let silentPasteboardObserver {
            NotificationCenter.default.removeObserver(silentPasteboardObserver)
        }
    }

    // MARK: 默认目录

    /// 默认存储目录：`~/Library/Application Support/anShot/clipboard-history/`。
    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base =
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return
            base
            .appendingPathComponent("anShot", isDirectory: true)
            .appendingPathComponent("clipboard-history", isDirectory: true)
    }

    // MARK: 轮询

    /// 开始低功耗轮询。
    ///
    /// 启动时先把 `lastChangeCount` 对齐到当前值：应用启动前用户复制的内容
    /// 不算「新复制」，避免一开机就把旧剪贴板吸进历史。
    public func startMonitoring() {
        guard pollTimer == nil else { return }
        isMonitoring = true
        lastChangeCount = pasteboard.changeCount

        // Timer 挂 `.common`：截图 / 拖拽期间主线程可能处在事件追踪循环，
        // 默认模式的定时器会停摆，剪贴板历史就会出现整段空窗。
        // 闭包弱引用 self，`MainActor.assumeIsolated` 同步直接调用，
        // 不额外创建 Task（未变化时保持 0 分配）。
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isMonitoring else { return }
                self.pollNow()
            }
        }
        // 开启 macOS Timer Coalescing 容差，允许内核与系统其它后台中断合并唤醒以显著省电。
        timer.tolerance = min(0.25, pollInterval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        if pasteboard === NSPasteboard.general, silentPasteboardObserver == nil {
            silentPasteboardObserver = NotificationCenter.default.addObserver(
                forName: Self.didSilentlyReplacePasteboardNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.acknowledgeExternalPasteboardWrite()
                }
            }
        }
    }

    /// 停止轮询（关闭总开关 / 销毁控制器时调用）。
    public func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let silentPasteboardObserver {
            NotificationCenter.default.removeObserver(silentPasteboardObserver)
            self.silentPasteboardObserver = nil
        }
        isMonitoring = false
    }

    /// 对齐外部静默写入剪贴板后的 `changeCount`，避免轮询把同一份内容再采集一遍。
    public func acknowledgeExternalPasteboardWrite() {
        lastChangeCount = pasteboard.changeCount
    }

    /// 动态调整剪贴板轮询节拍（多端实时同步开启时提速至 0.25s 压低复制同步延迟，关闭时恢复 0.8s）。
    /// 未发生变化时仍只做 `pasteboard.changeCount` 单次整数比较，0 分配 0 I/O。
    public func setPollInterval(_ newInterval: TimeInterval) {
        let clamped = max(0.15, newInterval)
        guard abs(clamped - pollInterval) > 0.01 else { return }
        pollInterval = clamped
        if isMonitoring {
            pollTimer?.invalidate()
            pollTimer = nil
            startMonitoring()
        }
    }

    /// 比较 `changeCount`，变化时才读取并记录。
    ///
    /// - Returns: 新记录（或去重置顶）的条目；未变化 / 被黑名单跳过时为 nil。
    @discardableResult
    public func pollNow() -> ShelfClipboardItem? {
        let current = pasteboard.changeCount
        guard current != lastChangeCount else { return nil }
        return capturePasteboardContents()
    }

    /// 立即读取当前剪贴板并入库（手动「立即采集」入口）。
    ///
    /// 与轮询一样遵守隐私黑名单：命中时连内容都不读。
    @discardableResult
    public func capturePasteboardContents() -> ShelfClipboardItem? {
        // 无论最终是否记录，都先对齐计数器——否则同一次复制会被反复处理。
        lastChangeCount = pasteboard.changeCount

        let context = foregroundProvider()
        guard
            !blacklistMatcher.isBlocked(
                appName: context.appName,
                bundleIdentifier: context.bundleIdentifier,
                windowTitle: context.windowTitle
            )
        else {
            return nil
        }

        // 1) 文件 URL 优先：从访达复制文件时剪贴板往往同时带图标位图，
        //    但用户意图是「这个文件」，记录路径才能保留原文件引用。
        //    先检查 types 中是否含 .fileURL，避免每次纯文本/图片复制都触发 NSPasteboard.readObjects IPC。
        let hasFileURLType = pasteboard.types?.contains(.fileURL) ?? false
        let urls = hasFileURLType ? fileURLs(from: pasteboard) : []
        if !urls.isEmpty {
            let paths = urls.map { $0.standardizedFileURL.path }
            let title: String
            if paths.count == 1 {
                title = URL(fileURLWithPath: paths[0]).lastPathComponent
            } else {
                title = "\(paths.count) 个文件"
            }
            let item = ShelfClipboardItem(
                kind: .file,
                createdAt: clock(),
                title: title,
                fileURLs: paths,
                sourceAppName: context.appName
            )
            return record(item)
        }

        // 2) 图片：先算内容指纹，若已存在相同字节的图片则直接复用旧文件（0 多余写盘），再入库去重。
        if let payload = imagePayload(from: pasteboard) {
            if policy.maximumImageBytes > 0, Int64(payload.data.count) > policy.maximumImageBytes {
                let limitText = ShelfStorageStats.formattedByteCount(policy.maximumImageBytes)
                lastError = "剪贴板图片超过单图大小上限（\(limitText)），已跳过缓存"
                return nil
            }
            let fingerprint = Self.computeImageFingerprint(data: payload.data)
            let resolvedWidth = payload.pixelWidth > 0 ? payload.pixelWidth : fingerprint.pixelWidth
            let resolvedHeight = payload.pixelHeight > 0 ? payload.pixelHeight : fingerprint.pixelHeight
            let title: String
            if resolvedWidth > 0, resolvedHeight > 0 {
                title = "图片 \(resolvedWidth)×\(resolvedHeight)"
            } else {
                title = "剪贴板图片"
            }

            let resolvedImagePath: String
            if let existingIdx = findActiveImageIndex(matchingContentHash: fingerprint.sha256),
               let existingPath = items[existingIdx].imagePath,
               fileManager.fileExists(atPath: existingPath)
            {
                resolvedImagePath = existingPath
            } else {
                guard let fileURL = storeImageFile(payload.data) else { return nil }
                resolvedImagePath = fileURL.path
            }

            let item = ShelfClipboardItem(
                kind: .image,
                createdAt: clock(),
                title: title,
                imagePath: resolvedImagePath,
                imageContentHash: fingerprint.sha256,
                imagePerceptualHash: fingerprint.perceptualHash,
                imagePixelWidth: resolvedWidth > 0 ? resolvedWidth : nil,
                imagePixelHeight: resolvedHeight > 0 ? resolvedHeight : nil,
                sourceAppName: context.appName
            )
            return record(item)
        }

        // 3) 文本：色值 → 链接 → 纯文本。
        guard let raw = pasteboard.string(forType: .string),
            !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return addText(raw, sourceAppName: context.appName)
    }

    // MARK: 写入条目

    private static func clampedTextContent(_ text: String) -> String {
        let utf8 = text.utf8
        guard utf8.count > maximumStoredTextBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maximumStoredTextBytes)
        while end > utf8.startIndex && (utf8[end] & 0xC0) == 0x80 {
            end = utf8.index(before: end)
        }
        return String(decoding: utf8[utf8.startIndex..<end], as: UTF8.self)
    }

    /// 分类并追加一段文本。
    @discardableResult
    public func addText(
        _ text: String,
        sourceAppName: String? = nil,
        tags: [String] = []
    ) -> ShelfClipboardItem? {
        let trimmed = Self.clampedTextContent(ShelfClipboardItem.normalizedText(text))
        guard !trimmed.isEmpty else { return nil }

        if let color = ClipboardColorParser.parse(trimmed) {
            let item = ShelfClipboardItem(
                kind: .color,
                createdAt: clock(),
                title: color.hex,
                textContent: trimmed,
                colorHex: color.hex,
                sourceAppName: sourceAppName,
                tags: tags
            )
            return record(item)
        }

        if let link = ClipboardTextClassifier.linkMatch(in: trimmed) {
            let item = ShelfClipboardItem(
                kind: .link,
                createdAt: clock(),
                title: link.domain,
                textContent: link.absoluteString,
                sourceAppName: sourceAppName,
                tags: tags
            )
            return record(item)
        }

        let item = ShelfClipboardItem(
            kind: .text,
            createdAt: clock(),
            title: ShelfClipboardItem.previewTitle(
                for: trimmed,
                maxLength: Self.maximumPreviewLength
            ),
            textContent: trimmed,
            sourceAppName: sourceAppName,
            tags: tags
        )
        return record(item)
    }

    /// 新增一条手写便签（便签不受容量上限淘汰）。
    @discardableResult
    public func addNote(_ text: String, tags: [String] = []) -> ShelfClipboardItem? {
        let trimmed = Self.clampedTextContent(ShelfClipboardItem.normalizedText(text))
        guard !trimmed.isEmpty else { return nil }
        let item = ShelfClipboardItem(
            kind: .note,
            createdAt: clock(),
            title: ShelfClipboardItem.previewTitle(for: trimmed, maxLength: 60),
            textContent: trimmed,
            tags: tags
        )
        return record(item)
    }

    /// 新增一条图片条目（截图产物 / 外部图片文件）。
    ///
    /// 引用磁盘上的文件并计算一次内容指纹，确保同一张截图即使同时走剪贴板轮询
    /// 也不会在暂存坞与多端同步中产生重复卡片。
    @discardableResult
    public func addImage(
        filePath: String,
        title: String? = nil,
        sourceAppName: String? = nil,
        tags: [String] = []
    ) -> ShelfClipboardItem {
        let fileURL = URL(fileURLWithPath: filePath)
        let fileName = fileURL.lastPathComponent
        let fingerprint = Self.computeImageFingerprint(fileURL: fileURL)

        let explicitTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle: String
        if !explicitTitle.isEmpty {
            resolvedTitle = explicitTitle
        } else if ShelfClipboardItem.isGeneratedUUIDImageTitle(fileName),
                  let fingerprint,
                  fingerprint.pixelWidth > 0,
                  fingerprint.pixelHeight > 0
        {
            resolvedTitle = "图片 \(fingerprint.pixelWidth)×\(fingerprint.pixelHeight)"
        } else {
            resolvedTitle = fileName
        }

        let item = ShelfClipboardItem(
            kind: .image,
            createdAt: clock(),
            title: resolvedTitle,
            imagePath: filePath,
            imageContentHash: fingerprint?.sha256,
            imagePerceptualHash: fingerprint?.perceptualHash,
            imagePixelWidth: (fingerprint?.pixelWidth ?? 0) > 0 ? fingerprint?.pixelWidth : nil,
            imagePixelHeight: (fingerprint?.pixelHeight ?? 0) > 0 ? fingerprint?.pixelHeight : nil,
            sourceAppName: sourceAppName,
            tags: tags
        )
        return record(item)
    }

    /// 登记一组本地文件路径引用到暂存坞（仅记路径，不拷贝文件内容）。
    @discardableResult
    public func addFiles(
        paths: [String],
        sourceAppName: String? = nil,
        tags: [String] = []
    ) -> ShelfClipboardItem? {
        let cleaned = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = cleaned.first else { return nil }
        let title = cleaned.count == 1
            ? URL(fileURLWithPath: first).lastPathComponent
            : "\(URL(fileURLWithPath: first).lastPathComponent) 等 \(cleaned.count) 项"
        let item = ShelfClipboardItem(
            kind: .file,
            createdAt: clock(),
            title: title,
            fileURLs: cleaned,
            sourceAppName: sourceAppName,
            tags: tags
        )
        return record(item)
    }

    /// 注入一组脱敏的演示数据（供文档截图与界面展示使用，绝不包含用户真实剪贴板隐私）。
    @discardableResult
    public func seedDemoItems() -> [ShelfClipboardItem] {
        var seeded: [ShelfClipboardItem] = []
        if let link = addText(
            "https://github.com/zzhang-AL/anShot/releases/latest",
            sourceAppName: "Safari",
            tags: ["演示"]
        ) {
            seeded.append(link)
        }
        if let snippet = addText(
            "swift test --package-path Packages/AnShotUI --no-parallel",
            sourceAppName: "Terminal",
            tags: ["开发"]
        ) {
            seeded.append(snippet)
        }
        if let color = addText(
            "#007AFF",
            sourceAppName: "取色器",
            tags: ["设计"]
        ) {
            seeded.append(color)
        }
        return seeded
    }

    /// 插入 / 去重置顶一条条目。
    ///
    /// 相同内容（按规范化 `contentSignature` / 图片 SHA-256 内容哈希）不会产生第二条：
    /// 旧条目的置顶状态、标签与 id 全部保留，只刷新时间并移到最前。
    @discardableResult
    public func record(_ item: ShelfClipboardItem) -> ShelfClipboardItem {
        var incoming = item
        incoming.isTrash = false
        if incoming.kind == .image, incoming.imageContentHash == nil, let path = incoming.imagePath, !path.isEmpty {
            if let fp = Self.computeImageFingerprint(fileURL: URL(fileURLWithPath: path)) {
                incoming.imageContentHash = fp.sha256
                incoming.imagePerceptualHash = incoming.imagePerceptualHash ?? fp.perceptualHash
                if (incoming.imagePixelWidth ?? 0) <= 0, fp.pixelWidth > 0 { incoming.imagePixelWidth = fp.pixelWidth }
                if (incoming.imagePixelHeight ?? 0) <= 0, fp.pixelHeight > 0 { incoming.imagePixelHeight = fp.pixelHeight }
            }
        }
        // 带进来的标签同时记入跨清空保留的标签目录。
        for tag in incoming.tags {
            registerKnownTag(tag)
        }

        if let index = findActiveDuplicateIndex(for: incoming, allowPerceptualImageMatch: false) {
            var existing = items.remove(at: index)
            let previousCreatedAt = existing.createdAt
            let previousPinned = existing.isPinned
            let previousFavorite = existing.isFavorite
            let previousTags = existing.tags
            let previousCollections = existing.collectionIDs
            let wasAlreadyTop = (index == 0)

            existing.createdAt = max(existing.createdAt, incoming.createdAt)
            // 优先保留友好可读标题，绝不用 UUID 文件名覆盖已有可读标题（如「图片 2940×1912」）。
            existing.title = Self.preferredTitle(existing: existing.title, incoming: incoming.title, kind: existing.kind)
            if let textContent = incoming.textContent, !textContent.isEmpty {
                existing.textContent = textContent
            }
            if incoming.kind == .image {
                if let hash = incoming.imageContentHash, !hash.isEmpty {
                    existing.imageContentHash = hash
                }
                if let pHash = incoming.imagePerceptualHash {
                    existing.imagePerceptualHash = existing.imagePerceptualHash ?? pHash
                }
                if let w = incoming.imagePixelWidth, w > 0, (existing.imagePixelWidth ?? 0) <= 0 {
                    existing.imagePixelWidth = w
                }
                if let h = incoming.imagePixelHeight, h > 0, (existing.imagePixelHeight ?? 0) <= 0 {
                    existing.imagePixelHeight = h
                }
                if let incomingPath = incoming.imagePath, !incomingPath.isEmpty {
                    if let existingPath = existing.imagePath,
                       !existingPath.isEmpty,
                       fileManager.fileExists(atPath: existingPath)
                    {
                        // 已有完好图片文件时保留旧路径，若新入库项生成了多余受管副本则立即清理，避免孤儿文件堆积。
                        if URL(fileURLWithPath: incomingPath).standardizedFileURL.path
                            != URL(fileURLWithPath: existingPath).standardizedFileURL.path
                        {
                            removeUnreferencedOwnedImage(at: incomingPath, excludingIDs: [existing.id])
                        }
                    } else {
                        existing.imagePath = incomingPath
                    }
                }
            } else if let imagePath = incoming.imagePath {
                existing.imagePath = imagePath
            }
            if let colorHex = incoming.colorHex { existing.colorHex = colorHex }
            if !incoming.fileURLs.isEmpty { existing.fileURLs = incoming.fileURLs }
            if let sourceAppName = incoming.sourceAppName, !sourceAppName.isEmpty {
                existing.sourceAppName = sourceAppName
            }
            existing.tags = Self.mergedTags(existing.tags, incoming.tags)
            existing.isFavorite = existing.isFavorite || incoming.isFavorite
            if !incoming.collectionIDs.isEmpty {
                var mergedIDs = existing.collectionIDs
                for cid in incoming.collectionIDs where !mergedIDs.contains(cid) {
                    mergedIDs.append(cid)
                }
                existing.collectionIDs = mergedIDs
            }
            existing.isTrash = false
            items.insert(existing, at: 0)
            enforceCapacity()
            persist()
            notifyChange()

            // 截图复制同时触发剪贴板轮询与 pushScreenshot 时，5 秒内二次汇合到顶部且状态未变则不再重推多端同步。
            let hasMetadataMutation = (existing.isPinned != previousPinned)
                || (existing.isFavorite != previousFavorite)
                || (existing.tags != previousTags)
                || (existing.collectionIDs != previousCollections)
            let isImmediateTopDuplicate = wasAlreadyTop
                && !hasMetadataMutation
                && abs(incoming.createdAt.timeIntervalSince(previousCreatedAt)) < 5.0
            if !isImmediateTopDuplicate {
                onLocalItemUpserted?(existing)
            }
            return existing
        }

        items.insert(incoming, at: 0)
        enforceCapacity()
        persist()
        notifyChange()
        onLocalItemUpserted?(incoming)
        return incoming
    }

    // MARK: 多端同步远端静默落库（防自回环）

    /// 查找本地活跃条目中是否已有对应的同步图片（供同步引擎在下载或落盘前先查重，避免重复下载与重复落盘）。
    public func findMatchingRemoteImageItem(
        id: UUID,
        contentHash: String? = nil,
        perceptualHash: UInt64? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        allowPerceptualMatch: Bool = true
    ) -> ShelfClipboardItem? {
        if let existing = items.first(where: { !$0.isTrash && $0.id == id && $0.kind == .image }),
           let path = existing.imagePath,
           fileManager.fileExists(atPath: path)
        {
            return existing
        }
        if let contentHash, !contentHash.isEmpty,
           let idx = findActiveImageIndex(matchingContentHash: contentHash),
           let path = items[idx].imagePath,
           fileManager.fileExists(atPath: path)
        {
            return items[idx]
        }
        if allowPerceptualMatch,
           let perceptualHash,
           let idx = findActiveImageIndex(
               matchingPerceptualHash: perceptualHash,
               pixelWidth: pixelWidth,
               pixelHeight: pixelHeight,
               maxSearchCount: 30
           ),
           let path = items[idx].imagePath,
           fileManager.fileExists(atPath: path)
        {
            return items[idx]
        }
        return nil
    }

    /// 将来自多端同步服务的图片字节流落盘至受管 `images/` 目录（遵守单图大小上限）。
    public func storeRemoteImageData(_ data: Data, fileExtension: String = "jpg") -> URL? {
        if policy.maximumImageBytes > 0, Int64(data.count) > policy.maximumImageBytes {
            let limitText = ShelfStorageStats.formattedByteCount(policy.maximumImageBytes)
            lastError = "同步图片超过单图上限（\(limitText)），已跳过"
            return nil
        }
        let ext = fileExtension.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
        let safeExt = ext.isEmpty ? "jpg" : ext
        do {
            try fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
            let url = imagesDirectory.appendingPathComponent("sync-\(UUID().uuidString).\(safeExt)")
            try data.write(to: url, options: .atomic)
            if let existing = cachedManagedImageBytes {
                cachedManagedImageBytes = existing + Int64(data.count)
            }
            return url
        } catch {
            lastError = "同步图片落盘失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 静默写入一条来自远端设备的同步条目（绝不触发 `onLocalItemUpserted` 防止同步风暴）。
    ///
    /// - Parameters:
    ///   - item: 已由同步引擎解密构造的条目。
    ///   - copyToPasteboard: 为 true 时同时写入系统剪贴板并立即对齐 `lastChangeCount` 切断轮询回环。
    @discardableResult
    public func applyRemoteSyncedItem(
        _ item: ShelfClipboardItem,
        copyToPasteboard: Bool = false
    ) -> ShelfClipboardItem {
        let result = upsertRemoteSyncedItemWithoutCommit(item)
        enforceCapacity()
        persist()
        if copyToPasteboard, !result.shouldSkipAutoCopy {
            _ = copyItemToPasteboard(result.saved)
        }
        notifyChange()
        return result.saved
    }

    /// 批量静默写入远端同步条目（一次容量检查、一次落盘、一次 UI 通知，消除 hello/reconcile 时的 N 次主线程全量重写）。
    @discardableResult
    public func applyRemoteSyncedItems(
        _ batch: [ShelfClipboardItem],
        copyLatestToPasteboard: Bool = false
    ) -> [ShelfClipboardItem] {
        guard !batch.isEmpty else { return [] }
        var savedList: [ShelfClipboardItem] = []
        savedList.reserveCapacity(batch.count)
        var lastResult: (saved: ShelfClipboardItem, shouldSkipAutoCopy: Bool)?
        for item in batch {
            let res = upsertRemoteSyncedItemWithoutCommit(item)
            savedList.append(res.saved)
            lastResult = res
        }
        enforceCapacity()
        persist()
        if copyLatestToPasteboard, let last = lastResult, !last.shouldSkipAutoCopy {
            _ = copyItemToPasteboard(last.saved)
        }
        notifyChange()
        return savedList
    }

    private func upsertRemoteSyncedItemWithoutCommit(
        _ item: ShelfClipboardItem
    ) -> (saved: ShelfClipboardItem, shouldSkipAutoCopy: Bool) {
        var incoming = item
        incoming.isTrash = false
        if let rawText = incoming.textContent, rawText.utf8.count > Self.maximumStoredTextBytes {
            incoming.textContent = Self.clampedTextContent(rawText)
        }
        if incoming.kind == .image, incoming.imageContentHash == nil, let path = incoming.imagePath, !path.isEmpty {
            if let fp = Self.computeImageFingerprint(fileURL: URL(fileURLWithPath: path)) {
                incoming.imageContentHash = fp.sha256
                incoming.imagePerceptualHash = incoming.imagePerceptualHash ?? fp.perceptualHash
                if (incoming.imagePixelWidth ?? 0) <= 0, fp.pixelWidth > 0 { incoming.imagePixelWidth = fp.pixelWidth }
                if (incoming.imagePixelHeight ?? 0) <= 0, fp.pixelHeight > 0 { incoming.imagePixelHeight = fp.pixelHeight }
            }
        }

        let saved: ShelfClipboardItem
        let shouldSkipAutoCopy: Bool
        if let idIndex = items.firstIndex(where: { $0.id == incoming.id }) {
            var existing = items.remove(at: idIndex)
            let hadSameContent = (existing.kind == incoming.kind && existing.contentSignature == incoming.contentSignature)
            let onlyPinOrFavoriteChanged = hadSameContent
                && (existing.isPinned != incoming.isPinned || existing.isFavorite != incoming.isFavorite)
            let wasAlreadyTop = (idIndex == 0)
            shouldSkipAutoCopy = onlyPinOrFavoriteChanged
                || (wasAlreadyTop && hadSameContent && isItemAlreadyOnPasteboard(existing))
            existing.title = Self.preferredTitle(existing: existing.title, incoming: incoming.title, kind: existing.kind)
            if let text = incoming.textContent, !text.isEmpty { existing.textContent = text }
            if incoming.kind == .image {
                if let hash = incoming.imageContentHash, !hash.isEmpty {
                    existing.imageContentHash = existing.imageContentHash ?? hash
                }
                if let pHash = incoming.imagePerceptualHash {
                    existing.imagePerceptualHash = existing.imagePerceptualHash ?? pHash
                }
                if let w = incoming.imagePixelWidth, w > 0, (existing.imagePixelWidth ?? 0) <= 0 {
                    existing.imagePixelWidth = w
                }
                if let h = incoming.imagePixelHeight, h > 0, (existing.imagePixelHeight ?? 0) <= 0 {
                    existing.imagePixelHeight = h
                }
                if let incomingPath = incoming.imagePath, !incomingPath.isEmpty {
                    if let existingPath = existing.imagePath,
                       !existingPath.isEmpty,
                       fileManager.fileExists(atPath: existingPath)
                    {
                        if URL(fileURLWithPath: incomingPath).standardizedFileURL.path
                            != URL(fileURLWithPath: existingPath).standardizedFileURL.path
                        {
                            removeUnreferencedOwnedImage(at: incomingPath, excludingIDs: [existing.id])
                        }
                    } else {
                        existing.imagePath = incomingPath
                    }
                }
            } else if let imagePath = incoming.imagePath, !imagePath.isEmpty {
                existing.imagePath = imagePath
            }
            if let colorHex = incoming.colorHex, !colorHex.isEmpty { existing.colorHex = colorHex }
            if let source = incoming.sourceAppName, !source.isEmpty { existing.sourceAppName = source }
            existing.isPinned = incoming.isPinned
            existing.isFavorite = incoming.isFavorite
            if let incomingUsed = incoming.lastUsedAt,
               existing.lastUsedAt == nil || incomingUsed > existing.lastUsedAt!
            {
                existing.lastUsedAt = incomingUsed
            }
            if incoming.createdAt > existing.createdAt {
                existing.createdAt = incoming.createdAt
            }
            existing.isTrash = false
            absorbDuplicateItems(into: &existing)
            items.insert(existing, at: 0)
            saved = existing
        } else if let dupIndex = findActiveDuplicateIndex(for: incoming, allowPerceptualImageMatch: true) {
            var existing = items.remove(at: dupIndex)
            let wasAlreadyTop = (dupIndex == 0)
            shouldSkipAutoCopy = wasAlreadyTop && isItemAlreadyOnPasteboard(existing)
            existing.createdAt = max(existing.createdAt, incoming.createdAt)
            if let incomingUsed = incoming.lastUsedAt {
                existing.lastUsedAt = max(existing.lastUsedAt ?? .distantPast, incomingUsed)
            }
            existing.title = Self.preferredTitle(existing: existing.title, incoming: incoming.title, kind: existing.kind)
            existing.isPinned = existing.isPinned || incoming.isPinned
            existing.isFavorite = existing.isFavorite || incoming.isFavorite
            if let source = incoming.sourceAppName, !source.isEmpty { existing.sourceAppName = source }
            if incoming.kind == .image {
                if existing.imageContentHash == nil, let hash = incoming.imageContentHash {
                    existing.imageContentHash = hash
                }
                if existing.imagePerceptualHash == nil, let pHash = incoming.imagePerceptualHash {
                    existing.imagePerceptualHash = pHash
                }
                if (existing.imagePixelWidth ?? 0) <= 0, let w = incoming.imagePixelWidth, w > 0 {
                    existing.imagePixelWidth = w
                }
                if (existing.imagePixelHeight ?? 0) <= 0, let h = incoming.imagePixelHeight, h > 0 {
                    existing.imagePixelHeight = h
                }
                if let incomingPath = incoming.imagePath, !incomingPath.isEmpty {
                    if let existingPath = existing.imagePath,
                       !existingPath.isEmpty,
                       fileManager.fileExists(atPath: existingPath)
                    {
                        if URL(fileURLWithPath: incomingPath).standardizedFileURL.path
                            != URL(fileURLWithPath: existingPath).standardizedFileURL.path
                        {
                            removeUnreferencedOwnedImage(at: incomingPath, excludingIDs: [existing.id])
                        }
                    } else {
                        existing.imagePath = incomingPath
                    }
                }
            }
            existing.isTrash = false
            absorbDuplicateItems(into: &existing)
            items.insert(existing, at: 0)
            saved = existing
        } else {
            shouldSkipAutoCopy = false
            items.insert(incoming, at: 0)
            saved = incoming
        }

        return (saved, shouldSkipAutoCopy)
    }

    /// 静默响应远端设备发起的删除事件（不回发 `onLocalItemDeleted`）。
    public func applyRemoteDeletedItem(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: index)
        item.isTrash = true
        item.isPinned = false
        trash.insert(item, at: 0)
        trimTrash()
        persist()
        notifyChange()
    }

    // MARK: 查询与筛选

    /// 按类型 / 标签 / 收藏 / 置顶 / 自定义分组 / 关键词实时筛选（关键词大小写不敏感）。
    ///
    /// 排序规则：
    /// 1. 置顶条目永远排在最前；
    /// 2. 组内按最近活动时间（`lastUsedAt ?? createdAt`）倒序，确保最近点击使用的任意类型内容排在前面；
    /// 3. 同一时间戳下保持数组先后（刚使用/刚入库移到 index 0 的在前）。
    public func filteredItems(
        kind: ClipboardItemKind? = nil,
        query: String = "",
        tag: String? = nil,
        favoritesOnly: Bool = false,
        pinnedOnly: Bool = false,
        collectionID: UUID? = nil
    ) -> [ShelfClipboardItem] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let collectionNamesByID = Dictionary(uniqueKeysWithValues: collections.map { ($0.id, $0.name.lowercased()) })
        let indexed = items.enumerated().filter { _, item in
            if let kind, item.kind != kind { return false }
            if favoritesOnly, !item.isFavorite { return false }
            if pinnedOnly, !item.isPinned { return false }
            if let collectionID, !item.collectionIDs.contains(collectionID) { return false }
            if let tag, !item.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                return false
            }
            guard !keyword.isEmpty else { return true }
            if item.searchableText.contains(keyword) { return true }
            return item.collectionIDs.contains { cid in
                collectionNamesByID[cid]?.contains(keyword) == true
            }
        }
        return indexed.sorted { lhs, rhs in
            if lhs.element.isPinned != rhs.element.isPinned {
                return lhs.element.isPinned
            }
            let lDate = lhs.element.lastActivityAt
            let rDate = rhs.element.lastActivityAt
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 标记条目已被用户点击使用：刷新 `lastUsedAt` 与 `useCount`，并将其提至队列最前。
    @discardableResult
    public func markItemUsed(id: UUID) -> ShelfClipboardItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        var item = items.remove(at: index)
        item.lastUsedAt = clock()
        item.useCount += 1
        items.insert(item, at: 0)
        persist()
        notifyChange()
        return item
    }

    /// 所有标签（条目内标签 ∪ 用户标签目录），按本地化顺序排序。
    public var allTags: [String] {
        Self.normalizedTags((items + trash).flatMap(\.tags) + knownTags)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: 收藏与自定义分组管理

    /// 切换条目的收藏状态（星标）。
    public func toggleFavorite(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isFavorite.toggle()
        let updated = items[index]
        persist()
        notifyChange()
        onLocalItemUpserted?(updated)
    }

    /// 显式设置条目的收藏状态。
    public func setFavorite(_ isFavorite: Bool, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].isFavorite != isFavorite else { return }
        items[index].isFavorite = isFavorite
        let updated = items[index]
        persist()
        notifyChange()
        onLocalItemUpserted?(updated)
    }

    /// 一键自动命名创建新分组（如「分组 1」「分组 2」…），自动避开已有同名分组并轮换色标。
    @discardableResult
    public func createAutoNamedCollection(baseName: String = "分组") -> ShelfCollection {
        var index = max(1, collections.count + 1)
        var candidate = "\(baseName) \(index)"
        while collections.contains(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame }) {
            index += 1
            candidate = "\(baseName) \(index)"
        }
        let pickedHex = ShelfCollection.presetColors[collections.count % ShelfCollection.presetColors.count].hex
        let collection = ShelfCollection(
            name: candidate,
            colorHex: pickedHex,
            symbolName: "folder.fill",
            createdAt: clock()
        )
        collections.append(collection)
        persist()
        notifyChange()
        return collection
    }

    /// 新建自定义收藏分组（同名分组大小写不敏感去重，已存在时直接返回原分组）。
    @discardableResult
    public func createCollection(
        name: String,
        colorHex: String? = nil,
        symbolName: String = "folder.fill"
    ) -> ShelfCollection? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let existing = collections.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return existing
        }
        let pickedHex = colorHex ?? ShelfCollection.presetColors[collections.count % ShelfCollection.presetColors.count].hex
        let collection = ShelfCollection(
            name: trimmed,
            colorHex: pickedHex,
            symbolName: symbolName,
            createdAt: clock()
        )
        collections.append(collection)
        persist()
        notifyChange()
        return collection
    }

    /// 重命名或更新自定义分组的属性。
    @discardableResult
    public func updateCollection(
        id: UUID,
        name: String,
        colorHex: String? = nil,
        symbolName: String? = nil
    ) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = collections.firstIndex(where: { $0.id == id })
        else { return false }
        // 避免与其他分组重名。
        let conflicts = collections.contains {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        guard !conflicts else { return false }
        collections[index].name = trimmed
        if let colorHex { collections[index].colorHex = colorHex }
        if let symbolName { collections[index].symbolName = symbolName }
        persist()
        notifyChange()
        return true
    }

    /// 删除自定义分组（只解除条目与该分组的关联，绝不删除条目本身）。
    public func deleteCollection(id: UUID) {
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections.remove(at: index)
        for i in items.indices {
            items[i].collectionIDs.removeAll { $0 == id }
        }
        for i in trash.indices {
            trash[i].collectionIDs.removeAll { $0 == id }
        }
        persist()
        notifyChange()
    }

    /// 将条目加入指定分组。
    public func addItem(_ itemID: UUID, toCollection collectionID: UUID) {
        guard collections.contains(where: { $0.id == collectionID }),
              let index = items.firstIndex(where: { $0.id == itemID })
        else { return }
        guard !items[index].collectionIDs.contains(collectionID) else { return }
        items[index].collectionIDs.append(collectionID)
        persist()
        notifyChange()
    }

    /// 将条目移出指定分组。
    public func removeItem(_ itemID: UUID, fromCollection collectionID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let before = items[index].collectionIDs.count
        items[index].collectionIDs.removeAll { $0 == collectionID }
        guard items[index].collectionIDs.count != before else { return }
        persist()
        notifyChange()
    }

    /// 切换条目在指定分组中的归属状态。
    public func toggleItem(_ itemID: UUID, inCollection collectionID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        if items[index].collectionIDs.contains(collectionID) {
            removeItem(itemID, fromCollection: collectionID)
        } else {
            addItem(itemID, toCollection: collectionID)
        }
    }

    /// 查询某分组当前包含的活跃条目数。
    public func itemCount(inCollection collectionID: UUID) -> Int {
        items.reduce(0) { $0 + ($1.collectionIDs.contains(collectionID) ? 1 : 0) }
    }

    /// 根据 ID 查找分组。
    public func collection(for id: UUID) -> ShelfCollection? {
        collections.first { $0.id == id }
    }

    // MARK: 标签 / 置顶 / 回收站

    /// 给条目添加标签（同时记入跨清空保留的标签目录）。
    public func addTag(_ tag: String, to id: UUID) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard !items[index].tags.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            registerKnownTag(trimmed)
            return
        }
        items[index].tags.append(trimmed)
        registerKnownTag(trimmed)
        persist()
        notifyChange()
    }

    /// 移除条目上的标签。
    public func removeTag(_ tag: String, from id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
        persist()
        notifyChange()
    }

    /// 切换置顶状态。
    public func togglePin(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        let updated = items[index]
        persist()
        notifyChange()
        onLocalItemUpserted?(updated)
    }

    /// 移入回收站（可还原）。
    public func moveToTrash(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: index)
        item.isTrash = true
        item.isPinned = false
        trash.insert(item, at: 0)
        trimTrash()
        persist()
        notifyChange()
        onLocalItemDeleted?(id)
    }

    /// 从回收站还原到列表最前。
    @discardableResult
    public func restore(id: UUID) -> ShelfClipboardItem? {
        guard let index = trash.firstIndex(where: { $0.id == id }) else { return nil }
        var item = trash.remove(at: index)
        item.isTrash = false
        // 还原视为一次新的使用：刷新时间，避免刚还原就被容量淘汰（最旧优先）踢回回收站。
        item.createdAt = clock()
        items.insert(item, at: 0)
        enforceCapacity()
        persist()
        notifyChange()
        onLocalItemUpserted?(item)
        return item
    }

    /// 永久删除一条（列表或回收站），并清理由本存储创建的图片副本。
    public func deletePermanently(id: UUID) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            let item = items.remove(at: index)
            deleteOwnedImageIfNeeded(item)
            persist()
            notifyChange()
            onLocalItemDeleted?(id)
            return
        }
        if let index = trash.firstIndex(where: { $0.id == id }) {
            let item = trash.remove(at: index)
            deleteOwnedImageIfNeeded(item)
            persist()
            notifyChange()
        }
    }

    /// 清空回收站。
    public func emptyTrash() {
        for item in trash {
            deleteOwnedImageIfNeeded(item)
        }
        trash.removeAll()
        persist()
        notifyChange()
    }

    /// 「清空暂存坞」：非置顶条目全部移入回收站，置顶条目保留。
    public func clearAllUnpinned() {
        let removed = items.filter { !$0.isPinned }.map { item -> ShelfClipboardItem in
            var copy = item
            copy.isTrash = true
            return copy
        }
        guard !removed.isEmpty else { return }
        items.removeAll { !$0.isPinned }
        trash.insert(contentsOf: removed, at: 0)
        trimTrash()
        persist()
        notifyChange()
    }

    // MARK: 存储治理、整理自检、迁移与导入导出

    /// 更新保留与空间策略，并按需立即应用到现有历史。
    public func updatePolicy(_ newPolicy: ShelfRetentionPolicy, enforceImmediately: Bool = false) {
        policy = newPolicy
        if enforceImmediately {
            enforceCapacity()
            persist()
            notifyChange()
        }
    }

    /// 计算当前暂存坞存储信息与健康度（条目数、磁盘占用、失效条目数、孤儿图片数）。
    public func storageStats() -> ShelfStorageStats {
        let referencedOwnedPaths = Set((items + trash).compactMap { ownedImagePath(for: $0) })
        let imageFiles = listManagedImageFiles()
        var totalBytes: Int64 = 0
        var orphanCount = 0

        if let indexSize = fileSize(at: indexURL) {
            totalBytes += indexSize
        }
        for fileURL in imageFiles {
            totalBytes += fileSize(at: fileURL) ?? 0
            if !referencedOwnedPaths.contains(fileURL.standardizedFileURL.path) {
                orphanCount += 1
            }
        }

        let missingCount = items.reduce(0) { count, item in
            count + (isMissingBackingFile(item) ? 1 : 0)
        }

        return ShelfStorageStats(
            activeItemCount: items.count,
            pinnedCount: items.filter(\.isPinned).count,
            favoriteCount: items.filter(\.isFavorite).count,
            collectionCount: collections.count,
            trashCount: trash.count,
            totalBytes: totalBytes,
            orphanImageCount: orphanCount,
            missingFileItemCount: missingCount,
            directory: directory
        )
    }

    /// 一键整理与自检：
    /// 1. 按保留时长清理过期非保护记录；
    /// 2. 移除丢失文件的失效图片/文件条目；
    /// 3. 按数量上限与空间上限裁剪超限条目；
    /// 4. 回收 `images/` 中未被任何条目引用的孤儿缓存文件；
    /// 5. 保留 5 分钟无损撤回快照，误操作可一键恢复。
    @discardableResult
    public func organizeAndClean() -> ShelfOrganizeReport {
        cleanupExpiredUndoSnapshots()
        let bytesBefore = storageStats().totalBytes
        let snapshotItems = items
        let snapshotTrash = trash
        let snapshotCollections = collections
        let snapshotKnownTags = knownTags

        let backupDir = undoSnapshotRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var stagedFiles: [(original: URL, backup: URL)] = []

        func stageFileForRemoval(_ url: URL) {
            let std = url.standardizedFileURL
            guard fileManager.fileExists(atPath: std.path) else { return }
            do {
                try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let backup = backupDir.appendingPathComponent("\(UUID().uuidString)-\(std.lastPathComponent)")
                try fileManager.moveItem(at: std, to: backup)
                stagedFiles.append((original: std, backup: backup))
            } catch {
                try? fileManager.removeItem(at: std)
            }
        }

        // 1) 按保留时长清理过期记录（尊重保护开关）
        var expiredRemoved = 0
        if policy.retentionDays > 0 {
            let cutoff = clock().addingTimeInterval(-Double(policy.retentionDays) * 86_400)
            var kept: [ShelfClipboardItem] = []
            for item in items {
                if !isProtectedFromAutoEviction(item), item.lastActivityAt < cutoff {
                    expiredRemoved += 1
                    if let owned = ownedImageURL(for: item) {
                        stageFileForRemoval(owned)
                    }
                } else {
                    kept.append(item)
                }
            }
            items = kept

            // 回收站内超过保留时长的旧条目一并清理。
            var keptTrash: [ShelfClipboardItem] = []
            for item in trash {
                if item.lastActivityAt < cutoff {
                    if let owned = ownedImageURL(for: item) {
                        stageFileForRemoval(owned)
                    }
                } else {
                    keptTrash.append(item)
                }
            }
            trash = keptTrash
        }

        // 2) 移除丢失磁盘文件的失效图片 / 文件条目
        var missingRemoved = 0
        items.removeAll { item in
            guard isMissingBackingFile(item) else { return false }
            missingRemoved += 1
            return true
        }
        trash.removeAll { isMissingBackingFile($0) }

        // 2.5) 合并重复条目（相同规范化文本 / 相同图片 SHA-256），保留友好标题、置顶/收藏/标签与完好文件
        let deduplicatedCount = deduplicateExistingItemsInternal(stageFileForRemoval: stageFileForRemoval)

        // 3) 按数量上限与空间上限裁剪超限非保护条目
        var limitEvicted = 0
        if policy.maximumEntries > 0 {
            while items.count > policy.maximumEntries {
                let candidates = items.enumerated().filter { !isProtectedFromAutoEviction($0.element) }
                guard let victim = candidates.min(by: { $0.element.lastActivityAt < $1.element.lastActivityAt }) else {
                    break
                }
                let removed = items.remove(at: victim.offset)
                limitEvicted += 1
                if let owned = ownedImageURL(for: removed) {
                    stageFileForRemoval(owned)
                }
            }
        }
        if policy.maximumStorageBytes > 0 {
            // 先释放回收站里受管图片，再按需淘汰最旧的非保护活跃条目
            while currentManagedStorageBytes() > policy.maximumStorageBytes {
                if let trashIdx = trash.lastIndex(where: { ownedImageURL(for: $0) != nil }) {
                    let removed = trash.remove(at: trashIdx)
                    if let owned = ownedImageURL(for: removed) {
                        stageFileForRemoval(owned)
                    }
                    continue
                }
                let candidates = items.enumerated().filter {
                    !isProtectedFromAutoEviction($0.element) && ownedImageURL(for: $0.element) != nil
                }
                guard let victim = candidates.min(by: { $0.element.lastActivityAt < $1.element.lastActivityAt }) else {
                    break
                }
                let removed = items.remove(at: victim.offset)
                limitEvicted += 1
                if let owned = ownedImageURL(for: removed) {
                    stageFileForRemoval(owned)
                }
            }
        }

        // 4) 回收未被任何活跃条目或回收站引用的孤儿图片缓存
        let referencedPaths = Set((items + trash).compactMap { ownedImagePath(for: $0) })
        var orphanRemoved = 0
        for fileURL in listManagedImageFiles() {
            if !referencedPaths.contains(fileURL.standardizedFileURL.path) {
                orphanRemoved += 1
                stageFileForRemoval(fileURL)
            }
        }

        persist()
        cachedManagedImageBytes = nil
        notifyChange()

        let bytesAfter = storageStats().totalBytes
        let reclaimed = max(0, bytesBefore - bytesAfter)
        let expiresAt = clock().addingTimeInterval(Self.undoSnapshotLifetime)

        let report = ShelfOrganizeReport(
            expiredRemovedCount: expiredRemoved,
            limitEvictedCount: limitEvicted,
            missingRemovedCount: missingRemoved,
            orphanFilesRemovedCount: orphanRemoved,
            reclaimedBytes: reclaimed,
            snapshotExpiresAt: expiresAt,
            deduplicatedCount: deduplicatedCount
        )

        if report.didCleanAnything {
            // 释放旧撤回快照目录后再保存本次快照。
            if let old = lastOrganizeUndoSnapshot {
                try? fileManager.removeItem(at: old.backupDirectory)
            }
            lastOrganizeUndoSnapshot = OrganizeUndoSnapshot(
                items: snapshotItems,
                trash: snapshotTrash,
                collections: snapshotCollections,
                knownTags: snapshotKnownTags,
                stagedFiles: stagedFiles,
                backupDirectory: backupDir,
                expiresAt: expiresAt
            )
        } else {
            try? fileManager.removeItem(at: backupDir)
        }

        return report
    }

    /// 在 5 分钟有效期内撤回最近一次一键整理操作，无损恢复所有记录与已移出的图片缓存。
    @discardableResult
    public func undoLastOrganize() -> Bool {
        guard let snapshot = lastOrganizeUndoSnapshot else { return false }
        guard clock() < snapshot.expiresAt else {
            cleanupExpiredUndoSnapshots()
            return false
        }

        try? fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        for pair in snapshot.stagedFiles {
            if fileManager.fileExists(atPath: pair.backup.path),
               !fileManager.fileExists(atPath: pair.original.path)
            {
                try? fileManager.moveItem(at: pair.backup, to: pair.original)
            }
        }
        try? fileManager.removeItem(at: snapshot.backupDirectory)

        items = snapshot.items
        trash = snapshot.trash
        collections = snapshot.collections
        knownTags = snapshot.knownTags
        defaults.set(knownTags, forKey: Self.knownTagsDefaultsKey)
        lastOrganizeUndoSnapshot = nil

        persist()
        cachedManagedImageBytes = nil
        notifyChange()
        return true
    }

    /// 迁移存储目录到新位置：自动复制现有索引与受管图片副本并保留原目录不删除。
    public func migrateStorage(to newDirectory: URL) throws {
        let oldDir = directory.standardizedFileURL
        let targetDir = newDirectory.standardizedFileURL
        guard oldDir != targetDir else { return }

        let oldImagesPrefix = imagesDirectory.standardizedFileURL.path + "/"
        let newImagesDir = targetDir.appendingPathComponent(Self.imagesDirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: newImagesDir, withIntermediateDirectories: true)

        func copyOwnedImageIfNeeded(_ item: inout ShelfClipboardItem) throws {
            guard item.kind == .image, let path = item.imagePath else { return }
            let src = URL(fileURLWithPath: path).standardizedFileURL
            guard src.path.hasPrefix(oldImagesPrefix) else { return }
            let dst = newImagesDir.appendingPathComponent(src.lastPathComponent)
            if fileManager.fileExists(atPath: src.path) {
                if fileManager.fileExists(atPath: dst.path) {
                    try fileManager.removeItem(at: dst)
                }
                try fileManager.copyItem(at: src, to: dst)
            }
            item.imagePath = dst.path
        }

        var migratedItems = items
        var migratedTrash = trash
        for idx in migratedItems.indices {
            try copyOwnedImageIfNeeded(&migratedItems[idx])
        }
        for idx in migratedTrash.indices {
            try copyOwnedImageIfNeeded(&migratedTrash[idx])
        }

        // 先清除旧目录相关的内存撤回快照，再原子切换到新目录并落盘。
        lastOrganizeUndoSnapshot = nil
        directory = targetDir
        items = migratedItems
        trash = migratedTrash
        cachedManagedImageBytes = nil
        cachedIndexBytes = nil
        persist()
        notifyChange()
    }

    /// 导出暂存坞完整归档（JSON，包含全部条目、分组收藏、回收站与标签目录）。
    public func exportArchive(to url: URL) throws {
        let archive = Archive(
            version: 2,
            items: items,
            trash: trash,
            knownTags: knownTags,
            collections: collections
        )
        let data = try Self.makeEncoder().encode(archive)
        try data.write(to: url, options: .atomic)
    }

    /// 从备份文件导入暂存坞数据；`replaceExisting == false` 时按内容指纹合并去重，返回新增/恢复条目数。
    @discardableResult
    public func importArchive(from url: URL, replaceExisting: Bool = false) throws -> Int {
        let data = try Data(contentsOf: url)
        let archive = try Self.makeDecoder().decode(Archive.self, from: data)

        if replaceExisting {
            items = archive.items.map { item in
                var copy = item
                copy.isTrash = false
                return copy
            }
            trash = archive.trash.map { item in
                var copy = item
                copy.isTrash = true
                return copy
            }
            collections = archive.collections
            knownTags = Self.normalizedTags(archive.knownTags + knownTags)
            defaults.set(knownTags, forKey: Self.knownTagsDefaultsKey)
            persist()
            notifyChange()
            return items.count
        }

        // 合并分组（按 ID 或同名映射）。
        var collectionIDRemap: [UUID: UUID] = [:]
        for incoming in archive.collections {
            if let byID = collections.first(where: { $0.id == incoming.id }) {
                collectionIDRemap[incoming.id] = byID.id
            } else if let byName = collections.first(where: { $0.name.caseInsensitiveCompare(incoming.name) == .orderedSame }) {
                collectionIDRemap[incoming.id] = byName.id
            } else {
                collections.append(incoming)
                collectionIDRemap[incoming.id] = incoming.id
            }
        }

        var existingSignatures = Set(items.map(\.contentSignature))
        var importedCount = 0
        for var incoming in archive.items {
            incoming.isTrash = false
            incoming.collectionIDs = incoming.collectionIDs.compactMap { collectionIDRemap[$0] }
            if existingSignatures.insert(incoming.contentSignature).inserted {
                items.append(incoming)
                importedCount += 1
            }
        }
        knownTags = Self.normalizedTags(knownTags + archive.knownTags + items.flatMap(\.tags))
        defaults.set(knownTags, forKey: Self.knownTagsDefaultsKey)
        items.sort { $0.lastActivityAt > $1.lastActivityAt }
        persist()
        notifyChange()
        return importedCount
    }

    /// 彻底清除全部暂存坞数据（包括置顶、收藏、分组、回收站及所有受管图片缓存）。
    public func clearAllDataPermanently() {
        for item in items + trash {
            deleteOwnedImageIfNeeded(item)
        }
        for fileURL in listManagedImageFiles() {
            try? fileManager.removeItem(at: fileURL)
        }
        if let old = lastOrganizeUndoSnapshot {
            try? fileManager.removeItem(at: old.backupDirectory)
        }
        try? fileManager.removeItem(at: thumbnailsDirectory)
        try? fileManager.removeItem(at: undoSnapshotRootURL)
        lastOrganizeUndoSnapshot = nil
        items.removeAll()
        trash.removeAll()
        collections.removeAll()
        persist()
        notifyChange()
    }

    // MARK: 回写剪贴板

    /// 一键复制回剪贴板。
    ///
    /// 写完后立刻把 `lastChangeCount` 对齐到新的 `changeCount`——这就是
    /// 「写入前记录自身 changeCount」的等价实现：轮询下一次比较时看到的
    /// 永远是自己刚写入的这一版，不会把这次操作再记一遍。
    @discardableResult
    public func copyItemToPasteboard(_ item: ShelfClipboardItem) -> Bool {
        let pasteboard = self.pasteboard
        var didWrite = false

        switch item.kind {
        case .image:
            if let path = item.imagePath {
                let fileURL = URL(fileURLWithPath: path)
                if let data = try? Data(contentsOf: fileURL) {
                    let pasteboardItem = NSPasteboardItem()
                    let isPNGHeader = data.count >= 8
                        && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47
                    var newLazyProvider: ClipboardLazyTIFFProvider?
                    if isPNGHeader {
                        pasteboardItem.setData(data, forType: .png)
                        let provider = ClipboardLazyTIFFProvider(fileURL: fileURL)
                        pasteboardItem.setDataProvider(provider, forTypes: [.tiff])
                        newLazyProvider = provider
                    } else if let rep = NSBitmapImageRep(data: data) {
                        if let png = rep.representation(using: .png, properties: [:]) {
                            pasteboardItem.setData(png, forType: .png)
                        }
                        let provider = ClipboardLazyTIFFProvider(fileURL: fileURL)
                        pasteboardItem.setDataProvider(provider, forTypes: [.tiff])
                        newLazyProvider = provider
                    } else {
                        pasteboardItem.setData(data, forType: .png)
                    }
                    pasteboardItem.setString(
                        fileURL.absoluteString,
                        forType: .fileURL
                    )
                    pasteboard.clearContents()
                    didWrite = pasteboard.writeObjects([pasteboardItem])
                    if didWrite {
                        lazyTIFFProvider = newLazyProvider
                    }
                }
            }

        case .file:
            let urls = item.fileURLs
                .map { URL(fileURLWithPath: $0) }
                .filter { fileManager.fileExists(atPath: $0.path) }
            if !urls.isEmpty {
                pasteboard.clearContents()
                didWrite = pasteboard.writeObjects(urls as [NSURL])
            }

        case .text, .link, .note:
            let text = item.textContent ?? item.title
            if !text.isEmpty {
                pasteboard.clearContents()
                didWrite = pasteboard.setString(text, forType: .string)
            }

        case .color:
            let text = item.colorHex ?? item.textContent ?? item.title
            if !text.isEmpty {
                pasteboard.clearContents()
                didWrite = pasteboard.setString(text, forType: .string)
            }
        }

        // 自触发防护：无论写入成功与否，都对齐计数器。
        lastChangeCount = pasteboard.changeCount
        return didWrite
    }

    // MARK: 图片读取（懒加载，不缓存）

    /// 读取图片数据（仅供拖拽 / 复制按需调用）。
    public func imageData(for item: ShelfClipboardItem) -> Data? {
        guard let url = item.imageURL else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 读取全尺寸图像（懒加载，调用方自行决定缓存策略）。
    public func image(for item: ShelfClipboardItem) -> NSImage? {
        guard let url = item.imageURL else { return nil }
        return NSImage(contentsOf: url)
    }

    /// 生成小尺寸缩略图（优先命中 320px 磁盘轻缩略图，缺失时降采样并原子落盘，避免重复解码数 MB 原图）。
    public func thumbnail(for item: ShelfClipboardItem, maxPixelSize: Int = 480) -> NSImage? {
        guard let url = item.imageURL else { return nil }
        let cgImage: CGImage?
        if maxPixelSize <= 320 {
            cgImage = Self.loadOrCreateDiskThumbnailCGImage(
                sourceURL: url,
                cacheURL: diskThumbnailURL(for: item.id),
                maxPixelSize: maxPixelSize
            )
        } else {
            cgImage = Self.decodedThumbnailCGImage(at: url, maxPixelSize: maxPixelSize)
        }
        if let cgImage {
            return NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
        }
        return NSImage(contentsOf: url)
    }

    /// 线程安全的后台磁盘缩略图读取与懒生成：
    /// - 命中有效磁盘小图（~15–25 KB JPEG）时直接解码，避免每次打开暂存坞重复解码数 MB PNG 原图造成堆膨胀；
    /// - 未命中或原图已更新时降采样 320px 并原子落盘，全程在 `autoreleasepool` 内及时回收中间缓冲。
    nonisolated public static func loadOrCreateDiskThumbnailCGImage(
        sourceURL: URL,
        cacheURL: URL,
        maxPixelSize: Int = 320
    ) -> CGImage? {
        autoreleasepool {
            let fm = FileManager.default
            if fm.fileExists(atPath: cacheURL.path) {
                let sourceMod = (try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let cacheMod = (try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let isCacheFresh = (sourceMod == nil || cacheMod == nil || cacheMod! >= sourceMod!)
                if isCacheFresh, let cached = decodeDirectCGImage(at: cacheURL) {
                    return cached
                }
            }

            guard let cgImage = decodedThumbnailCGImage(at: sourceURL, maxPixelSize: maxPixelSize) else {
                return nil
            }
            writeDiskThumbnailJPEG(cgImage, to: cacheURL)
            return cgImage
        }
    }

    /// 直接解码小尺寸图像文件（不走整套缩略图重采样管线，峰值内存与耗时最低）。
    nonisolated private static func decodeDirectCGImage(at url: URL) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, decodeOptions)
    }

    /// 将降采样后的 `CGImage` 原子写入磁盘 JPEG 缩略图缓存（~15–25 KB）。
    nonisolated private static func writeDiskThumbnailJPEG(_ image: CGImage, to cacheURL: URL) {
        let fm = FileManager.default
        let dir = cacheURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appendingPathComponent(".\(cacheURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer {
            if fm.fileExists(atPath: tmpURL.path) {
                try? fm.removeItem(at: tmpURL)
            }
        }
        guard let dest = CGImageDestinationCreateWithURL(
            tmpURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.82,
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        if fm.fileExists(atPath: cacheURL.path) {
            _ = try? fm.replaceItemAt(cacheURL, withItemAt: tmpURL)
        } else {
            try? fm.moveItem(at: tmpURL, to: cacheURL)
        }
    }

    /// 线程安全的后台降采样与预解码辅助：返回已立即解压完成的 `CGImage`，可在任意后台队列调用。
    nonisolated public static func decodedThumbnailCGImage(at url: URL, maxPixelSize: Int = 320) -> CGImage? {
        autoreleasepool {
            let clampedMax = max(32, maxPixelSize)
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
                return nil
            }
            // 小图且无方向旋转时直接解码，跳过重采样缩略图管线。
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let pixelW = props[kCGImagePropertyPixelWidth] as? Int,
               let pixelH = props[kCGImagePropertyPixelHeight] as? Int,
               pixelW > 0, pixelH > 0,
               max(pixelW, pixelH) <= clampedMax
            {
                let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
                if orientation == 1 {
                    let directOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                    if let direct = CGImageSourceCreateImageAtIndex(source, 0, directOptions) {
                        return direct
                    }
                }
            }
            let downsampleOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: clampedMax,
            ]
            return CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                downsampleOptions as CFDictionary
            )
        }
    }

    // MARK: 持久化

    /// 从磁盘重新读取索引。
    ///
    /// 索引损坏时不抛错：剪贴板历史是便利功能，读不出来就从空开始，
    /// 损坏文件改名保留，避免静默丢弃用户数据。
    public func reloadFromDisk() {
        lastError = nil
        cachedManagedImageBytes = nil
        cachedIndexBytes = nil
        defer { revision &+= 1 }
        guard fileManager.fileExists(atPath: indexURL.path) else {
            items = []
            trash = []
            collections = []
            knownTags = Self.normalizedTags(
                defaults.stringArray(forKey: Self.knownTagsDefaultsKey) ?? []
            )
            return
        }
        do {
            let data = try Data(contentsOf: indexURL)
            let archive = try Self.makeDecoder().decode(Archive.self, from: data)
            collections = archive.collections
            let validCollectionIDs = Set(collections.map(\.id))
            items = archive.items.map { item in
                var copy = item
                copy.isTrash = false
                copy.collectionIDs.removeAll { !validCollectionIDs.contains($0) }
                return copy
            }
            trash = archive.trash.map { item in
                var copy = item
                copy.isTrash = true
                copy.collectionIDs.removeAll { !validCollectionIDs.contains($0) }
                return copy
            }
            let stored = defaults.stringArray(forKey: Self.knownTagsDefaultsKey) ?? []
            knownTags = Self.normalizedTags(archive.knownTags + stored)
        } catch {
            lastError = "剪贴板历史读取失败：\(error.localizedDescription)"
            preserveCorruptedIndex()
            items = []
            trash = []
            collections = []
            knownTags = Self.normalizedTags(
                defaults.stringArray(forKey: Self.knownTagsDefaultsKey) ?? []
            )
        }
    }

    private func persist() {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let archive = Archive(
                version: 2,
                items: items,
                trash: trash,
                knownTags: knownTags,
                collections: collections
            )
            let data = try Self.makeEncoder().encode(archive)
            try data.write(to: indexURL, options: .atomic)
            cachedIndexBytes = Int64(data.count)
            lastError = nil
        } catch {
            lastError = "剪贴板历史写入失败：\(error.localizedDescription)"
        }
    }

    private func preserveCorruptedIndex() {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup =
            indexURL
            .deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp).json")
        try? fileManager.moveItem(at: indexURL, to: backup)
    }

    /// 日期策略使用「参考日期秒数」而非 ISO8601：
    /// ISO8601 默认丢掉亚秒精度，`createdAt` 解码后就与内存里的对象
    /// 不再 `Equatable` 相等，「JSON 无损往返」的契约会被悄悄破坏。
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.timeIntervalSinceReferenceDate)
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            return Date(timeIntervalSinceReferenceDate: try container.decode(Double.self))
        }
        return decoder
    }

    /// 扫描当前活跃条目并合并重复项（相同规范化文本 / 相同图片 SHA-256 内容哈希）。
    ///
    /// 合并后保留置顶/收藏/标签/分组与友好标题，同时清理多余的受管图片副本。
    @discardableResult
    public func deduplicateExistingItems() -> Int {
        var filesToRemove: [URL] = []
        let removedCount = deduplicateExistingItemsInternal { url in
            filesToRemove.append(url)
        }
        guard removedCount > 0 else { return 0 }
        let referencedPaths = Set((items + trash).compactMap { ownedImagePath(for: $0) })
        for url in filesToRemove where !referencedPaths.contains(url.standardizedFileURL.path) {
            try? fileManager.removeItem(at: url)
        }
        persist()
        notifyChange()
        return removedCount
    }

    /// 计算图片字节的内容指纹（SHA-256 + 零全图解码读尺寸 + 32px 缩略 9×8 dHash）。
    public nonisolated static func computeImageFingerprint(data: Data) -> ShelfImageFingerprint {
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return autoreleasepool {
            let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, srcOpts) else {
                return ShelfImageFingerprint(sha256: sha256, perceptualHash: nil, pixelWidth: 0, pixelHeight: 0)
            }
            var width = 0
            var height = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                if (5...8).contains(orientation) {
                    width = rawH
                    height = rawW
                } else {
                    width = rawW
                    height = rawH
                }
            }
            let perceptualHash = computeDifferenceHash(from: source)
            return ShelfImageFingerprint(
                sha256: sha256,
                perceptualHash: perceptualHash,
                pixelWidth: width,
                pixelHeight: height
            )
        }
    }

    /// 从磁盘文件计算图片内容指纹。
    public nonisolated static func computeImageFingerprint(fileURL: URL) -> ShelfImageFingerprint? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return computeImageFingerprint(data: data)
    }

    /// 硬件降采样到 ≤ 32px 后绘制 9×8 灰度图计算 64-bit dHash（横向相邻像素梯度，极低内存）。
    private nonisolated static func computeDifferenceHash(from source: CGImageSource) -> UInt64? {
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: 32,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        var pixels = [UInt8](repeating: 0, count: 9 * 8)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: 9,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 9,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 9, height: 8))

        var hash: UInt64 = 0
        var bitIndex: UInt64 = 0
        for row in 0..<8 {
            let rowOffset = row * 9
            for col in 0..<8 {
                if pixels[rowOffset + col] >= pixels[rowOffset + col + 1] {
                    hash |= (UInt64(1) << bitIndex)
                }
                bitIndex += 1
            }
        }
        return hash
    }

    // MARK: 内部工具

    private static func preferredTitle(existing: String, incoming: String, kind: ClipboardItemKind) -> String {
        let existingTrimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingTrimmed = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incomingTrimmed.isEmpty else { return existing }
        guard !existingTrimmed.isEmpty else { return incoming }
        if kind == .image {
            let existingIsUUID = ShelfClipboardItem.isGeneratedUUIDImageTitle(existingTrimmed)
            let incomingIsUUID = ShelfClipboardItem.isGeneratedUUIDImageTitle(incomingTrimmed)
            if !existingIsUUID && incomingIsUUID {
                return existing
            }
            if existingIsUUID && !incomingIsUUID {
                return incoming
            }
        }
        return incoming
    }

    private func ensureImageFingerprintIfMissing(at index: Int) {
        guard items.indices.contains(index),
              items[index].kind == .image,
              items[index].imageContentHash == nil,
              let path = items[index].imagePath,
              !path.isEmpty,
              let fp = Self.computeImageFingerprint(fileURL: URL(fileURLWithPath: path))
        else { return }
        items[index].imageContentHash = fp.sha256
        if items[index].imagePerceptualHash == nil {
            items[index].imagePerceptualHash = fp.perceptualHash
        }
        if (items[index].imagePixelWidth ?? 0) <= 0, fp.pixelWidth > 0 {
            items[index].imagePixelWidth = fp.pixelWidth
        }
        if (items[index].imagePixelHeight ?? 0) <= 0, fp.pixelHeight > 0 {
            items[index].imagePixelHeight = fp.pixelHeight
        }
    }

    private func findActiveImageIndex(matchingContentHash hash: String) -> Int? {
        guard !hash.isEmpty else { return nil }
        for idx in items.indices where !items[idx].isTrash && items[idx].kind == .image {
            if items[idx].imageContentHash == nil {
                ensureImageFingerprintIfMissing(at: idx)
            }
            if items[idx].imageContentHash == hash {
                return idx
            }
        }
        return nil
    }

    private func findActiveImageIndex(
        matchingPerceptualHash perceptualHash: UInt64,
        pixelWidth: Int?,
        pixelHeight: Int?,
        maxSearchCount: Int = 30
    ) -> Int? {
        var inspected = 0
        for idx in items.indices where !items[idx].isTrash && items[idx].kind == .image {
            if inspected >= maxSearchCount { break }
            inspected += 1
            if items[idx].imagePerceptualHash == nil {
                ensureImageFingerprintIfMissing(at: idx)
            }
            if ShelfClipboardItem.isPerceptuallySameImage(
                hash1: items[idx].imagePerceptualHash,
                width1: items[idx].imagePixelWidth,
                height1: items[idx].imagePixelHeight,
                hash2: perceptualHash,
                width2: pixelWidth,
                height2: pixelHeight,
                maxHammingDistance: 2
            ) {
                return idx
            }
        }
        return nil
    }

    private func findActiveDuplicateIndex(
        for incoming: ShelfClipboardItem,
        allowPerceptualImageMatch: Bool
    ) -> Int? {
        if incoming.kind == .image {
            if let hash = incoming.imageContentHash, !hash.isEmpty,
               let exactIdx = findActiveImageIndex(matchingContentHash: hash)
            {
                return exactIdx
            }
            if let path = incoming.imagePath, !path.isEmpty {
                let targetPath = URL(fileURLWithPath: path).standardizedFileURL.path
                if let pathIdx = items.firstIndex(where: {
                    !$0.isTrash
                        && $0.kind == .image
                        && $0.imagePath.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) == targetPath
                }) {
                    return pathIdx
                }
            }
            if allowPerceptualImageMatch,
               let pHash = incoming.imagePerceptualHash,
               let pIdx = findActiveImageIndex(
                   matchingPerceptualHash: pHash,
                   pixelWidth: incoming.imagePixelWidth,
                   pixelHeight: incoming.imagePixelHeight,
                   maxSearchCount: 30
               )
            {
                return pIdx
            }
            return nil
        }

        let targetSig = incoming.contentSignature
        if let idx = items.firstIndex(where: { !$0.isTrash && $0.contentSignature == targetSig }) {
            return idx
        }
        // 兼容跨端文本与链接/色值分类不一致导致的重复：仅当两者规范化正文完全一致且同属文本系（不含便签）时合并。
        if incoming.kind == .text || incoming.kind == .link || incoming.kind == .color {
            let incomingNorm = ShelfClipboardItem.normalizedText(incoming.textContent ?? incoming.title)
            guard !incomingNorm.isEmpty else { return nil }
            let incomingColorHex = ClipboardColorParser.parse(incomingNorm)?.hex
            return items.firstIndex { existing in
                guard !existing.isTrash,
                      existing.kind == .text || existing.kind == .link || existing.kind == .color
                else { return false }
                let existingNorm = ShelfClipboardItem.normalizedText(existing.textContent ?? existing.title)
                if existingNorm == incomingNorm {
                    return true
                }
                if let incomingColorHex,
                   let existingHex = existing.colorHex ?? ClipboardColorParser.parse(existingNorm)?.hex,
                   existingHex.caseInsensitiveCompare(incomingColorHex) == .orderedSame
                {
                    return true
                }
                return false
            }
        }
        return nil
    }

    private func absorbDuplicateItems(into primary: inout ShelfClipboardItem) {
        let primarySig = primary.contentSignature
        let primaryHash = primary.imageContentHash
        var kept: [ShelfClipboardItem] = []
        kept.reserveCapacity(items.count)
        for candidate in items {
            let isDup: Bool
            if candidate.id == primary.id {
                isDup = true
            } else if candidate.contentSignature == primarySig {
                isDup = true
            } else if primary.kind == .image,
                      candidate.kind == .image,
                      let primaryHash, !primaryHash.isEmpty,
                      candidate.imageContentHash == primaryHash
            {
                isDup = true
            } else {
                isDup = false
            }

            if isDup {
                primary.createdAt = max(primary.createdAt, candidate.createdAt)
                if let candUsed = candidate.lastUsedAt {
                    primary.lastUsedAt = max(primary.lastUsedAt ?? .distantPast, candUsed)
                }
                primary.title = Self.preferredTitle(existing: candidate.title, incoming: primary.title, kind: primary.kind)
                if (primary.sourceAppName ?? "").isEmpty, let src = candidate.sourceAppName, !src.isEmpty {
                    primary.sourceAppName = src
                }
                primary.isPinned = primary.isPinned || candidate.isPinned
                primary.isFavorite = primary.isFavorite || candidate.isFavorite
                primary.tags = Self.mergedTags(primary.tags, candidate.tags)
                for cid in candidate.collectionIDs where !primary.collectionIDs.contains(cid) {
                    primary.collectionIDs.append(cid)
                }
                if let candPath = candidate.imagePath,
                   candPath != primary.imagePath
                {
                    removeUnreferencedOwnedImage(at: candPath, excludingIDs: [primary.id, candidate.id])
                }
            } else {
                kept.append(candidate)
            }
        }
        items = kept
    }

    private func deduplicateExistingItemsInternal(
        stageFileForRemoval: (URL) -> Void
    ) -> Int {
        // 先补齐活跃图片缺失的内容哈希，让历史遗留的同图不同路径也能被一次性合并。
        for idx in items.indices where items[idx].kind == .image && items[idx].imageContentHash == nil {
            ensureImageFingerprintIfMissing(at: idx)
        }

        var uniqueItems: [ShelfClipboardItem] = []
        uniqueItems.reserveCapacity(items.count)
        var indexByKey: [String: Int] = [:]
        var removedCount = 0

        for candidate in items {
            let key: String
            if candidate.kind == .text || candidate.kind == .link || candidate.kind == .color {
                let norm = ShelfClipboardItem.normalizedText(candidate.textContent ?? candidate.title)
                if let color = ClipboardColorParser.parse(norm) {
                    key = "text-like:color:" + color.hex.uppercased()
                } else {
                    key = "text-like:" + norm
                }
            } else {
                key = candidate.contentSignature
            }

            if let existingIdx = indexByKey[key] {
                removedCount += 1
                var primary = uniqueItems[existingIdx]
                primary.createdAt = max(primary.createdAt, candidate.createdAt)
                if let candUsed = candidate.lastUsedAt {
                    primary.lastUsedAt = max(primary.lastUsedAt ?? .distantPast, candUsed)
                }
                primary.title = Self.preferredTitle(existing: candidate.title, incoming: primary.title, kind: primary.kind)
                if (primary.sourceAppName ?? "").isEmpty, let src = candidate.sourceAppName, !src.isEmpty {
                    primary.sourceAppName = src
                }
                primary.isPinned = primary.isPinned || candidate.isPinned
                primary.isFavorite = primary.isFavorite || candidate.isFavorite
                primary.tags = Self.mergedTags(primary.tags, candidate.tags)
                for cid in candidate.collectionIDs where !primary.collectionIDs.contains(cid) {
                    primary.collectionIDs.append(cid)
                }
                if primary.kind == .image {
                    if let primaryPath = primary.imagePath, fileManager.fileExists(atPath: primaryPath) {
                        if let candOwned = ownedImageURL(for: candidate),
                           candOwned.path != URL(fileURLWithPath: primaryPath).standardizedFileURL.path
                        {
                            stageFileForRemoval(candOwned)
                        }
                    } else if let candPath = candidate.imagePath, fileManager.fileExists(atPath: candPath) {
                        primary.imagePath = candPath
                    }
                    if primary.imageContentHash == nil { primary.imageContentHash = candidate.imageContentHash }
                    if primary.imagePerceptualHash == nil { primary.imagePerceptualHash = candidate.imagePerceptualHash }
                    if (primary.imagePixelWidth ?? 0) <= 0 { primary.imagePixelWidth = candidate.imagePixelWidth }
                    if (primary.imagePixelHeight ?? 0) <= 0 { primary.imagePixelHeight = candidate.imagePixelHeight }
                }
                uniqueItems[existingIdx] = primary
            } else {
                indexByKey[key] = uniqueItems.count
                uniqueItems.append(candidate)
            }
        }

        items = uniqueItems
        return removedCount
    }

    private func isItemAlreadyOnPasteboard(_ item: ShelfClipboardItem) -> Bool {
        switch item.kind {
        case .text, .link, .note:
            guard let current = pasteboard.string(forType: .string) else { return false }
            let target = item.textContent ?? item.title
            return ShelfClipboardItem.normalizedText(current) == ShelfClipboardItem.normalizedText(target)
        case .color:
            guard let current = pasteboard.string(forType: .string) else { return false }
            let targetHex = (item.colorHex ?? item.textContent ?? item.title).uppercased()
            if let parsed = ClipboardColorParser.parse(current) {
                return parsed.hex.uppercased() == targetHex
            }
            return ShelfClipboardItem.normalizedText(current).uppercased() == targetHex
        case .image:
            // 图片已在顶部且 5 秒内刚刚入库/同步时视为仍在剪贴板，避免无谓整图读剪贴板。
            return abs(clock().timeIntervalSince(item.lastActivityAt)) < 5.0
        case .file:
            return false
        }
    }

    private func removeUnreferencedOwnedImage(at path: String, excludingIDs: Set<UUID>) {
        let ownedRoot = imagesDirectory.standardizedFileURL.path + "/"
        let target = URL(fileURLWithPath: path).standardizedFileURL
        guard target.path.hasPrefix(ownedRoot) else { return }
        let stillReferenced = (items + trash).contains { item in
            guard !excludingIDs.contains(item.id), let p = item.imagePath else { return false }
            return URL(fileURLWithPath: p).standardizedFileURL.path == target.path
        }
        guard !stillReferenced else { return }
        if let existing = cachedManagedImageBytes, let bytes = fileSize(at: target) {
            cachedManagedImageBytes = max(0, existing - bytes)
        }
        try? fileManager.removeItem(at: target)
    }

    private func notifyChange() {
        revision &+= 1
        onChange?()
    }

    private func registerKnownTag(_ tag: String) {
        guard !knownTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) else {
            return
        }
        knownTags.append(tag)
        knownTags = Self.normalizedTags(knownTags)
        defaults.set(knownTags, forKey: Self.knownTagsDefaultsKey)
    }

    /// 条目是否受自动清理保护（置顶、便签永远受保护；开启保护时收藏与已分组条目同样受保护）。
    private func isProtectedFromAutoEviction(_ item: ShelfClipboardItem) -> Bool {
        if item.isPinned || item.kind == .note { return true }
        if policy.protectPinnedAndFavorites {
            return item.isFavorite || !item.collectionIDs.isEmpty
        }
        return false
    }

    /// 淘汰策略：按保留时长、条目上限与空间上限依次淘汰最旧的非保护普通条目。
    private func enforceCapacity() {
        var didMutateBackingFiles = false

        // 1) 保留时长淘汰
        if policy.retentionDays > 0 {
            let cutoff = clock().addingTimeInterval(-Double(policy.retentionDays) * 86_400)
            var kept: [ShelfClipboardItem] = []
            for item in items {
                if !isProtectedFromAutoEviction(item), item.lastActivityAt < cutoff {
                    var evicted = item
                    evicted.isTrash = true
                    evicted.isPinned = false
                    trash.insert(evicted, at: 0)
                } else {
                    kept.append(item)
                }
            }
            items = kept
        }

        // 2) 数量上限淘汰
        if policy.maximumEntries > 0 {
            while items.count > policy.maximumEntries {
                let candidates = items.enumerated().filter { !isProtectedFromAutoEviction($0.element) }
                guard let victim = candidates.min(by: { $0.element.lastActivityAt < $1.element.lastActivityAt }) else {
                    // 全是受保护条目：宁可短暂超限，也不淘汰用户明确要保留的内容。
                    break
                }
                var item = items.remove(at: victim.offset)
                item.isTrash = true
                item.isPinned = false
                trash.insert(item, at: 0)
            }
        }
        let trashCountBeforeTrim = trash.count
        trimTrash()
        if trash.count < trashCountBeforeTrim {
            didMutateBackingFiles = true
        }

        // 3) 空间上限淘汰（优先清孤儿缓存 → 回收站受管图片 → 最旧非保护活跃图片，绝不误删刚刚入库的唯一新图）
        if policy.maximumStorageBytes > 0, currentManagedStorageBytes() > policy.maximumStorageBytes {
            cachedManagedImageBytes = nil
            if currentManagedStorageBytes() > policy.maximumStorageBytes {
                let referencedPaths = Set((items + trash).compactMap { ownedImagePath(for: $0) })
                for fileURL in listManagedImageFiles() where !referencedPaths.contains(fileURL.standardizedFileURL.path) {
                    if let existing = cachedManagedImageBytes, let bytes = fileSize(at: fileURL) {
                        cachedManagedImageBytes = max(0, existing - bytes)
                    }
                    try? fileManager.removeItem(at: fileURL)
                    didMutateBackingFiles = true
                    if currentManagedStorageBytes() <= policy.maximumStorageBytes { break }
                }
                while currentManagedStorageBytes() > policy.maximumStorageBytes {
                    if let trashIdx = trash.lastIndex(where: { ownedImageURL(for: $0) != nil }) {
                        let removed = trash.remove(at: trashIdx)
                        deleteOwnedImageIfNeeded(removed)
                        didMutateBackingFiles = true
                        continue
                    }
                    let candidates = items.enumerated().filter {
                        !isProtectedFromAutoEviction($0.element) && ownedImageURL(for: $0.element) != nil
                    }
                    guard candidates.count > 1,
                          let victim = candidates.min(by: { $0.element.lastActivityAt < $1.element.lastActivityAt })
                    else {
                        break
                    }
                    let removed = items.remove(at: victim.offset)
                    deleteOwnedImageIfNeeded(removed)
                    didMutateBackingFiles = true
                }
            }
        }
        // 仅在实际发生文件淘汰时清理孤儿磁盘缩略图，避免每次普通复制都全目录扫描。
        if didMutateBackingFiles {
            pruneOrphanDiskThumbnails()
        }
    }

    private func pruneOrphanDiskThumbnails() {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: thumbnailsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ), !urls.isEmpty else {
            return
        }
        let activeNames = Set((items + trash).map { "\($0.id.uuidString).jpg" })
        for fileURL in urls where !activeNames.contains(fileURL.lastPathComponent) {
            try? fileManager.removeItem(at: fileURL)
        }
    }

    private func trimTrash() {
        while trash.count > maximumTrashEntries {
            let removed = trash.removeLast()
            deleteOwnedImageIfNeeded(removed)
        }
    }

    private func ownedImageURL(for item: ShelfClipboardItem) -> URL? {
        guard item.kind == .image, let path = item.imagePath else { return nil }
        let ownedRoot = imagesDirectory.standardizedFileURL.path + "/"
        let target = URL(fileURLWithPath: path).standardizedFileURL
        guard target.path.hasPrefix(ownedRoot) else { return nil }
        return target
    }

    private func ownedImagePath(for item: ShelfClipboardItem) -> String? {
        ownedImageURL(for: item)?.path
    }

    private func isMissingBackingFile(_ item: ShelfClipboardItem) -> Bool {
        switch item.kind {
        case .image:
            guard let path = item.imagePath, !path.isEmpty else { return true }
            return !fileManager.fileExists(atPath: path)
        case .file:
            guard !item.fileURLs.isEmpty else { return true }
            return !item.fileURLs.contains { fileManager.fileExists(atPath: $0) }
        case .text, .link, .color, .note:
            return false
        }
    }

    private func listManagedImageFiles() -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: imagesDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
        }
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    private func currentManagedStorageBytes() -> Int64 {
        let indexBytes: Int64
        if let cached = cachedIndexBytes {
            indexBytes = cached
        } else {
            let measured = fileSize(at: indexURL) ?? 0
            cachedIndexBytes = measured
            indexBytes = measured
        }
        let imagesBytes: Int64
        if let cached = cachedManagedImageBytes {
            imagesBytes = cached
        } else {
            var sum: Int64 = 0
            for fileURL in listManagedImageFiles() {
                sum += fileSize(at: fileURL) ?? 0
            }
            cachedManagedImageBytes = sum
            imagesBytes = sum
        }
        return indexBytes + imagesBytes
    }

    private func cleanupExpiredUndoSnapshots() {
        if let snapshot = lastOrganizeUndoSnapshot, clock() >= snapshot.expiresAt {
            try? fileManager.removeItem(at: snapshot.backupDirectory)
            lastOrganizeUndoSnapshot = nil
        }
        // 清理上一次进程遗留的孤立临时撤回目录。
        if lastOrganizeUndoSnapshot == nil, fileManager.fileExists(atPath: undoSnapshotRootURL.path) {
            try? fileManager.removeItem(at: undoSnapshotRootURL)
        }
    }

    /// 只删除由本存储写入 `images/` 的图片副本与对应磁盘缩略图，绝不碰用户自己的截图文件。
    private func deleteOwnedImageIfNeeded(_ item: ShelfClipboardItem) {
        try? fileManager.removeItem(at: diskThumbnailURL(for: item.id))
        guard let target = ownedImageURL(for: item) else { return }
        if let existing = cachedManagedImageBytes, let bytes = fileSize(at: target) {
            cachedManagedImageBytes = max(0, existing - bytes)
        }
        try? fileManager.removeItem(at: target)
    }

    private func storeImageFile(_ data: Data) -> URL? {
        do {
            try fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
            let url = imagesDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try data.write(to: url, options: .atomic)
            if let existing = cachedManagedImageBytes {
                cachedManagedImageBytes = existing + Int64(data.count)
            }
            return url
        } catch {
            lastError = "剪贴板图片缓存失败：\(error.localizedDescription)"
            return nil
        }
    }

    private struct ImagePayload {
        let data: Data
        let pixelWidth: Int
        let pixelHeight: Int
    }

    /// 读取剪贴板图片（PNG 优先，零解码直接透传原始字节，尺寸由后续 ImageIO 元数据头读取；仅 TIFF 转码为 PNG）。
    private func imagePayload(from pasteboard: NSPasteboard) -> ImagePayload? {
        if let png = pasteboard.data(forType: .png) {
            return ImagePayload(data: png, pixelWidth: 0, pixelHeight: 0)
        }
        if let tiff = pasteboard.data(forType: .tiff),
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        {
            return ImagePayload(data: png, pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh)
        }
        return nil
    }

    /// 只接受本地文件 URL（网页链接交给文本分类器处理）。
    private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard
            let objects = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: options
            )
        else { return [] }
        return objects.compactMap { object -> URL? in
            if let url = object as? URL {
                return url.isFileURL ? url : nil
            }
            if let url = object as? NSURL {
                let value = url as URL
                return value.isFileURL ? value : nil
            }
            return nil
        }
    }

    private static func mergedTags(_ lhs: [String], _ rhs: [String]) -> [String] {
        normalizedTags(lhs + rhs)
    }

    private static func normalizedTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in tags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    // MARK: 磁盘归档

    private struct Archive: Codable {
        var version: Int
        var items: [ShelfClipboardItem]
        var trash: [ShelfClipboardItem]
        var knownTags: [String]
        var collections: [ShelfCollection]

        init(
            version: Int,
            items: [ShelfClipboardItem],
            trash: [ShelfClipboardItem],
            knownTags: [String],
            collections: [ShelfCollection] = []
        ) {
            self.version = version
            self.items = items
            self.trash = trash
            self.knownTags = knownTags
            self.collections = collections
        }

        private enum CodingKeys: String, CodingKey {
            case version
            case items
            case trash
            case knownTags
            case collections
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            items = try container.decodeIfPresent([ShelfClipboardItem].self, forKey: .items) ?? []
            trash = try container.decodeIfPresent([ShelfClipboardItem].self, forKey: .trash) ?? []
            knownTags = try container.decodeIfPresent([String].self, forKey: .knownTags) ?? []
            collections = try container.decodeIfPresent([ShelfCollection].self, forKey: .collections) ?? []
        }
    }
}

/// 零内存占用的按需 TIFF 剪贴板提供器：仅保留磁盘路径引用，仅在老应用显式请求 `.tiff` 时才按需转码。
private final class ClipboardLazyTIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .tiff,
              let data = try? Data(contentsOf: fileURL),
              let tiff = NSBitmapImageRep(data: data)?.tiffRepresentation
        else { return }
        item.setData(tiff, forType: .tiff)
    }
}
