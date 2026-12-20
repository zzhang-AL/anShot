//
//  ShelfSyncService.swift
//  AnShotUI
//
//  暂存坞多端实时加密同步核心服务（生命周期、模式切换、进程内局域网直连桥与通道编排）。
//

import AppKit
import CryptoKit
import Foundation
import Network

// MARK: - macOS 多端同步主服务

/// macOS 端低延迟极低内存多端同步服务。
@MainActor
public final class ShelfSyncService {

    public let preferences: ShelfSyncPreferences
    public weak var store: ClipboardHistoryStore?

    public private(set) var state: ShelfSyncConnectionState = .disabled {
        didSet {
            guard state != oldValue else { return }
            onStateChange?(state)
        }
    }

    public internal(set) var lastSyncDate: Date? {
        didSet {
            if let lastSyncDate { onLastSyncChange?(lastSyncDate) }
        }
    }

    public var onStateChange: (@MainActor (ShelfSyncConnectionState) -> Void)?
    public var onLastSyncChange: (@MainActor (Date) -> Void)?
    /// 当本机网络接口（Wi-Fi / IPv4 / 公网 IPv6 / Tailscale）发生变化时触发，用于实时刷新设置页地址与二维码。
    public var onNetworkInterfacesChange: (@MainActor () -> Void)?

    internal enum TransportChannel {
        case primary
        case fallback
    }

    /// 有界 HTTP 短请求专用会话（健康检查、Blob 上传下载、HTTP 兜底推送）。
    /// 严禁承载 WebSocket 长连接，避免短请求的 `timeoutIntervalForResource` 定时掐断长连接。
    internal var urlSession: URLSession?

    /// 主通道 WebSocket 专属长连接客户端（仅 `.selfHosted` 模式使用；局域网模式改走进程内直连桥，零回环会话）。
    internal let primaryWSClient = SyncWebSocketClient()
    internal var reconnectTask: Task<Void, Never>?
    internal var wakeObserver: NSObjectProtocol?
    /// 局域网运行期间按需启用的网络拓扑监听器（Wi-Fi / DHCP 变动时自动通知界面刷新二维码；停止时立即取消零残留）。
    internal var pathMonitor: NWPathMonitor?
    internal var pathDebounceTask: Task<Void, Never>?
    internal var lastNetworkSnapshotSignature: String = ""

    // 双活兜底通道（仅在 `lanWithSelfHosted` 模式下启用，复用统一 WebSocket 客户端）
    internal var fallbackServerURL: URL?
    internal let fallbackWSClient = SyncWebSocketClient()
    internal var fallbackReconnectTask: Task<Void, Never>?
    internal var fallbackReconnectAttempt = 0

    #if DEBUG
    // 仅供单元测试观测 WebSocket 专属会话的创建与回收计数，确保每次重连 100% 释放旧会话。
    internal private(set) var primaryWebSocketSessionCreateCountForTesting = 0
    internal private(set) var primaryWebSocketSessionInvalidateCountForTesting = 0
    internal var hasActivePrimaryWebSocketSessionForTesting: Bool { primaryWSClient.hasActiveSession }
    #endif

    /// 当前是否通过进程内直连桥直接对接本机 `ShelfLANRelayServer`（零 127.0.0.1 自回环连接）。
    internal var directLocalRelay: ShelfLANRelayServer? {
        guard activeMode?.usesLANRelay == true, let relay = lanRelayServer, relay.isRunning else {
            return nil
        }
        return relay
    }

    internal var isRunning = false
    internal var activeMode: ShelfSyncMode?
    internal var lanRelayServer: ShelfLANRelayServer?
    internal var lanPeerMesh: ShelfLANPeerMesh?
    internal var pendingSeedPeerURLs: [String] = []
    internal var lanStartTask: Task<Void, Never>?
    internal var lanRecoveryTask: Task<Void, Never>?
    internal var lanRecoveryAttempt: Int = 0
    internal var didSeedLANHistory = false
    internal var reconnectAttempt = 0
    internal var primaryConnected = false
    internal var currentPeers = 1
    internal var currentRTTMs: Int?
    internal var activeKeys: ShelfSyncCrypto.DerivedKeys?
    internal var activeServerURL: URL?

    /// 双通道模式下自部署兜底通道的实时连接状态（供设置页清晰呈现主/备健康度）。
    public private(set) var fallbackConnected = false
    public private(set) var fallbackPeers = 1
    public private(set) var fallbackRTTMs: Int?
    public private(set) var fallbackStatusMessage: String?
    /// 服务器中心模式下因公网/服务器不可达而自动启用的局域网去中心化兜底网格状态。
    public private(set) var isLANFailoverActive = false

    /// 服务器下发的同房间其他设备私有局域网端点（用于同 Wi-Fi 大图直拉加速）。
    internal var peerLanEndpointsByDeviceID: [String: [URL]] = [:]
    /// 已通过 `/healthz` HMAC `roomProof` 验签的局域网直拉端点缓存（防止跨同网段陌生 Wi-Fi 泄露 authToken）。
    internal var verifiedPeerLANBlobCache: [String: (verifiedAt: Date, ok: Bool)] = [:]
    /// 本地最近删除墓碑时间戳（用于无游标 Manifest 差集对账，防离线删除被旧副本复活）。
    internal var recentDeletedItemTimestamps: [UUID: Int64] = [:]
    /// 记录远端条目的原始 ID 文本与已同步时间戳，保证 Manifest 对账零误判与大小写一致。
    internal var rawRemoteIDByUUID: [UUID: String] = [:]
    internal var syncedTimestampByUUID: [UUID: Int64] = [:]
    internal var lastActiveRoomID: String = ""
    internal var sessionGeneration: UInt64 = 0
    internal var activeReconcileTasks: [Task<Void, Never>] = []

    /// 局域网直连模式下实际绑定的监听端口（未启用局域网中继时为 0）。
    public private(set) var activeLANPort: UInt16 = 0

    /// 局域网模式是否启用 Bonjour 广播（单元测试可关闭避免局域网噪声）。
    public var bonjourEnabledForLAN: Bool = true

    #if DEBUG
    /// 可选覆盖局域网监听端口（测试传入 `0` 由系统分配空闲端口；生产留 `nil` 读取 `preferences.lanPort`）。
    public var lanPortOverrideForTesting: UInt16?

    /// 去中心化局域网模式下供单测观测已接入的出站对等节点。
    internal var connectedLANMeshPeersForTesting: [ShelfLANPeerMesh.PeerLinkSummary] {
        lanPeerMesh?.activeLinkSummariesForTesting ?? []
    }
    #endif

    internal var desiredLANPort: UInt16 {
        #if DEBUG
        return lanPortOverrideForTesting ?? UInt16(preferences.lanPort)
        #else
        return UInt16(preferences.lanPort)
        #endif
    }

    /// 显式登记已知局域网对等节点地址（如导入 Android 局域网配对码时直接接入去中心化对等网，无需等待 Bonjour）。
    public func addLANSeedPeerURL(_ rawURL: String) {
        let norm = ShelfSyncCrypto.normalizeServerURLString(rawURL)
        guard !norm.isEmpty else { return }
        if !pendingSeedPeerURLs.contains(norm) {
            pendingSeedPeerURLs.append(norm)
            if pendingSeedPeerURLs.count > 6 {
                pendingSeedPeerURLs.removeFirst()
            }
        }
        lanPeerMesh?.addSeedPeerURL(norm, forceDial: true)
    }

    /// 按当前同步配置后台静默预热 iOS 快捷指令签名并落盘缓存（仅纯局域网/Tailscale 模式需要动态预填签名）。
    public func prewarmIOSShortcutIfAppropriate() {
        guard isRunning,
              preferences.isEnabled,
              preferences.allowPlaintextShortcuts,
              let mode = activeMode,
              mode == .lan || mode == .lanWithTailscale,
              let keys = activeKeys,
              activeLANPort > 0
        else { return }
        guard let endpoints = preferences.resolvePairingEndpoints(activeLANPort: activeLANPort) else { return }
        let targetURL = endpoints.fallbackURL ?? endpoints.primaryURL
        let targetKey = (endpoints.fallbackURL != nil) ? endpoints.fallbackAccessKey : endpoints.primaryAccessKey
        let config = IOSShortcutConfig(
            serverURL: targetURL,
            roomID: keys.roomID,
            authToken: keys.authToken,
            accessKey: targetKey
        )
        IOSShortcutGenerator.prewarmSignedShortcut(kind: .sync, config: config)
    }

