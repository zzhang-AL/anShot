//
//  LANFileTransferEngine.swift
//  AnShotCore
//
//  局域网零内存流式文件传输支撑组件（纯 Apple 原生框架，零第三方依赖）：
//  - RFC 7233 HTTP Range 解析与校验；
//  - 纯 Swift 流式 ZIP（Store 模式 + Data Descriptor + IEEE CRC32），零临时磁盘占用；
//  - 上传文件名安全清洗与重名防覆盖；
//  - 按来源 IP 滑动窗口鉴权失败限流器（HTTP 429）。
//

import CryptoKit
import Foundation
import zlib

// MARK: - 局域网共享与接收数据模型

/// 登记到本机局域网直传列表的共享文件或文件夹（仅保留路径元数据，零内存拷贝）。
/// 注意：JSON 编码故意排除磁盘绝对路径 `path`，防止向网络泄露本机用户名与目录结构。
public struct LANSharedFileItem: Codable, Equatable, Sendable {
    public let id: String
    public let path: String
    public let name: String
    public var size: Int64
    public let isDirectory: Bool
    public var fileCount: Int
    public let mime: String
    public let createdAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, size, isDirectory, fileCount, mime, createdAtMs
    }

    public init(
        id: String,
        path: String,
        name: String,
        size: Int64,
        isDirectory: Bool,
        fileCount: Int,
        mime: String,
        createdAtMs: Int64
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.fileCount = fileCount
        self.mime = mime
        self.createdAtMs = createdAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = ""
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(Int64.self, forKey: .size)
        isDirectory = try c.decode(Bool.self, forKey: .isDirectory)
        fileCount = try c.decode(Int.self, forKey: .fileCount)
        mime = try c.decode(String.self, forKey: .mime)
        createdAtMs = try c.decode(Int64.self, forKey: .createdAtMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(size, forKey: .size)
        try c.encode(isDirectory, forKey: .isDirectory)
        try c.encode(fileCount, forKey: .fileCount)
        try c.encode(mime, forKey: .mime)
        try c.encode(createdAtMs, forKey: .createdAtMs)
    }
}

/// 局域网分片上传完成后的落盘记录。
public struct LANReceivedFileInfo: Equatable, Sendable {
    public let uploadId: String
    public let fileURL: URL
    public let fileName: String
    public let size: Int64
    public let sha256: String
    public let mime: String

    public init(
        uploadId: String,
        fileURL: URL,
        fileName: String,
        size: Int64,
        sha256: String,
        mime: String
    ) {
        self.uploadId = uploadId
        self.fileURL = fileURL
        self.fileName = fileName
        self.size = size
        self.sha256 = sha256
        self.mime = mime
    }
}

// MARK: - RFC 7233 HTTP Byte Range 解析器

public enum LANByteRangeResult: Equatable, Sendable {
    case full
    case partial(start: Int64, end: Int64)
    case unsatisfiable
}

public enum LANHTTPRangeParser {

    /// 解析单个 `Range: bytes=...` 请求头，支持 `start-`、`start-end` 与 `-suffix`。
    public static func parse(header: String?, fileSize: Int64) -> LANByteRangeResult {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .full
        }
        guard fileSize > 0 else {
            return .unsatisfiable
        }
        let lower = raw.lowercased()
        guard lower.hasPrefix("bytes=") else {
            return .full
        }
        let specList = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        // 仅处理单段 Range；多段 Range 规范允许服务端回退返回完整实体
        if specList.contains(",") {
            return .full
        }
        guard let dashIdx = specList.firstIndex(of: "-") else {
            // 按 RFC 7233 语法非法时忽略 Range 并返回完整实体
            return .full
        }
        let startPart = specList[..<dashIdx].trimmingCharacters(in: .whitespaces)
        let endPart = specList[specList.index(after: dashIdx)...].trimmingCharacters(in: .whitespaces)

        func isAllAsciiDigits(_ s: String) -> Bool {
            !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        }

        let start: Int64
        let end: Int64

