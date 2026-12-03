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

// MARK: - 局域网网卡 IPv4 自动探测

/// 本机可用局域网 IPv4 网卡信息（用于生成手机扫码地址）。
public struct ShelfLANInterface: Equatable, Sendable {
    /// 系统网卡名（如 `en0`、`en5`）。
    public let name: String
    /// 友好显示名（如 `Wi-Fi / 主网卡`）。
    public let displayName: String
    /// IPv4 地址（如 `192.168.1.25`）。
    public let ipAddress: String
    /// 排序优先级（越小越优先）。
    public let priority: Int
}

public enum ShelfLANNetworkInspector {

    /// 枚举当前 Mac 上所有适合手机扫码连接的局域网 IPv4 地址（已过滤回环与 VPN/虚拟隧道）。
    public static func detectLocalIPv4Interfaces() -> [ShelfLANInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var results: [ShelfLANInterface] = []
        var seenIPs = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            // 排除 VPN 隧道、Apple 隔空投送虚拟口、桥接与内部通信口
            let lower = name.lowercased()
            if lower.hasPrefix("utun")
                || lower.hasPrefix("awdl")
                || lower.hasPrefix("llw")
                || lower.hasPrefix("bridge")
                || lower.hasPrefix("anpi")
                || lower.hasPrefix("ap")
                || lower.hasPrefix("gif")
                || lower.hasPrefix("stf")
                || lower.hasPrefix("lo")
            {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let endIdx = hostname.firstIndex(of: 0) ?? hostname.count
            let ip = String(decoding: hostname[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // 排除 APIPA 链路本地自配地址 169.254.x.x
            guard !ip.isEmpty, !ip.hasPrefix("169.254."), seenIPs.insert(ip).inserted else { continue }

            let isPrivate = isPrivateLANIPv4(ip)
            let priority: Int
            let label: String
            if name == "en0" {
                priority = isPrivate ? 0 : 10
                label = "主网络 (en0)"
            } else if name.hasPrefix("en") {
                priority = isPrivate ? 2 : 12
                label = "局域网 (\(name))"
            } else {
                priority = isPrivate ? 5 : 20
                label = "网卡 (\(name))"
            }
            results.append(ShelfLANInterface(name: name, displayName: label, ipAddress: ip, priority: priority))
        }

        return results.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }
    }

    /// 探测本机活跃的 Tailscale 虚拟网卡 IPv4 地址（RFC 6598 CGNAT `100.64.0.0/10`）。
    ///
    /// 严格仅匹配 `100.64.x.x ~ 100.127.x.x`，避免误将代理软件 Fake-IP（如 `198.18.0.0/15`）识别为 Tailscale。
    public static func detectTailscaleInterfaces() -> [ShelfLANInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var results: [ShelfLANInterface] = []
        var seenIPs = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let endIdx = hostname.firstIndex(of: 0) ?? hostname.count
            let ip = String(decoding: hostname[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard isTailscaleIPv4(ip), seenIPs.insert(ip).inserted else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            let priority = name.lowercased().hasPrefix("utun") ? 0 : 5
            results.append(
                ShelfLANInterface(
                    name: name,
                    displayName: "Tailscale (\(name))",
                    ipAddress: ip,
                    priority: priority
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }
    }

    /// 判断 IPv4 地址是否属于 Tailscale 使用的 CGNAT 网段（`100.64.0.0/10`）。
    public static func isTailscaleIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4,
              let first = Int(parts[0]),
              let second = Int(parts[1]),
              let third = Int(parts[2]),
              let fourth = Int(parts[3]),
              (0...255).contains(third),
              (0...255).contains(fourth)
        else { return false }
        return first == 100 && (64...127).contains(second)
    }

    /// 定位配对引导与快捷指令静态资源目录：优先应用包 Resources/web 或 Resources/sync-server/web，其次源码树 sync-server/web。
    public static func locateBundledWebRoot() -> URL? {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL {
            for rel in ["sync-server/web", "web"] {
                let candidate = res.appendingPathComponent(rel, isDirectory: true)
                if fm.fileExists(atPath: candidate.appendingPathComponent("pair.html").path) {
                    return candidate
                }
            }
        }
        if let dir = locateBundledSyncServerDirectory() {
            return dir.appendingPathComponent("web", isDirectory: true)
        }
        return nil
    }

    /// 定位同步服务端与静态引导目录：优先应用包 Resources/sync-server，其次源码树 sync-server。
    public static func locateBundledSyncServerDirectory() -> URL? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("sync-server", isDirectory: true),
           fm.fileExists(atPath: resURL.appendingPathComponent("web/pair.html").path)
        {
            return resURL
        }
        // 开发 / swift test 环境回退到仓库根目录 sync-server/
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let devURL = repoRoot.appendingPathComponent("sync-server", isDirectory: true)
        if fm.fileExists(atPath: devURL.appendingPathComponent("web/pair.html").path) {
            return devURL
        }
        return nil
    }

    private static func isPrivateLANIPv4(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }
}

// MARK: - 内置轻量局域网 HTTP + WebSocket 同步中继服务器

/// 提供给 iOS 快捷指令拉取的本机最新剪贴板快照（支持纯文本或图片二进制）。
public struct LANShortcutClipboardSnapshot: Sendable {
    public let contentType: String
    public let data: Data
    public let createdAtMs: Int64

    public init(contentType: String, data: Data, createdAtMs: Int64) {
        self.contentType = contentType
        self.data = data
        self.createdAtMs = createdAtMs
    }
}

/// 基于 `Network.framework` 的零依赖单队列局域网中继服务端。
///
/// 在用户开启「局域网直连模式」时按需启动，关闭或销毁即释放全部端口与缓存。
public final class ShelfLANRelayServer: @unchecked Sendable {

    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let maxHTTPBodyBytes = 20 * 1024 * 1024
    private static let maxWSFrameBytes = 2 * 1024 * 1024
    private static let maxItemsPerRoom = 150

    private let queue = DispatchQueue(label: "com.anshot.shelf-lan-relay", qos: .utility)
    private let shortcutSignQueue = DispatchQueue(label: "com.anshot.shortcut-signer", qos: .userInitiated)
    private let blobDirectory: URL
    private let webRootURL: URL?
    private let bonjourServiceName: String?

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: LANConnection] = [:]
    private var wsClientsByRoom: [String: [ObjectIdentifier: LANConnection]] = [:]
    private var rooms: [String: LANRoomState] = [:]
    private var preparedShortcutTickets: [String: LANPreparedShortcutTicket] = [:]
    private var startedAt = Date()
    private var listeningPortStorage: UInt16 = 0
    private var isStopped = true
    private var latestClipboardProviderStorage: (@Sendable () -> LANShortcutClipboardSnapshot?)?

    /// 供局域网 `/api/v1/shortcuts/latest` 实时读取 Mac 最新剪贴板（文本或图片），避免受 E2EE 密文隔离影响。
    public var latestClipboardProvider: (@Sendable () -> LANShortcutClipboardSnapshot?)? {
        get { queue.sync { latestClipboardProviderStorage } }
        set { queue.async { self.latestClipboardProviderStorage = newValue } }
    }

    /// 实际监听端口（未运行时为 0）。
    public var actualPort: UInt16 {
        queue.sync { listeningPortStorage }
    }

    public var isRunning: Bool {
        queue.sync { !isStopped && listener != nil }
    }

    /// - Parameters:
    ///   - blobDirectory: 局域网图片 Blob 磁盘缓存目录（不常驻内存）。
    ///   - webRootURL: 移动端 PWA 静态目录（默认自动定位随包或仓库中的 `sync-server/web`）。
    ///   - bonjourServiceName: 可选 Bonjour 广播名（测试传 nil 避免局域网噪声）。
    public init(
        blobDirectory: URL? = nil,
        webRootURL: URL? = nil,
        bonjourServiceName: String? = Host.current().localizedName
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
        self.webRootURL = webRootURL ?? ShelfLANNetworkInspector.locateBundledWebRoot()
        self.bonjourServiceName = bonjourServiceName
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

    /// 精确探测本机 TCP 端口是否已被任何进程（包括仅绑 127.0.0.1 的服务）监听占用。
    public static func isPortInUseLocally(_ port: UInt16) -> Bool {
        // 1) 检查 loopback (127.0.0.1) 与通配地址 (0.0.0.0) 能否无复用独占绑定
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
        return false
    }

    /// 彻底停止监听、关闭全部客户端连接并释放内存与临时缓冲。
    public func stop() {
        queue.sync {
            isStopped = true
            listeningPortStorage = 0
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil

            for conn in connections.values {
                conn.close()
            }
            connections.removeAll(keepingCapacity: false)
            wsClientsByRoom.removeAll(keepingCapacity: false)
            rooms.removeAll(keepingCapacity: false)
            preparedShortcutTickets.removeAll(keepingCapacity: false)
        }
    }

    // MARK: 启动单个端口

    private func startOnPort(_ port: UInt16) async throws -> UInt16 {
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
                        let bound = newListener.port?.rawValue ?? port
                        self.listeningPortStorage = bound
                        self.startedAt = Date()
                        self.isStopped = false
                        resumeBox.resume(.success(bound))
                    case .failed(let error):
                        newListener.cancel()
                        if self.listener === newListener {
                            self.listener = nil
                            self.listeningPortStorage = 0
                        }
                        resumeBox.resume(.failure(error))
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

    private func acceptConnection(_ nwConn: NWConnection) {
        guard !isStopped else {
            nwConn.cancel()
            return
        }
        let client = LANConnection(connection: nwConn, server: self, queue: queue)
        connections[client.id] = client
        client.start()
    }

    fileprivate func connectionDidClose(_ client: LANConnection) {
        connections.removeValue(forKey: client.id)
        if let roomID = client.wsRoomID {
            wsClientsByRoom[roomID]?.removeValue(forKey: client.id)
            let remaining = wsClientsByRoom[roomID]?.count ?? 0
            if remaining == 0 {
                wsClientsByRoom.removeValue(forKey: roomID)
            } else {
                broadcastPresence(roomID: roomID, peers: remaining)
            }
        }
    }

    fileprivate func handleHTTPRequest(_ req: LANHTTPRequest, on client: LANConnection) {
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
                let active = (wsClientsByRoom[queryRoom]?.isEmpty == false) || (rooms[queryRoom] != nil)
                obj["roomActive"] = active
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
            handleShortcutTicketFile(filePart, on: client)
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

        // 智能配对与安装引导页（/pair 与兼容路径 /、/m）
        if path == "/m" || path == "/m/" {
            client.sendRedirect(location: "/pair")
            return
        }
        serveStaticPairingPage(path: path, on: client)
    }

    // MARK: WebSocket 升级与实时消息处理

    private func handleWebSocketUpgrade(_ req: LANHTTPRequest, on client: LANConnection) {
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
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
        let peers = roomSet.count

        let sinceSeq = Int64(req.query["since"] ?? "0") ?? 0
        let (items, latestSeq) = listEnvelopesSince(roomID: roomID, sinceSeq: sinceSeq, limit: 100)
        let hello = LANWSOutbound(
            type: "hello",
            seq: latestSeq,
            peers: peers,
            item: nil,
            items: items,
            ts: Self.epochMsNow()
        )
        if let data = try? JSONEncoder().encode(hello) {
            client.sendWSText(data)
        }
        broadcastPresence(roomID: roomID, peers: peers)
    }

    fileprivate func handleWebSocketText(_ data: Data, from client: LANConnection) {
        guard let roomID = client.wsRoomID,
              let inbound = try? JSONDecoder().decode(LANWSInbound.self, from: data)
        else { return }

        let peers = wsClientsByRoom[roomID]?.count ?? 1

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

            let saved = appendEnvelope(roomID: roomID, envelope: env)
            let ack = LANWSOutbound(type: "ack", seq: saved.seq, peers: nil, item: saved, items: nil, ts: nil)
            if let ackData = try? JSONEncoder().encode(ack) {
                client.sendWSText(ackData)
            }
            broadcastEvent(roomID: roomID, saved: saved, exclude: client.id)

        default:
            break
        }
    }

    // MARK: REST API（Items / Blobs / Shortcuts）

    private func handleItemsEndpoint(_ req: LANHTTPRequest, on client: LANConnection) {
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return
        }
        switch req.method {
        case "GET":
            let since = Int64(req.query["since"] ?? "0") ?? 0
            let limit = Int(req.query["limit"] ?? "200") ?? 200
            let (items, seq) = listEnvelopesSince(roomID: roomID, sinceSeq: since, limit: limit)
            let peers = wsClientsByRoom[roomID]?.count ?? 0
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
            let saved = appendEnvelope(roomID: roomID, envelope: env)
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            if let body = try? JSONEncoder().encode(saved) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    private func handleItemDeleteEndpoint(_ req: LANHTTPRequest, itemID: String, on client: LANConnection) {
        guard req.method == "DELETE" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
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
        let saved = appendEnvelope(roomID: roomID, envelope: env)
        broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
        if let body = try? JSONEncoder().encode(saved) {
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
        }
    }

    private func handleBlobEndpoint(_ req: LANHTTPRequest, blobID: String, on client: LANConnection) {
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return
        }
        guard isSafeID(blobID) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("invalid blob id".utf8))
            return
        }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        switch req.method {
        case "PUT", "POST":
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try req.body.write(to: fileURL, options: .atomic)
                client.sendJSON(status: 200, object: ["blobId": blobID, "size": req.body.count])
            } catch {
                client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data("write failed".utf8))
            }
        case "GET":
            guard let data = try? Data(contentsOf: fileURL) else {
                client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain", body: Data("not found".utf8))
                return
            }
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/octet-stream", body: data)
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    private func handleShortcutProfile(on client: LANConnection) {
        let obj: [String: Any] = [
            "mode": "lan",
            "dynamicShortcuts": IOSShortcutGenerator.isSystemSignerAvailable,
            "androidApkUrl": ShelfSyncDistribution.androidAPKDownloadURL,
            "androidReleasesUrl": ShelfSyncDistribution.androidReleasesPageURL,
        ]
        client.sendJSON(status: 200, object: obj)
    }