    /// 环形去重集合（上限 256，防止长跑内存增长）。
    internal var seenEventKeys: [String] = []
    internal var seenEventSet: Set<String> = []

    /// 避免并发重复下载同一个 Blob。
    internal var downloadingBlobIDs: Set<String> = []

    /// 记录本地图片已上传过的 Blob ID（同一张图仅置顶/收藏变更时无需重复上传 Blob；按 FIFO 淘汰旧条目避免整表清空）。
    internal var uploadedBlobByItemID: [UUID: (blobId: String, size: Int64, mime: String)] = [:]
    internal var uploadedBlobOrder: [UUID] = []
    internal var uploadedFallbackBlobByItemID: [UUID: (blobId: String, size: Int64, mime: String)] = [:]
    internal var uploadedFallbackBlobOrder: [UUID] = []

    internal func recordUploadedBlob(id: UUID, blobId: String, size: Int64, mime: String) {
        if uploadedBlobByItemID[id] == nil {
            uploadedBlobOrder.append(id)
        }
        uploadedBlobByItemID[id] = (blobId, size, mime)
        if uploadedBlobByItemID.count > 128 {
            let evictCount = min(32, uploadedBlobOrder.count)
            for oldID in uploadedBlobOrder.prefix(evictCount) {
                uploadedBlobByItemID.removeValue(forKey: oldID)
            }
            uploadedBlobOrder.removeFirst(evictCount)
        }
    }

    internal func recordUploadedFallbackBlob(id: UUID, blobId: String, size: Int64, mime: String) {
        if uploadedFallbackBlobByItemID[id] == nil {
            uploadedFallbackBlobOrder.append(id)
        }
        uploadedFallbackBlobByItemID[id] = (blobId, size, mime)
        if uploadedFallbackBlobByItemID.count > 128 {
            let evictCount = min(32, uploadedFallbackBlobOrder.count)
            for oldID in uploadedFallbackBlobOrder.prefix(evictCount) {
                uploadedFallbackBlobByItemID.removeValue(forKey: oldID)
            }
            uploadedFallbackBlobOrder.removeFirst(evictCount)
        }
    }

    /// 线程安全保存最近 1 条用于 iOS 快捷指令拉取的剪贴板快照。
    ///
    /// **内存纪律**：本地图片仅存轻量文件路径引用（0 字节常驻图片 Data），仅在手机实际请求
    /// `/api/v1/shortcuts/latest` 时按需读取；仅文本或无本地路径的小快照直接存内联数据。
    internal final class LatestShortcutSnapshotBox: @unchecked Sendable {
        private enum Storage {
            case inline(LANShortcutClipboardSnapshot)
            case imageFile(url: URL, maxBytes: Int, createdAtMs: Int64)
        }

        private let lock = NSLock()
        private var storage: Storage?

        func get() -> LANShortcutClipboardSnapshot? {
            let current: Storage? = {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }()
            guard let current else { return nil }
            switch current {
            case .inline(let snap):
                return snap
            case .imageFile(let url, let maxBytes, let createdAtMs):
                guard let compact = ShelfSyncService.prepareCompactImageData(at: url, maxBytes: maxBytes) else {
                    return nil
                }
                return LANShortcutClipboardSnapshot(
                    contentType: compact.mime,
                    data: compact.data,
                    createdAtMs: createdAtMs
                )
            }
        }

        func set(_ newValue: LANShortcutClipboardSnapshot?) {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue.map(Storage.inline)
        }

        func setImageFile(url: URL, maxBytes: Int, createdAtMs: Int64) {
            lock.lock()
            defer { lock.unlock() }
            storage = .imageFile(url: url, maxBytes: maxBytes, createdAtMs: createdAtMs)
        }
    }

    internal let latestShortcutSnapshotBox = LatestShortcutSnapshotBox()
    /// 局域网首次建连串行预热任务句柄（避免冷启动并发压多张大图冲高内存峰值，停止时即刻取消）。
    internal var lanSeedTask: Task<Void, Never>?

    public init(preferences: ShelfSyncPreferences, store: ClipboardHistoryStore) {
        self.preferences = preferences
        self.store = store
        #if DEBUG
        primaryWSClient.onSessionCreated = { [weak self] in
            self?.primaryWebSocketSessionCreateCountForTesting += 1
        }
        primaryWSClient.onSessionInvalidated = { [weak self] in
            self?.primaryWebSocketSessionInvalidateCountForTesting += 1
        }
        #endif
    }

    isolated deinit {
        stopInternal(resetState: false, reclaimMemory: false)
    }

    // MARK: 生命周期

    /// 按当前偏好启停或重连同步服务。
    public func applyPreferences() {
        guard preferences.isEnabled else {
            stop()
            return
        }
        preferences.ensurePassphraseIfEmpty()
        guard let keys = preferences.derivedKeys else {
            stopInternal(resetState: false)
            state = .unconfigured("请设置或生成端到端同步口令")
            return
        }

        switch preferences.mode {
        case .lan, .lanWithTailscale:
            let desiredPort = desiredLANPort
            if isRunning,
               activeMode == preferences.mode,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken,
               lanRelayServer?.isRunning == true
            {
                syncLANPublicIPv6AccessPolicy()
                return
            }
            startLANMode(preferredPort: desiredPort, keys: keys, mode: preferences.mode)

        case .lanWithSelfHosted:
            guard let fallbackURL = preferences.normalizedServerURL else {
                stopInternal(resetState: false)
                state = .unconfigured("请填写兜底自部署同步服务器地址")
                return
            }
            let desiredPort = desiredLANPort
            if isRunning,
               activeMode == .lanWithSelfHosted,
               fallbackServerURL == fallbackURL,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken,
               lanRelayServer?.isRunning == true
            {
                syncLANPublicIPv6AccessPolicy()
                return
            }
            startHybridSelfHostedMode(preferredPort: desiredPort, fallbackURL: fallbackURL, keys: keys)

        case .selfHosted:
            guard let serverURL = preferences.normalizedServerURL else {
                stopInternal(resetState: false)
                state = .unconfigured("请填写自部署同步服务器地址")
                return
            }
            if isRunning,
               activeMode == .selfHosted,
               activeServerURL == serverURL,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken
            {
                return
            }
            startSelfHostedMode(serverURL: serverURL, keys: keys)
        }
    }

    /// 立即启动（或以新配置重启）WebSocket 实时同步。
    public func restart() {
        stopInternal(resetState: false)
        applyPreferences()
    }

    /// 彻底停止并释放全部网络资源、Task 与临时状态，保证关闭后 0 内存残留。
    public func stop() {
        stopInternal(resetState: true)
    }

    /// 局域网直连模式下将本地文件或文件夹加入免装网页流式下载列表（仅记录路径，零拷贝）。
    @discardableResult
    public func shareFileForLANTransfer(_ url: URL) -> LANSharedFileItem? {
        lanRelayServer?.shareLocalFile(at: url)
    }

    /// 列出当前局域网直传共享列表。
    public func listLANSharedFiles() -> [LANSharedFileItem] {
        lanRelayServer?.listSharedFiles() ?? []
    }

    /// 移除指定局域网直传共享条目。
    public func removeLANSharedFile(id: String) {
        lanRelayServer?.removeSharedFile(id: id)
    }

    /// 按当前偏好同步局域网中继的公网 IPv6 入站连接访问控制策略（无需重启服务）。
    public func syncLANPublicIPv6AccessPolicy() {
        lanRelayServer?.allowPublicIPv6Connections = shouldAllowPublicIPv6Connections
    }

    internal var shouldAllowPublicIPv6Connections: Bool {
        preferences.enableIPv6Fallback || preferences.lanPreferredInterface.hasSuffix("#v6")
    }

    /// 当手机通过局域网大文件分片通道传完文件后，自动收录进本机暂存坞：
    /// 仅对 25 MB 内且文件头魔数确认为真实栅格图片的文件按图收录，超大或非真实图片直接走零解码文件引用，防止阻塞主线程。
    internal func handleIncomingLANReceivedFile(_ info: LANReceivedFileInfo) {
        guard let store else { return }
        let maxInlineImageBytes: Int64 = 25 * 1024 * 1024
        if info.size > 0,
           info.size <= maxInlineImageBytes,
           LANFileTransferUtilities.isSafeInlinePreviewMime(info.mime)
        {
            let fileURL = info.fileURL
            let fileName = info.fileName
            Task.detached(priority: .utility) { [weak self] in
                var isRealImage = false
                if let fh = try? FileHandle(forReadingFrom: fileURL) {
                    let head = (try? fh.read(upToCount: 16)) ?? Data()
                    try? fh.close()
                    isRealImage = (ShelfLANRelayServer.sniffImageContentType(head) != nil)
                }
                await MainActor.run { [weak self] in
                    guard let self, let store = self.store else { return }
                    if isRealImage {
                        store.addImage(
                            filePath: fileURL.path,
                            title: fileName,
                            sourceAppName: "局域网直传"
                        )
                    } else {
                        store.addFiles(paths: [fileURL.path], sourceAppName: "局域网直传")
                    }
                    self.lastSyncDate = Date()
                }
            }
            return
        }
        store.addFiles(paths: [info.fileURL.path], sourceAppName: "局域网直传")
        lastSyncDate = Date()
    }