        if startPart.isEmpty {
            // 后缀范围：bytes=-500
            guard isAllAsciiDigits(endPart) else { return .full }
            if let suffix = Int64(endPart) {
                guard suffix > 0 else { return .unsatisfiable }
                start = max(0, fileSize - suffix)
                end = fileSize - 1
            } else {
                // 超大纯数字后缀按 RFC 7233 覆盖完整文件
                start = 0
                end = fileSize - 1
            }
        } else {
            guard isAllAsciiDigits(startPart) else { return .full }
            guard let parsedStart = Int64(startPart) else {
                // 合法数字但远超 Int64.max，必然超过任何本地文件大小 -> 416
                return .unsatisfiable
            }
            if parsedStart >= fileSize {
                return .unsatisfiable
            }
            start = parsedStart
            if endPart.isEmpty {
                end = fileSize - 1
            } else {
                guard isAllAsciiDigits(endPart) else { return .full }
                if let parsedEnd = Int64(endPart) {
                    // start > end 属于语法非法 Range，按 RFC 7233 优雅忽略
                    guard parsedEnd >= start else { return .full }
                    end = min(fileSize - 1, parsedEnd)
                } else {
                    // 超大合法数字 last-byte-pos 按规范截断至 fileSize - 1
                    end = fileSize - 1
                }
            }
        }

        guard start >= 0, end >= start, end < fileSize else {
            return .unsatisfiable
        }
        return .partial(start: start, end: end)
    }
}

// MARK: - 文件名安全清洗、MIME 猜测与防覆盖落盘

public enum LANFileTransferUtilities {

    /// 清洗客户端提交的上传文件名，彻底防御路径穿越、控制字符与超长文件名。
    public static func sanitizeFileName(_ raw: String) -> String {
        let normalizedSlash = raw.replacingOccurrences(of: "\\", with: "/")
        let baseComponent = normalizedSlash.split(separator: "/").last.map(String.init) ?? ""

        var cleanedScalars: [UnicodeScalar] = []
        cleanedScalars.reserveCapacity(baseComponent.unicodeScalars.count)
        let forbidden: Set<UnicodeScalar> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        for scalar in baseComponent.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || forbidden.contains(scalar) {
                cleanedScalars.append("_")
            } else {
                cleanedScalars.append(scalar)
            }
        }

        let clean = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if clean.isEmpty || clean == "." || clean == ".." {
            return "file.bin"
        }

        let url = URL(fileURLWithPath: clean)
        var ext = url.pathExtension
        var stem = ext.isEmpty ? clean : url.deletingPathExtension().lastPathComponent
        if stem.isEmpty { stem = "file" }

