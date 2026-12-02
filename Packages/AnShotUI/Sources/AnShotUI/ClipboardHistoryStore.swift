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
import ImageIO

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

    public var totalCleanedItems: Int {
        expiredRemovedCount + limitEvictedCount + missingRemovedCount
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

    /// 内容指纹：用于「相同内容去重置顶」与轮询后的二次去重。
    ///
    /// 图片按路径区分（每次采集都会落成独立小副本，跨次内容哈希的收益
    /// 不值一次整图读盘），其余类型按规范化后的正文比较。
    public var contentSignature: String {
        switch kind {
        case .image:
            return "image:" + (imagePath ?? id.uuidString)
        case .file:
            return "file:" + fileURLs.joined(separator: "\u{1F}")
        case .color:
            return "color:" + ((colorHex ?? textContent ?? title).uppercased())
        case .link:
            return "link:" + (textContent ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        case .note:
            return "note:" + (textContent ?? "")
        case .text:
            return "text:" + (textContent ?? title)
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
    private static let undoSnapshotDirectoryName = ".undo-snapshot"
    private static let undoSnapshotLifetime: TimeInterval = 300
    private static let knownTagsDefaultsKey = "clipboardHistory.knownTags"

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

    private var pollTimer: Timer?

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
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// 停止轮询（关闭总开关 / 销毁控制器时调用）。
    public func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        isMonitoring = false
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
        let urls = fileURLs(from: pasteboard)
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

        // 2) 图片：像素先落盘成小副本，JSON 里只留路径（尊重单张图片大小上限）。
        if let payload = imagePayload(from: pasteboard) {
            if policy.maximumImageBytes > 0, Int64(payload.data.count) > policy.maximumImageBytes {
                let limitText = ShelfStorageStats.formattedByteCount(policy.maximumImageBytes)
                lastError = "剪贴板图片超过单图大小上限（\(limitText)），已跳过缓存"
                return nil
            }
            guard let fileURL = storeImageFile(payload.data) else { return nil }
            let title: String
            if payload.pixelWidth > 0, payload.pixelHeight > 0 {
                title = "图片 \(payload.pixelWidth)×\(payload.pixelHeight)"
            } else {
                title = "剪贴板图片"
            }
            let item = ShelfClipboardItem(
                kind: .image,
                createdAt: clock(),
                title: title,
                imagePath: fileURL.path,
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

    /// 分类并追加一段文本。
    @discardableResult
    public func addText(
        _ text: String,
        sourceAppName: String? = nil,
        tags: [String] = []
    ) -> ShelfClipboardItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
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
    /// 只引用磁盘上的文件，不复制也不读取内容。
    @discardableResult
    public func addImage(
        filePath: String,
        title: String? = nil,
        sourceAppName: String? = nil,
        tags: [String] = []
    ) -> ShelfClipboardItem {
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let item = ShelfClipboardItem(
            kind: .image,
            createdAt: clock(),
            title: title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? title!
                : fileName,
            imagePath: filePath,
            sourceAppName: sourceAppName,
            tags: tags
        )
        return record(item)
    }

    /// 插入 / 去重置顶一条条目。
    ///
    /// 相同内容（按 `contentSignature`）不会产生第二条：旧条目的置顶状态、
    /// 标签与 id 全部保留，只刷新时间并移到最前。
    @discardableResult
    public func record(_ item: ShelfClipboardItem) -> ShelfClipboardItem {
        var incoming = item
        incoming.isTrash = false
        // 带进来的标签同时记入跨清空保留的标签目录。
        for tag in incoming.tags {
            registerKnownTag(tag)
        }

        if let index = items.firstIndex(where: {
            !$0.isTrash && $0.contentSignature == incoming.contentSignature
        }) {
            var existing = items.remove(at: index)
            existing.createdAt = incoming.createdAt
            // 用非空的新值补齐旧值，但绝不因为一次去重丢掉已有的标签 / 置顶。
            if !incoming.title.isEmpty { existing.title = incoming.title }
            if let textContent = incoming.textContent, !textContent.isEmpty {
                existing.textContent = textContent
            }
            if let imagePath = incoming.imagePath { existing.imagePath = imagePath }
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
            onLocalItemUpserted?(existing)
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
        var incoming = item
        incoming.isTrash = false

        let saved: ShelfClipboardItem
        if let idIndex = items.firstIndex(where: { $0.id == incoming.id }) {
            var existing = items.remove(at: idIndex)
            existing.title = incoming.title.isEmpty ? existing.title : incoming.title
            if let text = incoming.textContent, !text.isEmpty { existing.textContent = text }
            if let imagePath = incoming.imagePath, !imagePath.isEmpty { existing.imagePath = imagePath }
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
            items.insert(existing, at: 0)
            saved = existing
        } else if let sigIndex = items.firstIndex(where: {
            !$0.isTrash && $0.contentSignature == incoming.contentSignature
        }) {
            var existing = items.remove(at: sigIndex)
            existing.createdAt = max(existing.createdAt, incoming.createdAt)
            if let incomingUsed = incoming.lastUsedAt {
                existing.lastUsedAt = max(existing.lastUsedAt ?? .distantPast, incomingUsed)
            }
            existing.isPinned = existing.isPinned || incoming.isPinned
            existing.isFavorite = existing.isFavorite || incoming.isFavorite
            if let source = incoming.sourceAppName, !source.isEmpty { existing.sourceAppName = source }
            existing.isTrash = false
            items.insert(existing, at: 0)
            saved = existing
        } else {
            items.insert(incoming, at: 0)
            saved = incoming
        }

        enforceCapacity()
        persist()
        if copyToPasteboard {
            _ = copyItemToPasteboard(saved)
        }
        notifyChange()
        return saved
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
            snapshotExpiresAt: expiresAt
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
            if let path = item.imagePath,
                let data = try? Data(contentsOf: URL(fileURLWithPath: path))
            {
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setData(data, forType: .png)
                if let rep = NSBitmapImageRep(data: data),
                    let tiff = rep.tiffRepresentation
                {
                    pasteboardItem.setData(tiff, forType: .tiff)
                }
                pasteboardItem.setString(
                    URL(fileURLWithPath: path).absoluteString,
                    forType: .fileURL
                )
                pasteboard.clearContents()
                didWrite = pasteboard.writeObjects([pasteboardItem])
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

    /// 生成小尺寸缩略图（ImageIO 降采样，不为长截图解码整图）。
    public func thumbnail(for item: ShelfClipboardItem, maxPixelSize: Int = 480) -> NSImage? {
        guard let url = item.imageURL else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return NSImage(contentsOf: url)
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
        ]
        guard
            let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                downsampleOptions as CFDictionary
            )
        else {
            return NSImage(contentsOf: url)
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
    }

    // MARK: 持久化

    /// 从磁盘重新读取索引。
    ///
    /// 索引损坏时不抛错：剪贴板历史是便利功能，读不出来就从空开始，
    /// 损坏文件改名保留，避免静默丢弃用户数据。
    public func reloadFromDisk() {
        lastError = nil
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

    // MARK: 内部工具

    private func notifyChange() {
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
        trimTrash()

        // 3) 空间上限淘汰（优先清孤儿缓存 → 回收站受管图片 → 最旧非保护活跃图片，绝不误删刚刚入库的唯一新图）
        if policy.maximumStorageBytes > 0, currentManagedStorageBytes() > policy.maximumStorageBytes {
            let referencedPaths = Set((items + trash).compactMap { ownedImagePath(for: $0) })
            for fileURL in listManagedImageFiles() where !referencedPaths.contains(fileURL.standardizedFileURL.path) {
                try? fileManager.removeItem(at: fileURL)
                if currentManagedStorageBytes() <= policy.maximumStorageBytes { break }
            }
            while currentManagedStorageBytes() > policy.maximumStorageBytes {
                if let trashIdx = trash.lastIndex(where: { ownedImageURL(for: $0) != nil }) {
                    let removed = trash.remove(at: trashIdx)
                    deleteOwnedImageIfNeeded(removed)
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
            }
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
        var total: Int64 = fileSize(at: indexURL) ?? 0
        for fileURL in listManagedImageFiles() {
            total += fileSize(at: fileURL) ?? 0
        }
        return total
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

    /// 只删除由本存储写入 `images/` 的图片副本，绝不碰用户自己的截图文件。
    private func deleteOwnedImageIfNeeded(_ item: ShelfClipboardItem) {
        guard let target = ownedImageURL(for: item) else { return }
        try? fileManager.removeItem(at: target)
    }

    private func storeImageFile(_ data: Data) -> URL? {
        do {
            try fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
            let url = imagesDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try data.write(to: url, options: .atomic)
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

    /// 读取剪贴板图片（PNG 优先，TIFF 转码为 PNG 后落盘）。
    private func imagePayload(from pasteboard: NSPasteboard) -> ImagePayload? {
        if let png = pasteboard.data(forType: .png) {
            if let rep = NSBitmapImageRep(data: png) {
                return ImagePayload(data: png, pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh)
            }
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
