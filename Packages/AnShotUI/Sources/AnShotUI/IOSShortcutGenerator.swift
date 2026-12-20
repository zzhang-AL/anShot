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
    /// 单一智能双向同步（自动判断拉取或推送，支持共享菜单直传与自动化静默运行）。
    case sync

    public var filename: String {
        switch self {
        case .sync: return "anShot-Sync.shortcut"
        }
    }

    public var displayName: String {
        switch self {
        case .sync: return "anShot 同步"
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

    private static let templateVersion = "v3"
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

    #if DEBUG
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
    #endif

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
        let encodedRoom = config.roomID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.roomID
        let smartSyncURL = "\(config.serverURL)/api/v1/shortcuts/sync?room=\(encodedRoom)&v=2&device=iPhone&platform=ios"
        let sharePushURL = "\(config.serverURL)/api/v1/shortcuts/sync?room=\(encodedRoom)&v=2&force=push&device=iPhone&platform=ios"

        var headerItems: [(String, [String: Any])] = [
            ("Authorization", plainTokenString("Bearer \(config.authToken)")),
            ("X-Device-Name", plainTokenString("iPhone")),
            ("X-Platform", plainTokenString("ios")),
        ]
        if !config.accessKey.isEmpty {
            headerItems.append(("X-Access-Key", plainTokenString(config.accessKey)))
        }

        let actions = buildSmartSyncActions(
            sharePushURL: sharePushURL,
            smartSyncURL: smartSyncURL,
            headerItems: headerItems
        )
        return try serializeWorkflow(kind: kind, actions: actions, importQuestions: [])
    }

    /// 构造通用导入版未签名二进制 plist（首次安装弹窗粘贴 JSON 配对配置，供 Linux 服务端与静态模板复用单一真相源）。
    public static func buildUnsignedTemplateWorkflowData(
        kind: IOSShortcutKind = .sync
    ) throws -> Data {
        let loader = buildTemplateConfigLoader()
        let headerItems: [(String, [String: Any])] = [
            ("Authorization", compositeTokenString([.literal("Bearer "), .actionOutput(uuid: loader.tokenUUID, name: "词典值")])),
            ("X-Access-Key", compositeTokenString([.actionOutput(uuid: loader.keyUUID, name: "词典值")])),
            ("X-Device-Name", plainTokenString("iPhone")),
            ("X-Platform", plainTokenString("ios")),
        ]
        let sharePushURL = compositeTokenString([
            .actionOutput(uuid: loader.urlUUID, name: "词典值"),
            .literal("/api/v1/shortcuts/sync?room="),
            .actionOutput(uuid: loader.roomUUID, name: "词典值"),
            .literal("&v=2&force=push&device=iPhone&platform=ios"),
        ])
        let smartSyncURL = compositeTokenString([
            .actionOutput(uuid: loader.urlUUID, name: "词典值"),
            .literal("/api/v1/shortcuts/sync?room="),
            .actionOutput(uuid: loader.roomUUID, name: "词典值"),
            .literal("&v=2&device=iPhone&platform=ios"),
        ])
        let actions = loader.actions + buildSmartSyncActions(
            sharePushURL: sharePushURL,
            smartSyncURL: smartSyncURL,
            headerItems: headerItems
        )
        return try serializeWorkflow(kind: kind, actions: actions, importQuestions: loader.importQuestions)
    }

    /// 生成并签名通用导入版 `.shortcut`（供 `tools/generate-ios-shortcuts.py` 刷新仓库内置模板）。
    public static func generateSignedTemplateShortcut(
        kind: IOSShortcutKind = .sync,
        timeoutSeconds: TimeInterval = defaultSignTimeoutSeconds
    ) throws -> Data {
        guard isSystemSignerAvailable else {
            throw IOSShortcutGeneratorError.signerUnavailable
        }
        let rawData = try buildUnsignedTemplateWorkflowData(kind: kind)
        return try signUnsignedWorkflowData(
            rawData,
            filename: kind.filename,
            timeoutSeconds: max(3, timeoutSeconds)
        )
    }

    private static func serializeWorkflow(
        kind: IOSShortcutKind,
        actions: [[String: Any]],
        importQuestions: [[String: Any]]
    ) throws -> Data {
        let iconColor: Int
        let iconGlyph: Int
        switch kind {
        case .sync:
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
            "WFWorkflowImportQuestions": importQuestions,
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
        let signedData = try signUnsignedWorkflowData(
            rawData,
            filename: kind.filename,
            timeoutSeconds: effectiveTimeout
        )

        cache.set(cacheKey, data: signedData)
        writeDiskCache(key: cacheKey, data: signedData)
        return signedData
    }

    private static func signUnsignedWorkflowData(
        _ rawData: Data,
        filename: String,
        timeoutSeconds: TimeInterval
    ) throws -> Data {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("anshot-shortcut-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let inputURL = tempDir.appendingPathComponent("raw.shortcut")
        let outputURL = tempDir.appendingPathComponent(filename)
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
        if exitSema.wait(timeout: .now() + timeoutSeconds) == .timedOut {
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

        return signedData
    }

    // MARK: - 动作构造辅助

    private static let syncedSentinel = "__ANSHOT_SYNCED__"
    private static let pushedSentinel = "__ANSHOT_PUSHED__"
    private static let noopSentinel = "__ANSHOT_NOOP__"
    private static let disabledSentinel = "__ANSHOT_DISABLED__"
    private static let responseVariableName = "AnShotResp"
    private static let imageTypePattern = "image|photo|图像|影像|圖片|照片|画像|png|jpeg|jpg|heic|heif|gif|webp|tiff|bmp"
    private static let webPageTypePattern = "safari|web\\s*page|网页|網頁"

    /// 类型安全的 POST 动作段（彻底规避 Apple Shortcuts 对 URL 使用 File Body 时自动抓取整页 HTML 的陷阱）：
    /// - 图片类型（截图/相册）：以 `File` 发送原始图片二进制；
    /// - Safari 网页对象：提取 `WFURLContentItem` 后以 `JSON({"text": ...})` 发送纯 URL；
    /// - URL / 纯文本 / 富文本 / 空：强转为 `WFStringContentItem` 以 `JSON({"text": ...})` 发送原文，零网页抓取；
    /// - 每个分支均显式通过 `setvariable("AnShotResp")` 固化响应，彻底规避跨版本嵌套 `End If` 输出丢失问题。
    private static func buildTypedPostActions(
        sourceAttachment: [String: Any],
        sourceTokenValue: [String: Any],
        sourceURLTokenValue: [String: Any],
        targetURL: Any,
        headerItems: [(String, [String: Any])]
    ) -> [[String: Any]] {
        let typeUUID = UUID().uuidString.uppercased()
        let matchImgUUID = UUID().uuidString.uppercased()
        let imgGroupID = UUID().uuidString.uppercased()
        let imgReqUUID = UUID().uuidString.uppercased()
        let matchWebUUID = UUID().uuidString.uppercased()
        let webGroupID = UUID().uuidString.uppercased()
        let webReqUUID = UUID().uuidString.uppercased()
        let textReqUUID = UUID().uuidString.uppercased()

        let headersDict = dictionaryFieldValue(headerItems)
        return [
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
                    "ShowWhenRun": false,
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
            setVariableAction(
                name: responseVariableName,
                input: actionOutputAttachment(uuid: imgReqUUID, name: "URL 的内容")
            ),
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
                    "ShowWhenRun": false,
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
            setVariableAction(
                name: responseVariableName,
                input: actionOutputAttachment(uuid: webReqUUID, name: "URL 的内容")
            ),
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
            setVariableAction(
                name: responseVariableName,
                input: actionOutputAttachment(uuid: textReqUUID, name: "URL 的内容")
            ),
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": webGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": imgGroupID,
                    "WFControlFlowMode": 2,
                ] as [String: Any],
            ],
        ]
    }

    /// 单指令智能双向同步动作流（预填版与通用导入版共用单一实现）：
    /// - 从相册/网页「共享」触发：按类型安全强制推送并弹出静默确认横幅；
    /// - 常规/自动化/轻点背面触发：读取剪贴板提交 `/api/v1/shortcuts/sync?v=2`，按明确哨兵给出「已发送 / 已拉取 / 已是最新 / 已关闭 / 未响应」即时静默横幅反馈。
    private static func buildSmartSyncActions(
        sharePushURL: Any,
        smartSyncURL: Any,
        headerItems: [(String, [String: Any])]
    ) -> [[String: Any]] {
        let shareGroupID = UUID().uuidString.uppercased()
        let shareDisabledGroupID = UUID().uuidString.uppercased()
        let clipUUID = UUID().uuidString.uppercased()
        let pushedGroupID = UUID().uuidString.uppercased()
        let legacySyncedGroupID = UUID().uuidString.uppercased()
        let noopGroupID = UUID().uuidString.uppercased()
        let disabledGroupID = UUID().uuidString.uppercased()
        let nonEmptyGroupID = UUID().uuidString.uppercased()

        let sharePostActions = buildTypedPostActions(
            sourceAttachment: extensionInputAttachment(),
            sourceTokenValue: singleExtensionTokenString(coerceClass: "WFStringContentItem"),
            sourceURLTokenValue: singleExtensionTokenString(coerceClass: "WFURLContentItem"),
            targetURL: sharePushURL,
            headerItems: headerItems
        )

        let clipPostActions = buildTypedPostActions(
            sourceAttachment: actionOutputAttachment(uuid: clipUUID, name: "剪贴板"),
            sourceTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFStringContentItem"),
            sourceURLTokenValue: singleActionTokenString(uuid: clipUUID, name: "剪贴板", coerceClass: "WFURLContentItem"),
            targetURL: smartSyncURL,
            headerItems: headerItems
        )

        let respAsText = variableAttachment(name: responseVariableName, coerceToString: true)
        let respRaw = variableAttachment(name: responseVariableName, coerceToString: false)

        var list: [[String: Any]] = [
            // 1) 若通过系统共享表单传入图片/链接/文本，直接推送到其他设备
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
        list.append(contentsOf: sharePostActions)
        list.append(contentsOf: [
            conditionalEqualsAction(groupID: shareDisabledGroupID, input: respAsText, expected: disabledSentinel),
            notificationAction(
                title: "anShot · 同步端已关闭快捷指令",
                body: "请在 Mac 设置 → 多端同步中开启「允许 iOS 快捷指令接入」"
            ),
            conditionalElseAction(groupID: shareDisabledGroupID),
            notificationAction(
                title: "anShot · 已发送到其他设备",
                body: "共享内容已同步"
            ),
            conditionalEndAction(groupID: shareDisabledGroupID),

            // 2) 否则（自动化 / 轻点背面 / 直接点击）：读取剪贴板走智能双向同步
            conditionalElseAction(groupID: shareGroupID),
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getclipboard",
                "WFWorkflowActionParameters": [
                    "UUID": clipUUID,
                ],
            ],
        ])
        list.append(contentsOf: clipPostActions)
        list.append(contentsOf: [
            // 分支 A：已推送 iPhone 新剪贴板到其他设备
            conditionalEqualsAction(groupID: pushedGroupID, input: respAsText, expected: pushedSentinel),
            notificationAction(
                title: "anShot · 已发送到其他设备",
                body: "手机剪贴板已同步"
            ),
            conditionalElseAction(groupID: pushedGroupID),

            // 分支 B：兼容旧版服务端哨兵 __ANSHOT_SYNCED__
            conditionalEqualsAction(groupID: legacySyncedGroupID, input: respAsText, expected: syncedSentinel),
            notificationAction(
                title: "anShot · 已同步完成",
                body: "剪贴板已完成同步"
            ),
            conditionalElseAction(groupID: legacySyncedGroupID),

            // 分支 C：两端内容已经一致
            conditionalEqualsAction(groupID: noopGroupID, input: respAsText, expected: noopSentinel),
            notificationAction(
                title: "anShot · 两端已是最新",
                body: "剪贴板内容一致，无需重复同步"
            ),
            conditionalElseAction(groupID: noopGroupID),

            // 分支 D：对端显式关闭了快捷指令通道
            conditionalEqualsAction(groupID: disabledGroupID, input: respAsText, expected: disabledSentinel),
            notificationAction(
                title: "anShot · 同步端已关闭快捷指令",
                body: "请在 Mac 设置 → 多端同步中开启「允许 iOS 快捷指令接入」"
            ),
            conditionalElseAction(groupID: disabledGroupID),

            // 分支 E：服务端返回了 Mac/Android 新文本或截图 → 写入 iPhone 剪贴板并静默横幅提示
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": nonEmptyGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 100,
                    "WFInput": conditionalVariableInput(respRaw),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.setclipboard",
                "WFWorkflowActionParameters": [
                    "WFInput": respRaw,
                ],
            ],
            notificationAction(
                title: "anShot · 已同步到剪贴板",
                body: "已拉取最新内容，直接粘贴即可"
            ),
            conditionalElseAction(groupID: nonEmptyGroupID),
            notificationAction(
                title: "anShot · 同步未响应",
                body: "请检查网络或确认 Mac / 服务器在线"
            ),
            conditionalEndAction(groupID: nonEmptyGroupID),
            conditionalEndAction(groupID: disabledGroupID),
            conditionalEndAction(groupID: noopGroupID),
            conditionalEndAction(groupID: legacySyncedGroupID),
            conditionalEndAction(groupID: pushedGroupID),
            conditionalEndAction(groupID: shareGroupID),
        ])
        return list
    }

    private static func setVariableAction(name: String, input: [String: Any]) -> [String: Any] {
        [
            "WFWorkflowActionIdentifier": "is.workflow.actions.setvariable",
            "WFWorkflowActionParameters": [
                "WFVariableName": name,
                "WFInput": input,
            ] as [String: Any],
        ]
    }

    private static func notificationAction(title: String, body: String) -> [String: Any] {
        [
            "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
            "WFWorkflowActionParameters": [
                "WFNotificationActionTitle": title,
                "WFNotificationActionBody": body,
                "WFNotificationActionSound": false,
            ] as [String: Any],
        ]
    }

    private static func conditionalEqualsAction(groupID: String, input: [String: Any], expected: String) -> [String: Any] {
        [
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": [
                "GroupingIdentifier": groupID,
                "WFControlFlowMode": 0,
                "WFCondition": 4,
                "WFConditionalActionString": expected,
                "WFInput": conditionalVariableInput(input),
            ] as [String: Any],
        ]
    }

    private static func conditionalElseAction(groupID: String) -> [String: Any] {
        [
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": [
                "GroupingIdentifier": groupID,
                "WFControlFlowMode": 1,
            ] as [String: Any],
        ]
    }

    private static func conditionalEndAction(groupID: String) -> [String: Any] {
        [
            "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
            "WFWorkflowActionParameters": [
                "GroupingIdentifier": groupID,
                "WFControlFlowMode": 2,
            ] as [String: Any],
        ]
    }

    private static func variableAttachment(name: String, coerceToString: Bool = false) -> [String: Any] {
        var value: [String: Any] = [
            "VariableName": name,
            "Type": "Variable",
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

    private enum TokenPart {
        case literal(String)
        case actionOutput(uuid: String, name: String)
    }

    private struct TemplateConfigLoader {
        let actions: [[String: Any]]
        let importQuestions: [[String: Any]]
        let urlUUID: String
        let roomUUID: String
        let tokenUUID: String
        let keyUUID: String
    }

    private static func buildTemplateConfigLoader() -> TemplateConfigLoader {
        let cfgUUID = UUID().uuidString.uppercased()
        let dictUUID = UUID().uuidString.uppercased()
        let urlUUID = UUID().uuidString.uppercased()
        let roomUUID = UUID().uuidString.uppercased()
        let tokenUUID = UUID().uuidString.uppercased()
        let keyUUID = UUID().uuidString.uppercased()
        let missingCfgGroupID = UUID().uuidString.uppercased()

        let actions: [[String: Any]] = [
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.gettext",
                "WFWorkflowActionParameters": [
                    "UUID": cfgUUID,
                    "WFTextActionText": #"{"url":"","room":"","token":"","key":""}"#,
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
                "WFWorkflowActionParameters": [
                    "UUID": dictUUID,
                    "WFInput": actionOutputAttachment(uuid: cfgUUID, name: "文本"),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
                "WFWorkflowActionParameters": [
                    "UUID": urlUUID,
                    "WFDictionaryKey": "url",
                    "WFInput": actionOutputAttachment(uuid: dictUUID, name: "词典"),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
                "WFWorkflowActionParameters": [
                    "UUID": roomUUID,
                    "WFDictionaryKey": "room",
                    "WFInput": actionOutputAttachment(uuid: dictUUID, name: "词典"),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
                "WFWorkflowActionParameters": [
                    "UUID": tokenUUID,
                    "WFDictionaryKey": "token",
                    "WFInput": actionOutputAttachment(uuid: dictUUID, name: "词典"),
                ] as [String: Any],
            ],
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
                "WFWorkflowActionParameters": [
                    "UUID": keyUUID,
                    "WFDictionaryKey": "key",
                    "WFInput": actionOutputAttachment(uuid: dictUUID, name: "词典"),
                ] as [String: Any],
            ],
            // 未填写或跳过配置时给出明确提示并提前退出，避免无声失败
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
                "WFWorkflowActionParameters": [
                    "GroupingIdentifier": missingCfgGroupID,
                    "WFControlFlowMode": 0,
                    "WFCondition": 101,
                    "WFInput": conditionalVariableInput(
                        actionOutputAttachment(uuid: urlUUID, name: "词典值")
                    ),
                ] as [String: Any],
            ],
            notificationAction(
                title: "anShot 同步未配置",
                body: "请编辑此快捷指令，在首行粘贴扫码页复制的配对配置 JSON"
            ),
            [
                "WFWorkflowActionIdentifier": "is.workflow.actions.exit",
                "WFWorkflowActionParameters": [String: Any](),
            ],
            conditionalEndAction(groupID: missingCfgGroupID),
        ]

        let importQuestions: [[String: Any]] = [
            [
                "ActionIndex": 0,
                "Category": "Parameter",
                "DefaultValue": "",
                "ParameterKey": "WFTextActionText",
                "Text": "请粘贴扫码页上点击「复制配对配置」得到的内容（仅首次填写）",
            ],
        ]

        return TemplateConfigLoader(
            actions: actions,
            importQuestions: importQuestions,
            urlUUID: urlUUID,
            roomUUID: roomUUID,
            tokenUUID: tokenUUID,
            keyUUID: keyUUID
        )
    }

    private static func compositeTokenString(_ parts: [TokenPart]) -> [String: Any] {
        var buffer = ""
        var attachments: [String: Any] = [:]
        var cursor = 0
        for part in parts {
            switch part {
            case .literal(let text):
                buffer.append(text)
                cursor += text.utf16.count
            case .actionOutput(let uuid, let name):
                buffer.append("\u{FFFC}")
                attachments["{\(cursor), 1}"] = [
                    "OutputName": name,
                    "OutputUUID": uuid,
                    "Type": "ActionOutput",
                ] as [String: Any]
                cursor += 1
            }
        }
        return [
            "Value": [
                "attachmentsByRange": attachments,
                "string": buffer,
            ],
            "WFSerializationType": "WFTextTokenString",
        ]
    }

    private static func dictionaryFieldValue(_ pairs: [(String, [String: Any])]) -> [String: Any] {
        let items: [[String: Any]] = pairs.map { key, valueToken in
            [
                "WFItemType": 0,
                "WFKey": plainTokenString(key),
                "WFValue": valueToken,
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