        // 限制主文件名与扩展名长度，避免超出 APFS/HFS+ 单段 255 字节上限
        if stem.count > 120 {
            stem = String(stem.prefix(120))
        }
        if ext.count > 20 {
            ext = String(ext.prefix(20))
        }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    /// 构造兼容 RFC 5987 的 `Content-Disposition` 响应头值。
    public static func contentDisposition(inline: Bool, fileName: String) -> String {
        var asciiFallback = ""
        asciiFallback.reserveCapacity(fileName.count)
        for scalar in fileName.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E
                && scalar != "\"" && scalar != "\\" && scalar != ";"
            {
                asciiFallback.unicodeScalars.append(scalar)
            } else {
                asciiFallback.append("_")
            }
        }
        if asciiFallback.isEmpty { asciiFallback = "download" }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let utf8Encoded = fileName.addingPercentEncoding(withAllowedCharacters: allowed) ?? asciiFallback
        let mode = inline ? "inline" : "attachment"
        return "\(mode); filename=\"\(asciiFallback)\"; filename*=UTF-8''\(utf8Encoded)"
    }

    /// 在目标目录内生成不覆盖既有文件的安全落盘路径（`name.ext` -> `name (1).ext`）。
    public static func resolveCollisionSafeURL(in directory: URL, fileName: String, fileManager: FileManager = .default) -> URL {
        let initial = directory.appendingPathComponent(fileName)
        if !fileManager.fileExists(atPath: initial.path) {
            return initial
        }
        let ext = initial.pathExtension
        let stem = ext.isEmpty ? fileName : initial.deletingPathExtension().lastPathComponent
        for idx in 1..<10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let fallbackPrefix = UUID().uuidString.prefix(8).lowercased()
        return directory.appendingPathComponent("\(fallbackPrefix)_\(fileName)")
    }

    /// 按扩展名推断常见 MIME 类型。
    public static func guessMimeType(forFileName name: String) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "svg": return "image/svg+xml"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt", "log", "md", "csv": return "text/plain; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    /// 流式计算大文件 SHA-256 十六进制摘要（恒定 256 KB 缓冲，不整文件加载进内存）。
    public static func computeFileSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 判断 MIME 类型是否允许以 `?inline=1` 在同源上下文内联预览（仅白名单栅格图片，排除 SVG/HTML 杜绝脚本执行）。
    public static func isSafeInlinePreviewMime(_ mime: String) -> Bool {
        let base = mime
            .split(separator: ";", maxSplits: 1)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        return base == "image/png"
            || base == "image/jpeg"
            || base == "image/jpg"
            || base == "image/gif"
            || base == "image/webp"
            || base == "image/bmp"
            || base == "image/avif"
            || base == "image/heic"
    }

    /// 递归安全枚举目录内普通文件与空子目录（跳过符号链接防死循环），返回相对 ZIP 路径与元数据列表。
    public static func collectFilesRecursively(
        in rootURL: URL,
        archivePrefix: String,
        fileManager: FileManager = .default
    ) -> [(entryName: String, fileURL: URL, size: Int64, modifiedAt: Date, isDirectory: Bool)] {
        var collected: [(String, URL, Int64, Date, Bool)] = []
        var usedNames = Set<String>()

        func uniqueEntry(_ raw: String, isDir: Bool) -> String {
            let normalized = isDir ? (raw.hasSuffix("/") ? raw : raw + "/") : raw
            let lower = normalized.lowercased()
            if usedNames.insert(lower).inserted { return normalized }
            if isDir { return normalized }
            let ext = URL(fileURLWithPath: raw).pathExtension
            let stem = ext.isEmpty ? raw : String(raw.dropLast(ext.count + 1))
            for n in 1..<10_000 {
                let cand = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                if usedNames.insert(cand.lowercased()).inserted { return cand }
            }
            return "\(UUID().uuidString.prefix(8))_\(raw)"
        }

        func walk(dir: URL, rel: String) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            guard let items = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else { return }

            if items.isEmpty, !rel.isEmpty {
                let mtime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                collected.append((uniqueEntry(rel, isDir: true), dir, 0, mtime, true))
                return
            }

            let sorted = items.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for url in sorted {
                guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if vals.isSymbolicLink == true { continue }
                let nextRel = rel.isEmpty ? url.lastPathComponent : "\(rel)/\(url.lastPathComponent)"
                if vals.isDirectory == true {
                    walk(dir: url, rel: nextRel)
                } else {
                    let size = Int64(vals.fileSize ?? 0)
                    let mtime = vals.contentModificationDate ?? Date()
                    collected.append((uniqueEntry(nextRel, isDir: false), url, size, mtime, false))
                }
            }
        }

        walk(dir: rootURL, rel: archivePrefix)
        return collected
    }
}

// MARK: - 滑动窗口鉴权防爆破限流器

