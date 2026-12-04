//
//  LocalSendClient.swift
//  AnShotUI
//
//  按需触发、零常驻后台的 LocalSend v2.1 发送客户端（纯 Apple 原生框架，零第三方依赖）。
//
//  ── 设计原则 ─────────────────────────────────────────────────
//  1. 严格遵循 anShot「空闲零后台占用」约束：绝不常驻监听 53317 端口、绝不后台周期发组播；
//  2. 仅在用户主动触发「发送到附近 LocalSend 设备」时瞬时执行发现（UDP 组播 + /24 子网轻探测），
//     任务结束立即关闭所有套接字与 URLSession；
//  3. 完整支持 LocalSend v2.1 文本直推（204 No Content 直达对端剪贴板）与文件流式上传，
//     自动处理局域网自签名 HTTPS 证书并支持明文 HTTP 回退。
//

import CryptoKit
import Darwin
import Foundation
import Network

/// 局域网内发现的 LocalSend v2.1 兼容设备。
public struct LocalSendPeer: Equatable, Identifiable, Sendable {
    public let fingerprint: String
    public let alias: String
    public let version: String
    public let deviceModel: String
    public let deviceType: String
    public let ip: String
    public let port: Int
    public let protocolScheme: String

    public var id: String { "\(ip):\(port)" }

    public init(
        fingerprint: String,
        alias: String,
        version: String = "2.1",
        deviceModel: String = "",
        deviceType: String = "mobile",
        ip: String,
        port: Int = 53317,
        protocolScheme: String = "https"
    ) {
        self.fingerprint = fingerprint
        self.alias = alias
        self.version = version
        self.deviceModel = deviceModel
        self.deviceType = deviceType
        self.ip = ip
        self.port = port
        self.protocolScheme = protocolScheme
    }

    public var displayTitle: String {
        let model = deviceModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty, !alias.localizedCaseInsensitiveContains(model) {
            return "\(alias)（\(model) · \(ip)）"
        }
        return "\(alias)（\(ip)）"
    }
}

public enum LocalSendClientError: LocalizedError, Sendable {
    case noFilesToSend
    case invalidEndpoint
    case rejected(statusCode: Int, message: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .noFilesToSend:
            return "没有可发送的内容"
        case .invalidEndpoint:
            return "目标设备地址无效"
        case .rejected(let code, let message):
            return message.isEmpty ? "对方设备拒绝接收或无响应（HTTP \(code)）" : message
        case .invalidResponse:
            return "对方设备返回了无法识别的协议响应"
        }
    }
}

