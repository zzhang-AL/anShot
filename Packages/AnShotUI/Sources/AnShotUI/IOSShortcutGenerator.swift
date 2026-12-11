import CryptoKit
import Foundation

/// 多端客户端官方分发地址（Mac 应用包内绝不内嵌 Android APK，统一指向 GitHub Releases）。
public enum ShelfSyncDistribution {
    public static let githubRepoURL = "https://github.com/zzhang-AL/anShot"
    /// 指向 GitHub 官方永久最新下载直链（统一单条 Latest Release 始终包含完整 Android APK）。
    public static let androidAPKDownloadURL = "https://github.com/zzhang-AL/anShot/releases/latest/download/anShot-Sync-Android.apk"
    public static let androidReleasesPageURL = "https://github.com/zzhang-AL/anShot/releases"
}

/// iOS 同步快捷指令类型。
public enum IOSShortcutKind: String, CaseIterable, Sendable {
    /// 单一智能双向同步（推荐：自动判断拉取或推送，支持共享菜单直传与自动化静默运行）。
    case sync
    /// 单向推送：发送 iPhone 剪贴板到 Mac。
    case push
    /// 单向拉取：从 Mac 拉取最新剪贴板到 iPhone。
    case pull

    public var filename: String {
        switch self {
        case .sync: return "anShot-Sync.shortcut"
        case .push: return "anShot-Push.shortcut"
        case .pull: return "anShot-Pull.shortcut"
        }
    }

    public var displayName: String {
        switch self {
        case .sync: return "anShot 同步"
        case .push: return "anShot 发送到 Mac"
        case .pull: return "anShot 从 Mac 拉取"
        }
    }
}

/// 预填版 iOS 快捷指令所需的连接参数。
public struct IOSShortcutConfig: Hashable, Sendable {
    public let serverURL: String
    public let roomID: String
    public let authToken: String
    public let accessKey: String

    public init(serverURL: String, roomID: String, authToken: String, accessKey: String = "") {
        self.serverURL = ShelfSyncCrypto.normalizeServerURLString(serverURL)
        self.roomID = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessKey = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isValid: Bool {
        !serverURL.isEmpty && !roomID.isEmpty && !authToken.isEmpty
    }
}

public enum IOSShortcutGeneratorError: LocalizedError, Sendable {
    case invalidConfiguration
    case signerUnavailable
    case signingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "同步地址、房间号或鉴权令牌为空，无法生成快捷指令"
        case .signerUnavailable:
            return "当前 macOS 环境缺少 /usr/bin/shortcuts 签名工具"
        case .signingFailed(let detail):
            return "快捷指令签名失败：\(detail)"
        }
    }
}

/// 使用 macOS 系统自带 `/usr/bin/shortcuts sign --mode anyone` 生成官方 AEA1 签名的 iOS 快捷指令。
///
/// 无需付费 Apple 开发者证书、不会 7 天过期、不占后台内存；
/// 局域网或本机导出时直接预填服务器地址与配对凭证，iPhone 点一下即可安装使用。
public enum IOSShortcutGenerator {

    private struct CacheKey: Hashable {
        let kind: IOSShortcutKind
        let config: IOSShortcutConfig
    }

    private static let templateVersion = "v2"
    private static let diskCacheMaxAgeSeconds: TimeInterval = 180 * 24 * 3600
    private static let diskCacheMaxFiles = 16
    public static let defaultSignTimeoutSeconds: TimeInterval = 20

