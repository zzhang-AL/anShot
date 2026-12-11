//
//  ShelfLANPeerMesh.swift
//  AnShotUI
//
//  去中心化局域网对等互联协调器（基于 Apple 原生 Network.framework，零第三方依赖）。
//
//  在无服务器的纯局域网模式（`.lan` / `.lanWithTailscale`）下：
//  1. 自动通过 Bonjour (`_anshot-sync._tcp`) 发现同局域网内的其他 anShot 节点（Mac / Android）；
//  2. 使用 `/healthz?room=...&nonce=...` 的 HMAC-SHA256 挑战证明零泄露校验同房间身份，严格过滤本机回环；
//  3. 基于 `deviceId` 做确定性去重连接，维持无中心对等互联；任意节点休眠/离网其余节点仍可无缝互通。
//

import CryptoKit
import Foundation
import Network

@MainActor
internal final class ShelfLANPeerMesh {

    struct PeerLinkSummary: Equatable, Sendable {
        let peerKey: String
        let peerDeviceID: String
        let baseURL: URL
        let connected: Bool
    }

    private final class PeerLink {
        let peerKey: String
        var peerDeviceID: String
        let baseURL: URL
        var session: URLSession?
        var wsTask: URLSessionWebSocketTask?
        var receiveTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        var reconnectTask: Task<Void, Never>?
        var connected: Bool = false
        var lastSeq: Int64 = 0
        var reconnectAttempt: Int = 0
        var lastRTTMs: Int?

        init(peerKey: String, peerDeviceID: String, baseURL: URL) {
            self.peerKey = peerKey
            self.peerDeviceID = peerDeviceID
            self.baseURL = baseURL
        }

        func teardown() {
            heartbeatTask?.cancel()
            heartbeatTask = nil
            receiveTask?.cancel()
            receiveTask = nil
            reconnectTask?.cancel()
            reconnectTask = nil
            if let ws = wsTask {
                wsTask = nil
                ws.cancel(with: .goingAway, reason: nil)
                ws.cancel()
            }
            if let s = session {
                session = nil
                s.invalidateAndCancel()
            }
            connected = false
        }
    }

    private static let maxOutboundPeers = 6

    private let browserQueue = DispatchQueue(label: "com.anshot.lan-peer-mesh-browser", qos: .utility)
    private var browser: NWBrowser?
    private var probeSession: URLSession?
    private var links: [String: PeerLink] = [:]
    private var pendingResolveTasks: [String: Task<Void, Never>] = [:]
    private var delayedDialTasks: [String: Task<Void, Never>] = [:]
    private var isRunning = false

    private var selfDeviceID: String = ""
    private var selfDeviceName: String = "Mac"
    private var activeKeys: ShelfSyncCrypto.DerivedKeys?
    private var localListeningPort: UInt16 = 0
    private var localHostIPs: Set<String> = []
    private var bonjourEnabled: Bool = false
    private var rememberedSeedURLs: [String] = []

    /// 供去重：返回当前已入站连接到本机 `ShelfLANRelayServer` 的远端设备 ID 集合。
    var inboundPeerDeviceIDsProvider: (@MainActor () -> Set<String>)?
    /// 返回本机最近条目与删除墓碑的 Manifest 摘要，用于在每次对等握手后执行无游标差集对账。
    var manifestProvider: (@MainActor () -> [WSManifestEntryDTO])?
    /// 对等节点在 `reconcile` 响应中声明其缺失条目 ID 列表时回调（由主服务精准定向补推给该节点）。
    var onMissingIDsRequested: (@MainActor (_ ids: [String], _ peerBaseURL: URL) -> Void)?
    /// 收到对等节点推送/同步的信封时回调（由 `ShelfSyncService` 统一去重、落库、写剪贴板并镜像给本机中继）。
    var onEnvelopeReceived: (@MainActor (_ env: SyncEnvelopeDTO, _ peerBaseURL: URL, _ allowAutoCopy: Bool) -> Void)?
    /// 对等节点连接数或状态变化时回调。
    var onPeersChanged: (@MainActor () -> Void)?