    private func parseShortcutRequestConfig(_ req: LANHTTPRequest) -> (kind: IOSShortcutKind, roomID: String, authToken: String, config: IOSShortcutConfig)? {
        var params = req.query
        if req.method == "POST", !req.body.isEmpty {
            let ct = (req.header("content-type") ?? "").lowercased()
            if ct.contains("application/json"),
               let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
            {
                for (k, v) in obj {
                    if let s = v as? String { params[k] = s }
                }
            } else if let bodyText = String(data: req.body, encoding: .utf8) {
                for pair in bodyText.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    guard let rawK = kv.first else { continue }
                    let k = String(rawK).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawK)
                    let rawV = kv.count > 1 ? String(kv[1]) : ""
                    let v = rawV.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawV
                    params[k] = v
                }
            }
        }

        let kind = IOSShortcutKind(rawValue: (params["kind"] ?? "sync").lowercased()) ?? .sync
        let roomID = (params["room"] ?? req.header("x-sync-room") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let authToken = (params["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = (params["key"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var serverURL = (params["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if serverURL.isEmpty, let host = req.header("host"), !host.isEmpty {
            serverURL = "http://\(host)"
        }
        let config = IOSShortcutConfig(
            serverURL: serverURL,
            roomID: roomID,
            authToken: authToken,
            accessKey: accessKey
        )
        guard config.isValid else { return nil }
        return (kind, roomID, authToken, config)
    }

    /// 预热并签发一次性短票据路径，供 iPhone 通过 `shortcuts://import-shortcut?url=...` 0ms 直跳快捷指令 App 导入（不弹 Safari 下载框）。
    private func handleShortcutPrepare(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }

        let fallbackRoot = webRootURL
        let kind = parsed.kind
        let config = parsed.config
        shortcutSignQueue.async { [weak self] in
            let data: Data?
            if let signed = try? IOSShortcutGenerator.generateSignedShortcut(kind: kind, config: config) {
                data = signed
            } else if let fallback = fallbackRoot?
                .appendingPathComponent("shortcuts", isDirectory: true)
                .appendingPathComponent(kind.filename),
                let bundled = try? Data(contentsOf: fallback)
            {
                data = bundled
            } else {
                data = nil
            }

            guard let server = self else { return }
            server.queue.async { [weak server] in
                guard let server, let data, !data.isEmpty else {
                    client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("shortcut preparation failed".utf8))
                    return
                }
                let ticket = server.storePreparedShortcutTicket(data: data, filename: kind.filename)
                client.sendJSON(status: 200, object: [
                    "ready": true,
                    "ticket": ticket,
                    "path": "/api/v1/shortcuts/file/\(ticket).shortcut",
                    "filename": kind.filename,
                ])
            }
        }
    }

    /// 供 iPhone 快捷指令 App 拉取已预热签名的 `.shortcut` 二进制（内存直出，毫秒级响应，不暴露任何房间令牌）。
    private func handleShortcutTicketFile(_ filePart: String, on client: LANConnection) {
        let ticket = filePart.hasSuffix(".shortcut")
            ? String(filePart.dropLast(".shortcut".count))
            : filePart
        pruneExpiredShortcutTickets()
        guard !ticket.isEmpty, let entry = preparedShortcutTickets[ticket] else {
            client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("ticket expired".utf8))
            return
        }
        client.sendHTTP(
            status: 200,
            reason: "OK",
            contentType: "application/x-apple-shortcut",
            body: entry.data,
            extraHeaders: [
                "Content-Disposition": "inline; filename=\"\(entry.filename)\"",
                "Cache-Control": "no-store",
            ]
        )
    }

    private func storePreparedShortcutTicket(data: Data, filename: String) -> String {
        pruneExpiredShortcutTickets()
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let expiresAt = Date().addingTimeInterval(600)
        preparedShortcutTickets[ticket] = LANPreparedShortcutTicket(data: data, filename: filename, expiresAt: expiresAt)
        if preparedShortcutTickets.count > 12 {
            let sorted = preparedShortcutTickets.sorted { $0.value.expiresAt < $1.value.expiresAt }
            for (oldKey, _) in sorted.prefix(preparedShortcutTickets.count - 12) {
                preparedShortcutTickets.removeValue(forKey: oldKey)
            }
        }
        return ticket
    }

    private func pruneExpiredShortcutTickets() {
        let now = Date()
        preparedShortcutTickets = preparedShortcutTickets.filter { $0.value.expiresAt > now }
    }

    private func handleShortcutDownload(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }

        let fallbackRoot = webRootURL
        let kind = parsed.kind
        let config = parsed.config
        shortcutSignQueue.async { [weak self] in
            let data: Data?
            if let signed = try? IOSShortcutGenerator.generateSignedShortcut(kind: kind, config: config) {
                data = signed
            } else if let fallback = fallbackRoot?
                .appendingPathComponent("shortcuts", isDirectory: true)
                .appendingPathComponent(kind.filename),
                let bundled = try? Data(contentsOf: fallback)
            {
                data = bundled
            } else {
                data = nil
            }

            self?.queue.async {
                guard let data, !data.isEmpty else {
                    client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("shortcut generation failed".utf8))
                    return
                }
                client.sendHTTP(
                    status: 200,
                    reason: "OK",
                    contentType: "application/x-apple-shortcut",
                    body: data,
                    extraHeaders: [
                        "Content-Disposition": "inline; filename=\"\(kind.filename)\"",
                        "Cache-Control": "no-store",
                    ]
                )
            }
        }
    }

    private static let shortcutSyncedSentinel = "__ANSHOT_SYNCED__"

    private func handleShortcutSmartSync(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return
        }

        let forcePush = (req.query["force"] ?? "").lowercased() == "push"
        let deviceName = req.header("x-device-name") ?? req.query["device"] ?? "iPhone"
        let platform = req.header("x-platform") ?? req.query["platform"] ?? "ios"
        let clientItem = parseShortcutInboundBody(req: req)
        let serverLatest = resolveLatestShortcutSnapshot(roomID: roomID)
        let lastSynced = rooms[roomID]?.lastSyncedFingerprint

        func sendSyncedSentinel(action: String) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "text/plain; charset=utf-8",
                body: Data(Self.shortcutSyncedSentinel.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": action,
                ]
            )
        }

        func sendPulledSnapshot(_ snap: LANShortcutClipboardSnapshot) {
            let fp = Self.computeShortcutFingerprint(contentType: snap.contentType, data: snap.data)
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: fp)
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: snap.contentType,
                body: snap.data,
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": "pulled",
                ]
            )
        }

        func pushClientItem(_ item: LANShortcutParsedItem) {
            if persistShortcutInboundItem(item, roomID: roomID, deviceName: deviceName, platform: platform) != nil {
                updateLastSyncedFingerprint(roomID: roomID, fingerprint: item.fingerprint)
                sendSyncedSentinel(action: "pushed")
            } else {
                client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data())
            }
        }

        let serverFP: LANShortcutFingerprint? = serverLatest.map {
            Self.computeShortcutFingerprint(contentType: $0.contentType, data: $0.data)
        }

        // 1) 来自系统「共享菜单」强制推送
        if forcePush, let clientItem {
            if let serverFP, clientItem.fingerprint.matches(serverFP) {
                updateLastSyncedFingerprint(roomID: roomID, fingerprint: clientItem.fingerprint)
                sendSyncedSentinel(action: "noop")
            } else {
                pushClientItem(clientItem)
            }
            return
        }

        // 2) 手机剪贴板为空 → 若 Mac 有内容则直接拉取
        guard let clientItem else {
            if let serverLatest {
                sendPulledSnapshot(serverLatest)
            } else {
                sendSyncedSentinel(action: "noop")
            }
            return
        }

        // 3) Mac 暂无内容 → 直接推送手机剪贴板到 Mac
        guard let serverLatest, let serverFP else {
            pushClientItem(clientItem)
            return
        }

        // 4) 两边内容一致 → 无需操作
        if clientItem.fingerprint.matches(serverFP) {
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: serverFP)
            sendSyncedSentinel(action: "noop")
            return
        }

        // 5) 手机剪贴板自上次同步后未变化 → Mac 有新内容，直接拉取到手机
        if let lastSynced, clientItem.fingerprint.matches(lastSynced) {
            sendPulledSnapshot(serverLatest)
            return
        }

        // 6) 首次同步且 Mac 在最近 60 秒内刚产生新截图/复制 → 优先拉取 Mac 最新内容
        let nowMs = Self.epochMsNow()
        if lastSynced == nil, serverLatest.createdAtMs > 0, (nowMs - serverLatest.createdAtMs) <= 60_000 {
            sendPulledSnapshot(serverLatest)
            return
        }

        // 7) 手机复制了新内容 → 自动推送到 Mac
        pushClientItem(clientItem)
    }

    private func handleShortcutPush(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return
        }
        let deviceName = req.header("x-device-name") ?? req.query["device"] ?? "Mobile Shortcut"
        let platform = req.header("x-platform") ?? req.query["platform"] ?? "ios"
        guard let parsed = parseShortcutInboundBody(req: req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("empty text".utf8))
            return
        }
        // 短时重复推送去重：30 秒内连点快捷指令或重试推送相同内容时直接返回上次信封，避免两端出现重复条目。
        let nowMs = Self.epochMsNow()
        if let lastPush = rooms[roomID]?.lastShortcutPush,
           (nowMs - lastPush.updatedAtMs) <= 30_000,
           parsed.fingerprint.matches(lastPush.fingerprint)
        {
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: parsed.fingerprint)
            if let body = try? JSONEncoder().encode(lastPush.envelope) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
            return
        }
        guard let saved = persistShortcutInboundItem(parsed, roomID: roomID, deviceName: deviceName, platform: platform) else {
            client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data())
            return
        }
        updateLastSyncedFingerprint(roomID: roomID, fingerprint: parsed.fingerprint)
        if let body = try? JSONEncoder().encode(saved) {
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
        }
    }

    private func parseShortcutInboundBody(req: LANHTTPRequest) -> LANShortcutParsedItem? {
        guard !req.body.isEmpty else { return nil }
        let rawContentType = (req.header("content-type") ?? "").lowercased()
        // iOS 快捷指令用 File Body 发送截图时经常带上 application/octet-stream，须通过魔数自动识别图片类型
        let sniffedImageMime = Self.sniffImageContentType(req.body)
        let imageMime: String? = rawContentType.hasPrefix("image/")
            ? rawContentType.split(separator: ";").first.map(String.init)
            : sniffedImageMime

        if let imageMime {
            let fp = Self.computeShortcutFingerprint(contentType: imageMime, data: req.body)
            return LANShortcutParsedItem(contentType: imageMime, data: req.body, text: nil, isImage: true, fingerprint: fp)
        }

        var text = String(data: req.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawContentType.contains("application/json"),
           let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
           obj.keys.contains("text")
        {
            // 明确含 text 键时（含 {"text":""} 空剪贴板）必须覆盖原始 JSON，避免把 {"text":""} 误当作正文推送
            text = (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        guard !text.isEmpty else { return nil }
        let textData = Data(text.utf8)
        let fp = Self.computeShortcutFingerprint(contentType: "text/plain; charset=utf-8", data: textData)
        return LANShortcutParsedItem(contentType: "text/plain; charset=utf-8", data: textData, text: text, isImage: false, fingerprint: fp)
    }

    private func persistShortcutInboundItem(
        _ item: LANShortcutParsedItem,
        roomID: String,
        deviceName: String,
        platform: String
    ) -> SyncEnvelopeDTO? {
        let nowMs = Self.epochMsNow()
        if item.isImage {
            let blobID = "sc-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
            let fileURL = blobFileURL(roomID: roomID, blobID: String(blobID))
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try item.data.write(to: fileURL, options: .atomic)
            } catch {
                return nil
            }
            let payloadObj = SyncedItemPayload(
                kind: "image",
                title: "\(deviceName) 图片",
                sourceAppName: deviceName,
                imageMime: item.contentType,
                blobId: String(blobID),
                createdAtMs: nowMs
            )
            let payloadStr = (try? String(data: JSONEncoder().encode(payloadObj), encoding: .utf8)) ?? "{}"
            let saved = appendEnvelope(
                roomID: roomID,
                envelope: SyncEnvelopeDTO(
                    seq: nil,
                    id: UUID().uuidString,
                    room: roomID,
                    originDeviceId: "shortcut-\(platform)",
                    originDeviceName: deviceName,
                    platform: platform,
                    op: "upsert",
                    encrypted: false,
                    payload: payloadStr,
                    blobId: String(blobID),
                    blobSize: Int64(item.data.count),
                    contentType: item.contentType,
                    createdAt: nowMs
                )
            )
            recordLastShortcutPush(roomID: roomID, fingerprint: item.fingerprint, envelope: saved)
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            return saved
        }

        let text = item.text ?? String(data: item.data, encoding: .utf8) ?? ""
        let payloadObj = SyncedItemPayload(
            kind: "text",
            title: String(text.prefix(80)),
            textContent: text,
            sourceAppName: deviceName,
            createdAtMs: nowMs
        )
        let payloadStr = (try? String(data: JSONEncoder().encode(payloadObj), encoding: .utf8)) ?? "{}"
        let saved = appendEnvelope(
            roomID: roomID,
            envelope: SyncEnvelopeDTO(
                seq: nil,
                id: UUID().uuidString,
                room: roomID,
                originDeviceId: "shortcut-\(platform)",
                originDeviceName: deviceName,
                platform: platform,
                op: "upsert",
                encrypted: false,
                payload: payloadStr,
                blobId: nil,
                blobSize: nil,
                contentType: nil,
                createdAt: nowMs
            )
        )
        recordLastShortcutPush(roomID: roomID, fingerprint: item.fingerprint, envelope: saved)
        broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
        return saved
    }

    private func recordLastShortcutPush(roomID: String, fingerprint: LANShortcutFingerprint, envelope: SyncEnvelopeDTO) {
        guard var room = rooms[roomID] else { return }
        room.lastShortcutPush = LANShortcutLastPush(
            fingerprint: fingerprint,
            envelope: envelope,
            updatedAtMs: Self.epochMsNow()
        )
        rooms[roomID] = room
    }

    private func updateLastSyncedFingerprint(roomID: String, fingerprint: LANShortcutFingerprint) {
        guard var room = rooms[roomID] else { return }
        room.lastSyncedFingerprint = fingerprint
        rooms[roomID] = room
    }

    private func resolveLatestShortcutSnapshot(roomID: String) -> LANShortcutClipboardSnapshot? {
        let localSnapshot = latestClipboardProviderStorage?()
        let latestPlainEnv = rooms[roomID]?.envelopes.reversed().first(where: {
            ($0.op ?? "upsert") == "upsert" && !$0.encrypted && !($0.payload ?? "").isEmpty
        })
        let plainTime = latestPlainEnv?.createdAt ?? 0

        if let localSnapshot, !localSnapshot.data.isEmpty, localSnapshot.createdAtMs >= plainTime {
            return localSnapshot
        }

        if let env = latestPlainEnv {
            if let blobID = env.blobId, !blobID.isEmpty,
               let imgData = try? Data(contentsOf: blobFileURL(roomID: roomID, blobID: blobID)),
               !imgData.isEmpty
            {
                return LANShortcutClipboardSnapshot(
                    contentType: env.contentType ?? "image/png",
                    data: imgData,
                    createdAtMs: env.createdAt ?? Self.epochMsNow()
                )
            }
            if let raw = env.payload?.data(using: .utf8),
               let payload = try? JSONDecoder().decode(SyncedItemPayload.self, from: raw),
               let text = payload.textContent,
               !text.isEmpty
            {
                return LANShortcutClipboardSnapshot(
                    contentType: "text/plain; charset=utf-8",
                    data: Data(text.utf8),
                    createdAtMs: env.createdAt ?? Self.epochMsNow()
                )
            }
        }

        if let localSnapshot, !localSnapshot.data.isEmpty {
            return localSnapshot
        }
        return nil
    }

    private func handleShortcutLatest(_ req: LANHTTPRequest, on client: LANConnection) {
        let (roomID, authToken) = extractRoomAndToken(from: req)
        guard authorizeOrCreateRoom(roomID: roomID, authToken: authToken) else {
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return
        }

        if let snap = resolveLatestShortcutSnapshot(roomID: roomID) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: snap.contentType,
                body: snap.data,
                extraHeaders: ["Cache-Control": "no-store"]
            )
            return
        }
        client.sendHTTP(status: 204, reason: "No Content", contentType: "text/plain", body: Data())
    }

    /// 计算剪贴板内容指纹（文本走规范化 SHA-256，图片额外计算 8×8 灰度感知哈希以抵御 iOS 重编码造成的字节差异）。
    static func computeShortcutFingerprint(contentType: String, data: Data) -> LANShortcutFingerprint {
        let lower = contentType.lowercased()
        let isImage = lower.hasPrefix("image/") || sniffImageContentType(data) != nil
        if isImage {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let perceptual = computeImageAverageHash(data)
            return LANShortcutFingerprint(
                isImage: true,
                sha256: digest,
                imageAHash: perceptual?.hash,
                imageWidth: perceptual?.width,
                imageHeight: perceptual?.height
            )
        }
        let normalized = (String(data: data, encoding: .utf8) ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        return LANShortcutFingerprint(isImage: false, sha256: digest, imageAHash: nil, imageWidth: nil, imageHeight: nil)
    }

    private static func computeImageAverageHash(_ data: Data) -> (hash: UInt64, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: 64)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 8, height: 8))

        let sum = pixels.reduce(0) { $0 + Int($1) }
        let mean = sum / 64
        var hash: UInt64 = 0
        for (idx, val) in pixels.enumerated() where Int(val) >= mean {
            hash |= (UInt64(1) << UInt64(idx))
        }
        return (hash, width, height)
    }

    /// 通过文件头魔数识别主流图片格式（PNG / JPEG / GIF / WebP），兼容 iOS 快捷指令二进制上传。
    static func sniffImageContentType(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A
        {
            return "image/png"
        }
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 {
            return "image/gif"
        }
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50
        {
            return "image/webp"
        }
        return nil
    }

    // MARK: 智能配对引导页与预签名快捷指令静态服务

    private func serveStaticPairingPage(path: String, on client: LANConnection) {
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
            extra["Content-Disposition"] = "inline; filename=\"\(target.lastPathComponent)\""
        default:
            mime = "application/octet-stream"
        }
        client.sendHTTP(status: 200, reason: "OK", contentType: mime, body: data, extraHeaders: extra)
    }

    // MARK: 房间状态与广播辅助

    private func authorizeOrCreateRoom(roomID: String, authToken: String) -> Bool {
        guard isSafeID(roomID), authToken.count >= 16 else { return false }
        if let existing = rooms[roomID] {
            return Self.constantTimeEquals(existing.authToken, authToken)
        }
        rooms[roomID] = LANRoomState(roomID: roomID, authToken: authToken)
        return true
    }

    private func appendEnvelope(roomID: String, envelope: SyncEnvelopeDTO) -> SyncEnvelopeDTO {
        var room = rooms[roomID] ?? LANRoomState(roomID: roomID, authToken: "")
        room.nextSeq += 1
        var env = envelope
        env.seq = room.nextSeq
        env.room = roomID
        if (env.createdAt ?? 0) <= 0 { env.createdAt = Self.epochMsNow() }
        if (env.op ?? "").isEmpty { env.op = "upsert" }

        // 同 ID 去重保留最新一条，避免重复置顶/收藏积压
        if !env.id.isEmpty {
            room.envelopes.removeAll { old in
                if old.id == env.id {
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
        return env
    }

    private func listEnvelopesSince(roomID: String, sinceSeq: Int64, limit: Int) -> ([SyncEnvelopeDTO], Int64) {
        guard let room = rooms[roomID] else { return ([], 0) }
        let cappedLimit = min(max(limit, 1), 300)
        let filtered = room.envelopes.filter { ($0.seq ?? 0) > sinceSeq }
        if filtered.count > cappedLimit {
            return (Array(filtered.suffix(cappedLimit)), room.nextSeq)
        }
        return (filtered, room.nextSeq)
    }

    private func broadcastEvent(roomID: String, saved: SyncEnvelopeDTO, exclude: ObjectIdentifier?) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "event", seq: saved.seq, peers: roomClients.count, item: saved, items: nil, ts: nil)
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for (id, client) in roomClients where id != exclude {
            client.sendWSText(payload)
        }
    }

    private func broadcastPresence(roomID: String, peers: Int) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "presence", seq: nil, peers: peers, item: nil, items: nil, ts: Self.epochMsNow())
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for client in roomClients.values {
            client.sendWSText(payload)
        }
    }

    private func extractRoomAndToken(from req: LANHTTPRequest) -> (String, String) {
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

    private func blobFileURL(roomID: String, blobID: String) -> URL {
        blobDirectory
            .appendingPathComponent(roomID, isDirectory: true)
            .appendingPathComponent("\(blobID).bin")
    }

    private func isSafeID(_ s: String) -> Bool {
        guard s.count >= 8 && s.count <= 128 else { return false }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
        }
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private static func epochMsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

// MARK: - 内部连接状态机（HTTP/1.1 解析 + RFC 6455 WebSocket 帧解析）

struct LANShortcutFingerprint: Equatable, Sendable {
    let isImage: Bool
    let sha256: String
    let imageAHash: UInt64?
    let imageWidth: Int?
    let imageHeight: Int?

    func matches(_ other: LANShortcutFingerprint) -> Bool {
        guard isImage == other.isImage else { return false }
        if sha256 == other.sha256 { return true }
        guard isImage,
              let h1 = imageAHash, let h2 = other.imageAHash
        else { return false }
        if let w1 = imageWidth, let ht1 = imageHeight, let w2 = other.imageWidth, let ht2 = other.imageHeight,
           ht1 > 0, ht2 > 0
        {
            let r1 = Double(w1) / Double(ht1)
            let r2 = Double(w2) / Double(ht2)
            let maxR = max(r1, r2)
            if maxR > 0, abs(r1 - r2) / maxR > 0.15 {
                return false
            }
        }
        return (h1 ^ h2).nonzeroBitCount <= 4
    }
}

private struct LANShortcutParsedItem {
    let contentType: String
    let data: Data
    let text: String?
    let isImage: Bool
    let fingerprint: LANShortcutFingerprint
}

private struct LANPreparedShortcutTicket {
    let data: Data
    let filename: String
    let expiresAt: Date
}

private struct LANShortcutLastPush {
    let fingerprint: LANShortcutFingerprint
    let envelope: SyncEnvelopeDTO
    let updatedAtMs: Int64
}

private struct LANRoomState {
    let roomID: String
    let authToken: String
    var nextSeq: Int64 = 0
    var envelopes: [SyncEnvelopeDTO] = []
    var lastSyncedFingerprint: LANShortcutFingerprint?
    var lastShortcutPush: LANShortcutLastPush?
}

private struct LANHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    func header(_ lowerName: String) -> String? {
        headers[lowerName.lowercased()]
    }
}