/// 局域网自签名证书信任委托：仅放行发往指定目标主机或私网/本机 IP 的 LocalSend 自签名 TLS 证书。
private final class LocalSendSelfSignedTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    private let allowedHost: String?

    init(allowedHost: String? = nil) {
        if let h = allowedHost {
            let clean = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(h).lowercased()
            self.allowedHost = clean.isEmpty ? nil : clean
        } else {
            self.allowedHost = nil
        }
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust
        {
            let host = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(challenge.protectionSpace.host).lowercased()
            let hostAllowed: Bool
            if let expected = allowedHost {
                hostAllowed = (host == expected)
            } else {
                hostAllowed = ShelfLANNetworkInspector.isPrivateLANIPv4(host)
                    || host == "127.0.0.1"
                    || host == "::1"
                    || host == "localhost"
            }
            if hostAllowed {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

/// 仅在按需发现窗口内存活的瞬时 HTTP 回调接收器：
/// 绑定系统分配的随机空闲端口处理 LocalSend 对端的 `POST /api/localsend/v2/register`，发现结束后立刻停止释放端口。
private final class TransientLocalSendRegisterListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.anshot.localsend-transient-reg", qos: .utility)
    private let lock = NSLock()
    private var listener: NWListener?
    private var peers: [LocalSendPeer] = []
    private let selfInfoProvider: @Sendable (Int) -> Data
    private let selfFingerprint: String

    init(selfFingerprint: String, selfInfoProvider: @escaping @Sendable (Int) -> Data) {
        self.selfFingerprint = selfFingerprint
        self.selfInfoProvider = selfInfoProvider
    }

    func start() async -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwListener = try? NWListener(using: params) else { return 0 }
        lock.withLock {
            listener = nwListener
        }

        return await withCheckedContinuation { cont in
            final class OnceBox: @unchecked Sendable {
                private let l = NSLock()
                private var done = false
                func finish(_ cont: CheckedContinuation<UInt16, Never>, _ val: UInt16) {
                    l.lock()
                    let should = !done
                    done = true
                    l.unlock()
                    if should { cont.resume(returning: val) }
                }
            }
            let once = OnceBox()
            nwListener.stateUpdateHandler = { [weak nwListener] state in
                switch state {
                case .ready:
                    once.finish(cont, nwListener?.port?.rawValue ?? 0)
                case .failed, .cancelled:
                    once.finish(cont, 0)
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self, weak nwListener] conn in
                let boundPort = Int(nwListener?.port?.rawValue ?? 0)
                self?.handle(conn, boundPort: boundPort)
            }
            nwListener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.35) {
                once.finish(cont, 0)
            }
        }
    }

    func collectAndStop() -> [LocalSendPeer] {
        lock.lock()
        let l = listener
        listener = nil
        let out = peers
        peers.removeAll()
        lock.unlock()
        l?.stateUpdateHandler = nil
        l?.newConnectionHandler = nil
        l?.cancel()
        return out
    }

    private func handle(_ conn: NWConnection, boundPort: Int) {
        conn.start(queue: queue)
        let remoteIP = ShelfLANRelayServer.extractRemoteIP(from: conn.endpoint)
        final class BufBox: @unchecked Sendable { var data = Data() }
        let box = BufBox()
        let responseBody = selfInfoProvider(boundPort)

        @Sendable func recvMore() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] chunk, _, isComplete, err in
                guard let self else { conn.cancel(); return }
                if let chunk, !chunk.isEmpty {
                    box.data.append(chunk)
                    if box.data.count > 64 * 1024 {
                        conn.cancel()
                        return
                    }
                }
                let sep = Data("\r\n\r\n".utf8)
                if let r = box.data.range(of: sep) {
                    let headStr = String(data: box.data.subdata(in: 0..<r.lowerBound), encoding: .utf8) ?? ""
                    let lines = headStr.components(separatedBy: "\r\n")
                    let reqTarget = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    var cl = 0
                    for line in lines.dropFirst() {
                        if line.lowercased().hasPrefix("content-length:") {
                            cl = Int(line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
                        }
                    }
                    let bodyStart = r.upperBound
                    if cl >= 0, cl <= 64 * 1024, box.data.count - bodyStart >= cl {
                        if reqTarget.hasPrefix("/api/localsend/v2/register") {
                            let body = box.data.subdata(in: bodyStart..<(bodyStart + cl))
                            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                               let peer = LocalSendClient.parsePeer(from: obj, ip: remoteIP, fallbackPort: LocalSendClient.defaultPort),
                               peer.fingerprint.caseInsensitiveCompare(self.selfFingerprint) != .orderedSame
                            {
                                self.lock.lock()
                                self.peers.append(peer)
                                self.lock.unlock()
                            }
                            var resp = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(responseBody.count)\r\nConnection: close\r\n\r\n".utf8)
                            resp.append(responseBody)
                            conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                        let nf = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                        conn.send(content: nf, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                }
                if isComplete || err != nil {
                    conn.cancel()
                    return
                }
                recvMore()
            }
        }
        recvMore()
    }
}

/// 按需、零常驻的 LocalSend v2.1 发送客户端。
public actor LocalSendClient {

    public static let multicastGroupIP = "224.0.0.167"
    public static let defaultPort = 53317

    private let deviceAlias: String
    private let selfFingerprint: String

    public init(deviceAlias: String = Host.current().localizedName ?? "Mac") {
        let trimmed = deviceAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceAlias = trimmed.isEmpty ? "anShot (Mac)" : "anShot (\(trimmed))"
        let seed = UUID().uuidString + "-" + ProcessInfo.processInfo.globallyUniqueString
        self.selfFingerprint = SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 协议载荷构造与解析（公开纯函数，便于单元测试）

    public static func buildDeviceInfoDictionary(
        alias: String,
        fingerprint: String,
        port: Int = defaultPort,
        announce: Bool = false
    ) -> [String: Any] {
        [
            "alias": alias,
            "version": "2.1",
            "deviceModel": "macOS",
            "deviceType": "desktop",
            "fingerprint": fingerprint,
            "port": port,
            "protocol": "http",
            "download": false,
            "announce": announce,
        ]
    }

    public static func parsePeer(
        from jsonObject: [String: Any],
        ip: String,
        fallbackPort: Int = defaultPort,
        fallbackProtocol: String = "https"
    ) -> LocalSendPeer? {
        guard let fingerprint = (jsonObject["fingerprint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fingerprint.isEmpty
        else { return nil }
        let alias = (jsonObject["alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAlias = (alias?.isEmpty == false) ? alias! : "LocalSend 设备"
        let version = (jsonObject["version"] as? String) ?? "2.1"
        let model = (jsonObject["deviceModel"] as? String) ?? ""
        let type = (jsonObject["deviceType"] as? String) ?? "mobile"
        let rawPort = (jsonObject["port"] as? NSNumber)?.intValue ?? fallbackPort
        let safePort = (1...65535).contains(rawPort) ? rawPort : ((1...65535).contains(fallbackPort) ? fallbackPort : defaultPort)
        let proto = ((jsonObject["protocol"] as? String)?.lowercased()).flatMap {
            ($0 == "http" || $0 == "https") ? $0 : nil
        } ?? fallbackProtocol
        return LocalSendPeer(
            fingerprint: fingerprint,
            alias: resolvedAlias,
            version: version,
            deviceModel: model,
            deviceType: type,
            ip: ip,
            port: safePort,
            protocolScheme: proto
        )
    }

    public static func buildUploadEndpointURL(
        peer: LocalSendPeer,
        sessionId: String,
        fileId: String,
        token: String
    ) -> URL? {
        let host = ShelfLANNetworkInspector.formatHostForURL(peer.ip)
        var comps = URLComponents()
        comps.scheme = peer.protocolScheme == "http" ? "http" : "https"
        comps.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        comps.port = peer.port
        comps.path = "/api/localsend/v2/upload"
        comps.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "fileId", value: fileId),
            URLQueryItem(name: "token", value: token),
        ]
        // URLComponents 对 IPv6 host 会自动加方括号，若解析失败则手拼
        if let url = comps.url {
            return url
        }
        let qSid = sessionId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sessionId
        let qFid = fileId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileId
        let qTok = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return URL(string: "\(peer.protocolScheme)://\(host):\(peer.port)/api/localsend/v2/upload?sessionId=\(qSid)&fileId=\(qFid)&token=\(qTok)")
    }

    // MARK: 按需局域网设备发现（UDP 多播公告 + /24 子网并发 TCP 轻探测）

    public func discoverPeers(
        port: Int = defaultPort,
        timeoutSeconds: TimeInterval = 2.4,
        includeSubnetScan: Bool = true
    ) async -> [LocalSendPeer] {
        guard let targetPort = Self.validPort(port) else { return [] }
        let interfaces = ShelfLANNetworkInspector.detectLocalIPv4Interfaces()
        let privateInterfaces = interfaces.filter { !$0.isIPv6 && ShelfLANNetworkInspector.isPrivateLANIPv4($0.ipAddress) }
        var discoveredByID: [String: LocalSendPeer] = [:]

        // 1. 瞬时启动随机端口的临时 register 回调监听，避免谎报不存在的 53317 端口制造幽灵设备；
        //    绑定成功后才发送 UDP 多播公告，并在短窗结束后立即关闭监听释放全部资源。
        let aliasCopy = deviceAlias
        let fpCopy = selfFingerprint
        let transientListener = TransientLocalSendRegisterListener(selfFingerprint: fpCopy) { listenPort in
            (try? JSONSerialization.data(
                withJSONObject: Self.buildDeviceInfoDictionary(
                    alias: aliasCopy,
                    fingerprint: fpCopy,
                    port: listenPort > 0 ? listenPort : Int(targetPort),
                    announce: false
                )
            )) ?? Data()
        }
        let ephemeralPort = await transientListener.start()
        defer { _ = transientListener.collectAndStop() }

        if ephemeralPort > 0, !privateInterfaces.isEmpty {
            let selfInfoData = (try? JSONSerialization.data(
                withJSONObject: Self.buildDeviceInfoDictionary(
                    alias: deviceAlias,
                    fingerprint: selfFingerprint,
                    port: Int(ephemeralPort),
                    announce: true
                )
            )) ?? Data()
            let udpPeers = await Task.detached(priority: .utility) {
                Self.sendAndListenUdpDiscoveryOnce(
                    payload: selfInfoData,
                    localInterfaces: privateInterfaces,
                    port: targetPort,
                    listenMs: 480
                )
            }.value
            for peer in udpPeers where peer.fingerprint.caseInsensitiveCompare(selfFingerprint) != .orderedSame {
                discoveredByID[peer.id] = peer
            }
            for peer in transientListener.collectAndStop() where peer.fingerprint.caseInsensitiveCompare(selfFingerprint) != .orderedSame {
                discoveredByID[peer.id] = peer
            }
        }

        // 2. 严格仅针对 RFC 1918 私网 /24 子网执行并发 TCP 探活兜底（严禁扫描公网段）
        if includeSubnetScan, let primaryIP = privateInterfaces.first?.ipAddress {
            let subnetHosts = Self.subnetHostIPs(from: primaryIP)
            let session = Self.makeEphemeralSession(timeout: min(2.0, timeoutSeconds), resourceTimeout: 10, allowedHost: nil)
            defer { session.invalidateAndCancel() }

            let openIPs: [String] = await withTaskGroup(of: [String].self) { group in
                let batchSize = 32
                var idx = 0
                while idx < subnetHosts.count {
                    let end = min(subnetHosts.count, idx + batchSize)
                    let batch = Array(subnetHosts[idx..<end])
                    idx = end
                    group.addTask {
                        var hit: [String] = []
                        for ip in batch {
                            if Self.quickTCPConnect(ip: ip, port: targetPort, timeoutMs: 220) {
                                hit.append(ip)
                            }
                        }
                        return hit
                    }
                }
                var all: [String] = []
                for await part in group {
                    all.append(contentsOf: part)
                }
                return all
            }

            let regBody = (try? JSONSerialization.data(
                withJSONObject: Self.buildDeviceInfoDictionary(
                    alias: deviceAlias,
                    fingerprint: selfFingerprint,
                    port: Int(ephemeralPort > 0 ? ephemeralPort : targetPort),
                    announce: false
                )
            )) ?? Data()
            let myFP = selfFingerprint

            await withTaskGroup(of: LocalSendPeer?.self) { group in
                for ip in openIPs {
                    group.addTask {
                        await Self.registerPeer(ip: ip, port: Int(targetPort), body: regBody, selfFingerprint: myFP, session: session)
                    }
                }
                for await peer in group {
                    if let peer {
                        discoveredByID[peer.id] = peer
                    }
                }
            }
        }

        return discoveredByID.values.sorted {
            $0.alias.localizedStandardCompare($1.alias) == .orderedAscending
        }
    }

    // MARK: 文本与文件发送（LocalSend v2.1）

    /// 发送纯文本到目标 LocalSend 设备（对端返回 204 即直达剪贴板，返回 200 则继续上传字节）。
    public func sendText(_ text: String, to peer: LocalSendPeer) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalSendClientError.noFilesToSend }
        let utf8Data = Data(trimmed.utf8)
        let fileId = "txt1"
        let filesMap: [String: Any] = [
            fileId: [
                "id": fileId,
                "fileName": "clipboard.txt",
                "size": utf8Data.count,
                "fileType": "text/plain",
                "preview": trimmed,
            ]
        ]
        let prepBody: [String: Any] = [
            "info": Self.buildDeviceInfoDictionary(alias: deviceAlias, fingerprint: selfFingerprint, announce: false),
            "files": filesMap,
        ]

        let session = Self.makeEphemeralSession(timeout: 35, resourceTimeout: 120, allowedHost: peer.ip)
        defer { session.invalidateAndCancel() }

        let (status, respData, activePeer) = try await performPrepareUpload(peer: peer, bodyObject: prepBody, session: session)
        if status == 204 {
            return
        }
        guard status == 200,
              let respObj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let sessionId = respObj["sessionId"] as? String,
              let tokenMap = respObj["files"] as? [String: String],
              let token = tokenMap[fileId],
              let uploadURL = Self.buildUploadEndpointURL(peer: activePeer, sessionId: sessionId, fileId: fileId, token: token)
        else {
            throw LocalSendClientError.rejected(statusCode: status, message: "")
        }

        var req = URLRequest(url: uploadURL)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, uploadResp) = try await session.upload(for: req, from: utf8Data)
        guard let http = uploadResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (uploadResp as? HTTPURLResponse)?.statusCode ?? 0
            throw LocalSendClientError.rejected(statusCode: code, message: "文本上传失败")
        }
    }

    /// 流式发送本地文件列表到目标 LocalSend 设备（若传入目录则自动展开其中顶层普通文件）。
    public func sendFiles(_ urls: [URL], to peer: LocalSendPeer) async throws {
        var resolvedFiles: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let children = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                for child in children {
                    if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
                        resolvedFiles.append(child)
                    }
                }
            } else {
                resolvedFiles.append(url)
            }
        }
        guard !resolvedFiles.isEmpty else { throw LocalSendClientError.noFilesToSend }

        var filesMap: [String: Any] = [:]
        var fileByID: [String: URL] = [:]
        for (idx, fileURL) in resolvedFiles.enumerated() {
            let fid = "f\(idx)"
            let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mime = LANFileTransferUtilities.guessMimeType(forFileName: fileURL.lastPathComponent)
            filesMap[fid] = [
                "id": fid,
                "fileName": fileURL.lastPathComponent,
                "size": size,
                "fileType": mime,
            ]
            fileByID[fid] = fileURL
        }

        let prepBody: [String: Any] = [
            "info": Self.buildDeviceInfoDictionary(alias: deviceAlias, fingerprint: selfFingerprint, announce: false),
            "files": filesMap,
        ]

        let session = Self.makeEphemeralSession(timeout: 60, resourceTimeout: 3600, allowedHost: peer.ip)
        defer { session.invalidateAndCancel() }

        let (status, respData, activePeer) = try await performPrepareUpload(peer: peer, bodyObject: prepBody, session: session)
        if status == 204 { return }
        guard status == 200,
              let respObj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let sessionId = respObj["sessionId"] as? String,
              let tokenMap = respObj["files"] as? [String: String]
        else {
            throw LocalSendClientError.rejected(statusCode: status, message: "")
        }

        // 校验对端返回的上传令牌必须完整覆盖所有待传文件，严禁静默漏传
        for fid in fileByID.keys {
            guard let tok = tokenMap[fid], !tok.isEmpty else {
                throw LocalSendClientError.invalidResponse
            }
        }

        for fid in fileByID.keys.sorted() {
            guard let fileURL = fileByID[fid],
                  let token = tokenMap[fid],
                  let uploadURL = Self.buildUploadEndpointURL(peer: activePeer, sessionId: sessionId, fileId: fid, token: token)
            else {
                throw LocalSendClientError.invalidEndpoint
            }
            var req = URLRequest(url: uploadURL)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            // 使用 fromFile 实现系统级零内存流式上传
            let (_, uploadResp) = try await session.upload(for: req, fromFile: fileURL)
            guard let http = uploadResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (uploadResp as? HTTPURLResponse)?.statusCode ?? 0
                throw LocalSendClientError.rejected(statusCode: code, message: "文件 \(fileURL.lastPathComponent) 上传失败")
            }
        }
    }

    // MARK: 内部网络辅助

    private func performPrepareUpload(
        peer: LocalSendPeer,
        bodyObject: [String: Any],
        session: URLSession
    ) async throws -> (status: Int, data: Data, resolvedPeer: LocalSendPeer) {
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObject)
        let schemes = peer.protocolScheme == "http" ? ["http", "https"] : ["https", "http"]
        var lastError: Error = LocalSendClientError.invalidEndpoint
        let host = ShelfLANNetworkInspector.formatHostForURL(peer.ip)

        for scheme in schemes {
            guard let url = URL(string: "\(scheme)://\(host):\(peer.port)/api/localsend/v2/prepare-upload") else {
                continue
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 35
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            do {
                let (data, response) = try await session.data(for: req)
                if let http = response as? HTTPURLResponse {
                    let effective = LocalSendPeer(
                        fingerprint: peer.fingerprint,
                        alias: peer.alias,
                        version: peer.version,
                        deviceModel: peer.deviceModel,
                        deviceType: peer.deviceType,
                        ip: peer.ip,
                        port: peer.port,
                        protocolScheme: scheme
                    )
                    return (http.statusCode, data, effective)
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func makeEphemeralSession(
        timeout: TimeInterval,
        resourceTimeout: TimeInterval = 60,
        allowedHost: String? = nil
    ) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, resourceTimeout)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: LocalSendSelfSignedTrustDelegate(allowedHost: allowedHost), delegateQueue: nil)
    }

    public static func validPort(_ port: Int) -> UInt16? {
        guard (1...65535).contains(port) else { return nil }
        return UInt16(port)
    }

    private static func registerPeer(
        ip: String,
        port: Int,
        body: Data,
        selfFingerprint: String,
        session: URLSession
    ) async -> LocalSendPeer? {
        let host = ShelfLANNetworkInspector.formatHostForURL(ip)
        for scheme in ["https", "http"] {
            guard let url = URL(string: "\(scheme)://\(host):\(port)/api/localsend/v2/register") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 1.6
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let peer = parsePeer(from: obj, ip: ip, fallbackPort: port, fallbackProtocol: scheme),
               peer.fingerprint.caseInsensitiveCompare(selfFingerprint) != .orderedSame
            {
                return peer
            }
        }
        return nil
    }

    private static func subnetHostIPs(from localIP: String) -> [String] {
        let parts = localIP.split(separator: ".")
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]), let selfD = Int(parts[3])
        else { return [] }
        let prefix = "\(a).\(b).\(c)."
        return (1...254).compactMap { d in d == selfD ? nil : "\(prefix)\(d)" }
    }

    /// 轻量非阻塞 TCP 探活（单次 connect 超时控制，立即关闭描述符防泄漏）。
    private static func quickTCPConnect(ip: String, port: UInt16, timeoutMs: Int) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return false
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, Int32(timeoutMs))
        guard pollRes > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return false }

        var soError: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &errLen)
        return soError == 0
    }

    /// 瞬时发送一次 UDP 多播公告并短窗监听直连回包，结束立刻关闭描述符。
    private static func sendAndListenUdpDiscoveryOnce(
        payload: Data,
        localInterfaces: [ShelfLANInterface],
        port: UInt16,
        listenMs: Int
    ) -> [LocalSendPeer] {
        guard !payload.isEmpty else { return [] }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var ttl: UInt8 = 2
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        _ = multicastGroupIP.withCString { inet_pton(AF_INET, $0, &dest.sin_addr) }

        // 逐个有效私网接口发一次组播包
        for iface in localInterfaces where !iface.isIPv6 {
            var ifAddr = in_addr()
            if iface.ipAddress.withCString({ inet_pton(AF_INET, $0, &ifAddr) }) == 1 {
                _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ifAddr, socklen_t(MemoryLayout<in_addr>.size))
            }
            payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                _ = withUnsafePointer(to: &dest) { dPtr in
                    dPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sPtr in
                        Darwin.sendto(fd, base, rawBuf.count, 0, sPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        // 短窗非阻塞收单播回包
        var results: [LocalSendPeer] = []
        let deadline = Date().addingTimeInterval(Double(listenMs) / 1000.0)
        var recvBuf = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            let remMs = max(10, Int32(deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            guard pr > 0 else { break }
            var srcAddr = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sPtr in
                    Darwin.recvfrom(fd, &recvBuf, recvBuf.count, 0, sPtr, &srcLen)
                }
            }
            guard n > 0 else { continue }
            var ipCStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = srcAddr.sin_addr
            guard inet_ntop(AF_INET, &addrCopy, &ipCStr, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let endIdx = ipCStr.firstIndex(of: 0) ?? ipCStr.count
            let senderIP = String(decoding: ipCStr[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let data = Data(recvBuf.prefix(n))
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let peer = parsePeer(from: obj, ip: senderIP, fallbackPort: Int(port))
            {
                results.append(peer)
            }
        }
        return results
    }
}
