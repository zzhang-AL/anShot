//
//  ShelfLANRelayServer.swift
//  AnShotUI
//
//  内置极轻量局域网直连同步中继服务（基于 Apple 原生 Network.framework，零第三方依赖）。
//
//  ── 设计目标 ─────────────────────────────────────────────────
//
//  1. 零部署傻瓜化：用户无需购买服务器、无需 Docker，在设置页选择「局域网直连」
//     并打开开关，本机 Mac 即刻在局域网提供 WebSocket 实时中继 + Android/iOS E2EE PWA；
//  2. 100% 协议兼容：与自部署 Go 版 `sync-server` 完全一致的 HTTP / WS / Blob / 快捷指令协议，
//     `ShelfSyncService` 与移动端 PWA 无需任何特殊适配；
//  3. 极低后台内存：单串行队列管理全部连接与房态，图片 Blob 直接落盘缓存并自动淘汰，
//     关闭同步即 `cancel()` 监听并断开全部连接、释放缓存，严格遵守 0 后台残留约束。
//

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Network

// MARK: - 内置轻量局域网 HTTP + WebSocket 同步中继服务器

/// 基于 `Network.framework` 的零依赖单队列局域网中继服务端。
///
/// 在用户开启「局域网直连模式」时按需启动，关闭或销毁即释放全部端口与缓存。
public final class ShelfLANRelayServer: @unchecked Sendable {

    internal static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    internal static let maxHTTPBodyBytes = 20 * 1024 * 1024
    internal static let maxWSFrameBytes = 2 * 1024 * 1024
    internal static let maxItemsPerRoom = 150
    internal static let maxRooms = 16
    internal static let maxConcurrentConnections = 64
    internal static let maxConnectionsPerIP = 16
    internal static let maxConcurrentStreamTransfers = 4
    internal static let maxActiveUploads = 16
    internal static let maxUploadFileBytes: Int64 = 128 * 1024 * 1024 * 1024
    internal static let uploadDiskMarginBytes: Int64 = 32 * 1024 * 1024
    internal static let uploadIdleTimeoutSeconds: TimeInterval = 30 * 60
    internal static let downloadTicketTTLSeconds: TimeInterval = 15 * 60
    internal static let maxDownloadTickets = 256
    public static let recommendedUploadChunkBytes = 8 * 1024 * 1024
    internal static let maxSingleUploadChunkBytes = 64 * 1024 * 1024

    internal let queue = DispatchQueue(label: "com.anshot.shelf-lan-relay", qos: .utility)
    internal let shortcutSignQueue = DispatchQueue(label: "com.anshot.shortcut-signer", qos: .userInitiated)
    internal let transferIOQueue = DispatchQueue(label: "com.anshot.shelf-lan-transfer-io", qos: .utility, attributes: .concurrent)
    internal let blobDirectory: URL
    internal let receiveDirectory: URL
    internal let webRootURL: URL?
    internal let bonjourServiceName: String?
    internal let hostDeviceID: String

    internal var listener: NWListener?
    internal var connections: [ObjectIdentifier: LANConnection] = [:]
    internal var wsClientsByRoom: [String: [ObjectIdentifier: LANConnection]] = [:]
    internal var rooms: [String: LANRoomState] = [:]
    internal var pairedRoom: (roomID: String, authToken: String)?
    internal var allowPublicIPv6Storage: Bool
    internal var preparedShortcutTickets: [String: LANPreparedShortcutTicket] = [:]
    internal var transferDownloadTickets: [String: LANTransferDownloadTicket] = [:]
    internal var sharedFiles: [LANSharedFileItem] = []
    internal var activeUploads: [String: LANActiveUploadSession] = [:]
    internal var maintenanceTimer: DispatchSourceTimer?
    internal let authRateLimiter = LANAuthRateLimiter(maxFailures: 15, windowSeconds: 60, exemptLoopback: true)
    internal var activeStreamTransferCount: Int = 0
    internal var sleepAssertionToken: NSObjectProtocol?
    internal var startedAt = Date()
    internal var listeningPortStorage: UInt16 = 0
    internal var isStopped = true
    internal let atomicStateLock = NSLock()
    internal var atomicAllowPublicIPv6: Bool
    internal var atomicAllowPlaintextShortcuts: Bool = true
    internal var atomicListeningPort: UInt16 = 0
    internal var atomicIsRunning: Bool = false
    internal var atomicConnectedPeerDeviceIDs: Set<String> = []
    internal var latestClipboardProviderStorage: (@Sendable () -> LANShortcutClipboardSnapshot?)?
    internal var onFileReceivedStorage: (@Sendable (LANReceivedFileInfo) -> Void)?
    internal var onListenerFailedStorage: (@Sendable (Error) -> Void)?
    internal var hasLocalHostBridgeStorage: Bool = false
    internal var bridgedRoomIDStorage: String?
    internal var onExternalEnvelopeStorage: (@Sendable (SyncEnvelopeDTO) -> Void)?
    internal var onPeersChangedStorage: (@Sendable (Int) -> Void)?
    internal var lastAdvertisementRefreshAt: Date = .distantPast

    /// 是否允许来自公网单播 IPv6（`2000::/3`）的入站连接；默认关闭，与「启用公网 IPv6 兜底」开关严格一致。
    public var allowPublicIPv6Connections: Bool {
        get {
            atomicStateLock.lock()
            defer { atomicStateLock.unlock() }
            return atomicAllowPublicIPv6
        }
        set {
            atomicStateLock.lock()
            atomicAllowPublicIPv6 = newValue
            atomicStateLock.unlock()
            queue.async { self.allowPublicIPv6Storage = newValue }
        }
    }

    /// 显式绑定本机当前配对房间：绑定后仅允许该房间通过鉴权，阻断局域网任意设备自建房访问本机共享文件或写入暂存坞。
    public func configurePairedRoom(roomID: String, authToken: String) {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async {
            guard self.isSafeID(cleanRoom), cleanToken.count >= 16 else {
                self.pairedRoom = nil
                return
            }
            self.pairedRoom = (cleanRoom, cleanToken)
            if self.rooms[cleanRoom] == nil {
                self.rooms[cleanRoom] = LANRoomState(roomID: cleanRoom, authToken: cleanToken)
            }
        }
    }

    #if DEBUG
    /// 供测试临时切换回环地址限流豁免（默认生产环境豁免回环地址以防本机自连误伤）。
    internal func setRateLimitExemptLoopbackForTesting(_ exempt: Bool) {
        queue.sync {
            authRateLimiter.exemptLoopback = exempt
            authRateLimiter.clearAll()
        }
    }
    #endif