    /// 立即触发一次增量拉取；若未连接则立刻尝试重连。
    public func syncNow() {
        guard preferences.isEnabled else { return }
        guard isRunning else {
            applyPreferences()
            return
        }
        if let relay = directLocalRelay, let keys = activeKeys {
            reconcileWithDirectLocalRelay(relay, keys: keys)
        } else if primaryWSClient.isTaskRunning {
            sendManifestMessage(channel: .primary)
            primaryWSClient.sendPingNow()
        } else if activeMode == .selfHosted, activeServerURL != nil {
            reconnectAttempt = 0
            openWebSocketIfRunning()
        }
        if activeMode == .lanWithSelfHosted {
            if fallbackWSClient.isTaskRunning {
                sendManifestMessage(channel: .fallback)
                fallbackWSClient.sendPingNow()
            } else if fallbackServerURL != nil {
                fallbackReconnectAttempt = 0
                openFallbackWebSocketIfRunning()
            }
        }
    }

    /// 主动探测服务器健康度、延迟与房间鉴权状态（设置页「测试连接」按钮使用）。
    public func testConnection() async -> Result<(rttMs: Int, version: String), Error> {
        let targetBaseURL: URL
        let useAccessKey: Bool
        switch preferences.mode {
        case .lan:
            if activeLANPort > 0, let lanLocal = URL(string: "http://127.0.0.1:\(activeLANPort)") {
                targetBaseURL = lanLocal
                useAccessKey = false
            } else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先打开上方「开启多端实时同步」总开关以启动本机局域网服务"]))
            }
        case .lanWithTailscale:
            guard activeLANPort > 0 else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先打开上方「开启多端实时同步」总开关以启动本机服务"]))
            }
            if let tsStr = preferences.resolveTailscaleServerURL(activeLANPort: activeLANPort),
               let tsURL = URL(string: tsStr)
            {
                targetBaseURL = tsURL
                useAccessKey = false
            } else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "未检测到本机 Tailscale（请先启动 Tailscale 或手动填写 Tailscale 地址）"]))
            }
        case .selfHosted, .lanWithSelfHosted:
            guard let baseURL = preferences.normalizedServerURL else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先输入有效的服务器地址（如 https://sync.example.com）"]))
            }
            targetBaseURL = baseURL
            useAccessKey = true
        }
        let baseURL = targetBaseURL
        guard let keys = preferences.derivedKeys else {
            return .failure(NSError(domain: "ShelfSync", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先设置同步口令"]))
        }
        let accessKey = useAccessKey ? preferences.serverAccessKey : ""
        let ownedSession: URLSession?
        let session: URLSession
        if let existing = urlSession {
            session = existing
            ownedSession = nil
        } else {
            let temp = Self.makeEphemeralSession(timeout: 8)
            session = temp
            ownedSession = temp
        }
        defer { ownedSession?.invalidateAndCancel() }

        do {
            // 1) 健康检查并预热 TCP / TLS 长连接
            let healthURL = baseURL.appendingPathComponent("healthz")
            var healthReq = URLRequest(url: healthURL)
            healthReq.timeoutInterval = 8
            let (healthData, healthResp) = try await session.data(for: healthReq)
            guard let httpHealth = healthResp as? HTTPURLResponse, httpHealth.statusCode == 200 else {
                let code = (healthResp as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "ShelfSync", code: code, userInfo: [NSLocalizedDescriptionKey: "服务器健康检查失败（HTTP \(code)）"])
            }
            var version = "1.0.0"
            if let obj = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any],
               let v = obj["version"] as? String
            {
                version = v
            }

            // 2) 复用同一热连接校验房间口令鉴权与访问密钥，并单独测算真实单次往返 RTT
            var comps = URLComponents(url: baseURL.appendingPathComponent("api/v1/items"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "since", value: "0"),
                URLQueryItem(name: "limit", value: "1"),
            ]
            guard let itemsURL = comps?.url else {
                throw NSError(domain: "ShelfSync", code: -3, userInfo: [NSLocalizedDescriptionKey: "服务器地址格式无效"])
            }
            var req = URLRequest(url: itemsURL)
            req.timeoutInterval = 8
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            let rttStart = Date()
            let (_, authResp) = try await session.data(for: req)
            guard let httpAuth = authResp as? HTTPURLResponse else {
                throw NSError(domain: "ShelfSync", code: -4, userInfo: [NSLocalizedDescriptionKey: "未收到有效 HTTP 响应"])
            }
            if httpAuth.statusCode == 403 {
                throw NSError(domain: "ShelfSync", code: 403, userInfo: [NSLocalizedDescriptionKey: "服务器访问密钥（Access Key）不正确"])
            }
            if httpAuth.statusCode == 401 {
                throw NSError(domain: "ShelfSync", code: 401, userInfo: [NSLocalizedDescriptionKey: "同步口令与该房间已有密钥不匹配"])
            }
            guard httpAuth.statusCode == 200 else {
                throw NSError(domain: "ShelfSync", code: httpAuth.statusCode, userInfo: [NSLocalizedDescriptionKey: "鉴权接口返回异常（HTTP \(httpAuth.statusCode)）"])
            }
            let rtt = max(1, Int(Date().timeIntervalSince(rttStart) * 1000))
            return .success((rttMs: rtt, version: version))
        } catch {
            return .failure(error)
        }
    }

    // MARK: 本地变更实时上行推送

    /// 将本地新增/更新的暂存坞条目加密并实时推送至服务端。
    public func pushLocalItem(_ item: ShelfClipboardItem) {
        pushLocalItemInternal(item, mirrorToFallback: true, mirrorToLANMesh: true, createdAtMsOverride: nil)
    }

    internal func pushLocalItemInternal(
        _ item: ShelfClipboardItem,
        mirrorToFallback: Bool,
        mirrorToLANMesh: Bool = true,
        createdAtMsOverride: Int64? = nil
    ) {
        guard isRunning,
              preferences.isEnabled,
              let keys = activeKeys,
              let primaryURL = activeServerURL ?? fallbackServerURL
        else { return }

        // 本地文件路径（如桌面大文件引用）仅在本机有效，不推送文件内容。
        if item.kind == .file { return }
        if item.kind == .image, !preferences.syncImages { return }
        recentDeletedItemTimestamps.removeValue(forKey: item.id)

        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let accessKey = preferences.serverAccessKey
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024
        let cachedBlob = uploadedBlobByItemID[item.id]
        let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString

        if item.kind == .image {
            guard let path = item.imagePath, !path.isEmpty else { return }
            let imageURL = URL(fileURLWithPath: path)
            Task { [weak self] in
                await self?.pushLocalImageItem(
                    item,
                    imageURL: imageURL,
                    maxImageBytes: maxImageBytes,
                    cachedBlob: cachedBlob,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    serverURL: primaryURL,
                    keys: keys,
                    accessKey: accessKey,
                    syncPinFav: syncPinFav,
                    mirrorToFallback: mirrorToFallback,
                    mirrorToLANMesh: mirrorToLANMesh,
                    createdAtMsOverride: createdAtMsOverride
                )
            }
            return
        }

        let textValue = ShelfClipboardItem.normalizedText(item.textContent ?? item.title)
        guard !textValue.isEmpty else { return }
        let textHash = SHA256.hash(data: Data(("text:" + textValue).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let payload = SyncedItemPayload(
            v: 1,
            id: wireID,
            kind: item.kind.rawValue,
            title: item.displayTitle,
            textContent: textValue,
            sourceAppName: item.sourceAppName ?? deviceName,
            colorHex: item.colorHex,
            imageMime: nil,
            pixelWidth: nil,
            pixelHeight: nil,
            blobId: nil,
            contentHash: textHash,
            isPinned: syncPinFav ? item.isPinned : false,
            isFavorite: syncPinFav ? item.isFavorite : false,
            createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
            lastUsedAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
        )
        encryptAndTransmit(
            itemID: wireID,
            payload: payload,
            blobID: nil,
            blobSize: nil,
            contentType: nil,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            serverURL: primaryURL,
            accessKey: accessKey,
            mirrorToFallback: mirrorToFallback,
            mirrorToLANMesh: mirrorToLANMesh,
            createdAtMs: createdAtMsOverride
        )
        if preferences.allowPlaintextShortcuts, mirrorToFallback {
            recordAndPublishShortcutSnapshot(
                contentType: "text/plain; charset=utf-8",
                data: Data(textValue.utf8),
                createdAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000),
                serverURL: fallbackServerURL ?? primaryURL,
                keys: keys,
                accessKey: accessKey
            )
        }
    }

    /// 同步本地删除事件到其他设备。
    public func pushLocalDelete(id: UUID) {
        uploadedBlobByItemID.removeValue(forKey: id)
        uploadedFallbackBlobByItemID.removeValue(forKey: id)
        let nowMs = Self.epochMsNow()
        recordDeletedTombstone(id: id, timestampMs: nowMs)
        guard isRunning,
              preferences.isEnabled,
              let keys = activeKeys,
              let primaryURL = activeServerURL ?? fallbackServerURL
        else { return }

        let wireID = rawRemoteIDByUUID[id] ?? id.uuidString
        let env = SyncEnvelopeDTO(
            seq: nil,
            id: wireID,
            room: keys.roomID,
            originDeviceId: preferences.deviceID,
            originDeviceName: preferences.deviceName,
            platform: "macos",
            op: "delete",
            encrypted: true,
            payload: nil,
            blobId: nil,
            blobSize: nil,
            contentType: nil,
            createdAt: nowMs
        )
        transmitEnvelope(env, serverURL: primaryURL, keys: keys, accessKey: preferences.serverAccessKey)
    }

    /// 串行/单图上行封装：同一张图只压缩一次，局域网热槽按需读盘（零常驻图片内存），双活模式下同时异步镜像到兜底自部署服务器。
    internal func pushLocalImageItem(
        _ item: ShelfClipboardItem,
        imageURL: URL,
        maxImageBytes: Int,
        cachedBlob: (blobId: String, size: Int64, mime: String)?,
        deviceID: String,
        deviceName: String,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        syncPinFav: Bool,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true,
        createdAtMsOverride: Int64? = nil
    ) async {
        guard isRunning else { return }
        let gen = sessionGeneration
        let primaryIsSelfHosted = (activeMode == .selfHosted)
            || (activeMode == .lanWithSelfHosted && activeServerURL == nil && serverURL == fallbackServerURL)
        let isHybrid = mirrorToFallback && (activeMode == .lanWithSelfHosted && fallbackServerURL != nil && !primaryIsSelfHosted)
        let hasLANMeshPeers = mirrorToLANMesh && (lanPeerMesh?.connectedOutboundDeviceIDs.isEmpty == false)
        let needsRemoteShortcutBytes = mirrorToFallback && preferences.allowPlaintextShortcuts
            && ((activeMode == .selfHosted) || (activeMode == .lanWithSelfHosted && fallbackConnected))
        let primaryAccessKey = primaryIsSelfHosted ? accessKey : ""
        let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString

        let uploaded: (blobId: String, size: Int64, mime: String, width: Int, height: Int, shortcutData: Data?, encryptedData: Data?)?
        if let cachedBlob {
            uploaded = (cachedBlob.blobId, cachedBlob.size, cachedBlob.mime, 0, 0, nil, nil)
        } else {
            let sharedSession = urlSession
            let localRelayForPrimary = primaryIsSelfHosted ? nil : directLocalRelay
            uploaded = await Self.prepareAndUploadEncryptedImage(
                fileURL: imageURL,
                maxBytes: maxImageBytes,
                serverURL: serverURL,
                keys: keys,
                accessKey: primaryAccessKey,
                keepCompactDataForShortcut: needsRemoteShortcutBytes,
                keepEncryptedDataForMirror: isHybrid || hasLANMeshPeers,
                session: sharedSession,
                localRelay: localRelayForPrimary
            )
        }
        guard let uploaded, isRunning, sessionGeneration == gen else { return }
        recordUploadedBlob(id: item.id, blobId: uploaded.blobId, size: uploaded.size, mime: uploaded.mime)
        if primaryIsSelfHosted {
            recordUploadedFallbackBlob(id: item.id, blobId: uploaded.blobId, size: uploaded.size, mime: uploaded.mime)
        }
        let payload = SyncedItemPayload(
            v: 1,
            id: wireID,
            kind: item.kind.rawValue,
            title: item.displayTitle,
            textContent: nil,
            sourceAppName: item.sourceAppName ?? deviceName,
            colorHex: nil,
            imageMime: uploaded.mime,
            pixelWidth: uploaded.width > 0 ? uploaded.width : item.imagePixelWidth,
            pixelHeight: uploaded.height > 0 ? uploaded.height : item.imagePixelHeight,
            blobId: uploaded.blobId,
            contentHash: item.imageContentHash,
            isPinned: syncPinFav ? item.isPinned : false,
            isFavorite: syncPinFav ? item.isFavorite : false,
            createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
            lastUsedAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
        )
        // 若为双活模式，先仅向局域网秒发（不等待公网上传）；公网 Blob 传完后再向兜底通道广播同一信封，避免 5G 端拿到 404 Blob。
        encryptAndTransmit(
            itemID: wireID,
            payload: payload,
            blobID: uploaded.blobId,
            blobSize: uploaded.size,
            contentType: uploaded.mime,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            serverURL: serverURL,
            accessKey: primaryAccessKey,
            mirrorToFallback: mirrorToFallback && !isHybrid && !primaryIsSelfHosted,
            mirrorToLANMesh: false,
            createdAtMs: createdAtMsOverride
        )

        if hasLANMeshPeers,
           let mesh = lanPeerMesh,
           let meshEnv = makeEncryptedEnvelope(
               itemID: wireID,
               payload: payload,
               blobID: uploaded.blobId,
               blobSize: uploaded.size,
               contentType: uploaded.mime,
               keys: keys,
               deviceID: deviceID,
               deviceName: deviceName,
               createdAtMs: createdAtMsOverride
           )
        {
            if let encBytes = uploaded.encryptedData {
                mesh.broadcastImageEnvelope(meshEnv, encryptedBlobData: encBytes, blobID: uploaded.blobId)
            } else {
                let blobID = uploaded.blobId
                Task.detached(priority: .utility) { [weak self] in
                    guard let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes),
                          let encBytes = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    else { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                        self.lanPeerMesh?.broadcastImageEnvelope(meshEnv, encryptedBlobData: encBytes, blobID: blobID)
                    }
                }
            }
        }

        if isHybrid, fallbackConnected, let fbURL = fallbackServerURL {
            let cachedFallback = uploadedFallbackBlobByItemID[item.id]
            if cachedFallback != nil {
                // 同一张图置顶/收藏变更：Blob 已在自部署服务器，直接转发元数据更新信封。
                if let env = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: uploaded.blobId,
                    blobSize: uploaded.size,
                    contentType: uploaded.mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: createdAtMsOverride
                ) {
                    transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
                }
            } else {
                let sharedSession = urlSession
                let blobID = uploaded.blobId
                let blobSize = uploaded.size
                let mime = uploaded.mime
                let itemID = item.id
                let preEncrypted = uploaded.encryptedData
                let mirrorEnv = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: blobID,
                    blobSize: blobSize,
                    contentType: mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: createdAtMsOverride
                )
                Task.detached(priority: .utility) { [weak self] in
                    let encryptedMirror: Data
                    if let preEncrypted {
                        encryptedMirror = preEncrypted
                    } else if let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes),
                              let enc = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    {
                        encryptedMirror = enc
                    } else {
                        return
                    }
                    let ok = await Self.uploadEncryptedBlobBytes(
                        encryptedMirror,
                        blobID: blobID,
                        serverURL: fbURL,
                        keys: keys,
                        accessKey: accessKey,
                        session: sharedSession
                    )
                    guard ok, let mirrorEnv else { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                        self.recordUploadedFallbackBlob(id: itemID, blobId: blobID, size: Int64(encryptedMirror.count), mime: mime)
                        self.transmitEnvelopeToFallback(mirrorEnv, serverURL: fbURL, keys: keys, accessKey: accessKey)
                    }
                }
            }
        }

        if preferences.allowPlaintextShortcuts, mirrorToFallback {
            let ts = Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
            // 局域网仅登记轻量文件引用（零常驻图片 Data），真正被手机拉取时才按需读取
            latestShortcutSnapshotBox.setImageFile(url: imageURL, maxBytes: maxImageBytes, createdAtMs: ts)
            if let remoteURL = selfHostedShortcutTargetURL() {
                if let reused = uploaded.shortcutData {
                    publishShortcutSnapshotToSelfHosted(
                        contentType: uploaded.mime,
                        data: reused,
                        serverURL: remoteURL,
                        keys: keys,
                        accessKey: accessKey
                    )
                } else {
                    Task.detached(priority: .utility) { [weak self] in
                        guard let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes) else { return }
                        await MainActor.run { [weak self] in
                            guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                            self.publishShortcutSnapshotToSelfHosted(
                                contentType: compact.mime,
                                data: compact.data,
                                serverURL: remoteURL,
                                keys: keys,
                                accessKey: accessKey
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: 内部连接与收发循环

    internal func resetRoomScopedStateIfRoomChanged(_ newRoomID: String) {
        guard !newRoomID.isEmpty, lastActiveRoomID != newRoomID else { return }
        if !lastActiveRoomID.isEmpty {
            pendingSeedPeerURLs.removeAll(keepingCapacity: false)
            recentDeletedItemTimestamps.removeAll(keepingCapacity: false)
            rawRemoteIDByUUID.removeAll(keepingCapacity: false)
            syncedTimestampByUUID.removeAll(keepingCapacity: false)
        }
        lastActiveRoomID = newRoomID
    }

    private func makeConfiguredLANRelayServer(keys: ShelfSyncCrypto.DerivedKeys) -> ShelfLANRelayServer {
        let relay = ShelfLANRelayServer(
            bonjourServiceName: bonjourEnabledForLAN ? preferences.deviceName : nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken,
            allowPublicIPv6Connections: shouldAllowPublicIPv6Connections,
            hostDeviceID: preferences.deviceID
        )
        let snapshotBox = latestShortcutSnapshotBox
        relay.latestClipboardProvider = { [weak snapshotBox] in
            snapshotBox?.get()
        }
        relay.allowPlaintextShortcuts = preferences.allowPlaintextShortcuts
        relay.onFileReceived = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handleIncomingLANReceivedFile(info)
            }
        }
        relay.onListenerFailed = { [weak self, weak relay] error in
            Task { @MainActor [weak self, weak relay] in
                guard let self, let relay else { return }
                self.handleLANRelayUnexpectedFailure(error, failedRelay: relay)
            }
        }
        return relay
    }

    internal func attachDirectLocalRelayBridge(_ relay: ShelfLANRelayServer, keys: ShelfSyncCrypto.DerivedKeys) {
        let gen = sessionGeneration
        relay.attachLocalHostBridge(
            roomID: keys.roomID,
            authToken: keys.authToken,
            onExternalEnvelope: { [weak self, weak relay] env in
                Task { @MainActor [weak self, weak relay] in
                    guard let self, let relay, self.isRunning, self.sessionGeneration == gen, self.lanRelayServer === relay else { return }
                    self.handleRemoteEnvelope(
                        env,
                        allowAutoCopy: self.preferences.autoCopyRemoteToPasteboard,
                        channel: .primary
                    )
                    self.lastSyncDate = Date()
                }
            },
            onPeersChanged: { [weak self, weak relay] peers in
                Task { @MainActor [weak self, weak relay] in
                    guard let self, let relay, self.isRunning, self.sessionGeneration == gen, self.lanRelayServer === relay else { return }
                    self.currentPeers = max(1, peers)
                    self.refreshAggregatedState()
                }
            }
        )
        if !didSeedLANHistory {
            didSeedLANHistory = true
            seedRecentItemsToLANRoom()
        }
        reconnectAttempt = 0
        primaryConnected = true
        currentPeers = max(1, 1 + relay.connectedPeerDeviceIDs.count)
        currentRTTMs = nil
        refreshAggregatedState()
        lastSyncDate = Date()
    }

    internal func reconcileWithDirectLocalRelay(_ relay: ShelfLANRelayServer, keys: ShelfSyncCrypto.DerivedKeys) {
        let gen = sessionGeneration
        let entries = buildLocalManifest()
        relay.reconcileLocalManifest(roomID: keys.roomID, manifest: entries) { [weak self, weak relay] items, missingIDs, seq in
            Task { @MainActor [weak self, weak relay] in
                guard let self, let relay, self.isRunning, self.sessionGeneration == gen, self.lanRelayServer === relay else { return }
                if seq > self.preferences.lastSyncedSeq {
                    self.preferences.lastSyncedSeq = seq
                }
                if !items.isEmpty {
                    var pendingBatch: [ShelfClipboardItem] = []
                    pendingBatch.reserveCapacity(items.count)
                    for env in items {
                        if env.op == "delete", !pendingBatch.isEmpty {
                            self.store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                            pendingBatch.removeAll(keepingCapacity: true)
                        }
                        self.handleRemoteEnvelope(env, allowAutoCopy: false, channel: .primary, batchBuffer: &pendingBatch)
                    }
                    if !pendingBatch.isEmpty {
                        self.store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                    }
                }
                if !missingIDs.isEmpty {
                    self.handleReconcileMissingIDs(missingIDs, target: .primary)
                }
                self.lastSyncDate = Date()
            }
        }
    }

    private func startLANMode(preferredPort: UInt16, keys: ShelfSyncCrypto.DerivedKeys, mode: ShelfSyncMode = .lan) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = mode
        activeKeys = keys
        didSeedLANHistory = false
        state = .connecting

        seedLatestShortcutSnapshotFromStore()
        let relay = makeConfiguredLANRelayServer(keys: keys)
        lanRelayServer = relay
        lanStartTask = Task { @MainActor [weak self, weak relay] in
            defer {
                if let self, let relay, self.lanRelayServer === relay {
                    self.lanStartTask = nil
                }
            }
            guard let self, let relay else { return }
            do {
                let boundPort = try await relay.start(preferredPort: preferredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.activeLANPort = boundPort
                guard let localURL = URL(string: "http://127.0.0.1:\(boundPort)") else { return }
                self.activeServerURL = localURL
                self.reconnectAttempt = 0
                self.urlSession = Self.makeEphemeralSession(timeout: 30)
                self.bindStoreHooks()
                self.observeSystemWake()
                self.startNetworkPathMonitorIfNeeded()
                self.startLANPeerMesh(localPort: boundPort, keys: keys)
                self.attachDirectLocalRelayBridge(relay, keys: keys)
                self.prewarmIOSShortcutIfAppropriate()
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                self.state = .error("本机局域网服务启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 双活模式：同时启动本机局域网极速中继 + 外部自部署兜底长连接，手机在 Wi-Fi 与 5G 间切换永不断连。
    private func startHybridSelfHostedMode(
        preferredPort: UInt16,
        fallbackURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = .lanWithSelfHosted
        fallbackServerURL = fallbackURL
        activeKeys = keys
        didSeedLANHistory = false
        reconnectAttempt = 0
        fallbackReconnectAttempt = 0
        state = .connecting
        urlSession = Self.makeEphemeralSession(timeout: 30)
        seedLatestShortcutSnapshotFromStore()
        bindStoreHooks()
        observeSystemWake()
        startNetworkPathMonitorIfNeeded()

        // 先行建立自部署兜底长连接，不阻塞局域网端口绑定
        openFallbackWebSocketIfRunning()

        let relay = makeConfiguredLANRelayServer(keys: keys)
        lanRelayServer = relay
        lanStartTask = Task { @MainActor [weak self, weak relay] in
            defer {
                if let self, let relay, self.lanRelayServer === relay {
                    self.lanStartTask = nil
                }
            }
            guard let self, let relay else { return }
            do {
                let boundPort = try await relay.start(preferredPort: preferredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.activeLANPort = boundPort
                guard let localURL = URL(string: "http://127.0.0.1:\(boundPort)") else { return }
                self.activeServerURL = localURL
                self.reconnectAttempt = 0
                self.attachDirectLocalRelayBridge(relay, keys: keys)
                if self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                } else if self.fallbackReconnectAttempt > 0 {
                    self.activateLANFailoverMeshIfNeeded()
                }
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                // 局域网中继偶发启动失败时，兜底自部署通道保持工作不中断
                self.primaryConnected = false
                if !self.fallbackConnected {
                    self.state = .error("本机局域网启动失败，正在通过自部署兜底重连：\(error.localizedDescription)")
                } else {
                    self.refreshAggregatedState()
                }
            }
        }
    }

    private func startSelfHostedMode(serverURL: URL, keys: ShelfSyncCrypto.DerivedKeys) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = .selfHosted
        activeServerURL = serverURL
        activeKeys = keys
        reconnectAttempt = 0
        urlSession = Self.makeEphemeralSession(timeout: 30)
        seedLatestShortcutSnapshotFromStore()
        bindStoreHooks()
        observeSystemWake()
        openWebSocketIfRunning()
    }

    /// 用户在设置页切换「允许 iOS 快捷指令接入」后立即刷新本地热槽并同步至自部署服务器。
    public func refreshShortcutSnapshotPolicy() {
        lanRelayServer?.allowPlaintextShortcuts = preferences.allowPlaintextShortcuts
        seedLatestShortcutSnapshotFromStore()
        if preferences.allowPlaintextShortcuts {
            publishSeededShortcutSnapshotToSelfHostedIfNeeded()
        }
    }

    private func stopInternal(resetState: Bool, reclaimMemory: Bool = true) {
        let hadActiveResources = primaryWSClient.hasActiveSession
            || fallbackWSClient.hasActiveSession
            || urlSession != nil
        sessionGeneration &+= 1
        isRunning = false
        activeMode = nil
        didSeedLANHistory = false
        lanStartTask?.cancel()
        lanStartTask = nil
        lanRecoveryTask?.cancel()
        lanRecoveryTask = nil
        lanRecoveryAttempt = 0
        lanSeedTask?.cancel()
        lanSeedTask = nil
        for t in activeReconcileTasks { t.cancel() }
        activeReconcileTasks.removeAll(keepingCapacity: false)
        lanPeerMesh?.stop()
        lanPeerMesh = nil
        isLANFailoverActive = false
        lanRelayServer?.detachLocalHostBridge()
        lanRelayServer?.stop()
        lanRelayServer = nil
        activeLANPort = 0
        peerLanEndpointsByDeviceID.removeAll(keepingCapacity: false)
        verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
        if resetState {
            recentDeletedItemTimestamps.removeAll(keepingCapacity: false)
            rawRemoteIDByUUID.removeAll(keepingCapacity: false)
            syncedTimestampByUUID.removeAll(keepingCapacity: false)
            pendingSeedPeerURLs.removeAll(keepingCapacity: false)
            lastActiveRoomID = ""
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        teardownPrimaryWebSocket(closeCode: .goingAway, reclaimMemory: false)

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = nil
        teardownFallbackWebSocket(closeCode: .goingAway, reclaimMemory: false)
        fallbackServerURL = nil
        fallbackReconnectAttempt = 0
        primaryConnected = false
        fallbackConnected = false
        fallbackPeers = 1
        fallbackRTTMs = nil
        fallbackStatusMessage = nil

        urlSession?.invalidateAndCancel()
        urlSession = nil

        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopNetworkPathMonitor()

        store?.onLocalItemUpserted = nil
        store?.onLocalItemDeleted = nil
        store?.setPollInterval(ClipboardHistoryStore.defaultPollInterval)

        activeKeys = nil
        activeServerURL = nil
        latestShortcutSnapshotBox.set(nil)
        downloadingBlobIDs.removeAll(keepingCapacity: false)
        uploadedBlobByItemID.removeAll(keepingCapacity: false)
        uploadedBlobOrder.removeAll(keepingCapacity: false)
        uploadedFallbackBlobByItemID.removeAll(keepingCapacity: false)
        uploadedFallbackBlobOrder.removeAll(keepingCapacity: false)
        seenEventKeys.removeAll(keepingCapacity: false)
        seenEventSet.removeAll(keepingCapacity: false)

        if resetState {
            state = .disabled
        }
        if reclaimMemory && hadActiveResources {
            IdleMemoryReclaimer.shared.schedule()
        }
    }

    /// 启动按需 `NWPathMonitor` 监听网卡与 IP 变动（仅在局域网模式活跃时持有，带 600ms 防抖）。
    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        lastNetworkSnapshotSignature = Self.currentNetworkSnapshotSignature()
        let monitor = NWPathMonitor()
        let monitorQueue = DispatchQueue(label: "com.anshot.shelf-sync-path-monitor", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleNetworkInterfaceRefresh()
            }
        }
        pathMonitor = monitor
        monitor.start(queue: monitorQueue)
    }

    private func stopNetworkPathMonitor() {
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetworkSnapshotSignature = ""
    }

    private func scheduleNetworkInterfaceRefresh() {
        guard isRunning else { return }
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, self.isRunning else { return }
            let nextSignature = ShelfLANNetworkInspector.currentNetworkSnapshotSignature(forceRefresh: true)
            let interfaceChanged = (nextSignature != self.lastNetworkSnapshotSignature)
            if interfaceChanged {
                self.lastNetworkSnapshotSignature = nextSignature
            }
            // 网卡拓扑变动或监听器已意外失效时，立即自愈并刷新 Bonjour 广播与多网卡路由表
            if interfaceChanged {
                self.verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
            }
            self.ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: interfaceChanged)
            self.lanPeerMesh?.refreshAfterNetworkChange()
            if interfaceChanged {
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                self.onNetworkInterfacesChange?()
            }
        }
    }

    /// 监听运行中意外进入 `.failed` 时按指数退避重建局域网中继（保留双活兜底通道不中断，防止极端网络抖动引发高频震荡）。
    private func handleLANRelayUnexpectedFailure(_ error: Error, failedRelay: ShelfLANRelayServer) {
        guard isRunning,
              activeMode?.usesLANRelay == true,
              lanRelayServer === failedRelay
        else { return }
        let backoffStepsMs = [800, 2_000, 5_000, 10_000]
        let stepIndex = min(lanRecoveryAttempt, backoffStepsMs.count - 1)
        lanRecoveryAttempt += 1
        scheduleLANRelayRecovery(delayMs: backoffStepsMs[stepIndex])
    }

    /// 检查本机局域网中继是否仍存活：若失效则原地自愈重建；若正在启动中则等待启动完成；若存活且需要刷新则重推 Bonjour 广播与多网卡端点。
    private func ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: Bool) {
        guard isRunning, activeMode?.usesLANRelay == true else { return }
        if lanRelayServer?.isRunning == true {
            lanRecoveryAttempt = 0
            if forceRefresh {
                lanRelayServer?.refreshNetworkAdvertisement()
            }
        } else if lanStartTask == nil {
            // 仅在没有进行中的启动任务时触发自愈，避免打断刚发起的冷启动监听
            lanRecoveryAttempt = 0
            scheduleLANRelayRecovery(delayMs: 350)
        }
    }

    private func scheduleLANRelayRecovery(delayMs: Int) {
        guard isRunning, activeMode?.usesLANRelay == true, lanRecoveryTask == nil, lanStartTask == nil else { return }
        lanRecoveryTask = Task { @MainActor [weak self] in
            defer { self?.lanRecoveryTask = nil }
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self,
                  !Task.isCancelled,
                  self.isRunning,
                  self.activeMode?.usesLANRelay == true,
                  let keys = self.activeKeys,
                  self.lanRelayServer?.isRunning != true
            else { return }

            let desiredPort = self.desiredLANPort
            let oldRelay = self.lanRelayServer
            oldRelay?.onListenerFailed = nil
            oldRelay?.detachLocalHostBridge()
            oldRelay?.stop()

            let relay = self.makeConfiguredLANRelayServer(keys: keys)
            self.lanRelayServer = relay
            do {
                let boundPort = try await relay.start(preferredPort: desiredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.lanRecoveryAttempt = 0
                self.activeLANPort = boundPort
                if let localURL = URL(string: "http://127.0.0.1:\(boundPort)") {
                    self.activeServerURL = localURL
                }
                self.lanPeerMesh?.updateLocalPort(boundPort)
                self.reconnectAttempt = 0
                self.attachDirectLocalRelayBridge(relay, keys: keys)
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                self.onNetworkInterfacesChange?()
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                self.primaryConnected = false
                self.activeLANPort = 0
                self.activeServerURL = nil
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                if self.activeMode != .lanWithSelfHosted || !self.fallbackConnected {
                    self.state = .error("本机局域网服务恢复失败：\(error.localizedDescription)")
                } else {
                    self.refreshAggregatedState()
                }
            }
        }
    }

    internal static func currentNetworkSnapshotSignature() -> String {
        ShelfLANNetworkInspector.currentNetworkSnapshotSignature()
    }

    /// 彻底拆除主通道 WebSocket 任务及其专属 `URLSession`，释放底层网络流与 TLS 证书对象。
    private func teardownPrimaryWebSocket(
        closeCode: URLSessionWebSocketTask.CloseCode,
        reclaimMemory: Bool = false
    ) {
        primaryWSClient.onMessage = nil
        primaryWSClient.onDisconnected = nil
        primaryWSClient.disconnect(closeCode: closeCode, reclaimMemory: reclaimMemory)
    }

    /// 彻底拆除双活兜底通道 WebSocket 任务及其专属 `URLSession`。
    private func teardownFallbackWebSocket(
        closeCode: URLSessionWebSocketTask.CloseCode,
        reclaimMemory: Bool = false
    ) {
        fallbackWSClient.onMessage = nil
        fallbackWSClient.onDisconnected = nil
        fallbackWSClient.disconnect(closeCode: closeCode, reclaimMemory: reclaimMemory)
    }

    private func bindStoreHooks() {
        store?.onLocalItemUpserted = { [weak self] item in
            self?.pushLocalItem(item)
        }
        store?.onLocalItemDeleted = { [weak self] id in
            self?.pushLocalDelete(id: id)
        }
        // 多端同步开启期间将剪贴板变更检测提速至 0.35s（配合 Timer Coalescing 容差，兼顾低延迟同步与更低空闲唤醒）。
        store?.setPollInterval(0.35)
    }

    private func observeSystemWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                ShelfLANNetworkInspector.invalidateCache()
                self.reconnectAttempt = 0
                // 休眠唤醒后先自检/自愈局域网监听器并重发 Bonjour 广播，避免手机切回 Wi-Fi 后搜不到沉寂的 Mac
                self.ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: true)
                self.lanPeerMesh?.refreshAfterNetworkChange()
                if self.activeMode == .selfHosted {
                    self.openWebSocketIfRunning()
                }
                if self.activeMode == .lanWithSelfHosted {
                    self.fallbackReconnectAttempt = 0
                    self.openFallbackWebSocketIfRunning()
                }
            }
        }
    }

    private func openWebSocketIfRunning() {
        guard isRunning,
              activeMode?.usesLANRelay != true,
              let serverURL = activeServerURL,
              let keys = activeKeys
        else { return }

        reconnectTask?.cancel()
        reconnectTask = nil
        teardownPrimaryWebSocket(closeCode: .goingAway, reclaimMemory: false)

        let useAccessKey = (activeMode == .selfHosted)
        let accessKey = useAccessKey ? preferences.serverAccessKey : ""
        guard let wsURL = SyncWebSocketClient.buildWebSocketURL(
            baseURL: serverURL,
            keys: keys,
            sinceSeq: preferences.lastSyncedSeq,
            deviceID: preferences.deviceID,
            deviceName: preferences.deviceName,
            accessKey: accessKey
        ) else {
            if activeMode != .lanWithSelfHosted || !fallbackConnected {
                state = .error("服务器地址无法转换为 WebSocket 地址")
            }
            return
        }

        if activeMode != .lanWithSelfHosted || !fallbackConnected {
            state = reconnectAttempt == 0 ? .connecting : .reconnecting(attempt: reconnectAttempt, reason: "正在重新连接")
        }

        let request = SyncWebSocketClient.buildWebSocketRequest(wsURL: wsURL, keys: keys, accessKey: accessKey)
        primaryWSClient.onMessage = { [weak self] data in
            self?.handleInboundMessageData(data, channel: .primary)
        }
        primaryWSClient.onDisconnected = { [weak self] error in
            guard let self, self.isRunning else { return }
            self.scheduleReconnect(reason: error.localizedDescription)
        }
        // 首次 RTT 在收到服务端 hello（WebSocket 握手彻底完成）后立刻探测，避免将冷握手耗时误算为 RTT。
        primaryWSClient.connect(request: request)
    }

    private func openFallbackWebSocketIfRunning() {
        guard isRunning,
              activeMode == .lanWithSelfHosted,
              let serverURL = fallbackServerURL,
              let keys = activeKeys
        else { return }

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = nil
        teardownFallbackWebSocket(closeCode: .goingAway, reclaimMemory: false)

        guard let wsURL = SyncWebSocketClient.buildWebSocketURL(
            baseURL: serverURL,
            keys: keys,
            sinceSeq: preferences.fallbackLastSyncedSeq,
            deviceID: preferences.deviceID,
            deviceName: preferences.deviceName,
            accessKey: preferences.serverAccessKey
        ) else {
            fallbackConnected = false
            fallbackStatusMessage = "自部署兜底地址无效"
            refreshAggregatedState()
            return
        }

        fallbackStatusMessage = fallbackReconnectAttempt == 0 ? "自部署连接中…" : "自部署重连中…"
        let request = SyncWebSocketClient.buildWebSocketRequest(
            wsURL: wsURL,
            keys: keys,
            accessKey: preferences.serverAccessKey
        )
        fallbackWSClient.onMessage = { [weak self] data in
            self?.handleInboundMessageData(data, channel: .fallback)
        }
        fallbackWSClient.onDisconnected = { [weak self] error in
            guard let self, self.isRunning else { return }
            self.scheduleFallbackReconnect(reason: error.localizedDescription)
        }
        fallbackWSClient.connect(request: request)
    }

    private func scheduleFallbackReconnect(reason: String) {
        teardownFallbackWebSocket(closeCode: .abnormalClosure, reclaimMemory: true)
        fallbackConnected = false

        // 服务器暂不可达时，自动激活去中心化局域网兜底网格（无需用户手动切换模式），同 Wi-Fi 设备继续无缝同步。
        let rawReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAuthRejected = rawReason.localizedCaseInsensitiveContains("bad response")
        if !isAuthRejected {
            activateLANFailoverMeshIfNeeded()
        }

        fallbackReconnectAttempt += 1
        let delaySec = min(20, Int(pow(2.0, Double(min(fallbackReconnectAttempt - 1, 5)))))
        let compactReason = isAuthRejected
            ? "服务器拒绝连接，请检查访问密钥或同步口令"
            : rawReason
        if isLANFailoverActive {
            fallbackStatusMessage = "已自动切局域网兜底（\(delaySec)s 后探测服务器）"
        } else {
            fallbackStatusMessage = compactReason.isEmpty ? "服务器 \(delaySec)s 后重连" : "服务器异常：\(compactReason)"
        }
        refreshAggregatedState(fallbackReconnectReason: "\(compactReason)（\(delaySec)s 后重试）")

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, self.isRunning, self.activeMode == .lanWithSelfHosted else { return }
            self.openFallbackWebSocketIfRunning()
        }
    }

    private func activateLANFailoverMeshIfNeeded() {
        guard isRunning,
              activeMode == .lanWithSelfHosted,
              !fallbackConnected,
              activeLANPort > 0,
              let keys = activeKeys
        else { return }
        if !isLANFailoverActive {
            isLANFailoverActive = true
        }
        if lanPeerMesh == nil {
            startLANPeerMesh(localPort: activeLANPort, keys: keys)
        }
    }

    private func deactivateLANFailoverMeshIfActive() {
        guard isLANFailoverActive || (activeMode == .lanWithSelfHosted && lanPeerMesh != nil) else { return }
        isLANFailoverActive = false
        lanPeerMesh?.stop()
        lanPeerMesh = nil
    }

    private func refreshAggregatedState(primaryReconnectReason: String? = nil, fallbackReconnectReason: String? = nil) {
        guard isRunning else { return }
        if activeMode != .lanWithSelfHosted {
            if primaryConnected {
                let totalPeers: Int
                let effectiveRTT: Int?
                if activeMode == .lan || activeMode == .lanWithTailscale {
                    var peerIDs = lanRelayServer?.connectedPeerDeviceIDs ?? []
                    peerIDs.remove(preferences.deviceID)
                    if let meshIDs = lanPeerMesh?.connectedOutboundDeviceIDs {
                        peerIDs.formUnion(meshIDs)
                    }
                    totalPeers = max(currentPeers, 1 + peerIDs.count)
                    effectiveRTT = lanPeerMesh?.connectedOutboundRTTMs ?? currentRTTMs
                } else {
                    totalPeers = currentPeers
                    effectiveRTT = currentRTTMs
                }
                let nextState: ShelfSyncConnectionState = .connected(peers: totalPeers, rttMs: effectiveRTT)
                if state == nextState {
                    onStateChange?(nextState)
                } else {
                    state = nextState
                }
            } else if let reason = primaryReconnectReason {
                state = .reconnecting(attempt: max(1, reconnectAttempt), reason: reason)
            }
            return
        }

        // 服务器中心 + 自动局域网加速与断网兜底状态汇总：任意通道在线即视为已连接，零中断感知。
        if primaryConnected || fallbackConnected {
            var lanExternalIDs = lanRelayServer?.connectedPeerDeviceIDs ?? []
            lanExternalIDs.remove(preferences.deviceID)
            if isLANFailoverActive, let meshIDs = lanPeerMesh?.connectedOutboundDeviceIDs {
                lanExternalIDs.formUnion(meshIDs)
            }
            let lanExternal = primaryConnected ? max(max(0, currentPeers - 1), lanExternalIDs.count) : lanExternalIDs.count
            let fbExternal = fallbackConnected ? max(0, fallbackPeers - 1) : 0
            let totalPeers = 1 + (fallbackConnected ? max(fbExternal, lanExternal) : lanExternal)
            let displayRTT: Int?
            if fallbackConnected {
                displayRTT = fallbackRTTMs ?? currentRTTMs
            } else {
                displayRTT = lanPeerMesh?.connectedOutboundRTTMs ?? currentRTTMs
            }
            let nextState: ShelfSyncConnectionState = .connected(peers: totalPeers, rttMs: displayRTT)
            if state == nextState {
                // 即使 peers/rtt 未变，兜底状态变更也主动通知设置页刷新展示文案。
                onStateChange?(nextState)
            } else {
                state = nextState
            }
        } else if let reason = fallbackReconnectReason ?? primaryReconnectReason {
            state = .reconnecting(attempt: max(1, max(reconnectAttempt, fallbackReconnectAttempt)), reason: reason)
        } else {
            state = .connecting
        }
    }

    private func scheduleReconnect(reason: String) {
        teardownPrimaryWebSocket(closeCode: .abnormalClosure, reclaimMemory: true)
        primaryConnected = false

        reconnectAttempt += 1
        let delaySec = min(30, Int(pow(2.0, Double(min(reconnectAttempt - 1, 5)))))
        let rawReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let compactReason: String
        if activeMode == .selfHosted, rawReason.localizedCaseInsensitiveContains("bad response") {
            compactReason = "服务器拒绝连接，请检查访问密钥或同步口令"
        } else {
            compactReason = rawReason
        }
        let displayReason = compactReason.isEmpty ? "\(delaySec)s 后重试" : "\(compactReason)（\(delaySec)s 后重试）"
        refreshAggregatedState(primaryReconnectReason: displayReason)

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.openWebSocketIfRunning()
        }
    }

    private func handleInboundMessageData(_ data: Data, channel: TransportChannel) {
        guard let msg = try? JSONDecoder().decode(WSServerMessageDTO.self, from: data) else {
            return
        }
        if let peers = msg.peers {
            switch channel {
            case .primary: currentPeers = max(1, peers)
            case .fallback: fallbackPeers = max(1, peers)
            }
        }
        let isCentralServerChannel = (channel == .fallback) || (channel == .primary && activeMode == .selfHosted)
        if isCentralServerChannel, (msg.type == "hello" || msg.type == "presence") {
            // 服务器下发 hello/presence 时无论字段是否为空均全量刷新（避免已断线节点的旧 LAN IP 永久残留）
            updatePeerLANEndpoints(from: msg.peerLanEndpoints ?? [])
        }
        switch msg.type {
        case "hello", "snapshot":
            let willSeedFreshLocalRelay = (channel == .primary && activeMode?.usesLANRelay == true && !didSeedLANHistory)
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if msg.type == "hello" {
                    // 握手已就绪：立即发送一次纯长连接 ping 测算真实 RTT；若非刚冷启动的本机空中继则立刻执行无游标 Manifest 对账。
                    sendControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
                    if !willSeedFreshLocalRelay {
                        sendManifestMessage(channel: .primary)
                    }
                }
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if msg.type == "hello" {
                    deactivateLANFailoverMeshIfActive()
                    sendFallbackControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
                    sendManifestMessage(channel: .fallback)
                    announceLocalLANEndpointsToServer()
                }
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let items = msg.items, !items.isEmpty {
                // 历史批量追平时不覆盖当前剪贴板，并将同批文本条目合并一次入库落盘。
                var pendingBatch: [ShelfClipboardItem] = []
                pendingBatch.reserveCapacity(items.count)
                for env in items {
                    if env.op == "delete", !pendingBatch.isEmpty {
                        store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                        pendingBatch.removeAll(keepingCapacity: true)
                    }
                    handleRemoteEnvelope(env, allowAutoCopy: false, channel: channel, batchBuffer: &pendingBatch)
                }
                if !pendingBatch.isEmpty {
                    store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                }
            }
            // 局域网中继首次建连：把 Mac 暂存坞最近 15 条文本/链接/色值/便签及最近 3 张图预热到本机房间，
            // 让手机一扫码连接立即看到历史内容（严格保留原始时间戳且不广播给对等网，绝不复活已删墓碑）。
            if willSeedFreshLocalRelay {
                didSeedLANHistory = true
                seedRecentItemsToLANRoom()
            }
            if msg.type == "hello",
               preferences.allowPlaintextShortcuts,
               (activeMode == .selfHosted && channel == .primary) || (activeMode == .lanWithSelfHosted && channel == .fallback)
            {
                publishSeededShortcutSnapshotToSelfHostedIfNeeded()
            }
            lastSyncDate = Date()

        case "reconcile":
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let items = msg.items, !items.isEmpty {
                var pendingBatch: [ShelfClipboardItem] = []
                pendingBatch.reserveCapacity(items.count)
                for env in items {
                    if env.op == "delete", !pendingBatch.isEmpty {
                        store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                        pendingBatch.removeAll(keepingCapacity: true)
                    }
                    handleRemoteEnvelope(env, allowAutoCopy: false, channel: channel, batchBuffer: &pendingBatch)
                }
                if !pendingBatch.isEmpty {
                    store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                }
            }
            if let missing = msg.missingIds, !missing.isEmpty {
                handleReconcileMissingIDs(missing, target: channel == .fallback ? .fallback : .primary)
            }
            lastSyncDate = Date()

        case "event":
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let env = msg.item {
                handleRemoteEnvelope(env, allowAutoCopy: preferences.autoCopyRemoteToPasteboard, channel: channel)
            }
            lastSyncDate = Date()

        case "ack":
            if let seq = msg.seq {
                switch channel {
                case .primary:
                    if seq > preferences.lastSyncedSeq { preferences.lastSyncedSeq = seq }
                case .fallback:
                    if seq > preferences.fallbackLastSyncedSeq { preferences.fallbackLastSyncedSeq = seq }
                }
            }
            lastSyncDate = Date()

        case "pong":
            switch channel {
            case .primary:
                if let ts = msg.ts {
                    currentRTTMs = max(1, Int(Self.epochMsNow() - ts))
                }
                reconnectAttempt = 0
                primaryConnected = true
            case .fallback:
                if let ts = msg.ts {
                    fallbackRTTMs = max(1, Int(Self.epochMsNow() - ts))
                }
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
            }
            refreshAggregatedState()

        case "presence":
            refreshAggregatedState()

        default:
            break
        }
    }

    private func startLANPeerMesh(localPort: UInt16, keys: ShelfSyncCrypto.DerivedKeys) {
        let mesh = ShelfLANPeerMesh()
        mesh.inboundPeerDeviceIDsProvider = { [weak self] in
            var ids = self?.lanRelayServer?.connectedPeerDeviceIDs ?? []
            if let selfID = self?.preferences.deviceID {
                ids.remove(selfID)
            }
            return ids
        }
        mesh.manifestProvider = { [weak self] in
            self?.buildLocalManifest() ?? []
        }
        mesh.onMissingIDsRequested = { [weak self] ids, peerBaseURL in
            self?.handleReconcileMissingIDs(ids, target: .lanMeshPeer(peerBaseURL))
        }
        mesh.onEnvelopeReceived = { [weak self] env, peerBaseURL, allowAutoCopy in
            guard let self else { return }
            self.handleRemoteEnvelope(
                env,
                allowAutoCopy: allowAutoCopy && self.preferences.autoCopyRemoteToPasteboard,
                channel: .primary,
                sourceServerURLOverride: peerBaseURL,
                fromLANMeshPeer: true
            )
        }
        mesh.onPeersChanged = { [weak self] in
            self?.refreshAggregatedState()
        }
        lanPeerMesh = mesh
        mesh.start(
            selfDeviceID: preferences.deviceID,
            selfDeviceName: preferences.deviceName,
            keys: keys,
            localPort: localPort,
            bonjourEnabled: bonjourEnabledForLAN,
            seedPeerURLs: pendingSeedPeerURLs
        )
    }
}