    /// 当前已建立的去重出站对等节点设备 ID 集合。
    var connectedOutboundDeviceIDs: Set<String> {
        var ids = Set<String>()
        for link in links.values where link.connected {
            ids.insert(link.peerDeviceID.isEmpty ? link.peerKey : link.peerDeviceID)
        }
        return ids
    }

    var connectedOutboundRTTMs: Int? {
        links.values.compactMap { $0.connected ? $0.lastRTTMs : nil }.min()
    }

    #if DEBUG
    var activeLinkSummariesForTesting: [PeerLinkSummary] {
        links.values.map {
            PeerLinkSummary(
                peerKey: $0.peerKey,
                peerDeviceID: $0.peerDeviceID,
                baseURL: $0.baseURL,
                connected: $0.connected
            )
        }
    }
    #endif

    func start(
        selfDeviceID: String,
        selfDeviceName: String,
        keys: ShelfSyncCrypto.DerivedKeys,
        localPort: UInt16,
        bonjourEnabled: Bool,
        seedPeerURLs: [String] = []
    ) {
        stop()
        isRunning = true
        self.selfDeviceID = selfDeviceID
        self.selfDeviceName = selfDeviceName
        self.activeKeys = keys
        self.localListeningPort = localPort
        self.localHostIPs = Self.collectLocalIPs()
        self.bonjourEnabled = bonjourEnabled
        self.rememberedSeedURLs = []
        self.probeSession = URLSession(configuration: ShelfSyncService.makeShortRequestSessionConfiguration(timeout: 3))

        if bonjourEnabled {
            startBonjourBrowser()
        }
        for raw in seedPeerURLs {
            addSeedPeerURL(raw, forceDial: true)
        }
    }

    func updateLocalPort(_ port: UInt16) {
        localListeningPort = port
        localHostIPs = Self.collectLocalIPs()
    }

    func stop() {
        isRunning = false
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil

        for task in pendingResolveTasks.values { task.cancel() }
        pendingResolveTasks.removeAll(keepingCapacity: false)

        for task in delayedDialTasks.values { task.cancel() }
        delayedDialTasks.removeAll(keepingCapacity: false)

        for link in links.values { link.teardown() }
        links.removeAll(keepingCapacity: false)

        probeSession?.invalidateAndCancel()
        probeSession = nil
        activeKeys = nil
        rememberedSeedURLs.removeAll(keepingCapacity: false)
    }

    /// 显式接入已知局域网对等节点（如导入 Android 局域网配对码或单测注入），立即验签并加入去中心化网络。
    func addSeedPeerURL(_ rawURL: String, forceDial: Bool = true) {
        guard isRunning else { return }
        let normalized = ShelfSyncCrypto.normalizeServerURLString(rawURL)
        guard let url = URL(string: normalized), !isOwnEndpoint(url) else { return }
        if !rememberedSeedURLs.contains(normalized) {
            rememberedSeedURLs.append(normalized)
            if rememberedSeedURLs.count > 6 {
                rememberedSeedURLs.removeFirst()
            }
        }
        probeAndMaybeConnect(baseURL: url, forceDial: forceDial)
    }

    /// 当有新入站节点连到本机时，可刷新去重状态；网络切换时主动重刷本机 IP 集合并重探已失联节点与 Seed 节点。
    func refreshAfterNetworkChange() {
        guard isRunning else { return }
        localHostIPs = Self.collectLocalIPs()
        if bonjourEnabled && browser == nil {
            startBonjourBrowser()
        }
        for link in links.values where !link.connected {
            link.reconnectAttempt = 0
            openPeerWebSocket(for: link)
        }
        for raw in rememberedSeedURLs {
            if let url = URL(string: raw), !isOwnEndpoint(url) {
                probeAndMaybeConnect(baseURL: url, forceDial: true)
            }
        }
    }