    /// 计算 `/healthz` 局域网无泄露发现挑战证明：`HMAC-SHA256(authToken, "anshot-discover:<roomID>:<nonce>")`。
    public static func computeDiscoveryProof(roomID: String, authToken: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(authToken.utf8))
        let msg = Data("anshot-discover:\(roomID):\(nonce)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// 供局域网 `/api/v1/shortcuts/latest` 实时读取 Mac 最新剪贴板（文本或图片），避免受 E2EE 密文隔离影响。
    public var latestClipboardProvider: (@Sendable () -> LANShortcutClipboardSnapshot?)? {
        get { queue.sync { latestClipboardProviderStorage } }
        set { queue.async { self.latestClipboardProviderStorage = newValue } }
    }

    /// 是否允许 iOS 快捷指令明文通道（默认 true；关闭时向快捷指令明确返回禁用哨兵而非静默吞消息）。
    public var allowPlaintextShortcuts: Bool {
        get {
            atomicStateLock.lock()
            defer { atomicStateLock.unlock() }
            return atomicAllowPlaintextShortcuts
        }
        set {
            atomicStateLock.lock()
            atomicAllowPlaintextShortcuts = newValue
            atomicStateLock.unlock()
        }
    }

    /// 当手机通过局域网分片通道上传完成文件时触发（可用于自动收录进暂存坞与提示）。
    public var onFileReceived: (@Sendable (LANReceivedFileInfo) -> Void)? {
        get { queue.sync { onFileReceivedStorage } }
        set { queue.async { self.onFileReceivedStorage = newValue } }
    }

    /// 当已就绪运行中的局域网监听因系统休眠或网络切换异常进入 `.failed` 时触发，供上层自动重建自愈。
    public var onListenerFailed: (@Sendable (Error) -> Void)? {
        get { queue.sync { onListenerFailedStorage } }
        set { queue.async { self.onListenerFailedStorage = newValue } }
    }

    // MARK: 进程内直连宿主桥（零 127.0.0.1 自回环 WebSocket / HTTP）

    /// 将宿主 `ShelfSyncService` 直接桥接到本机局域网中继，彻底消除 127.0.0.1 自回环 WebSocket 与 HTTP 开销。
    public func attachLocalHostBridge(
        roomID: String,
        authToken: String,
        onExternalEnvelope: @escaping @Sendable (SyncEnvelopeDTO) -> Void,
        onPeersChanged: @escaping @Sendable (Int) -> Void
    ) {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.hasLocalHostBridgeStorage = true
            self.bridgedRoomIDStorage = cleanRoom
            self.onExternalEnvelopeStorage = onExternalEnvelope
            self.onPeersChangedStorage = onPeersChanged
            if Self.isSafeIDStatic(cleanRoom), cleanToken.count >= 16, self.rooms[cleanRoom] == nil {
                self.rooms[cleanRoom] = LANRoomState(roomID: cleanRoom, authToken: cleanToken)
            }
            let peers = self.effectivePeerCount(for: cleanRoom)
            onPeersChanged(peers)
            self.broadcastPresence(roomID: cleanRoom, peers: peers)
        }
    }

    /// 解除宿主进程内直连桥。
    public func detachLocalHostBridge() {
        queue.async { [weak self] in
            guard let self else { return }
            self.hasLocalHostBridgeStorage = false
            self.bridgedRoomIDStorage = nil
            self.onExternalEnvelopeStorage = nil
            self.onPeersChangedStorage = nil
        }
    }

