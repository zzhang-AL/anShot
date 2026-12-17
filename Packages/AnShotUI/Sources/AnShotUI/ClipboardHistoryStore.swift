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

    static let indexFileName = "index.json"
    static let imagesDirectoryName = "images"
    static let thumbnailsDirectoryName = "thumbs"
    static let undoSnapshotDirectoryName = ".undo-snapshot"
    static let undoSnapshotLifetime: TimeInterval = 300
    static let knownTagsDefaultsKey = "clipboardHistory.knownTags"

    /// 内部静默替换系统剪贴板内容（例如后台无损 PNG 精压替换）时发出的通知，
    /// 供正在轮询系统剪贴板的存储实例立即对齐 `lastChangeCount`，切断二次采集回环。
    public static let didSilentlyReplacePasteboardNotification = Notification.Name(
        "com.anshot.pasteboardDidSilentlyReplace"
    )

    // MARK: 配置

    /// 索引与图片副本的根目录（支持通过 `migrateStorage(to:)` 动态迁移）。
    public internal(set) var directory: URL

    /// 历史保留、条目数量、磁盘空间与单图上限策略（可由设置页动态更新）。
    public var policy: ShelfRetentionPolicy {
        didSet {
            maximumEntries = policy.maximumEntries
        }
    }

    /// 条目上限：置顶、收藏、分组与便签优先保留，其余按时间淘汰进回收站（`0` 表示不限）。
    public internal(set) var maximumEntries: Int

    /// 回收站上限。
    public let maximumTrashEntries: Int

    let defaults: UserDefaults
    let pasteboard: NSPasteboard
    let fileManager: FileManager
    let foregroundProvider: @MainActor () -> ClipboardForegroundContext
    let clock: @MainActor () -> Date
    var pollInterval: TimeInterval

    var imagesDirectory: URL {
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

    var indexURL: URL {
        directory.appendingPathComponent(Self.indexFileName)
    }

    var undoSnapshotRootURL: URL {
        directory.appendingPathComponent(Self.undoSnapshotDirectoryName, isDirectory: true)
    }

    // MARK: 状态

    /// 当前条目，按最近活动时间倒序（最新使用/最新采集在前）。
    public internal(set) var items: [ShelfClipboardItem] = []

    /// 回收站队列（`isTrash == true`）。
    public internal(set) var trash: [ShelfClipboardItem] = []

    /// 用户自定义收藏分组目录。
    public internal(set) var collections: [ShelfCollection] = []

    /// 最近一次读写错误（界面用于提示，不打断流程）。
    public internal(set) var lastError: String?

    /// 用户自定义标签目录（跨清空保留，存于注入的 `UserDefaults`）。
    public internal(set) var knownTags: [String] = []

    /// 一键整理 5 分钟撤回快照。
    struct OrganizeUndoSnapshot {
        let items: [ShelfClipboardItem]
        let trash: [ShelfClipboardItem]
        let collections: [ShelfCollection]
        let knownTags: [String]
        let stagedFiles: [(original: URL, backup: URL)]
        let backupDirectory: URL
        let expiresAt: Date
    }

    var lastOrganizeUndoSnapshot: OrganizeUndoSnapshot?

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
    public internal(set) var isMonitoring = false

    /// 上次读到的 `changeCount`；写入剪贴板后立即对齐，切断自触发回路。
    public internal(set) var lastChangeCount: Int = 0

    /// 数据变更单调递增版本号（供 UI 视图 O(1) 判断是否需要重建卡片树，替代全量拼接 contentSignature）。
    public internal(set) var revision: UInt64 = 0

    /// 单条文本内容持久化体积上限（512 KiB），防止复制超大日志导致 index.json 膨胀。
    public static let maximumStoredTextBytes = 512 * 1024

    /// 受管图片目录字节数与索引体积的增量缓存（nil 表示尚未扫描或已失效）。
    var cachedManagedImageBytes: Int64?
    var cachedIndexBytes: Int64?

    /// 复制图片回剪贴板时的零内存按需 TIFF 提供器。
    var lazyTIFFProvider: ClipboardLazyTIFFProvider?

    var pollTimer: Timer?
    var silentPasteboardObserver: NSObjectProtocol?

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
        installPollTimer(alignChangeCount: true)
    }

    private func installPollTimer(alignChangeCount: Bool) {
        isMonitoring = true
        if alignChangeCount {
            lastChangeCount = pasteboard.changeCount
        }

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

    /// 动态调整剪贴板轮询节拍（多端实时同步开启时提速至 0.35s 压低复制同步延迟，关闭时恢复 0.8s）。
    /// 切换频率期间保留既有 `lastChangeCount` 并立即检查一次变化，避免切频瞬间漏采剪贴板更新。
    public func setPollInterval(_ newInterval: TimeInterval) {
        let clamped = max(0.15, newInterval)
        guard abs(clamped - pollInterval) > 0.01 else { return }
        pollInterval = clamped
        if isMonitoring {
            pollTimer?.invalidate()
            pollTimer = nil
            installPollTimer(alignChangeCount: false)
            _ = pollNow()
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
        //    先读取一次 types 供文件与图片分支复用，避免纯文本复制触发多余跨进程 IPC。
        let availableTypes = pasteboard.types ?? []
        let hasFileURLType = availableTypes.contains(.fileURL)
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
        if let payload = imagePayload(from: pasteboard, availableTypes: availableTypes) {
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

    static func clampedTextContent(_ text: String) -> String {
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

    func upsertRemoteSyncedItemWithoutCommit(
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

}