    private final class CacheBox: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: Data] = [:]
        private var order: [CacheKey] = []
        private var inFlight: [CacheKey: DispatchGroup] = [:]
        private let maxEntries = 12
        private var cacheDirectoryOverride: URL?

        func setCacheDirectoryOverride(_ url: URL?) {
            lock.lock()
            cacheDirectoryOverride = url
            lock.unlock()
        }

        func existingInFlightGroup(_ key: CacheKey) -> DispatchGroup? {
            lock.lock()
            defer { lock.unlock() }
            return inFlight[key]
        }

        func get(_ key: CacheKey) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ key: CacheKey, data: Data) {
            lock.lock()
            defer { lock.unlock() }
            if entries[key] == nil {
                order.append(key)
            }
            entries[key] = data
            while order.count > maxEntries {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }

        func clearMemory() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
        }

        /// 返回 `(existingGroup, ownedGroup)`：若已有同 Key 正在签名则返回 existingGroup 供等待复用，否则新建 ownedGroup 占有签名权。
        func beginSigning(_ key: CacheKey) -> (existing: DispatchGroup?, owned: DispatchGroup?) {
            lock.lock()
            defer { lock.unlock() }
            if let existing = inFlight[key] {
                return (existing, nil)
            }
            let group = DispatchGroup()
            group.enter()
            inFlight[key] = group
            return (nil, group)
        }

        func endSigning(_ key: CacheKey, owned: DispatchGroup) {
            lock.lock()
            if inFlight[key] === owned {
                inFlight.removeValue(forKey: key)
            }
            lock.unlock()
            owned.leave()
        }

        func resolveDiskCacheDirectory() -> URL {
            lock.lock()
            let override = cacheDirectoryOverride
            lock.unlock()
            if let override { return override }
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base
                .appendingPathComponent("anShot", isDirectory: true)
                .appendingPathComponent("signed-shortcuts", isDirectory: true)
        }
    }

    private static let cache = CacheBox()
    private static let prewarmQueue = DispatchQueue(label: "com.anshot.shortcut-prewarm", qos: .utility, attributes: .concurrent)
    private static let shortcutsExecutablePath = "/usr/bin/shortcuts"

    /// 供单元测试注入独立磁盘缓存目录并重置内存缓存。
    internal static func setCacheDirectoryOverrideForTesting(_ url: URL?) {
        cache.setCacheDirectoryOverride(url)
        cache.clearMemory()
    }

    /// 仅用于测试预置缓存条目。
    internal static func seedCachedShortcutForTesting(kind: IOSShortcutKind, config: IOSShortcutConfig, data: Data) {
        let key = CacheKey(kind: kind, config: config)
        cache.set(key, data: data)
        writeDiskCache(key: key, data: data)
    }

    private static func diskCacheFileURL(for key: CacheKey) -> URL {
        let raw = "\(templateVersion)|\(key.kind.rawValue)|\(key.config.serverURL)|\(key.config.roomID)|\(key.config.authToken)|\(key.config.accessKey)"
        let digest = SHA256.hash(data: Data(raw.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return cache.resolveDiskCacheDirectory().appendingPathComponent("\(templateVersion)-\(key.kind.rawValue)-\(digest).shortcut")
    }

    private static func readDiskCache(for key: CacheKey) -> Data? {
        let url = diskCacheFileURL(for: key)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let mdate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mdate) > diskCacheMaxAgeSeconds
        {
            try? fm.removeItem(at: url)
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              data.count >= 16,
              data.starts(with: Data("AEA1".utf8))
        else {
            try? fm.removeItem(at: url)
            return nil
        }
        return data
    }

    private static func writeDiskCache(key: CacheKey, data: Data) {
        guard data.count >= 16, data.starts(with: Data("AEA1".utf8)) else { return }
        let dir = cache.resolveDiskCacheDirectory()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = diskCacheFileURL(for: key)
            try data.write(to: url, options: .atomic)
            pruneDiskCache(in: dir)
        } catch {
            // 磁盘缓存写入失败不影响内存返回
        }
    }

    private static func pruneDiskCache(in dir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > diskCacheMaxFiles else { return }
        let sorted = urls.sorted { lhs, rhs in
            let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d1 < d2
        }
        for stale in sorted.prefix(urls.count - diskCacheMaxFiles) {
            try? fm.removeItem(at: stale)
        }
    }

    /// 0ms 查询已签名的快捷指令缓存（依次命中内存与磁盘缓存，绝不阻塞或拉起子进程）。
    public static func cachedSignedShortcut(
        kind: IOSShortcutKind,
        config: IOSShortcutConfig
    ) -> Data? {
        guard config.isValid else { return nil }
        let key = CacheKey(kind: kind, config: config)
        if let mem = cache.get(key) {
            return mem
        }
        if let disk = readDiskCache(for: key) {
            cache.set(key, data: disk)
            return disk
        }
        return nil
    }

    /// 在后台静默预热签名并落盘缓存（命中缓存时 0ms 回调，避免手机打开扫码页才苦等 Apple 在线公证）。
    public static func prewarmSignedShortcut(
        kind: IOSShortcutKind,
        config: IOSShortcutConfig,
        completion: (@Sendable (Data?) -> Void)? = nil
    ) {
        guard config.isValid else {
            completion?(nil)
            return
        }
        if let cached = cachedSignedShortcut(kind: kind, config: config) {
            completion?(cached)
            return
        }
        guard isSystemSignerAvailable else {
            completion?(nil)
            return
        }
        let cacheKey = CacheKey(kind: kind, config: config)
        if let existing = cache.existingInFlightGroup(cacheKey) {
            if let completion {
                existing.notify(queue: prewarmQueue) {
                    completion(cachedSignedShortcut(kind: kind, config: config))
                }
            }
            return
        }
        prewarmQueue.async {
            let signed = try? generateSignedShortcut(kind: kind, config: config)
            completion?(signed)
        }
    }

    /// 检测本机 `/usr/bin/shortcuts` 工具是否可用。
    public static var isSystemSignerAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: shortcutsExecutablePath)
    }

    /// 构造未签名的二进制 plist 快捷指令数据（已将连接参数直接写入动作）。
    public static func buildUnsignedWorkflowData(
        kind: IOSShortcutKind,
        config: IOSShortcutConfig
    ) throws -> Data {
        guard config.isValid else {
            throw IOSShortcutGeneratorError.invalidConfiguration
        }
        let actions: [[String: Any]]
        let iconColor: Int
        let iconGlyph: Int

        switch kind {
        case .push:
            actions = buildPushActions(config: config)
            iconColor = 4282601983
            iconGlyph = 59771
        case .pull:
            actions = buildPullActions(config: config)
            iconColor = 4292093695
            iconGlyph = 59770
        case .sync:
            actions = buildSmartSyncActions(config: config)
            iconColor = 4282601983
            iconGlyph = 59746
        }

        let workflow: [String: Any] = [
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowClientVersion": "2605.0.5",
            "WFWorkflowHasOutputFallback": false,
            "WFWorkflowHasShortcutInputVariables": kind == .sync,
            "WFWorkflowIcon": [
                "WFWorkflowIconStartColor": iconColor,
                "WFWorkflowIconGlyphNumber": iconGlyph,
            ],
            "WFWorkflowImportQuestions": [[String: Any]](),
            "WFWorkflowInputContentItemClasses": [
                "WFStringContentItem",
                "WFImageContentItem",
                "WFURLContentItem",
                "WFGenericFileContentItem",
            ],
            "WFWorkflowOutputContentItemClasses": [String](),
            "WFWorkflowTypes": ["NCWidget", "ActionExtension"],
            "WFWorkflowActions": actions,
        ]

        return try PropertyListSerialization.data(fromPropertyList: workflow, format: .binary, options: 0)
    }

    /// 生成并签名（带内存 + 磁盘缓存、并发去重与 20s 硬超时）可直接安装到 iPhone 的 AEA1 `.shortcut` 字节数据。
    ///
    /// 注意：首次签名会调用外部 `/usr/bin/shortcuts sign --mode anyone`，请在后台线程调用以免阻塞主线程。
    public static func generateSignedShortcut(
        kind: IOSShortcutKind,
        config: IOSShortcutConfig,
        timeoutSeconds: TimeInterval = defaultSignTimeoutSeconds
    ) throws -> Data {
        guard config.isValid else {
            throw IOSShortcutGeneratorError.invalidConfiguration
        }
        if let cached = cachedSignedShortcut(kind: kind, config: config) {
            return cached
        }
        guard isSystemSignerAvailable else {
            throw IOSShortcutGeneratorError.signerUnavailable
        }

        let cacheKey = CacheKey(kind: kind, config: config)
        let effectiveTimeout = max(3, timeoutSeconds)

        // 并发请求同一配置时合并为单次签名进程，防止多个 17s 请求串行排队叠加
        let claim = cache.beginSigning(cacheKey)
        if let existing = claim.existing {
            _ = existing.wait(timeout: .now() + effectiveTimeout)
            if let cached = cachedSignedShortcut(kind: kind, config: config) {
                return cached
            }
            throw IOSShortcutGeneratorError.signingFailed("等待并发签名完成超时")
        }
        let ownedGroup = claim.owned!
        defer { cache.endSigning(cacheKey, owned: ownedGroup) }

        if let cached = cachedSignedShortcut(kind: kind, config: config) {
            return cached
        }

        let rawData = try buildUnsignedWorkflowData(kind: kind, config: config)
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("anshot-shortcut-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let inputURL = tempDir.appendingPathComponent("raw.shortcut")
        let outputURL = tempDir.appendingPathComponent(kind.filename)
        try rawData.write(to: inputURL, options: .atomic)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shortcutsExecutablePath)
        process.arguments = [
            "sign",
            "--mode", "anyone",
            "--input", inputURL.path,
            "--output", outputURL.path,
        ]
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        // stdout 不需要读取：重定向至 nullDevice，杜绝输出超过 64 KB 管道缓冲引发子进程永久阻塞死锁
        process.standardOutput = FileHandle.nullDevice

        final class StderrCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()
            func append(_ chunk: Data) {
                lock.lock()
                if buffer.count < 16_384 {
                    buffer.append(chunk.prefix(16_384 - buffer.count))
                }
                lock.unlock()
            }
            func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return buffer
            }
        }
        let stderrCollector = StderrCollector()
        let stderrHandle = stderrPipe.fileHandleForReading
        stderrHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrCollector.append(chunk)
            }
        }
        defer {
            stderrHandle.readabilityHandler = nil
            try? stderrHandle.close()
        }

        let exitSema = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSema.signal()
        }

        try process.run()
        if exitSema.wait(timeout: .now() + effectiveTimeout) == .timedOut {
            process.terminate()
            if exitSema.wait(timeout: .now() + 1.5) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exitSema.wait(timeout: .now() + 0.5)
            }
            throw IOSShortcutGeneratorError.signingFailed("Apple 签名服务响应超时，请稍后重试或使用预签名通用模板")
        }

        guard process.terminationStatus == 0,
              let signedData = try? Data(contentsOf: outputURL),
              !signedData.isEmpty
        else {
            stderrHandle.readabilityHandler = nil
            let tail = (try? stderrHandle.readToEnd()) ?? Data()
            var combinedErr = stderrCollector.snapshot()
            combinedErr.append(tail)
            let errText = String(data: combinedErr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知错误"
            throw IOSShortcutGeneratorError.signingFailed(errText.isEmpty ? "未知错误" : errText)
        }

        cache.set(cacheKey, data: signedData)
        writeDiskCache(key: cacheKey, data: signedData)
        return signedData
    }

    // MARK: - 动作构造辅助

    private static let syncedSentinel = "__ANSHOT_SYNCED__"
    private static let imageTypePattern = "image|photo|图像|影像|圖片|照片|画像|png|jpeg|jpg|heic|heif|gif|webp|tiff|bmp"
    private static let webPageTypePattern = "safari|web\\s*page|网页|網頁"

    /// 类型安全的 POST 动作段（彻底规避 Apple Shortcuts 对 URL 使用 File Body 时自动抓取整页 HTML 的陷阱）：
    /// - 图片类型（截图/相册）：以 `File` 发送原始图片二进制；
    /// - Safari 网页对象：提取 `WFURLContentItem` 后以 `JSON({"text": ...})` 发送纯 URL；
    /// - URL / 纯文本 / 富文本 / 空：强转为 `WFStringContentItem` 以 `JSON({"text": ...})` 发送原文，零网页抓取。
    /// 返回 `(actions, resultUUID)`，`resultUUID` 为外层 `End If` 的输出（即命中的 `downloadurl` 响应内容）。
    private static func buildTypedPostActions(
        sourceAttachment: [String: Any],
        sourceTokenValue: [String: Any],
        sourceURLTokenValue: [String: Any],
        targetURL: String,
        headerItems: [(String, String)]
    ) -> (actions: [[String: Any]], resultUUID: String) {
        let typeUUID = UUID().uuidString.uppercased()
        let matchImgUUID = UUID().uuidString.uppercased()
        let imgGroupID = UUID().uuidString.uppercased()
        let imgReqUUID = UUID().uuidString.uppercased()
        let matchWebUUID = UUID().uuidString.uppercased()
        let webGroupID = UUID().uuidString.uppercased()
        let webReqUUID = UUID().uuidString.uppercased()
        let textReqUUID = UUID().uuidString.uppercased()
        let webResultUUID = UUID().uuidString.uppercased()
        let finalResultUUID = UUID().uuidString.uppercased()

        let headersDict = dictionaryFieldValue(headerItems)
        let actions: [[String: Any]] = [
            // 1) 读取项目本地类型名（纯元数据，0 网络请求）
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getitemtype",
                "WFWorkflowActionParameters": [
                    "UUID": typeUUID,
                    "WFInput": sourceAttachment,
                ] as [String: Any],
            ],
            // 2) 判断是否为图片类型（覆盖中/英/繁/日常见图片类型名）
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.text.match",
                "WFWorkflowActionParameters": [
                    "UUID": matchImgUUID,
                    "text": singleActionTokenString(uuid: typeUUID, name: "类型"),
                    "WFMatchTextPattern": imageTypePattern,
                    "WFMatchTextCaseSensitive": false,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": imgGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": conditionalVariableInput(
                        actionOutputAttachment(uuid: matchImgUUID, name: "匹配结果")
                    ),
                ] as [String: Any],
            ],
            // 2a) 图片分支：保持 File 二进制上传原图
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": [
                    "UUID": imgReqUUID,
                    "WFURL": targetURL,
                    "WFHTTPMethod": "POST",
                    "WFHTTPBodyType": "File",
                    "WFRequestVariable": sourceAttachment,
                    "ShowHeaders": true,
                    "WFHTTPHeaders": headersDict,
                ] as [String: Any],
            ],
            // 2b) 非图片分支（URL / Safari 网页 / 纯文本 / 空）
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": imgGroupID,
                    "WFControlFlowMode": 1,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.text.match",
                "WFWorkflowActionParameters": [
                    "UUID": matchWebUUID,
                    "text": singleActionTokenString(uuid: typeUUID, name: "类型"),
                    "WFMatchTextPattern": webPageTypePattern,
                    "WFMatchTextCaseSensitive": false,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": webGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": conditionalVariableInput(
                        actionOutputAttachment(uuid: matchWebUUID, name: "匹配结果")
                    ),
                ] as [String: Any],
            ],
            // Safari 网页对象：仅提取页面 URL 发送
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": [
                    "UUID": webReqUUID,
                    "WFURL": targetURL,
                    "WFHTTPMethod": "POST",
                    "WFHTTPBodyType": "JSON",
                    "WFJSONValues": jsonTextDictionary(tokenString: sourceURLTokenValue),
                    "ShowHeaders": true,
                    "WFHTTPHeaders": headersDict,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": webGroupID,
                    "WFControlFlowMode": 1,
                ] as [String: Any],
            ],
            // 普通 URL / 文本 / 空剪贴板：以纯文本 JSON 发送，绝不触发网页 HTML 抓取
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": [
                    "UUID": textReqUUID,
                    "WFURL": targetURL,
                    "WFHTTPMethod": "POST",
                    "WFHTTPBodyType": "JSON",
                    "WFJSONValues": jsonTextDictionary(tokenString: sourceTokenValue),
                    "ShowHeaders": true,
                    "WFHTTPHeaders": headersDict,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "UUID": webResultUUID,
                    "GroupingIdentifier": webGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "UUID": finalResultUUID,
                    "GroupingIdentifier": imgGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
        ]
        return (actions, finalResultUUID)
    }

    /// 单指令智能双向同步动作流：
    /// - 从相册/网页「共享」触发：按类型安全强制推送到 Mac（URL 仅发纯链接，绝不抓 HTML）；
    /// - 常规/自动化/轻点背面触发：读取剪贴板提交 `/api/v1/shortcuts/sync`，由服务端自动判断方向；
    ///   若返回 Mac 新内容则自动写入 iPhone 剪贴板，若返回同步完成哨兵则保持原剪贴板不变，全程静默无菜单。
    private static func buildSmartSyncActions(config: IOSShortcutConfig) -> [[String: Any]] {
        let shareGroupID = UUID().uuidString.uppercased()
        let clipUUID = UUID().uuidString.uppercased()
        let sentinelGroupID = UUID().uuidString.uppercased()
        let nonEmptyGroupID = UUID().uuidString.uppercased()

        let encodedRoom = config.roomID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.roomID
        let smartSyncURL = "\(config.serverURL)/api/v1/shortcuts/sync?room=\(encodedRoom)&device=iPhone&platform=ios"
        let sharePushURL = "\(config.serverURL)/api/v1/shortcuts/sync?room=\(encodedRoom)&force=push&device=iPhone&platform=ios"

        var headerItems: [(String, String)] = [
            ("Authorization", "Bearer \(config.authToken)"),
            ("X-Device-Name", "iPhone"),
            ("X-Platform", "ios"),
        ]
        if !config.accessKey.isEmpty {
            headerItems.append(("X-Access-Key", config.accessKey))
        }

        let sharePost = buildTypedPostActions(
            sourceAttachment: extensionInputAttachment(),
            sourceTokenValue: singleExtensionTokenString(coerceClass: "WFStringContentItem"),
            sourceURLTokenValue: singleExtensionTokenString(coerceClass: "WFURLContentItem"),
            targetURL: sharePushURL,
            headerItems: headerItems
        )

        let clipPost = buildTypedPostActions(
            sourceAttachment: actionOutputAttachment(uuid: clipUUID, name: "剪贴板"),
            sourceTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFStringContentItem"),
            sourceURLTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFURLContentItem"),
            targetURL: smartSyncURL,
            headerItems: headerItems
        )

        var list: [[String: Any]] = [
            // 1) 若通过系统共享表单传入图片/链接/文本，直接推送到 Mac
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": shareGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": conditionalVariableInput(extensionInputAttachment()),
                ] as [String: Any],
            ],
        ]
        list.append(contentsOf: sharePost.actions)
        list.append(contentsOf: [
            // 2) 否则（自动化 / 轻点背面 / 直接点击）：读取剪贴板走智能双向同步
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": shareGroupID,
                    "WFControlFlowMode": 1,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getclipboard",
                "WFWorkflowActionParameters": [
                    "UUID": clipUUID,
                ],
            ],
        ])
        list.append(contentsOf: clipPost.actions)
        list.append(contentsOf: [
            // 若服务端返回哨兵（说明已把手机新内容推到 Mac 或两边一致），跳过写入以保护原剪贴板
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": sentinelGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 4,
                    "WFConditionalActionString": syncedSentinel,
                    "WFInput": conditionalVariableInput(
                        actionOutputAttachment(uuid: clipPost.resultUUID, name: "如果的结果", coerceToString: true)
                    ),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": sentinelGroupID,
                    "WFControlFlowMode": 1,
                ] as [String: Any],
            ],
            // 服务端返回了 Mac 的新文本或截图 → 写入 iPhone 剪贴板
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": nonEmptyGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": conditionalVariableInput(
                        actionOutputAttachment(uuid: clipPost.resultUUID, name: "如果的结果")
                    ),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
                "WFWorkflowActionParameters": [
                    "WFInput": actionOutputAttachment(uuid: clipPost.resultUUID, name: "如果的结果"),
                ],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": nonEmptyGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": sentinelGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": shareGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
        ])
        return list
    }

    private static func buildPushActions(config: IOSShortcutConfig) -> [[String: Any]] {
        let clipUUID = UUID().uuidString.uppercased()
        let encodedRoom = config.roomID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.roomID
        let targetURL = "\(config.serverURL)/api/v1/shortcuts/push?room=\(encodedRoom)&device=iPhone&platform=ios"

        var headerItems: [(String, String)] = [
            ("Authorization", "Bearer \(config.authToken)"),
            ("X-Device-Name", "iPhone"),
            ("X-Platform", "ios"),
        ]
        if !config.accessKey.isEmpty {
            headerItems.append(("X-Access-Key", config.accessKey))
        }

        let post = buildTypedPostActions(
            sourceAttachment: actionOutputAttachment(uuid: clipUUID, name: "剪贴板"),
            sourceTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFStringContentItem"),
            sourceURLTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFURLContentItem"),
            targetURL: targetURL,
            headerItems: headerItems
        )

        var list: [[String: Any]] = [
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getclipboard",
                "WFWorkflowActionParameters": [
                    "UUID": clipUUID,
                ],
            ],
        ]
        list.append(contentsOf: post.actions)
        list.append([
            "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
            "WFWorkflowActionParameters": [
                "WFNotificationActionTitle": "anShot 已发送到 Mac",
                "WFNotificationActionBody": "在 Mac 上直接 ⌘V 粘贴即可",
            ],
        ])
        return list
    }

    private static func buildPullActions(config: IOSShortcutConfig) -> [[String: Any]] {
        let reqUUID = UUID().uuidString.uppercased()
        let encodedRoom = config.roomID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.roomID
        let targetURL = "\(config.serverURL)/api/v1/shortcuts/latest?room=\(encodedRoom)"

        var headerItems: [(String, String)] = [
            ("Authorization", "Bearer \(config.authToken)"),
        ]
        if !config.accessKey.isEmpty {
            headerItems.append(("X-Access-Key", config.accessKey))
        }

        return [
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                "WFWorkflowActionParameters": [
                    "UUID": reqUUID,
                    "WFURL": targetURL,
                    "WFHTTPMethod": "GET",
                    "ShowHeaders": true,
                    "WFHTTPHeaders": dictionaryFieldValue(headerItems),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
                "WFWorkflowActionParameters": [
                    "WFInput": actionOutputAttachment(uuid: reqUUID, name: "URL 的内容"),
                ],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
                "WFWorkflowActionParameters": [
                    "WFNotificationActionTitle": "anShot 已同步到 iPhone 剪贴板",
                    "WFNotificationActionBody": "现在可直接粘贴 Mac 最新内容",
                ],
            ],
        ]
    }

    private static func singleActionTokenString(uuid: String, name: String, coerceClass: String? = nil) -> [String: Any] {
        var att: [String: Any] = [
            "OutputName": name,
            "OutputUUID": uuid,
            "Type": "ActionOutput",
        ]
        if let coerceClass {
            att["Aggrandizements"] = [
                [
                    "Type": "WFCoercionVariableAggrandizement",
                    "CoercionItemClass": coerceClass,
                ],
            ]
        }
        return [
            "Value": [
                "attachmentsByRange": ["{0, 1}": att],
                "string": "\u{FFFC}",
            ],
            "WFSerializationType": "WFTextTokenString",
        ]
    }

    private static func singleExtensionTokenString(coerceClass: String? = nil) -> [String: Any] {
        var att: [String: Any] = [
            "Type": "ExtensionInput",
        ]
        if let coerceClass {
            att["Aggrandizements"] = [
                [
                    "Type": "WFCoercionVariableAggrandizement",
                    "CoercionItemClass": coerceClass,
                ],
            ]
        }
        return [
            "Value": [
                "attachmentsByRange": ["{0, 1}": att],
                "string": "\u{FFFC}",
            ],
            "WFSerializationType": "WFTextTokenString",
        ]
    }

    private static func jsonTextDictionary(tokenString: [String: Any]) -> [String: Any] {
        [
            "Value": [
                "WFDictionaryFieldValueItems": [
                    [
                        "WFItemType": 0,
                        "WFKey": plainTokenString("text"),
                        "WFValue": tokenString,
                    ] as [String: Any],
                ],
            ],
            "WFSerializationType": "WFDictionaryFieldValue",
        ]
    }

    private static func plainTokenString(_ text: String) -> [String: Any] {
        [
            "Value": [
                "attachmentsByRange": [String: Any](),
                "string": text,
            ],
            "WFSerializationType": "WFTextTokenString",
        ]
    }

    private static func actionOutputAttachment(uuid: String, name: String, coerceToString: Bool = false) -> [String: Any] {
        var value: [String: Any] = [
            "OutputName": name,
            "OutputUUID": uuid,
            "Type": "ActionOutput",
        ]
        if coerceToString {
            value["Aggrandizements"] = [
                [
                    "Type": "WFCoercionVariableAggrandizement",
                    "CoercionItemClass": "WFStringContentItem",
                ],
            ]
        }
        return [
            "Value": value,
            "WFSerializationType": "WFTextTokenAttachment",
        ]
    }

    private static func extensionInputAttachment() -> [String: Any] {
        [
            "Value": [
                "Type": "ExtensionInput",
            ],
            "WFSerializationType": "WFTextTokenAttachment",
        ]
    }

    private static func conditionalVariableInput(_ attachment: [String: Any]) -> [String: Any] {
        [
            "Type": "Variable",
            "Variable": attachment,
        ]
    }

    private static func dictionaryFieldValue(_ pairs: [(String, String)]) -> [String: Any] {
        let items: [[String: Any]] = pairs.map { key, value in
            [
                "WFItemType": 0,
                "WFKey": plainTokenString(key),
                "WFValue": plainTokenString(value),
            ]
        }
        return [
            "Value": [
                "WFDictionaryFieldValueItems": items,
            ],
            "WFSerializationType": "WFDictionaryFieldValue",
        ]
    }
}
