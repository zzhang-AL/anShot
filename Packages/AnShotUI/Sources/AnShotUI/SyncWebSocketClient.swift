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
    func connect(
        request: URLRequest,
        maximumMessageSize: Int = 2 * 1024 * 1024,
        heartbeatIntervalSeconds: Int = 25
    ) {
        disconnect(closeCode: .goingAway, reclaimMemory: false)

        let wsSession = URLSession(configuration: ShelfSyncService.makeWebSocketSessionConfiguration())
        session = wsSession
        onSessionCreated?()

        let task = wsSession.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        wsTask = task
        task.resume()

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(heartbeatIntervalSeconds))
                guard !Task.isCancelled, let self, self.wsTask === task else { return }
                self.sendPingNow()
            }
        }

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, self.wsTask === task else { return }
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
                    self.onDisconnected?(error)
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

    /// 立即发送一帧标准协议心跳 ping（带毫秒时间戳用于计算 RTT）。
    @discardableResult
    func sendPingNow() -> Bool {
        let ping = WSControlMessageDTO(
            type: "ping",
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            since: nil
        )
        return sendEncodable(ping)
    }

    /// 彻底取消心跳/接收任务、关闭 WebSocket 并 `invalidateAndCancel()` 专属 `URLSession`。
    func disconnect(
        closeCode: URLSessionWebSocketTask.CloseCode = .goingAway,
        reclaimMemory: Bool = false
    ) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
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