/// 线程安全、带全局容量上限的按来源 IP 滑动窗口鉴权失败限流器（防止局域网或公网 IPv6 端口暴力枚举与内存膨胀）。
public final class LANAuthRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxFailures: Int
    private let windowSeconds: TimeInterval
    private let maxTrackedIPs: Int
    public var exemptLoopback: Bool
    private var failuresByIP: [String: [Date]] = [:]

    public init(
        maxFailures: Int = 15,
        windowSeconds: TimeInterval = 60,
        maxTrackedIPs: Int = 256,
        exemptLoopback: Bool = false
    ) {
        self.maxFailures = max(1, maxFailures)
        self.windowSeconds = max(1, windowSeconds)
        self.maxTrackedIPs = max(16, maxTrackedIPs)
        self.exemptLoopback = exemptLoopback
    }

    private func isLoopback(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip == "localhost"
    }

    public func isBlocked(ip: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if exemptLoopback, isLoopback(ip) { return false }
        pruneLocked(ip: ip, now: now)
        return (failuresByIP[ip]?.count ?? 0) >= maxFailures
    }

    public func recordFailure(ip: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if exemptLoopback, isLoopback(ip) { return }
        pruneLocked(ip: ip, now: now)
        if failuresByIP[ip] == nil, failuresByIP.count >= maxTrackedIPs {
            pruneAllLocked(now: now)
            if failuresByIP.count >= maxTrackedIPs,
               let oldestKey = failuresByIP.min(by: { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) })?.key
            {
                failuresByIP.removeValue(forKey: oldestKey)
            }
        }
        var list = failuresByIP[ip] ?? []
        list.append(now)
        // 单 IP 时间戳数组有界，防止持续攻击拉长数组
        if list.count > maxFailures * 2 {
            list.removeFirst(list.count - maxFailures * 2)
        }
        failuresByIP[ip] = list
    }

    public func reset(ip: String) {
        lock.lock()
        defer { lock.unlock() }
        failuresByIP.removeValue(forKey: ip)
    }

    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        failuresByIP.removeAll(keepingCapacity: false)
    }

    private func pruneLocked(ip: String, now: Date) {
        guard var list = failuresByIP[ip] else { return }
        let cutoff = now.addingTimeInterval(-windowSeconds)
        list.removeAll { $0 < cutoff }
        if list.isEmpty {
            failuresByIP.removeValue(forKey: ip)
        } else {
            failuresByIP[ip] = list
        }
    }

    private func pruneAllLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-windowSeconds)
        for (ip, list) in failuresByIP {
            let kept = list.filter { $0 >= cutoff }
            if kept.isEmpty {
                failuresByIP.removeValue(forKey: ip)
            } else {
                failuresByIP[ip] = kept
            }
        }
    }
}

// MARK: - 纯 Swift 零临时磁盘流式 ZIP（Store 模式 + Data Descriptor + IEEE CRC32）

/// 按 PKWARE ZIP32 规范逐块产出 ZIP 字节流：
/// - 使用无压缩 Store 方法（method 0）+ General Purpose Bit 3（Data Descriptor）+ Bit 11（UTF-8 文件名）；
/// - 发送前提供 `validateZip32Bounds` 预检，超出 ZIP32 安全范围（>4 GiB 或 >65535 条目）直接拒绝并返回 413，绝不产出损坏压缩包。
public final class LANStreamingZipWriter {

    public static let maxZip32ArchiveBytes: UInt64 = UInt64(UInt32.max) - 1_048_576
    public static let maxZip32EntryCount: Int = 65_535

    public struct EntryInput: Sendable {
        public let entryName: String
        public let fileURL: URL
        public let modifiedAt: Date
        public let size: Int64
        public let isDirectory: Bool

        public init(
            entryName: String,
            fileURL: URL,
            modifiedAt: Date = Date(),
            size: Int64 = 0,
            isDirectory: Bool = false
        ) {
            self.entryName = entryName
            self.fileURL = fileURL
            self.modifiedAt = modifiedAt
            self.size = size
            self.isDirectory = isDirectory
        }
    }

    /// 预检待打包条目是否处于标准 ZIP32 安全边界内（防 >4 GiB 或 >65535 条目静默截断）。
    public static func validateZip32Bounds(entries: [EntryInput]) -> Bool {
        guard entries.count <= maxZip32EntryCount else { return false }
        var estimatedBytes: UInt64 = 22
        for entry in entries {
            guard entry.size >= 0 else { return false }
            let fileBytes = UInt64(entry.size)
            guard fileBytes < maxZip32ArchiveBytes else { return false }
            let nameLen = UInt64(entry.entryName.utf8.count)
            // local header(30) + data descriptor(16) + central dir(46) + 2 * nameLen + fileBytes
            let overhead: UInt64 = 92 + nameLen * 2
            guard fileBytes <= maxZip32ArchiveBytes - overhead,
                  estimatedBytes <= maxZip32ArchiveBytes - (fileBytes + overhead)
            else {
                return false
            }
            estimatedBytes += fileBytes + overhead
        }
        return true
    }