    /// 向所有已连通的出站对等节点广播文本/删除信封（自动跳过原始发送方与直接来源节点防回环）。
    func broadcastEnvelope(_ env: SyncEnvelopeDTO, excludePeerBaseURL: URL? = nil) {
        guard isRunning, !links.isEmpty else { return }
        var clean = env
        clean.seq = nil
        guard let data = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: clean)),
              let text = String(data: data, encoding: .utf8)
        else { return }

        for link in links.values where link.connected {
            if let excludePeerBaseURL, link.baseURL == excludePeerBaseURL {
                continue
            }
            if let origin = clean.originDeviceId, !origin.isEmpty, origin == link.peerDeviceID {
                continue
            }
            link.wsTask?.send(.string(text)) { _ in }
        }
    }

    /// 向所有已连通的出站对等节点上传加密图片 Blob 并推送元信息信封。
    func broadcastImageEnvelope(_ env: SyncEnvelopeDTO, encryptedBlobData: Data, blobID: String, excludePeerBaseURL: URL? = nil) {
        guard isRunning, let keys = activeKeys, !links.isEmpty else { return }
        var clean = env
        clean.seq = nil
        let immutableEnv = clean
        let targetLinks = links.values.filter { link in
            guard link.connected else { return false }
            if let excludePeerBaseURL, link.baseURL == excludePeerBaseURL {
                return false
            }
            if let origin = immutableEnv.originDeviceId, !origin.isEmpty, origin == link.peerDeviceID {
                return false
            }
            return true
        }
        guard !targetLinks.isEmpty else { return }
        let sharedSession = probeSession
        let roomID = keys.roomID
        let authToken = keys.authToken
        for link in targetLinks {
            let dstURL = link.baseURL
            let peerKey = link.peerKey
            Task.detached(priority: .utility) { [weak self] in
                let ok = await Self.uploadBlob(
                    encryptedBlobData,
                    blobID: blobID,
                    baseURL: dstURL,
                    roomID: roomID,
                    authToken: authToken,
                    session: sharedSession
                )
                guard ok else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.isRunning, let activeLink = self.links[peerKey], activeLink.connected else { return }
                    guard let data = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: immutableEnv)),
                          let text = String(data: data, encoding: .utf8)
                    else { return }
                    activeLink.wsTask?.send(.string(text)) { _ in }
                }
            }
        }
    }

    /// 仅向指定对等节点精准补推单条文本/删除信封（用于 Manifest 差集对账回补）。
    func sendEnvelope(_ env: SyncEnvelopeDTO, toPeerBaseURL targetURL: URL) {
        guard isRunning,
              let link = links.values.first(where: { $0.connected && $0.baseURL == targetURL })
        else { return }
        var clean = env
        clean.seq = nil
        guard let data = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: clean)),
              let text = String(data: data, encoding: .utf8)
        else { return }
        link.wsTask?.send(.string(text)) { _ in }
    }

    /// 仅向指定对等节点上传图片 Blob 并精准补推信封（用于 Manifest 差集对账回补）。
    func sendImageEnvelope(_ env: SyncEnvelopeDTO, encryptedBlobData: Data, blobID: String, toPeerBaseURL targetURL: URL) {
        guard isRunning,
              let keys = activeKeys,
              let link = links.values.first(where: { $0.connected && $0.baseURL == targetURL })
        else { return }
        var clean = env
        clean.seq = nil
        let immutableEnv = clean
        let dstURL = link.baseURL
        let peerKey = link.peerKey
        let sharedSession = probeSession
        let roomID = keys.roomID
        let authToken = keys.authToken
        Task.detached(priority: .utility) { [weak self] in
            let ok = await Self.uploadBlob(
                encryptedBlobData,
                blobID: blobID,
                baseURL: dstURL,
                roomID: roomID,
                authToken: authToken,
                session: sharedSession
            )
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning, let activeLink = self.links[peerKey], activeLink.connected else { return }
                guard let data = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: immutableEnv)),
                      let text = String(data: data, encoding: .utf8)
                else { return }
                activeLink.wsTask?.send(.string(text)) { _ in }
            }
        }
    }

    // MARK: - Bonjour 服务发现

    private func startBonjourBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_anshot-sync._tcp", domain: nil)
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.stateUpdateHandler = { [weak self, weak nwBrowser] state in
            guard case .failed = state else { return }
            Task { @MainActor [weak self, weak nwBrowser] in
                guard let self, self.isRunning, self.bonjourEnabled, self.browser === nwBrowser else { return }
                self.browser?.stateUpdateHandler = nil
                self.browser?.browseResultsChangedHandler = nil
                self.browser?.cancel()
                self.browser = nil
                try? await Task.sleep(for: .seconds(2))
                guard self.isRunning, self.bonjourEnabled, self.browser == nil else { return }
                self.startBonjourBrowser()
            }
        }
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let endpoints = results.map(\.endpoint)
            Task { @MainActor [weak self] in
                self?.handleDiscoveredEndpoints(endpoints)
            }
        }
        browser = nwBrowser
        nwBrowser.start(queue: browserQueue)
    }

    private func handleDiscoveredEndpoints(_ endpoints: [NWEndpoint]) {
        guard isRunning else { return }
        for endpoint in endpoints {
            let descKey = endpoint.debugDescription
            guard pendingResolveTasks[descKey] == nil else { continue }
            let task = Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.pendingResolveTasks.removeValue(forKey: descKey)
                    }
                }
                guard let resolvedURL = await Self.resolveServiceEndpoint(endpoint, queue: self?.browserQueue ?? .global(qos: .utility)) else {
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self, self.isRunning, !self.isOwnEndpoint(resolvedURL) else { return }
                    self.probeAndMaybeConnect(baseURL: resolvedURL, forceDial: false)
                }
            }
            pendingResolveTasks[descKey] = task
        }
    }

    private nonisolated static func resolveServiceEndpoint(_ endpoint: NWEndpoint, queue: DispatchQueue) async -> URL? {
        await withCheckedContinuation { cont in
            final class OnceBox: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func finish(_ cont: CheckedContinuation<URL?, Never>, value: URL?) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !done else { return }
                    done = true
                    cont.resume(returning: value)
                }
            }
            let once = OnceBox()
            let params = NWParameters.tcp
            if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ipOpts.version = .v4
            }
            let conn = NWConnection(to: endpoint, using: params)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    var resolved: URL?
                    if let remote = conn.currentPath?.remoteEndpoint,
                       case .hostPort(let host, let port) = remote
                    {
                        let rawHost: String
                        switch host {
                        case .ipv4(let v4):
                            rawHost = v4.debugDescription
                        case .ipv6(let v6):
                            let stripped = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(v6.debugDescription)
                            // 跳过无 scope ID 时 URLSession 不可达的 fe80:: 链路本地地址
                            rawHost = stripped.lowercased().hasPrefix("fe80:") ? "" : stripped
                        case .name(let name, _):
                            rawHost = name
                        @unknown default:
                            rawHost = ""
                        }
                        if !rawHost.isEmpty, port.rawValue > 0 {
                            let formatted = ShelfLANNetworkInspector.formatHostForURL(rawHost)
                            resolved = URL(string: "http://\(formatted):\(port.rawValue)")
                        }
                    }
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    once.finish(cont, value: resolved)
                case .failed, .cancelled:
                    conn.stateUpdateHandler = nil
                    once.finish(cont, value: nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.5) {
                conn.stateUpdateHandler = nil
                conn.cancel()
                once.finish(cont, value: nil)
            }
        }
    }

    // MARK: - 零泄露挑战验签与去重连接

    private func probeAndMaybeConnect(baseURL: URL, forceDial: Bool) {
        guard isRunning, let keys = activeKeys else { return }
        let normalizedStr = ShelfSyncCrypto.normalizeServerURLString(baseURL.absoluteString)
        guard !normalizedStr.isEmpty, let normURL = URL(string: normalizedStr), !isOwnEndpoint(normURL) else { return }
        if links.values.contains(where: { $0.baseURL.absoluteString == normURL.absoluteString && $0.connected }) {
            return
        }
        let session = probeSession
        Task.detached(priority: .utility) { [weak self] in
            guard let peerInfo = await Self.probePeerHealth(baseURL: normURL, keys: keys, session: session) else {
                return
            }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                let peerID = peerInfo.deviceID
                if !peerID.isEmpty, peerID == self.selfDeviceID {
                    return
                }
                let peerKey = peerID.isEmpty ? normURL.absoluteString : peerID
                if let existing = self.links[peerKey] {
                    if existing.connected { return }
                    if existing.baseURL == normURL {
                        // 若已在握手或退避重连中且非强制拨号，不打断现有连接/退避节奏
                        if !forceDial && (existing.wsTask != nil || existing.reconnectTask != nil) {
                            return
                        }
                        self.openPeerWebSocket(for: existing)
                        return
                    }
                    existing.teardown()
                    self.links.removeValue(forKey: peerKey)
                }

                // 若该节点已作为入站客户端连到本机中继，则无需重复建立双向反向连接
                if !peerID.isEmpty, self.inboundPeerDeviceIDsProvider?().contains(peerID) == true {
                    return
                }

                if forceDial {
                    self.delayedDialTasks.removeValue(forKey: peerKey)?.cancel()
                } else if !peerID.isEmpty, self.selfDeviceID < peerID {
                    // 确定性发起方去重：deviceId 较大一方立即主动拨号，较小一方短暂退让 1.5s，若对端未拨入再兜底直连
                    self.delayedDialTasks[peerKey]?.cancel()
                    self.delayedDialTasks[peerKey] = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(1500))
                        guard let self, !Task.isCancelled, self.isRunning else { return }
                        self.delayedDialTasks.removeValue(forKey: peerKey)
                        if self.inboundPeerDeviceIDsProvider?().contains(peerID) == true { return }
                        if let current = self.links[peerKey], (current.connected || current.wsTask != nil) { return }
                        self.attachAndConnectPeer(peerKey: peerKey, peerDeviceID: peerID, baseURL: normURL)
                    }
                    return
                }

                self.attachAndConnectPeer(peerKey: peerKey, peerDeviceID: peerID, baseURL: normURL)
            }
        }
    }

    private func attachAndConnectPeer(peerKey: String, peerDeviceID: String, baseURL: URL) {
        guard isRunning else { return }
        if links.count >= Self.maxOutboundPeers, links[peerKey] == nil {
            return
        }
        delayedDialTasks.removeValue(forKey: peerKey)?.cancel()
        links[peerKey]?.teardown()
        let link = PeerLink(peerKey: peerKey, peerDeviceID: peerDeviceID, baseURL: baseURL)
        links[peerKey] = link
        openPeerWebSocket(for: link)
    }

    private func openPeerWebSocket(for link: PeerLink) {
        guard isRunning, let keys = activeKeys else { return }
        guard var comps = URLComponents(url: link.baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (comps.scheme?.lowercased() == "https") ? "wss" : "ws"
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/ws"
        comps.queryItems = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "token", value: keys.authToken),
            URLQueryItem(name: "since", value: String(link.lastSeq)),
            URLQueryItem(name: "deviceId", value: selfDeviceID),
            URLQueryItem(name: "deviceName", value: selfDeviceName),
            URLQueryItem(name: "platform", value: "macos"),
        ]
        guard let wsURL = comps.url else { return }

        link.teardown()
        var req = URLRequest(url: wsURL)
        req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")

        let session = URLSession(configuration: ShelfSyncService.makeWebSocketSessionConfiguration())
        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = 2 * 1024 * 1024
        link.session = session
        link.wsTask = wsTask
        wsTask.resume()

        link.heartbeatTask = Task { [weak self, weak link] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.isRunning, let link, link.wsTask === wsTask else { return }
                let ping = WSControlMessageDTO(type: "ping", ts: Int64(Date().timeIntervalSince1970 * 1000), since: nil)
                if let data = try? JSONEncoder().encode(ping), let text = String(data: data, encoding: .utf8) {
                    wsTask.send(.string(text)) { _ in }
                }
            }
        }

        link.receiveTask = Task { [weak self, weak link] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    guard let self, self.isRunning, let link, link.wsTask === wsTask else { return }
                    let rawData: Data?
                    switch message {
                    case .string(let s): rawData = s.data(using: .utf8)
                    case .data(let d): rawData = d
                    @unknown default: rawData = nil
                    }
                    if let rawData {
                        self.handlePeerMessage(rawData, from: link)
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.isRunning, let link, link.wsTask === wsTask else { return }
                    self.handlePeerDisconnected(link)
                    return
                }
            }
        }
    }

    private func handlePeerMessage(_ data: Data, from link: PeerLink) {
        guard let msg = try? JSONDecoder().decode(WSServerMessageDTO.self, from: data) else { return }
        if let hostID = msg.hostDeviceId, !hostID.isEmpty {
            if hostID == selfDeviceID {
                // 误连到本机自身：立即销毁
                link.teardown()
                links.removeValue(forKey: link.peerKey)
                onPeersChanged?()
                return
            }
            if link.peerDeviceID.isEmpty {
                link.peerDeviceID = hostID
            }
        }
        switch msg.type {
        case "hello", "snapshot":
            let wasConnected = link.connected
            link.connected = true
            link.reconnectAttempt = 0
            if let seq = msg.seq, seq > link.lastSeq {
                link.lastSeq = seq
            }
            if msg.type == "hello" {
                let ping = WSControlMessageDTO(type: "ping", ts: Int64(Date().timeIntervalSince1970 * 1000), since: nil)
                if let payload = try? JSONEncoder().encode(ping), let text = String(data: payload, encoding: .utf8) {
                    link.wsTask?.send(.string(text)) { _ in }
                }
                let entries = manifestProvider?() ?? []
                let manifestMsg = WSManifestMessageDTO(type: "manifest", manifest: entries)
                if let payload = try? JSONEncoder().encode(manifestMsg), let text = String(data: payload, encoding: .utf8) {
                    link.wsTask?.send(.string(text)) { _ in }
                }
            }
            if let items = msg.items {
                for env in items {
                    onEnvelopeReceived?(env, link.baseURL, false)
                }
            }
            if !wasConnected {
                onPeersChanged?()
            }

        case "reconcile":
            let wasConnected = link.connected
            link.connected = true
            link.reconnectAttempt = 0
            if let seq = msg.seq, seq > link.lastSeq {
                link.lastSeq = seq
            }
            if let items = msg.items {
                for env in items {
                    onEnvelopeReceived?(env, link.baseURL, false)
                }
            }
            if let missing = msg.missingIds, !missing.isEmpty {
                onMissingIDsRequested?(missing, link.baseURL)
            }
            if !wasConnected {
                onPeersChanged?()
            }

        case "event":
            link.connected = true
            link.reconnectAttempt = 0
            if let seq = msg.seq, seq > link.lastSeq {
                link.lastSeq = seq
            }
            if let env = msg.item {
                onEnvelopeReceived?(env, link.baseURL, true)
            }

        case "ack":
            if let seq = msg.seq, seq > link.lastSeq {
                link.lastSeq = seq
            }

        case "pong":
            if let ts = msg.ts {
                link.lastRTTMs = max(1, Int(Int64(Date().timeIntervalSince1970 * 1000) - ts))
            }
            if !link.connected {
                link.connected = true
                onPeersChanged?()
            }

        default:
            break
        }
    }

    private func handlePeerDisconnected(_ link: PeerLink) {
        let wasConnected = link.connected
        link.teardown()
        if wasConnected {
            onPeersChanged?()
        }
        guard isRunning, links[link.peerKey] === link else { return }

        // 若该对等节点此时已反向连入本机，或已重试多次离线，则清理释放资源（待 Bonjour 下次重现再接入）
        if !link.peerDeviceID.isEmpty, inboundPeerDeviceIDsProvider?().contains(link.peerDeviceID) == true {
            links.removeValue(forKey: link.peerKey)
            return
        }
        link.reconnectAttempt += 1
        if link.reconnectAttempt > 4 {
            links.removeValue(forKey: link.peerKey)
            return
        }
        let delaySec = min(15, 1 << min(link.reconnectAttempt - 1, 3))
        link.reconnectTask = Task { @MainActor [weak self, weak link] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, self.isRunning, let link, self.links[link.peerKey] === link else { return }
            self.openPeerWebSocket(for: link)
        }
    }

    // MARK: - 网络与安全辅助

    private func isOwnEndpoint(_ url: URL) -> Bool {
        let port = url.port ?? ((url.scheme?.lowercased() == "https") ? 443 : 80)
        guard localListeningPort > 0, port == Int(localListeningPort) else { return false }
        let host = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(url.host ?? "").lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return true
        }
        return localHostIPs.contains(host)
    }

    private static func collectLocalIPs() -> Set<String> {
        var ips = Set<String>()
        for iface in ShelfLANNetworkInspector.detectSelectableLANInterfaces() {
            ips.insert(ShelfLANNetworkInspector.stripIPv6BracketsAndScope(iface.ipAddress).lowercased())
        }
        for iface in ShelfLANNetworkInspector.detectTailscaleInterfaces() {
            ips.insert(iface.ipAddress.lowercased())
        }
        return ips
    }

    private nonisolated static func probePeerHealth(
        baseURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        session sharedSession: URLSession?
    ) async -> (deviceID: String, service: String)? {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("healthz"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.queryItems = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "nonce", value: nonce),
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.2
        let tempSession = sharedSession == nil ? URLSession(configuration: ShelfSyncService.makeShortRequestSessionConfiguration(timeout: 2.5)) : nil
        let session = sharedSession ?? tempSession!
        defer { tempSession?.invalidateAndCancel() }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              (obj["roomActive"] as? Bool) == true,
              let proof = obj["roomProof"] as? String,
              !proof.isEmpty
        else {
            return nil
        }
        let expected = ShelfLANRelayServer.computeDiscoveryProof(
            roomID: keys.roomID,
            authToken: keys.authToken,
            nonce: nonce
        )
        guard proof.lowercased() == expected.lowercased() else {
            return nil
        }
        let deviceID = (obj["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let service = (obj["service"] as? String) ?? ""
        return (deviceID: deviceID, service: service)
    }

    private nonisolated static func uploadBlob(
        _ encrypted: Data,
        blobID: String,
        baseURL: URL,
        roomID: String,
        authToken: String,
        session sharedSession: URLSession?
    ) async -> Bool {
        let url = baseURL.appendingPathComponent("api/v1/blobs/\(blobID)")
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 20
        req.httpBody = encrypted
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(roomID, forHTTPHeaderField: "X-Sync-Room")
        req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        let tempSession = sharedSession == nil ? URLSession(configuration: ShelfSyncService.makeShortRequestSessionConfiguration(timeout: 20)) : nil
        let session = sharedSession ?? tempSession!
        defer { tempSession?.invalidateAndCancel() }
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200
        else {
            return false
        }
        return true
    }
}
