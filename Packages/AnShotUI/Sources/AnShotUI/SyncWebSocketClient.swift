//
//  SyncWebSocketClient.swift
//  AnShotUI
//
//  统一的多端同步 WebSocket 长连接客户端（供主通道、双活自部署兜底通道与局域网对等网复用）。
//
//  每次建连独立持有专属 `URLSession` 与 `URLSessionWebSocketTask`，断连/重连时 100% 同步
//  `invalidateAndCancel()` 旧会话，彻底杜绝 macOS CFNetwork 累积已结束 WebSocket 任务与 TLS 证书链。
//

import Foundation

@MainActor
internal final class SyncWebSocketClient {

    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pongWatchdogTask: Task<Void, Never>?
    private var activeHeartbeatTimeoutSeconds: TimeInterval = 10

    var hasActiveSession: Bool { session != nil }
    var hasActiveTask: Bool { wsTask != nil }
    var isTaskRunning: Bool { wsTask?.state == .running }

    var onMessage: (@MainActor (Data) -> Void)?
    var onDisconnected: (@MainActor (Error) -> Void)?
    var onSessionCreated: (@MainActor () -> Void)?
    var onSessionInvalidated: (@MainActor () -> Void)?

    /// 构造标准同步协议 WebSocket URL（自动转换 http/https -> ws/wss 并附带鉴权与设备元数据参数）。
    static func buildWebSocketURL(
        baseURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        sinceSeq: Int64,
        deviceID: String,
        deviceName: String,
        platform: String = "macos",
        accessKey: String = ""
    ) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        switch comps.scheme?.lowercased() {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        case "wss", "ws": break
        default: comps.scheme = "ws"
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/ws"
        var items = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "token", value: keys.authToken),
            URLQueryItem(name: "since", value: String(sinceSeq)),
            URLQueryItem(name: "deviceId", value: deviceID),
            URLQueryItem(name: "deviceName", value: deviceName),
            URLQueryItem(name: "platform", value: platform),
        ]
        if !accessKey.isEmpty {
            items.append(URLQueryItem(name: "accessKey", value: accessKey))
        }
        comps.queryItems = items
        return comps.url
    }

    /// 构造带房间与 Bearer 鉴权请求头的 WebSocket `URLRequest`。
    static func buildWebSocketRequest(
        wsURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String = ""
    ) -> URLRequest {
        var request = URLRequest(url: wsURL)
        request.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        request.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        if !accessKey.isEmpty {
            request.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
        }
        return request
    }

    /// 拆除旧会话并建立全新的 WebSocket 长连接、心跳与接收循环。
    ///
    /// 心跳除定期发送应用层 `ping` 外，还会监听发送失败并挂载 `pong` 超时看门狗，
    /// 彻底避免休眠、切网或 NAT 回收导致的 TCP 半开僵尸连接长期不重连。
    func connect(
        request: URLRequest,
        maximumMessageSize: Int = 2 * 1024 * 1024,
        heartbeatIntervalSeconds: TimeInterval = 25,
        heartbeatTimeoutSeconds: TimeInterval = 10
    ) {
        disconnect(closeCode: .goingAway, reclaimMemory: false)

        let resolvedInterval = max(0.05, heartbeatIntervalSeconds)
        activeHeartbeatTimeoutSeconds = max(0.05, heartbeatTimeoutSeconds)

        let wsSession = URLSession(configuration: ShelfSyncService.makeWebSocketSessionConfiguration())
        session = wsSession
        onSessionCreated?()

        let task = wsSession.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        wsTask = task
        task.resume()

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(resolvedInterval))
                guard !Task.isCancelled, let self, self.wsTask === task else { return }
                self.sendPingNow()
            }
        }

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, self.wsTask === task else { return }
                    self.clearPongWatchdog()
                    switch message {
                    case .string(let text):
                        if let data = text.data(using: .utf8) {
                            self.onMessage?(data)
                        }
                    case .data(let data):
                        self.onMessage?(data)
                    @unknown default:
                        break
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.wsTask === task else { return }
                    self.reportTransportFailure(error, for: task)
                    return
                }
            }
        }
    }

    /// 通过当前运行中的 WebSocket 任务发送文本帧；若当前未就绪则返回 `false`。
    @discardableResult
    func sendText(_ text: String, completion: (@Sendable (Error?) -> Void)? = nil) -> Bool {
        guard let ws = wsTask, ws.state == .running else { return false }
        ws.send(.string(text)) { error in
            completion?(error)
        }
        return true
    }

    /// 序列化并发送 JSON 文本帧。
    @discardableResult
    func sendEncodable<T: Encodable>(_ value: T, completion: (@Sendable (Error?) -> Void)? = nil) -> Bool {
        guard let ws = wsTask, ws.state == .running,
              let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8)
        else { return false }
        ws.send(.string(text)) { error in
            completion?(error)
        }
        return true
    }

    /// 立即发送一帧标准协议心跳 ping（带毫秒时间戳用于计算 RTT），并挂载发送错误与回包超时看门狗。
    @discardableResult
    func sendPingNow() -> Bool {
        guard let task = wsTask, task.state == .running else { return false }
        let ping = WSControlMessageDTO(
            type: "ping",
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            since: nil
        )
        let sent = sendEncodable(ping) { [weak self, weak task] error in
            guard let error, let task else { return }
            Task { @MainActor [weak self] in
                self?.reportTransportFailure(error, for: task)
            }
        }
        if sent {
            armPongWatchdog(for: task)
        }
        return sent
    }

    private func armPongWatchdog(for task: URLSessionWebSocketTask) {
        guard pongWatchdogTask == nil else { return }
        let timeout = activeHeartbeatTimeoutSeconds
        pongWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, self.wsTask === task else { return }
            self.pongWatchdogTask = nil
            let timeoutError = NSError(
                domain: "SyncWebSocketClient",
                code: NSURLErrorTimedOut,
                userInfo: [NSLocalizedDescriptionKey: "WebSocket 心跳超时"]
            )
            self.reportTransportFailure(timeoutError, for: task)
        }
    }

    private func clearPongWatchdog() {
        pongWatchdogTask?.cancel()
        pongWatchdogTask = nil
    }

    /// 幂等上报传输层失败：先断开失效会话再通知外部重连，避免收发/心跳看门狗并发重复回调。
    private func reportTransportFailure(_ error: Error, for task: URLSessionWebSocketTask) {
        guard wsTask === task else { return }
        let callback = onDisconnected
        disconnect(closeCode: .abnormalClosure, reclaimMemory: true)
        callback?(error)
    }

    /// 彻底取消心跳/接收任务、关闭 WebSocket 并 `invalidateAndCancel()` 专属 `URLSession`。
    func disconnect(
        closeCode: URLSessionWebSocketTask.CloseCode = .goingAway,
        reclaimMemory: Bool = false
    ) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        clearPongWatchdog()
        receiveTask?.cancel()
        receiveTask = nil

        if let oldTask = wsTask {
            wsTask = nil
            if oldTask.state == .running {
                oldTask.cancel(with: closeCode, reason: nil)
            }
            oldTask.cancel()
        }

        if let oldSession = session {
            session = nil
            oldSession.invalidateAndCancel()
            onSessionInvalidated?()
            if reclaimMemory {
                IdleMemoryReclaimer.shared.schedule()
            }
        }
    }
}