    private struct CentralRecord {
        let nameBytes: Data
        let crc32: UInt32
        let size32: UInt32
        let dosTime: UInt16
        let dosDate: UInt16
        let localHeaderOffset32: UInt32
        let isDirectory: Bool
    }

    public static func updateCRC32(_ crc: UInt32, data: Data) -> UInt32 {
        guard !data.isEmpty else { return crc }
        var running = uLong(crc ^ 0xFFFF_FFFF)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
            var offset = 0
            let total = raw.count
            let maxChunk = Int(Int32.max)
            while offset < total {
                let chunk = min(maxChunk, total - offset)
                running = zlib.crc32(running, base.advanced(by: offset), uInt(chunk))
                offset += chunk
            }
        }
        return UInt32(truncatingIfNeeded: running) ^ 0xFFFF_FFFF
    }

    private var writtenOffset: UInt64 = 0
    private var records: [CentralRecord] = []

    public init() {}

    /// 顺序流式输出全部条目与 Central Directory；每次产出片段调用 `emit`（返回 `false` 即中止）。
    @discardableResult
    public func streamArchive(
        entries: [EntryInput],
        chunkSize: Int = 128 * 1024,
        emit: (Data) -> Bool
    ) -> Bool {
        let readChunkSize = max(8 * 1024, chunkSize)

        for entry in entries {
            let trimmedName = entry.entryName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmedName.isEmpty else { continue }
            let finalName = entry.isDirectory ? "\(trimmedName)/" : trimmedName
            let nameData = Data(finalName.utf8)
            let (dosTime, dosDate) = Self.dosDateTime(from: entry.modifiedAt)
            let localOffset = writtenOffset
            if localOffset >= UInt64(UInt32.max) { return false }

            if entry.isDirectory {
                // 空目录条目（size 0、crc 0、不依赖 Data Descriptor）
                var localHeader = Data(capacity: 30 + nameData.count)
                localHeader.appendLE(UInt32(0x04034b50))
                localHeader.appendLE(UInt16(20))
                localHeader.appendLE(UInt16(0x0800)) // UTF-8
                localHeader.appendLE(UInt16(0))
                localHeader.appendLE(dosTime)
                localHeader.appendLE(dosDate)
                localHeader.appendLE(UInt32(0))
                localHeader.appendLE(UInt32(0))
                localHeader.appendLE(UInt32(0))
                localHeader.appendLE(UInt16(nameData.count))
                localHeader.appendLE(UInt16(0))
                localHeader.append(nameData)
                guard emitTracked(localHeader, emit: emit) else { return false }
                records.append(
                    CentralRecord(
                        nameBytes: nameData,
                        crc32: 0,
                        size32: 0,
                        dosTime: dosTime,
                        dosDate: dosDate,
                        localHeaderOffset32: UInt32(localOffset),
                        isDirectory: true
                    )
                )
                continue
            }

            guard let handle = try? FileHandle(forReadingFrom: entry.fileURL) else { continue }
            defer { try? handle.close() }

            // 1. Local File Header (30 bytes + filename)，使用 bit 3 (Data Descriptor) + bit 11 (UTF-8)
            var localHeader = Data(capacity: 30 + nameData.count)
            localHeader.appendLE(UInt32(0x04034b50)) // signature
            localHeader.appendLE(UInt16(20))         // version needed 2.0
            localHeader.appendLE(UInt16(0x0808))     // flags: bit 3 + bit 11
            localHeader.appendLE(UInt16(0))          // method: 0 (Store)
            localHeader.appendLE(dosTime)
            localHeader.appendLE(dosDate)
            localHeader.appendLE(UInt32(0))          // crc32 in descriptor
            localHeader.appendLE(UInt32(0))          // comp size in descriptor
            localHeader.appendLE(UInt32(0))          // uncomp size in descriptor
            localHeader.appendLE(UInt16(nameData.count))
            localHeader.appendLE(UInt16(0))          // extra len
            localHeader.append(nameData)

            guard emitTracked(localHeader, emit: emit) else { return false }

            // 2. 流式文件内容 + 增量 CRC32
            var crc: UInt32 = 0xFFFF_FFFF
            var entrySize: UInt64 = 0
            while true {
                let data = (try? handle.read(upToCount: readChunkSize)) ?? Data()
                if data.isEmpty { break }
                crc = Self.updateCRC32(crc, data: data)
                entrySize += UInt64(data.count)
                if entrySize > Self.maxZip32ArchiveBytes { return false }
                guard emitTracked(data, emit: emit) else { return false }
            }
            let finalCRC = crc ^ 0xFFFF_FFFF
            let size32 = UInt32(entrySize)

            // 3. Data Descriptor (16 bytes)
            var desc = Data(capacity: 16)
            desc.appendLE(UInt32(0x08074b50))
            desc.appendLE(finalCRC)
            desc.appendLE(size32)
            desc.appendLE(size32)
            guard emitTracked(desc, emit: emit) else { return false }

            records.append(
                CentralRecord(
                    nameBytes: nameData,
                    crc32: finalCRC,
                    size32: size32,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    localHeaderOffset32: UInt32(localOffset),
                    isDirectory: false
                )
            )
        }

        // 4. Central Directory Records
        let cdStartOffset = writtenOffset
        var cdSize: UInt64 = 0
        for rec in records {
            var cd = Data(capacity: 46 + rec.nameBytes.count)
            cd.appendLE(UInt32(0x02014b50)) // signature
            cd.appendLE(UInt16(0x0314))     // version made by: UNIX (3) + ZIP 2.0，确保 macOS unzip 与 Finder/iOS 均按 UTF-8 还原中文路径
            cd.appendLE(UInt16(20))         // version needed
            cd.appendLE(UInt16(rec.isDirectory ? 0x0800 : 0x0808)) // flags: UTF-8 (+ Data Descriptor)
            cd.appendLE(UInt16(0))          // method: 0 (Store)
            cd.appendLE(rec.dosTime)
            cd.appendLE(rec.dosDate)
            cd.appendLE(rec.crc32)
            cd.appendLE(rec.size32)
            cd.appendLE(rec.size32)
            cd.appendLE(UInt16(rec.nameBytes.count))
            cd.appendLE(UInt16(0))          // extra len
            cd.appendLE(UInt16(0))          // comment len
            cd.appendLE(UInt16(0))          // disk number
            cd.appendLE(UInt16(0))          // internal attrs
            cd.appendLE(UInt32(rec.isDirectory ? 0x41ED_0010 : 0x81A4_0000)) // POSIX dir 0755 / file 0644
            cd.appendLE(rec.localHeaderOffset32)
            cd.append(rec.nameBytes)

            cdSize += UInt64(cd.count)
            guard emitTracked(cd, emit: emit) else { return false }
        }

        // 5. End of Central Directory (22 bytes)
        var eocd = Data(capacity: 22)
        eocd.appendLE(UInt32(0x06054b50))
        eocd.appendLE(UInt16(0))
        eocd.appendLE(UInt16(0))
        let count16 = UInt16(min(records.count, Int(UInt16.max)))
        eocd.appendLE(count16)
        eocd.appendLE(count16)
        eocd.appendLE(UInt32(min(cdSize, UInt64(UInt32.max))))
        eocd.appendLE(UInt32(min(cdStartOffset, UInt64(UInt32.max))))
        eocd.appendLE(UInt16(0))

        return emitTracked(eocd, emit: emit)
    }

    private func emitTracked(_ data: Data, emit: (Data) -> Bool) -> Bool {
        guard !data.isEmpty else { return true }
        writtenOffset += UInt64(data.count)
        return emit(data)
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0))
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second >> 1))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