private struct LANWSOutbound: Encodable {
    let type: String
    let seq: Int64?
    let peers: Int?
    let item: SyncEnvelopeDTO?
    let items: [SyncEnvelopeDTO]?
    let ts: Int64?
}

private struct LANItemsResponse: Encodable {
    let seq: Int64
    let peers: Int
    let items: [SyncEnvelopeDTO]
}

private struct LANWSInbound: Decodable {
    let type: String
    let id: String?
    let op: String?
    let encrypted: Bool?
    let payload: String?
    let blobId: String?
    let blobSize: Int64?
    let contentType: String?
    let originDeviceId: String?
    let originDeviceName: String?
    let platform: String?
    let since: Int64?
    let ts: Int64?
    let item: SyncEnvelopeDTO?
}

private final class LANConnection: @unchecked Sendable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    private let connection: NWConnection
    private weak var server: ShelfLANRelayServer?
    private let queue: DispatchQueue

    private var buffer = Data()
    private var isWebSocket = false
    private var isClosed = false
    private var fragmentedOpcode: UInt8 = 0
    private var fragmentedPayload = Data()

    var wsRoomID: String?
    var wsAuthToken: String?
    var wsDeviceID: String = ""
    var wsDeviceName: String = ""
    var wsPlatform: String = "web"

    init(connection: NWConnection, server: ShelfLANRelayServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNextChunk()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        buffer.removeAll(keepingCapacity: false)
        fragmentedPayload.removeAll(keepingCapacity: false)
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.connectionDidClose(self)
    }

    func upgradeToWebSocket(handshakeResponse: Data) {
        isWebSocket = true
        connection.send(content: handshakeResponse, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
    }

    func sendRedirect(location: String) {
        let raw =
            "HTTP/1.1 302 Found\r\n" +
            "Location: \(location)\r\n" +
            "Content-Length: 0\r\n" +
            "Connection: close\r\n\r\n"
        sendAndClose(Data(raw.utf8))
    }

    func sendJSON(status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        sendHTTP(status: status, reason: status == 200 ? "OK" : "Error", contentType: "application/json; charset=utf-8", body: data)
    }

    func sendHTTP(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        var extraLines = ""
        for (k, v) in extraHeaders {
            extraLines += "\(k): \(v)\r\n"
        }
        let head =
            "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            extraLines +
            "Access-Control-Allow-Origin: *\r\n" +
            "Access-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: Authorization, Content-Type, X-Sync-Room, X-Device-Id, X-Device-Name, X-Platform, X-Access-Key\r\n" +
            "Connection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        sendAndClose(packet)
    }

    private func sendAndClose(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    func sendWSText(_ payload: Data) {
        sendWSFrame(opcode: 0x1, payload: payload)
    }

    private func sendWSFrame(opcode: UInt8, payload: Data) {
        guard !isClosed, isWebSocket else { return }
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
    }

    private func receiveNextChunk() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if self.isWebSocket {
                    self.drainWebSocketFrames()
                } else {
                    self.tryParseHTTPRequest()
                }
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.receiveNextChunk()
        }
    }

    private func tryParseHTTPRequest() {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerEndRange = buffer.range(of: delimiter) else {
            if buffer.count > 64 * 1024 { close() }
            return
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            close()
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { close(); return }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { close(); return }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[k] {
                headers[k] = existing + ", " + v
            } else {
                headers[k] = v
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength < 0 || contentLength > 20 * 1024 * 1024 {
            sendHTTP(status: 413, reason: "Payload Too Large", contentType: "text/plain", body: Data("too large".utf8))
            return
        }

        let bodyStart = headerEndRange.upperBound
        guard buffer.count - bodyStart >= contentLength else {
            return // 等待剩余 HTTP Body
        }

        let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
        buffer.removeSubrange(buffer.startIndex..<(bodyStart + contentLength))

        let (path, query) = parseTarget(rawTarget)
        let req = LANHTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
        server?.handleHTTPRequest(req, on: self)

        // 若刚刚升级成了 WebSocket 且同包紧跟着客户端 WS 帧，立刻处理
        if isWebSocket, !buffer.isEmpty {
            drainWebSocketFrames()
        }
    }

    private func drainWebSocketFrames() {
        while !isClosed {
            guard buffer.count >= 2 else { return }
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var length = UInt64(b1 & 0x7F)
            var offset = 2

            if length == 126 {
                guard buffer.count >= offset + 2 else { return }
                let hi = UInt64(buffer[buffer.startIndex + offset])
                let lo = UInt64(buffer[buffer.startIndex + offset + 1])
                length = (hi << 8) | lo
                offset += 2
            } else if length == 127 {
                guard buffer.count >= offset + 8 else { return }
                length = 0
                for i in 0..<8 {
                    length = (length << 8) | UInt64(buffer[buffer.startIndex + offset + i])
                }
                offset += 8
            }

            if length > 2 * 1024 * 1024 {
                close()
                return
            }

            let maskLen = masked ? 4 : 0
            let totalLen = offset + maskLen + Int(length)
            guard buffer.count >= totalLen else { return }

            var maskKey: [UInt8] = [0, 0, 0, 0]
            if masked {
                for i in 0..<4 {
                    maskKey[i] = buffer[buffer.startIndex + offset + i]
                }
                offset += 4
            }

            var payload = buffer.subdata(in: (buffer.startIndex + offset)..<(buffer.startIndex + totalLen))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + totalLen))

            if masked, !payload.isEmpty {
                payload.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<raw.count {
                        ptr[i] ^= maskKey[i & 3]
                    }
                }
            }

            switch opcode {
            case 0x8: // Close
                sendWSFrame(opcode: 0x8, payload: Data())
                close()
                return
            case 0x9: // Ping
                sendWSFrame(opcode: 0xA, payload: payload.prefix(125))
            case 0xA: // Pong
                break
            case 0x1, 0x2:
                if fin {
                    if opcode == 0x1 {
                        server?.handleWebSocketText(payload, from: self)
                    }
                } else {
                    fragmentedOpcode = opcode
                    fragmentedPayload = payload
                }
            case 0x0:
                guard fragmentedOpcode != 0 else { close(); return }
                fragmentedPayload.append(payload)
                if fragmentedPayload.count > 2 * 1024 * 1024 {
                    close()
                    return
                }
                if fin {
                    let assembled = fragmentedPayload
                    let op = fragmentedOpcode
                    fragmentedOpcode = 0
                    fragmentedPayload.removeAll(keepingCapacity: false)
                    if op == 0x1 {
                        server?.handleWebSocketText(assembled, from: self)
                    }
                }
            default:
                close()
                return
            }
        }
    }

    private func parseTarget(_ rawTarget: String) -> (String, [String: String]) {
        guard let comps = URLComponents(string: "http://local" + rawTarget) else {
            return (rawTarget, [:])
        }
        var query: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        return (comps.path.isEmpty ? "/" : comps.path, query)
    }
}