    /// 宿主直接向房间发布本地变更信封并向外部局域网 WebSocket 客户端广播（零回环、不回弹 `onExternalEnvelope`）。
    public func publishLocalEnvelope(
        roomID: String,
        envelope: SyncEnvelopeDTO,
        completion: (@Sendable (SyncEnvelopeDTO, Bool) -> Void)? = nil
    ) {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeIDStatic(cleanRoom) else { return }
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if self.rooms[cleanRoom] == nil, let paired = self.pairedRoom, paired.roomID == cleanRoom {
                self.rooms[cleanRoom] = LANRoomState(roomID: cleanRoom, authToken: paired.authToken)
            }
            let (saved, changed) = self.appendEnvelope(roomID: cleanRoom, envelope: envelope)
            if changed {
                self.broadcastEvent(roomID: cleanRoom, saved: saved, exclude: nil)
            }
            completion?(saved, changed)
        }
    }

    /// 宿主直接通过进程内 Manifest 差集对账读取缺失事件（无自回环 WebSocket 往返）。
    internal func reconcileLocalManifest(
        roomID: String,
        manifest: [WSManifestEntryDTO],
        maxItems: Int = 100,
        completion: @escaping @Sendable ([SyncEnvelopeDTO], [String], Int64) -> Void
    ) {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = manifest.map { LANManifestEntry(id: $0.id, updatedAt: $0.updatedAt, op: $0.op) }
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let (toClient, missingIDs, seq) = self.reconcile(
                roomID: cleanRoom,
                clientManifest: mapped,
                maxItems: maxItems
            )
            completion(toClient, missingIDs, seq)
        }
    }

    internal func isBridgedRoom(_ roomID: String) -> Bool {
        guard hasLocalHostBridgeStorage else { return false }
        if let bridged = bridgedRoomIDStorage {
            return bridged == roomID
        }
        return pairedRoom?.roomID == roomID
    }

    internal func effectivePeerCount(for roomID: String) -> Int {
        let externalCount = wsClientsByRoom[roomID]?.count ?? 0
        return externalCount + (isBridgedRoom(roomID) ? 1 : 0)
    }

    internal func notifyLocalHostExternalEnvelopeIfNeeded(roomID: String, saved: SyncEnvelopeDTO) {
        guard isBridgedRoom(roomID), let handler = onExternalEnvelopeStorage else { return }
        handler(saved)
    }

    internal func notifyLocalHostPeersChangedIfNeeded(roomID: String) {
        guard isBridgedRoom(roomID), let handler = onPeersChangedStorage else { return }
        handler(effectivePeerCount(for: roomID))
    }

    /// 采集当前 Mac 全部适合局域网直连的私有 IPv4 端点（按 Wi-Fi / 有线优先级排序，最多 6 条，参考 T3 Code 多网卡直连路由表）。
    public static func currentAdvertisedLanEndpoints(port: UInt16) -> [String] {
        guard port > 0 else { return [] }
        let interfaces = ShelfLANNetworkInspector.detectLocalIPv4Interfaces()
        var urls: [String] = []
        var seen = Set<String>()
        for iface in interfaces {
            let url = "http://\(iface.ipAddress):\(port)"
            if seen.insert(url).inserted {
                urls.append(url)
                if urls.count >= 6 { break }
            }
        }
        return urls
    }

    /// 规范化本机 mDNS `.local` 主机名（供移动端在 DHCP 变更 IP 后直接通过系统 mDNS 毫秒解析新地址）。
    public static func normalizeLocalHostName(_ rawHostName: String) -> String? {
        let trimmed = rawHostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" {
            return nil
        }
        // 排除纯 IPv4 / IPv6 字面量
        var in4 = in_addr()
        if inet_pton(AF_INET, trimmed, &in4) == 1 { return nil }
        var in6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &in6) == 1 { return nil }

        let normalized: String
        if lower.hasSuffix(".local") {
            normalized = trimmed
        } else if !trimmed.contains(".") {
            normalized = "\(trimmed).local"
        } else {
            // 非 `.local` 的公网/企业多段 FQDN 不作为局域网 mDNS 主机名下发
            return nil
        }
        guard normalized.count <= 128 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-."))
        guard normalized.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return normalized
    }

    /// 获取当前 Mac 的 `.local` 局域网主机名。
    public static func currentLocalHostName() -> String? {
        normalizeLocalHostName(ProcessInfo.processInfo.hostName)
    }

    /// 在 Mac 休眠唤醒或切换 Wi-Fi / 插拔网线后调用：刷新 Bonjour 服务广播，并向所有在线客户端推送最新多网卡直连端点。
    /// 内置 1.5s 最小节流间隔，防止休眠唤醒与网卡路径变更事件连发造成重复 Bonjour 重注册震荡。
    public func refreshNetworkAdvertisement() {
        queue.async { [weak self] in
            guard let self, !self.isStopped, let activeListener = self.listener else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastAdvertisementRefreshAt) >= 1.5 else { return }
            self.lastAdvertisementRefreshAt = now
            if let bonjourName = self.bonjourServiceName, !bonjourName.isEmpty {
                // 重新赋值 service 以触发 mDNSResponder 主动重发广播包，避免唤醒/换网后广播沉寂或残留旧 IP
                activeListener.service = nil
                activeListener.service = NWListener.Service(name: bonjourName, type: "_anshot-sync._tcp")
            }
            let endpoints = Self.currentAdvertisedLanEndpoints(port: self.listeningPortStorage)
            let localHost = Self.currentLocalHostName()
            guard !endpoints.isEmpty || localHost != nil else { return }
            let nowMs = Self.epochMsNow()
            for (roomID, roomClients) in self.wsClientsByRoom where !roomClients.isEmpty {
                let msg = LANWSOutbound(
                    type: "presence",
                    seq: nil,
                    peers: self.effectivePeerCount(for: roomID),
                    item: nil,
                    items: nil,
                    ts: nowMs,
                    directEndpoints: endpoints.isEmpty ? nil : endpoints,
                    lanHostName: localHost
                )
                guard let payload = try? JSONEncoder().encode(msg) else { continue }
                for client in roomClients.values {
                    client.sendWSText(payload)
                }
            }
        }
    }

    /// 实际监听端口（未运行时为 0，无锁队列等待）。
    public var actualPort: UInt16 {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicListeningPort
    }

    public var isRunning: Bool {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicIsRunning
    }

    /// 当前已入站连接到本机中继的远端设备 ID 集合（用于去中心化局域网对等连接去重，无队列阻塞）。
    public var connectedPeerDeviceIDs: Set<String> {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicConnectedPeerDeviceIDs
    }

    internal func refreshAtomicConnectedPeerDeviceIDs() {
        var ids = Set<String>()
        for roomClients in wsClientsByRoom.values {
            for client in roomClients.values where !client.wsDeviceID.isEmpty {
                ids.insert(client.wsDeviceID)
            }
        }
        atomicStateLock.lock()
        atomicConnectedPeerDeviceIDs = ids
        atomicStateLock.unlock()
    }

    internal func updateAtomicRuntimeState(port: UInt16, running: Bool) {
        atomicStateLock.lock()
        atomicListeningPort = port
        atomicIsRunning = running
        atomicStateLock.unlock()
    }

    #if DEBUG
    /// 仅用于测试验证防休眠活动计数是否在传输结束后彻底归零。
    internal var hasActiveSleepAssertionForTesting: Bool {
        queue.sync { sleepAssertionToken != nil }
    }
    #endif

    /// - Parameters:
    ///   - blobDirectory: 局域网图片 Blob 磁盘缓存目录（不常驻内存）。
    ///   - receiveDirectory: 局域网直传大文件接收目录（默认 `~/Downloads/anShot`）。
    ///   - webRootURL: 移动端引导与临时工作台静态目录（默认自动定位随包或仓库中的 `sync-server/web`）。
    ///   - bonjourServiceName: 可选 Bonjour 广播名（测试传 nil 避免局域网噪声）。
    ///   - pairedRoomID: 本机当前配对房间号（设置后严格仅放行该配对房间，禁止局域网任意自建房）。
    ///   - pairedAuthToken: 与 `pairedRoomID` 对应的房间认证令牌。
    ///   - allowPublicIPv6Connections: 是否允许公网单播 IPv6 入站连接（默认 false）。
    public init(
        blobDirectory: URL? = nil,
        receiveDirectory: URL? = nil,
        webRootURL: URL? = nil,
        bonjourServiceName: String? = Host.current().localizedName,
        pairedRoomID: String? = nil,
        pairedAuthToken: String? = nil,
        allowPublicIPv6Connections: Bool = false,
        hostDeviceID: String = ""
    ) {
        if let blobDirectory {
            self.blobDirectory = blobDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.blobDirectory = caches
                .appendingPathComponent("anShot", isDirectory: true)
                .appendingPathComponent("lan-sync-blobs", isDirectory: true)
        }
        if let receiveDirectory {
            self.receiveDirectory = receiveDirectory
        } else {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.receiveDirectory = downloads.appendingPathComponent("anShot", isDirectory: true)
        }
        self.webRootURL = webRootURL ?? ShelfLANNetworkInspector.locateBundledWebRoot()
        self.bonjourServiceName = bonjourServiceName
        self.hostDeviceID = hostDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowPublicIPv6Storage = allowPublicIPv6Connections
        self.atomicAllowPublicIPv6 = allowPublicIPv6Connections
        if let rid = pairedRoomID?.trimmingCharacters(in: .whitespacesAndNewlines),
           let tok = pairedAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isSafeIDStatic(rid), tok.count >= 16
        {
            self.pairedRoom = (rid, tok)
            self.rooms[rid] = LANRoomState(roomID: rid, authToken: tok)
        }
    }

    deinit {
        stop()
    }

    /// 启动局域网中继，若首选端口被占用会自动顺延尝试后续 12 个端口（传入 `0` 则由系统分配空闲端口）。
    public func start(preferredPort: UInt16 = 8787) async throws -> UInt16 {
        let candidatePorts: [UInt16]
        if preferredPort == 0 {
            candidatePorts = [0]
        } else {
            let start = Int(preferredPort)
            candidatePorts = (0..<12).compactMap { offset in
                let p = start + offset
                return (p >= 1024 && p <= 65535) ? UInt16(p) : nil
            }
        }

        var lastError: Error = NSError(
            domain: "ShelfLANRelayServer",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "无法绑定局域网端口"]
        )

        for port in candidatePorts {
            // 先检测 127.0.0.1:<port> 与 0.0.0.0:<port> 是否已被其他进程（如本机 node/dev server）占用，
            // 避免因 SO_REUSEADDR 导致 0.0.0.0 表面绑定成功却在连 127.0.0.1 时错连到其他服务。
            if port != 0, Self.isPortInUseLocally(port) {
                continue
            }
            do {
                let bound = try await startOnPort(port)
                return bound
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    #if DEBUG
    /// 仅供单元测试在模拟服务器停机重启时复用同一端口（绕过 kernel TIME_WAIT 端口顺延）。
    internal func startOnExactPortForTesting(_ port: UInt16) async throws -> UInt16 {
        try await startOnPort(port)
    }
    #endif

    /// 精确探测本机 TCP 端口是否已被任何进程（包括仅绑 IPv4/IPv6 loopback 或通配地址的服务）监听占用。
    public static func isPortInUseLocally(_ port: UInt16) -> Bool {
        // 1) 检查 IPv4 loopback (127.0.0.1) 与通配地址 (0.0.0.0) 能否无复用独占绑定
        for ip in ["127.0.0.1", "0.0.0.0"] {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            _ = ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                return true
            }
        }
        // 2) 检查 IPv6 loopback (::1) 与通配地址 (::) 占用冲突（双栈监听场景防端口碰撞）
        for ip6 in ["::1", "::"] {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var v6Only: Int32 = 1
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            _ = ip6.withCString { inet_pton(AF_INET6, $0, &addr6.sin6_addr) }
            let bindResult = withUnsafePointer(to: &addr6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bindResult != 0, errno == EADDRINUSE {
                return true
            }
        }
        return false
    }

    /// 彻底停止监听、关闭全部客户端连接并释放内存与临时缓冲。
    public func stop() {
        queue.sync {
            isStopped = true
            listeningPortStorage = 0
            updateAtomicRuntimeState(port: 0, running: false)
            lastAdvertisementRefreshAt = .distantPast
            onListenerFailedStorage = nil
            hasLocalHostBridgeStorage = false
            bridgedRoomIDStorage = nil
            onExternalEnvelopeStorage = nil
            onPeersChangedStorage = nil
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            maintenanceTimer?.cancel()
            maintenanceTimer = nil

            for conn in connections.values {
                conn.close()
            }
            connections.removeAll(keepingCapacity: false)
            wsClientsByRoom.removeAll(keepingCapacity: false)
            refreshAtomicConnectedPeerDeviceIDs()
            rooms.removeAll(keepingCapacity: false)
            if let paired = pairedRoom {
                rooms[paired.roomID] = LANRoomState(roomID: paired.roomID, authToken: paired.authToken)
            }
            preparedShortcutTickets.removeAll(keepingCapacity: false)
            transferDownloadTickets.removeAll(keepingCapacity: false)
            sharedFiles.removeAll(keepingCapacity: false)
            for session in activeUploads.values {
                try? FileManager.default.removeItem(at: session.tempURL)
            }
            activeUploads.removeAll(keepingCapacity: false)
            authRateLimiter.clearAll()
            activeStreamTransferCount = 0
            if let token = sleepAssertionToken {
                ProcessInfo.processInfo.endActivity(token)
                sleepAssertionToken = nil
            }
        }
    }

    // MARK: 局域网共享文件列表管理（仅登记路径，零内存拷贝）

    /// 将本地文件或文件夹登记到本机局域网直传列表，供手机端免装浏览器流式下载。
    @discardableResult
    public func shareLocalFile(at url: URL) -> LANSharedFileItem? {
        let stdURL = url.standardizedFileURL
        var isDirObj: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDirObj) else {
            return nil
        }
        let isDir = isDirObj.boolValue
        let name = stdURL.lastPathComponent.isEmpty ? stdURL.path : stdURL.lastPathComponent
        let fileSize: Int64
        if isDir {
            fileSize = 0
        } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: stdURL.path)
            fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        let item: LANSharedFileItem = queue.sync {
            if let existing = sharedFiles.first(where: { $0.path == stdURL.path }) {
                return existing
            }
            let created = LANSharedFileItem(
                id: "f_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
                path: stdURL.path,
                name: name,
                size: fileSize,
                isDirectory: isDir,
                fileCount: isDir ? 0 : 1,
                mime: isDir ? "application/zip" : LANFileTransferUtilities.guessMimeType(forFileName: name),
                createdAtMs: Self.epochMsNow()
            )
            sharedFiles.insert(created, at: 0)
            if sharedFiles.count > 64 {
                sharedFiles.removeLast(sharedFiles.count - 64)
            }
            self.broadcastTransferChanged()
            return created
        }

        if isDir {
            let itemID = item.id
            transferIOQueue.async { [weak self] in
                let files = LANFileTransferUtilities.collectFilesRecursively(in: stdURL, archivePrefix: name)
                let regularFiles = files.filter { !$0.isDirectory }
                let totalBytes = regularFiles.reduce(Int64(0)) { $0 + $1.size }
                let totalCount = regularFiles.count
                self?.queue.async { [weak self] in
                    guard let self, let idx = self.sharedFiles.firstIndex(where: { $0.id == itemID }) else { return }
                    self.sharedFiles[idx].size = totalBytes
                    self.sharedFiles[idx].fileCount = totalCount
                    self.broadcastTransferChanged()
                }
            }
        }
        return item
    }

    public func removeSharedFile(id: String) {
        queue.async {
            let before = self.sharedFiles.count
            self.sharedFiles.removeAll { $0.id == id }
            if self.sharedFiles.count != before {
                self.broadcastTransferChanged()
            }
        }
    }

    public func clearSharedFiles() {
        queue.async {
            guard !self.sharedFiles.isEmpty else { return }
            self.sharedFiles.removeAll(keepingCapacity: false)
            self.broadcastTransferChanged()
        }
    }

    public func listSharedFiles() -> [LANSharedFileItem] {
        queue.sync { sharedFiles }
    }

    internal func beginStreamTransferActivity() {
        activeStreamTransferCount += 1
        if sleepAssertionToken == nil {
            sleepAssertionToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "anShot 局域网流式文件传输"
            )
        }
    }

    internal func endStreamTransferActivity() {
        activeStreamTransferCount = max(0, activeStreamTransferCount - 1)
        if activeStreamTransferCount == 0, let token = sleepAssertionToken {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertionToken = nil
        }
    }

    /// 统一执行房间鉴权与按 IP 滑动窗口防爆破限流（超限直接返回 HTTP 429）。
    /// - Parameter allowAutoCreate: 对 `/api/v1/transfer/*` 必须传 `false`，严禁任意新房间触发建房访问本机共享文件或写入磁盘。
    internal func authorizeRoomWithRateLimit(
        _ req: LANHTTPRequest,
        on client: LANConnection,
        allowAutoCreate: Bool = true
    ) -> (roomID: String, authToken: String)? {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(
                status: 429,
                reason: "Too Many Requests",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"ok\":false,\"error\":\"too many failed auth attempts\"}".utf8),
                extraHeaders: ["Retry-After": "60"]
            )
            return nil
        }
        let (roomID, authToken) = extractRoomAndToken(from: req)
        let ok = allowAutoCreate
            ? authorizeOrCreateRoom(roomID: roomID, authToken: authToken)
            : authorizeExistingRoom(roomID: roomID, authToken: authToken)
        guard ok else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return nil
        }
        authRateLimiter.reset(ip: ip)
        return (roomID, authToken)
    }

    /// 为网页下载链接与图片内联预览签发 15 分钟短时只读票据，避免长期房间令牌暴露在浏览器 URL 与历史记录中。
    internal func issueDownloadTicket(roomID: String, fileID: String?) -> String {
        pruneExpiredDownloadTickets()
        let now = Date()
        let reuseThreshold = now.addingTimeInterval(5 * 60)
        if let existing = transferDownloadTickets.first(where: {
            $0.value.roomID == roomID && $0.value.fileID == fileID && $0.value.expiresAt > reuseThreshold
        }) {
            return existing.key
        }
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let expiresAt = now.addingTimeInterval(Self.downloadTicketTTLSeconds)
        transferDownloadTickets[ticket] = LANTransferDownloadTicket(
            roomID: roomID,
            fileID: fileID,
            expiresAt: expiresAt
        )
        if transferDownloadTickets.count > Self.maxDownloadTickets {
            let sorted = transferDownloadTickets.sorted { $0.value.expiresAt < $1.value.expiresAt }
            for (oldKey, _) in sorted.prefix(transferDownloadTickets.count - Self.maxDownloadTickets) {
                transferDownloadTickets.removeValue(forKey: oldKey)
            }
        }
        return ticket
    }

    internal func pruneExpiredDownloadTickets() {
        let now = Date()
        transferDownloadTickets = transferDownloadTickets.filter { $0.value.expiresAt > now }
    }

    /// 校验局域网文件下载与打包请求：支持短时 `?ticket=` 票据，也兼容原生客户端 `Authorization` Header（均禁止 auto-create）。
    internal func authorizeTransferDownload(
        _ req: LANHTTPRequest,
        fileID: String?,
        on client: LANConnection
    ) -> Bool {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(
                status: 429,
                reason: "Too Many Requests",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"ok\":false,\"error\":\"too many failed auth attempts\"}".utf8),
                extraHeaders: ["Retry-After": "60"]
            )
            return false
        }
        if let ticket = req.query["ticket"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ticket.isEmpty {
            pruneExpiredDownloadTickets()
            if let entry = transferDownloadTickets[ticket],
               entry.fileID == fileID,
               (pairedRoom == nil || pairedRoom?.roomID == entry.roomID)
            {
                authRateLimiter.reset(ip: ip)
                return true
            }
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("invalid or expired download ticket".utf8))
            return false
        }
        return authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) != nil
    }

    /// 启动周期维护定时器（每 5 分钟清理过期上传分片会话与过期票据），并在后台清理重启遗留超过 24 小时的孤儿 `.part` 文件。
    internal func startMaintenanceTimerAndCleanupOrphans() {
        maintenanceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 300, repeating: 300)
        timer.setEventHandler { [weak self] in
            self?.pruneStaleUploads()
            self?.pruneExpiredDownloadTickets()
            self?.pruneExpiredShortcutTickets()
        }
        timer.resume()
        maintenanceTimer = timer

        let dir = receiveDirectory
        transferIOQueue.async {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            ) else { return }
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            for url in items {
                let name = url.lastPathComponent
                guard name.hasPrefix(".up_"), name.hasSuffix(".part") else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mtime < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    internal func pruneStaleUploads(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.uploadIdleTimeoutSeconds)
        var expiredIDs: [String] = []
        for (id, session) in activeUploads {
            if !session.isWritingChunk && session.lastActivityAt < cutoff {
                expiredIDs.append(id)
            }
        }
        for id in expiredIDs {
            if let removed = activeUploads.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: removed.tempURL)
            }
        }
    }

    // MARK: 启动单个端口

    internal func startOnPort(_ port: UInt16) async throws -> UInt16 {
        try FileManager.default.createDirectory(at: blobDirectory, withIntermediateDirectories: true)

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "ShelfLANRelayServer", code: -2))
                    return
                }
                self.listener?.cancel()
                self.listener = nil

                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let nwPort: NWEndpoint.Port? = (port == 0) ? nil : NWEndpoint.Port(rawValue: port)

                let newListener: NWListener
                do {
                    if let nwPort {
                        newListener = try NWListener(using: params, on: nwPort)
                    } else {
                        newListener = try NWListener(using: params)
                    }
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                if let bonjourName = self.bonjourServiceName, !bonjourName.isEmpty {
                    newListener.service = NWListener.Service(name: bonjourName, type: "_anshot-sync._tcp")
                }

                final class ResumeOnceBox: @unchecked Sendable {
                    private var resumed = false
                    var didBecomeReady = false
                    private let continuation: CheckedContinuation<UInt16, Error>
                    init(_ c: CheckedContinuation<UInt16, Error>) { self.continuation = c }
                    func resume(_ result: Result<UInt16, Error>) {
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(with: result)
                    }
                }
                let resumeBox = ResumeOnceBox(continuation)

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener else { return }
                    switch state {
                    case .ready:
                        resumeBox.didBecomeReady = true
                        let bound = newListener.port?.rawValue ?? port
                        self.listeningPortStorage = bound
                        self.startedAt = Date()
                        self.isStopped = false
                        self.updateAtomicRuntimeState(port: bound, running: self.listener != nil)
                        self.startMaintenanceTimerAndCleanupOrphans()
                        resumeBox.resume(.success(bound))
                    case .failed(let error):
                        newListener.cancel()
                        let wasActiveListener = (self.listener === newListener)
                        if wasActiveListener {
                            self.listener = nil
                            self.listeningPortStorage = 0
                            self.updateAtomicRuntimeState(port: 0, running: false)
                        }
                        resumeBox.resume(.failure(error))
                        if wasActiveListener && resumeBox.didBecomeReady && !self.isStopped,
                           let failureHandler = self.onListenerFailedStorage
                        {
                            DispatchQueue.global(qos: .utility).async {
                                failureHandler(error)
                            }
                        }
                    case .cancelled:
                        resumeBox.resume(.failure(NSError(domain: "ShelfLANRelayServer", code: -3, userInfo: [NSLocalizedDescriptionKey: "监听已取消"])))
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] nwConn in
                    self?.acceptConnection(nwConn)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            }
        }
    }

    // MARK: 连接与协议分发（全程在 self.queue 串行执行）

    /// 判断是否允许指定来源 IP 建立 TCP 连接（用于强制执行公网 IPv6 开关与连接上限策略）。
    internal func shouldAcceptConnection(fromRemoteIP remoteIP: String) -> Bool {
        if !allowPublicIPv6Storage && ShelfLANNetworkInspector.isGlobalUnicastIPv6(remoteIP) {
            return false
        }
        if connections.count >= Self.maxConcurrentConnections {
            return false
        }
        if !Self.isLoopbackIP(remoteIP) {
            let sameIPCount = connections.values.reduce(0) { $0 + ($1.remoteIP == remoteIP ? 1 : 0) }
            if sameIPCount >= Self.maxConnectionsPerIP {
                return false
            }
        }
        return true
    }

    #if DEBUG
    /// 供测试线程安全地校验指定来源 IP 的入站访问控制策略。
    internal func shouldAcceptConnectionForTesting(remoteIP: String) -> Bool {
        queue.sync { shouldAcceptConnection(fromRemoteIP: remoteIP) }
    }
    #endif

    internal func acceptConnection(_ nwConn: NWConnection) {
        guard !isStopped else {
            nwConn.cancel()
            return
        }
        let remoteIP = Self.extractRemoteIP(from: nwConn.endpoint)
        guard shouldAcceptConnection(fromRemoteIP: remoteIP) else {
            nwConn.cancel()
            return
        }
        let client = LANConnection(connection: nwConn, server: self, queue: queue)
        connections[client.id] = client
        client.start()
    }

    internal func connectionDidClose(_ client: LANConnection) {
        connections.removeValue(forKey: client.id)
        if let roomID = client.wsRoomID {
            wsClientsByRoom[roomID]?.removeValue(forKey: client.id)
            refreshAtomicConnectedPeerDeviceIDs()
            let remaining = wsClientsByRoom[roomID]?.count ?? 0
            if remaining == 0 {
                wsClientsByRoom.removeValue(forKey: roomID)
            } else {
                broadcastPresence(roomID: roomID, peers: effectivePeerCount(for: roomID))
            }
            notifyLocalHostPeersChangedIfNeeded(roomID: roomID)
        }
    }

    internal func handleHTTPRequest(_ req: LANHTTPRequest, on client: LANConnection) {
        // 统一 CORS 预检
        if req.method == "OPTIONS" {
            client.sendHTTP(status: 204, reason: "No Content", contentType: "text/plain", body: Data())
            return
        }

        let path = req.path
        if path == "/healthz" {
            let uptimeMs = Int64(Date().timeIntervalSince(startedAt) * 1000)
            var obj: [String: Any] = [
                "ok": true,
                "service": "anshot-lan-relay",
                "version": "1.0.0",
                "uptimeMs": uptimeMs,
            ]
            if let queryRoom = req.query["room"], !queryRoom.isEmpty {
                var tokenForProof: String?
                var active = false
                if let paired = pairedRoom, paired.roomID == queryRoom {
                    tokenForProof = paired.authToken
                    active = true
                } else if let existing = rooms[queryRoom] {
                    tokenForProof = existing.authToken
                    active = true
                } else if wsClientsByRoom[queryRoom]?.isEmpty == false {
                    active = true
                }
                obj["roomActive"] = active
                if let nonce = req.query["nonce"],
                   let tok = tokenForProof,
                   Self.isValidDiscoveryNonce(nonce)
                {
                    obj["roomProof"] = Self.computeDiscoveryProof(roomID: queryRoom, authToken: tok, nonce: nonce)
                    if !hostDeviceID.isEmpty {
                        obj["deviceId"] = hostDeviceID
                    }
                }
            }
            client.sendJSON(status: 200, object: obj)
            return
        }

        if path == "/ws" {
            handleWebSocketUpgrade(req, on: client)
            return
        }

        if path == "/api/v1/items" {
            handleItemsEndpoint(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/items/") {
            let itemID = String(path.dropFirst("/api/v1/items/".count))
            handleItemDeleteEndpoint(req, itemID: itemID, on: client)
            return
        }

        if path.hasPrefix("/api/v1/blobs/") {
            let blobID = String(path.dropFirst("/api/v1/blobs/".count))
            handleBlobEndpoint(req, blobID: blobID, on: client)
            return
        }

        if path == "/api/v1/shortcuts/profile" {
            handleShortcutProfile(on: client)
            return
        }

        if path == "/api/v1/shortcuts/prepare" {
            handleShortcutPrepare(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/shortcuts/file/") {
            let filePart = String(path.dropFirst("/api/v1/shortcuts/file/".count))
            handleShortcutTicketFile(req, filePart: filePart, on: client)
            return
        }

        if path == "/api/v1/shortcuts/download" {
            handleShortcutDownload(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/sync" {
            handleShortcutSmartSync(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/push" {
            handleShortcutPush(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/latest" {
            handleShortcutLatest(req, on: client)
            return
        }

        if path == "/api/v1/transfer/files" {
            handleTransferFilesList(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/transfer/download/") {
            let fileID = String(path.dropFirst("/api/v1/transfer/download/".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            handleTransferDownload(req, fileID: fileID, on: client)
            return
        }

        if path == "/api/v1/transfer/bundle.zip" {
            handleTransferBundleZip(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/init" {
            handleTransferUploadInit(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/finish" {
            handleTransferUploadFinish(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/cancel" {
            handleTransferUploadCancel(req, on: client)
            return
        }

        // 智能配对与安装引导页（/pair 与兼容路径 /、/m）
        if path == "/m" || path == "/m/" {
            client.sendRedirect(location: "/pair")
            return
        }
        serveStaticPairingPage(req, path: path, on: client)
    }

    // MARK: WebSocket 升级与实时消息处理

    internal func handleWebSocketUpgrade(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, authToken) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }

        guard let wsKey = req.header("sec-websocket-key"), !wsKey.isEmpty else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("missing websocket key".utf8))
            return
        }

        let acceptDigest = Insecure.SHA1.hash(data: Data((wsKey + Self.wsGUID).utf8))
        let acceptValue = Data(acceptDigest).base64EncodedString()

        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(acceptValue)\r\n\r\n"

        client.wsRoomID = roomID
        client.wsAuthToken = authToken
        client.wsDeviceID = req.query["deviceId"]?.isEmpty == false ? req.query["deviceId"]! : UUID().uuidString
        client.wsDeviceName = req.query["deviceName"]?.isEmpty == false ? req.query["deviceName"]! : "Device"
        client.wsPlatform = req.query["platform"]?.isEmpty == false ? req.query["platform"]! : "web"
        client.upgradeToWebSocket(handshakeResponse: Data(response.utf8))

        var roomSet = wsClientsByRoom[roomID] ?? [:]
        roomSet[client.id] = client
        wsClientsByRoom[roomID] = roomSet
        refreshAtomicConnectedPeerDeviceIDs()
        let peers = effectivePeerCount(for: roomID)

        let sinceSeq = Int64(req.query["since"] ?? "0") ?? 0
        let (items, latestSeq) = listEnvelopesSince(roomID: roomID, sinceSeq: sinceSeq, limit: 100)
        let directEndpoints = Self.currentAdvertisedLanEndpoints(port: listeningPortStorage)
        let lanHostName = Self.currentLocalHostName()
        let hello = LANWSOutbound(
            type: "hello",
            seq: latestSeq,
            peers: peers,
            item: nil,
            items: items,
            ts: Self.epochMsNow(),
            directEndpoints: directEndpoints.isEmpty ? nil : directEndpoints,
            lanHostName: lanHostName,
            hostDeviceId: hostDeviceID.isEmpty ? nil : hostDeviceID
        )
        if let data = try? JSONEncoder().encode(hello) {
            client.sendWSText(data)
        }
        broadcastPresence(roomID: roomID, peers: peers)
        notifyLocalHostPeersChangedIfNeeded(roomID: roomID)
    }

    internal func handleWebSocketText(_ data: Data, from client: LANConnection) {
        guard let roomID = client.wsRoomID,
              let inbound = try? JSONDecoder().decode(LANWSInbound.self, from: data)
        else { return }

        let peers = max(1, effectivePeerCount(for: roomID))

        switch inbound.type {
        case "ping":
            let pong = LANWSOutbound(type: "pong", seq: nil, peers: peers, item: nil, items: nil, ts: inbound.ts)
            if let out = try? JSONEncoder().encode(pong) {
                client.sendWSText(out)
            }

        case "sync":
            let (items, curSeq) = listEnvelopesSince(roomID: roomID, sinceSeq: inbound.since ?? 0, limit: 100)
            let snap = LANWSOutbound(type: "snapshot", seq: curSeq, peers: peers, item: nil, items: items, ts: nil)
            if let out = try? JSONEncoder().encode(snap) {
                client.sendWSText(out)
            }

        case "manifest":
            let (toClient, missingIDs, curSeq) = reconcile(
                roomID: roomID,
                clientManifest: inbound.manifest ?? [],
                maxItems: 100
            )
            let resp = LANWSOutbound(
                type: "reconcile",
                seq: curSeq,
                peers: peers,
                item: nil,
                items: toClient,
                ts: Self.epochMsNow(),
                missingIds: missingIDs.isEmpty ? nil : missingIDs
            )
            if let out = try? JSONEncoder().encode(resp) {
                client.sendWSText(out)
            }

        case "push":
            var env: SyncEnvelopeDTO
            if let nested = inbound.item {
                env = nested
            } else {
                env = SyncEnvelopeDTO(
                    seq: nil,
                    id: inbound.id ?? UUID().uuidString,
                    room: roomID,
                    originDeviceId: inbound.originDeviceId ?? client.wsDeviceID,
                    originDeviceName: inbound.originDeviceName ?? client.wsDeviceName,
                    platform: inbound.platform ?? client.wsPlatform,
                    op: inbound.op ?? "upsert",
                    encrypted: inbound.encrypted ?? true,
                    payload: inbound.payload,
                    blobId: inbound.blobId,
                    blobSize: inbound.blobSize,
                    contentType: inbound.contentType,
                    createdAt: Self.epochMsNow()
                )
            }
            if env.id.isEmpty { env.id = UUID().uuidString }
            if (env.originDeviceId ?? "").isEmpty { env.originDeviceId = client.wsDeviceID }
            if (env.originDeviceName ?? "").isEmpty { env.originDeviceName = client.wsDeviceName }
            if (env.platform ?? "").isEmpty { env.platform = client.wsPlatform }

            let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
            let ack = LANWSOutbound(type: "ack", seq: saved.seq, peers: nil, item: saved, items: nil, ts: nil)
            if let ackData = try? JSONEncoder().encode(ack) {
                client.sendWSText(ackData)
            }
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: client.id)
                notifyLocalHostExternalEnvelopeIfNeeded(roomID: roomID, saved: saved)
            }

        default:
            break
        }
    }

    // MARK: REST API（Items / Blobs / Shortcuts）

    internal func handleItemsEndpoint(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        switch req.method {
        case "GET":
            let since = Int64(req.query["since"] ?? "0") ?? 0
            let limit = Int(req.query["limit"] ?? "200") ?? 200
            let (items, seq) = listEnvelopesSince(roomID: roomID, sinceSeq: since, limit: limit)
            let peers = effectivePeerCount(for: roomID)
            let resp = LANItemsResponse(seq: seq, peers: peers, items: items)
            if let body = try? JSONEncoder().encode(resp) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
        case "POST":
            guard var env = try? JSONDecoder().decode(SyncEnvelopeDTO.self, from: req.body) else {
                client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("bad request".utf8))
                return
            }
            if env.id.isEmpty { env.id = UUID().uuidString }
            let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
                notifyLocalHostExternalEnvelopeIfNeeded(roomID: roomID, saved: saved)
            }
            if let body = try? JSONEncoder().encode(saved) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    internal func handleItemDeleteEndpoint(_ req: LANHTTPRequest, itemID: String, on client: LANConnection) {
        guard req.method == "DELETE" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        guard !itemID.isEmpty else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("missing id".utf8))
            return
        }
        let env = SyncEnvelopeDTO(
            seq: nil,
            id: itemID,
            room: roomID,
            originDeviceId: req.header("x-device-id"),
            originDeviceName: req.header("x-device-name"),
            platform: req.header("x-platform") ?? "web",
            op: "delete",
            encrypted: true,
            payload: nil,
            blobId: nil,
            blobSize: nil,
            contentType: nil,
            createdAt: Self.epochMsNow()
        )
        let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
        if changed {
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            notifyLocalHostExternalEnvelopeIfNeeded(roomID: roomID, saved: saved)
        }
        if let body = try? JSONEncoder().encode(saved) {
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
        }
    }

    internal func handleBlobEndpoint(_ req: LANHTTPRequest, blobID: String, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        guard isSafeID(blobID) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("invalid blob id".utf8))
            return
        }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        switch req.method {
        case "PUT", "POST":
            let body = req.body
            transferIOQueue.async { [weak self] in
                do {
                    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try body.write(to: fileURL, options: .atomic)
                    self?.queue.async {
                        guard !client.isClosed else { return }
                        client.sendJSON(status: 200, object: ["blobId": blobID, "size": body.count])
                    }
                } catch {
                    self?.queue.async {
                        guard !client.isClosed else { return }
                        client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data("write failed".utf8))
                    }
                }
            }
        case "GET":
            transferIOQueue.async { [weak self] in
                let loaded = try? Data(contentsOf: fileURL)
                self?.queue.async {
                    guard !client.isClosed else { return }
                    guard let data = loaded else {
                        client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain", body: Data("not found".utf8))
                        return
                    }
                    client.sendHTTP(status: 200, reason: "OK", contentType: "application/octet-stream", body: data)
                }
            }
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    internal func handleShortcutProfile(on client: LANConnection) {
        let obj: [String: Any] = [
            "mode": "lan",
            "dynamicShortcuts": IOSShortcutGenerator.isSystemSignerAvailable,
            "lanFileTransfer": true,
            "chunkSize": Self.recommendedUploadChunkBytes,
            "androidApkUrl": ShelfSyncDistribution.androidAPKDownloadURL,
            "androidReleasesUrl": ShelfSyncDistribution.androidReleasesPageURL,
        ]
        client.sendJSON(status: 200, object: obj)
    }


    // MARK: 智能配对引导页与预签名快捷指令静态服务

    internal func serveStaticPairingPage(_ req: LANHTTPRequest, path: String, on client: LANConnection) {
        var rel = path
        if rel == "/" || rel == "/pair" || rel == "/pair/" {
            rel = "pair.html"
        } else if rel.hasPrefix("/m/") {
            rel = String(rel.dropFirst(3))
        } else if rel.hasPrefix("/") {
            rel = String(rel.dropFirst(1))
        }
        if rel.isEmpty { rel = "pair.html" }
        guard !rel.contains(".."), !rel.hasPrefix("/") else {
            client.sendHTTP(status: 403, reason: "Forbidden", contentType: "text/plain", body: Data())
            return
        }
        guard let webRoot = webRootURL else {
            let fallback = "<html><meta charset='utf-8'><body><h3>anShot 局域网同步已就绪</h3></body></html>"
            client.sendHTTP(status: 200, reason: "OK", contentType: "text/html; charset=utf-8", body: Data(fallback.utf8))
            return
        }
        let target = webRoot.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: target) else {
            client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain", body: Data("not found".utf8))
            return
        }
        let ext = target.pathExtension.lowercased()
        let mime: String
        var extra: [String: String] = [:]
        switch ext {
        case "html":
            mime = "text/html; charset=utf-8"
        case "js":
            mime = "application/javascript; charset=utf-8"
        case "json":
            mime = "application/json; charset=utf-8"
        case "svg":
            mime = "image/svg+xml"
        case "css":
            mime = "text/css; charset=utf-8"
        case "shortcut":
            mime = "application/x-apple-shortcut"
            extra["Content-Disposition"] = "attachment; filename=\"\(target.lastPathComponent)\""
            extra["Cache-Control"] = "no-store"
        default:
            mime = "application/octet-stream"
        }
        if req.method == "HEAD" {
            var headHeaders = extra
            headHeaders["Content-Type"] = mime
            headHeaders["Content-Length"] = "\(data.count)"
            client.sendHTTPHeadOnly(status: 200, reason: "OK", headers: headHeaders)
            return
        }
        client.sendHTTP(status: 200, reason: "OK", contentType: mime, body: data, extraHeaders: extra)
    }

    // MARK: 房间状态与广播辅助

    internal func authorizeOrCreateRoom(roomID: String, authToken: String) -> Bool {
        guard isSafeID(roomID), authToken.count >= 16 else { return false }
        if let paired = pairedRoom {
            guard roomID == paired.roomID, Self.constantTimeEquals(paired.authToken, authToken) else {
                return false
            }
            if rooms[roomID] == nil {
                rooms[roomID] = LANRoomState(roomID: roomID, authToken: paired.authToken)
            }
            return true
        }
        if let existing = rooms[roomID] {
            return Self.constantTimeEquals(existing.authToken, authToken)
        }
        guard rooms.count < Self.maxRooms else { return false }
        rooms[roomID] = LANRoomState(roomID: roomID, authToken: authToken)
        return true
    }

    /// 严格校验已存在或已配对的房间凭证，严禁通过此路径自动创建新房间（专供局域网直传文件 API 使用）。
    internal func authorizeExistingRoom(roomID: String, authToken: String) -> Bool {
        guard isSafeID(roomID), authToken.count >= 16 else { return false }
        if let paired = pairedRoom {
            return roomID == paired.roomID && Self.constantTimeEquals(paired.authToken, authToken)
        }
        guard let existing = rooms[roomID] else { return false }
        return Self.constantTimeEquals(existing.authToken, authToken)
    }

    /// 本地零延迟写入加密 Blob 到本机局域网中继缓存（供同 Wi-Fi 设备直拉，不绕公网）。
    public func saveLocalEncryptedBlob(roomID: String, blobID: String, data: Data) {
        guard Self.isSafeIDStatic(roomID), Self.isSafeIDStatic(blobID), !data.isEmpty else { return }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        queue.async {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 异步落盘加密 Blob 到本机局域网中继缓存（完成后返回 `true`，确保广播信封前对端下载零 404 竞态）。
    public func saveLocalEncryptedBlobAsync(roomID: String, blobID: String, data: Data) async -> Bool {
        guard Self.isSafeIDStatic(roomID), Self.isSafeIDStatic(blobID), !data.isEmpty else { return false }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, !self.isStopped else {
                    continuation.resume(returning: false)
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: fileURL, options: .atomic)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 本地零延迟读取本机局域网中继已收到的加密 Blob（请在后台线程调用，经串行队列与写入/淘汰互斥）。
    public func readLocalEncryptedBlob(roomID: String, blobID: String) -> Data? {
        guard Self.isSafeIDStatic(roomID), Self.isSafeIDStatic(blobID) else { return nil }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        return queue.sync {
            try? Data(contentsOf: fileURL)
        }
    }

    internal func appendEnvelope(roomID: String, envelope: SyncEnvelopeDTO) -> (SyncEnvelopeDTO, Bool) {
        var room = rooms[roomID] ?? LANRoomState(roomID: roomID, authToken: "")
        var env = envelope
        env.room = roomID
        env.id = env.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if (env.createdAt ?? 0) <= 0 { env.createdAt = Self.epochMsNow() }
        if (env.op ?? "").isEmpty { env.op = "upsert" }

        // 粘性删除墓碑 + 抗时钟偏差删除 + 重复内容抑制（ID 大小写无关匹配）：
        // 1. 已删除墓碑不可被任何非 delete 信封复活；
        // 2. 删除操作即使存在设备时钟偏差也强制生效，并将时间戳钳制为 >= 旧记录；
        // 3. 过期或完全重复写入返回 changed=false，防止局域网网格回环广播。
        let canonEnvID = env.id.lowercased()
        if !canonEnvID.isEmpty,
           let existing = room.envelopes.first(where: { $0.id.lowercased() == canonEnvID })
        {
            let oldTs = existing.createdAt ?? 0
            let newTs = env.createdAt ?? 0
            let oldOp = (existing.op ?? "").isEmpty ? "upsert" : (existing.op ?? "upsert")
            let newOp = (env.op ?? "").isEmpty ? "upsert" : (env.op ?? "upsert")
            if oldOp == "delete" {
                return (existing, false)
            }
            if newOp == "delete" {
                if newTs < oldTs {
                    env.createdAt = oldTs
                }
            } else {
                if newTs < oldTs {
                    return (existing, false)
                }
                if newTs == oldTs && existing.payload == env.payload && existing.blobId == env.blobId {
                    return (existing, false)
                }
            }
        }

        room.nextSeq += 1
        env.seq = room.nextSeq

        // 同 ID 去重保留最新一条，避免重复置顶/收藏积压
        if !canonEnvID.isEmpty {
            room.envelopes.removeAll { old in
                if old.id.lowercased() == canonEnvID {
                    if let oldBlob = old.blobId, !oldBlob.isEmpty, oldBlob != env.blobId {
                        try? FileManager.default.removeItem(at: blobFileURL(roomID: roomID, blobID: oldBlob))
                    }
                    return true
                }
                return false
            }
        }
        room.envelopes.append(env)
        while room.envelopes.count > Self.maxItemsPerRoom {
            let dropped = room.envelopes.removeFirst()
            if let oldBlob = dropped.blobId, !oldBlob.isEmpty {
                try? FileManager.default.removeItem(at: blobFileURL(roomID: roomID, blobID: oldBlob))
            }
        }
        rooms[roomID] = room
        return (env, true)
    }

    internal func reconcile(
        roomID: String,
        clientManifest: [LANManifestEntry],
        maxItems: Int
    ) -> ([SyncEnvelopeDTO], [String], Int64) {
        let cappedMax = min(max(maxItems, 1), Self.maxItemsPerRoom)
        let boundedManifest = clientManifest.prefix(512)
        var clientByID: [String: (rawID: String, updatedAt: Int64, op: String)] = [:]
        clientByID.reserveCapacity(boundedManifest.count)
        for entry in boundedManifest {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 128 else { continue }
            let canonID = id.lowercased()
            let op = (entry.op ?? "").isEmpty ? "upsert" : (entry.op ?? "upsert")
            let ts = entry.updatedAt ?? 0
            if let prev = clientByID[canonID] {
                if (op == "delete" && prev.op != "delete") || (prev.op != "delete" && ts > prev.updatedAt) || (op == "delete" && prev.op == "delete" && ts > prev.updatedAt) {
                    clientByID[canonID] = (id, ts, op)
                }
            } else {
                clientByID[canonID] = (id, ts, op)
            }
        }

        guard let room = rooms[roomID] else {
            let missing = clientByID.values
                .filter { $0.op != "delete" }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(min(cappedMax, 64))
                .map(\.rawID)
            return ([], Array(missing), 0)
        }

        var serverByID: [String: SyncEnvelopeDTO] = [:]
        serverByID.reserveCapacity(room.envelopes.count)
        var toClient: [SyncEnvelopeDTO] = []
        for env in room.envelopes {
            let canonID = env.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !canonID.isEmpty else { continue }
            serverByID[canonID] = env
            let sTs = env.createdAt ?? 0
            let sOp = (env.op ?? "").isEmpty ? "upsert" : (env.op ?? "upsert")
            if let cm = clientByID[canonID] {
                if sOp == "delete" {
                    if cm.op != "delete" {
                        toClient.append(env)
                    }
                } else if cm.op != "delete" && sTs > cm.updatedAt {
                    toClient.append(env)
                }
            } else {
                toClient.append(env)
            }
        }
        if toClient.count > cappedMax {
            toClient = Array(toClient.suffix(cappedMax))
        }

        var missingCandidates: [(rawID: String, updatedAt: Int64, isDelete: Bool)] = []
        for (canonID, cm) in clientByID {
            if let sEnv = serverByID[canonID] {
                let sTs = sEnv.createdAt ?? 0
                let sOp = (sEnv.op ?? "").isEmpty ? "upsert" : (sEnv.op ?? "upsert")
                if sOp == "delete" {
                    continue
                }
                if cm.op == "delete" || cm.updatedAt > sTs {
                    missingCandidates.append((cm.rawID, cm.updatedAt, cm.op == "delete"))
                }
            } else if cm.op != "delete" {
                missingCandidates.append((cm.rawID, cm.updatedAt, false))
            }
        }
        // 按更新时间倒序（删除墓碑优先）截断，确保最新离线变更与删除绝不被旧条目挤掉
        missingCandidates.sort { lhs, rhs in
            if lhs.isDelete != rhs.isDelete { return lhs.isDelete }
            return lhs.updatedAt > rhs.updatedAt
        }
        let missingIDs = Array(missingCandidates.prefix(min(cappedMax, 64)).map(\.rawID))
        return (toClient, missingIDs, room.nextSeq)
    }

    internal func listEnvelopesSince(roomID: String, sinceSeq: Int64, limit: Int) -> ([SyncEnvelopeDTO], Int64) {
        guard let room = rooms[roomID] else { return ([], 0) }
        let cappedLimit = min(max(limit, 1), 300)
        let filtered = room.envelopes.filter { ($0.seq ?? 0) > sinceSeq }
        if filtered.count > cappedLimit {
            return (Array(filtered.suffix(cappedLimit)), room.nextSeq)
        }
        return (filtered, room.nextSeq)
    }

    internal func broadcastEvent(roomID: String, saved: SyncEnvelopeDTO, exclude: ObjectIdentifier?) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "event", seq: saved.seq, peers: effectivePeerCount(for: roomID), item: saved, items: nil, ts: nil)
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for (id, client) in roomClients where id != exclude {
            client.sendWSText(payload)
        }
    }

    internal func broadcastPresence(roomID: String, peers: Int) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "presence", seq: nil, peers: peers, item: nil, items: nil, ts: Self.epochMsNow())
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for client in roomClients.values {
            client.sendWSText(payload)
        }
    }

    internal func broadcastTransferChanged() {
        guard !wsClientsByRoom.isEmpty else { return }
        let msg = LANWSOutbound(type: "transfer_changed", seq: nil, peers: nil, item: nil, items: nil, ts: Self.epochMsNow())
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for roomClients in wsClientsByRoom.values {
            for client in roomClients.values {
                client.sendWSText(payload)
            }
        }
    }

    internal func extractRoomAndToken(from req: LANHTTPRequest) -> (String, String) {
        let room = req.header("x-sync-room") ?? req.query["room"] ?? ""
        var token = ""
        if let auth = req.header("authorization"), auth.lowercased().hasPrefix("bearer ") {
            token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if token.isEmpty {
            token = req.query["token"] ?? ""
        }
        return (room.trimmingCharacters(in: .whitespacesAndNewlines), token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    internal func blobFileURL(roomID: String, blobID: String) -> URL {
        blobDirectory
            .appendingPathComponent(roomID, isDirectory: true)
            .appendingPathComponent("\(blobID).bin")
    }

    internal func isSafeID(_ s: String) -> Bool {
        Self.isSafeIDStatic(s)
    }

    internal static func isSafeIDStatic(_ s: String) -> Bool {
        guard s.count >= 8 && s.count <= 128 else { return false }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
        }
    }

    internal static func isValidDiscoveryNonce(_ s: String) -> Bool {
        guard s.count >= 8 && s.count <= 64 else { return false }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
        }
    }

    internal static func isLoopbackIP(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip == "localhost"
    }

    internal static func extractRemoteIP(from endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            let raw = "\(host)"
            var clean = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(raw)
            if clean.lowercased().hasPrefix("::ffff:") {
                clean = String(clean.dropFirst(7))
            }
            return clean.isEmpty ? "unknown" : clean
        default:
            return "unknown"
        }
    }

    internal static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    internal static func epochMsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
