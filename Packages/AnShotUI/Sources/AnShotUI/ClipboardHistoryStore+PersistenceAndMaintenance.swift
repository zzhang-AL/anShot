//
//  ClipboardHistoryStore+PersistenceAndMaintenance.swift
//  AnShotUI
//
//  剪贴板历史存储：存储治理、整理自检、迁移与导入导出、回写剪贴板、图片懒加载与磁盘归档。
//

import AnShotCore
import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
extension ClipboardHistoryStore {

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
    nonisolated static func decodeDirectCGImage(at url: URL) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, decodeOptions)
    }

    /// 将降采样后的 `CGImage` 原子写入磁盘 JPEG 缩略图缓存（~15–25 KB）。
    nonisolated static func writeDiskThumbnailJPEG(_ image: CGImage, to cacheURL: URL) {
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

    func persist() {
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

    func preserveCorruptedIndex() {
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
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.timeIntervalSinceReferenceDate)
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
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
    nonisolated static func computeDifferenceHash(from source: CGImageSource) -> UInt64? {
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

    static func preferredTitle(existing: String, incoming: String, kind: ClipboardItemKind) -> String {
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

    func ensureImageFingerprintIfMissing(at index: Int) {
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

    func findActiveImageIndex(matchingContentHash hash: String) -> Int? {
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

    func findActiveImageIndex(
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

    func findActiveDuplicateIndex(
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

    func absorbDuplicateItems(into primary: inout ShelfClipboardItem) {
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

    func deduplicateExistingItemsInternal(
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

    func isItemAlreadyOnPasteboard(_ item: ShelfClipboardItem) -> Bool {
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

    func removeUnreferencedOwnedImage(at path: String, excludingIDs: Set<UUID>) {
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

    func notifyChange() {
        revision &+= 1
        onChange?()
    }

    func registerKnownTag(_ tag: String) {
        guard !knownTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) else {
            return
        }
        knownTags.append(tag)
        knownTags = Self.normalizedTags(knownTags)
        defaults.set(knownTags, forKey: Self.knownTagsDefaultsKey)
    }

    /// 条目是否受自动清理保护（置顶、便签永远受保护；开启保护时收藏与已分组条目同样受保护）。
    func isProtectedFromAutoEviction(_ item: ShelfClipboardItem) -> Bool {
        if item.isPinned || item.kind == .note { return true }
        if policy.protectPinnedAndFavorites {
            return item.isFavorite || !item.collectionIDs.isEmpty
        }
        return false
    }

    /// 淘汰策略：按保留时长、条目上限与空间上限依次淘汰最旧的非保护普通条目。
    func enforceCapacity() {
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

    func pruneOrphanDiskThumbnails() {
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

    func trimTrash() {
        while trash.count > maximumTrashEntries {
            let removed = trash.removeLast()
            deleteOwnedImageIfNeeded(removed)
        }
    }

    func ownedImageURL(for item: ShelfClipboardItem) -> URL? {
        guard item.kind == .image, let path = item.imagePath else { return nil }
        let ownedRoot = imagesDirectory.standardizedFileURL.path + "/"
        let target = URL(fileURLWithPath: path).standardizedFileURL
        guard target.path.hasPrefix(ownedRoot) else { return nil }
        return target
    }

    func ownedImagePath(for item: ShelfClipboardItem) -> String? {
        ownedImageURL(for: item)?.path
    }

    func isMissingBackingFile(_ item: ShelfClipboardItem) -> Bool {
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

    func listManagedImageFiles() -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: imagesDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
        }
    }

    func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    func currentManagedStorageBytes() -> Int64 {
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

    func cleanupExpiredUndoSnapshots() {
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
    func deleteOwnedImageIfNeeded(_ item: ShelfClipboardItem) {
        try? fileManager.removeItem(at: diskThumbnailURL(for: item.id))
        guard let target = ownedImageURL(for: item) else { return }
        if let existing = cachedManagedImageBytes, let bytes = fileSize(at: target) {
            cachedManagedImageBytes = max(0, existing - bytes)
        }
        try? fileManager.removeItem(at: target)
    }

    func storeImageFile(_ data: Data) -> URL? {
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

    struct ImagePayload {
        let data: Data
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static let fallbackImagePasteboardTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
    ]

    /// 读取剪贴板图片：
    /// 1. 优先非空 PNG（零解码透传原始字节，尺寸由后续 ImageIO 元数据头读取）；
    /// 2. 其次兼容 TIFF 与 JPEG/HEIC/WebP/GIF（仅在 types 声明对应 UTI 时读取，保证纯文本复制零额外 IPC）。
    func imagePayload(
        from pasteboard: NSPasteboard,
        availableTypes: [NSPasteboard.PasteboardType]? = nil
    ) -> ImagePayload? {
        let types = availableTypes ?? (pasteboard.types ?? [])
        if types.contains(.png),
           let png = pasteboard.data(forType: .png),
           !png.isEmpty
        {
            return ImagePayload(data: png, pixelWidth: 0, pixelHeight: 0)
        }
        if types.contains(.tiff),
           let tiff = pasteboard.data(forType: .tiff),
           !tiff.isEmpty,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           !png.isEmpty
        {
            return ImagePayload(data: png, pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh)
        }
        for imageType in Self.fallbackImagePasteboardTypes where types.contains(imageType) {
            guard let raw = pasteboard.data(forType: imageType), !raw.isEmpty else { continue }
            if let converted = Self.transcodeImageDataToPNG(raw) {
                return converted
            }
        }
        return nil
    }

    /// 通过 ImageIO 将 JPEG / HEIC / WebP / GIF 等栅格图片无损转存为 PNG，供暂存坞与跨端同步统一复用。
    private static func transcodeImageDataToPNG(_ rawData: Data) -> ImagePayload? {
        autoreleasepool {
            let srcOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(rawData as CFData, srcOptions),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                return nil
            }
            let outData = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                outData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cgImage, nil)
            guard CGImageDestinationFinalize(dest), outData.length > 0 else {
                return nil
            }
            return ImagePayload(
                data: outData as Data,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height
            )
        }
    }

    /// 只接受本地文件 URL（网页链接交给文本分类器处理）。
    func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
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

    static func mergedTags(_ lhs: [String], _ rhs: [String]) -> [String] {
        normalizedTags(lhs + rhs)
    }

    static func normalizedTags(_ tags: [String]) -> [String] {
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

    struct Archive: Codable {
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
final class ClipboardLazyTIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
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
