//
//  ShelfLANConnection.swift
//  AnShotUI
//
//  基于 Network.framework 的单连接 HTTP/1.1 与 RFC 6455 WebSocket 帧解析及流式传输状态机。
//

import Foundation
import Network

internal final class LANConnection: @unchecked Sendable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    private let connection: NWConnection
    private weak var server: ShelfLANRelayServer?
    private let queue: DispatchQueue

    private struct PendingHTTPHeader {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let bodyStart: Int
        let contentLength: Int
    }

    private var buffer = Data()
    private var pendingHTTPHeader: PendingHTTPHeader?
    private var isWebSocket = false
    internal private(set) var isClosed = false
    private var fragmentedOpcode: UInt8 = 0
    private var fragmentedPayload = Data()
    private var streamingUpload: LANStreamingUploadContext?
    private var activeDownloadHandle: FileHandle?
    private var activeDownloadCompletion: (() -> Void)?
    private var idleTimer: DispatchSourceTimer?

    var wsRoomID: String?
    var wsAuthToken: String?
    var wsDeviceID: String = ""
    var wsDeviceName: String = ""
    var wsPlatform: String = "web"

    /// 提取来源客户端的标准化 IP 地址（兼容 IPv4 / IPv6 与 IPv4-mapped IPv6，供限流器与连接上限使用）。
    var remoteIP: String {
        ShelfLANRelayServer.extractRemoteIP(from: connection.endpoint)
    }

    init(connection: NWConnection, server: ShelfLANRelayServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
    }

    private func resetIdleTimer(seconds: TimeInterval = 45) {
        guard !isClosed, !isWebSocket else { return }
        if let existing = idleTimer {
            existing.schedule(deadline: .now() + seconds)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            self?.close()
        }
        timer.resume()
        idleTimer = timer
    }

    private func cancelIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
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
        resetIdleTimer(seconds: 45)
        receiveNextChunk()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pendingHTTPHeader = nil
        cancelIdleTimer()
        if let upload = streamingUpload {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(upload, succeeded: false, on: self)
        }
        if let handle = activeDownloadHandle {
            activeDownloadHandle = nil
            try? handle.close()
        }
        if let onDone = activeDownloadCompletion {
            activeDownloadCompletion = nil
            onDone()
        }
        buffer.removeAll(keepingCapacity: false)
        fragmentedPayload.removeAll(keepingCapacity: false)
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.connectionDidClose(self)
    }

    func sendHTTPHeadOnly(
        status: Int,
        reason: String,
        headers: [String: String]
    ) {
        var lines = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            lines += "\(k): \(v)\r\n"
        }
        lines += "X-Content-Type-Options: nosniff\r\n"
        lines += "Referrer-Policy: no-referrer\r\n"
        lines += "Connection: close\r\n\r\n"
        sendAndClose(Data(lines.utf8))
    }

    /// 零内存流式文件发送（256 KB 分块顺序驱动，发完一块再读下一块，天然背压）。
    func sendFileStream(
        status: Int,
        reason: String,
        headers: [String: String],
        fileHandle: FileHandle,
        remainingBytes: Int64,
        onComplete: @escaping () -> Void
    ) {
        guard !isClosed else {
            try? fileHandle.close()
            onComplete()
            return
        }
        activeDownloadHandle = fileHandle
        activeDownloadCompletion = onComplete
        resetIdleTimer(seconds: 45)

        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "Connection: close\r\n\r\n"

        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] err in
            guard let self, !self.isClosed else { return }
            if err != nil {
                self.close()
                return
            }
            self.resetIdleTimer(seconds: 45)
            self.pumpNextFileChunk(remaining: remainingBytes)
        })
    }

    private func pumpNextFileChunk(remaining: Int64) {
        guard !isClosed, let handle = activeDownloadHandle else { return }
        if remaining <= 0 {
            close()
            return
        }
        let readLen = Int(min(remaining, 256 * 1024))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: readLen) ?? Data()
        } catch {
            close()
            return
        }
        if chunk.isEmpty {
            close()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self, !self.isClosed else { return }
            if err != nil || nextRemaining <= 0 {
                self.close()
                return
            }
            self.resetIdleTimer(seconds: 45)
            self.pumpNextFileChunk(remaining: nextRemaining)
        })
    }

    /// 零临时磁盘流式 ZIP 分块发送（后台 I/O 队列按 HTTP chunked 帧输出，严格背压防堆积，单块 30s 看门狗防线程挂死）。
    func sendStreamingZip(
        headers: [String: String],
        entries: [LANStreamingZipWriter.EntryInput],
        ioQueue: DispatchQueue,
        onComplete: @escaping @Sendable () -> Void
    ) {
        guard !isClosed else {
            onComplete()
            return
        }
        cancelIdleTimer()
        var head = "HTTP/1.1 200 OK\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "Connection: close\r\n\r\n"

        let headData = Data(head.utf8)
        ioQueue.async { [weak self] in
            let weakSelf = self
            defer {
                onComplete()
                weakSelf?.queue.async { [weak weakSelf] in weakSelf?.close() }
            }
            guard let self = weakSelf else { return }

            func sendBlocking(_ raw: Data) -> Bool {
                let sema = DispatchSemaphore(value: 0)
                final class SendResultBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value = false
                    func set(_ ok: Bool) {
                        lock.lock(); value = ok; lock.unlock()
                    }
                    func get() -> Bool {
                        lock.lock(); defer { lock.unlock() }
                        return value
                    }
                }
                let box = SendResultBox()
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else {
                        sema.signal()
                        return
                    }
                    self.connection.send(content: raw, completion: .contentProcessed { err in
                        box.set(err == nil)
                        sema.signal()
                    })
                }
                if sema.wait(timeout: .now() + .seconds(30)) == .timedOut {
                    self.queue.async { [weak self] in self?.close() }
                    return false
                }
                return box.get()
            }

            guard sendBlocking(headData) else { return }

            let writer = LANStreamingZipWriter()
            let finished = writer.streamArchive(entries: entries, chunkSize: 128 * 1024) { slice in
                var framed = Data(capacity: slice.count + 16)
                framed.append(Data("\(String(slice.count, radix: 16))\r\n".utf8))
                framed.append(slice)
                framed.append(Data("\r\n".utf8))
                return sendBlocking(framed)
            }
            if finished {
                _ = sendBlocking(Data("0\r\n\r\n".utf8))
            }
        }
    }

    func upgradeToWebSocket(handshakeResponse: Data) {
        isWebSocket = true
        cancelIdleTimer()
        connection.send(content: handshakeResponse, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
    }

    func sendRedirect(location: String) {
        let raw =
            "HTTP/1.1 302 Found\r\n" +
            "Location: \(location)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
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
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            extraLines +
            "Connection: close\r\n\r\n"
        let headData = Data(head.utf8)
        if body.isEmpty {
            sendAndClose(headData)
        } else {
            guard !isClosed else { return }
            connection.send(content: headData, completion: .contentProcessed { _ in })
            sendAndClose(body)
        }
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
                self.resetIdleTimer(seconds: 45)
                if self.streamingUpload != nil {
                    self.consumeStreamingUploadData(data)
                } else {
                    self.buffer.append(data)
                    if self.isWebSocket {
                        self.drainWebSocketFrames()
                    } else {
                        self.tryParseHTTPRequest()
                    }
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
        if let pending = pendingHTTPHeader {
            guard buffer.count - pending.bodyStart >= pending.contentLength else {
                return // 等待剩余 HTTP Body（复用已解析的请求头）
            }
            pendingHTTPHeader = nil
            let body = pending.contentLength > 0
                ? buffer.subdata(in: pending.bodyStart..<(pending.bodyStart + pending.contentLength))
                : Data()
            buffer.removeSubrange(buffer.startIndex..<(pending.bodyStart + pending.contentLength))
            let req = LANHTTPRequest(
                method: pending.method,
                path: pending.path,
                query: pending.query,
                headers: pending.headers,
                body: body
            )
            server?.handleHTTPRequest(req, on: self)
            if isWebSocket, !buffer.isEmpty {
                drainWebSocketFrames()
            }
            return
        }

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
        var rawContentLengths: [String] = []
        var hasTransferEncoding = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if k == "content-length" {
                rawContentLengths.append(contentsOf: v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            } else if k == "transfer-encoding" {
                hasTransferEncoding = true
            }
            if let existing = headers[k] {
                headers[k] = existing + ", " + v
            } else {
                headers[k] = v
            }
        }

        if hasTransferEncoding {
            sendHTTP(status: 501, reason: "Not Implemented", contentType: "text/plain", body: Data("transfer-encoding not supported".utf8))
            return
        }

        var contentLength64: Int64 = 0
        if !rawContentLengths.isEmpty {
            let uniqueLengths = Set(rawContentLengths)
            guard uniqueLengths.count == 1,
                  let only = uniqueLengths.first,
                  let parsed = Int64(only),
                  parsed >= 0
            else {
                sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("invalid content-length".utf8))
                return
            }
            contentLength64 = parsed
        }
        let (path, query) = parseTarget(rawTarget)
        let bodyStart = headerEndRange.upperBound

        // 分片上传路由直接切入零内存流式写盘模式，不受常规 20 MB 内存缓冲上限限制
        if method == "PUT", path == "/api/v1/transfer/upload/chunk" {
            let headerReq = LANHTTPRequest(method: method, path: path, query: query, headers: headers, body: Data())
            let prefetched = buffer.subdata(in: bodyStart..<buffer.endIndex)
            buffer.removeAll(keepingCapacity: false)
            guard let ctx = server?.prepareStreamingUploadChunk(
                headerReq: headerReq,
                contentLength: contentLength64,
                on: self
            ) else {
                return
            }
            streamingUpload = ctx
            if !prefetched.isEmpty {
                consumeStreamingUploadData(prefetched)
            } else if ctx.expectedBytes == 0 {
                streamingUpload = nil
                server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
            }
            return
        }

        if contentLength64 < 0 || contentLength64 > 20 * 1024 * 1024 {
            sendHTTP(status: 413, reason: "Payload Too Large", contentType: "text/plain", body: Data("too large".utf8))
            return
        }
        let contentLength = Int(contentLength64)

        guard buffer.count - bodyStart >= contentLength else {
            pendingHTTPHeader = PendingHTTPHeader(
                method: method,
                path: path,
                query: query,
                headers: headers,
                bodyStart: bodyStart,
                contentLength: contentLength
            )
            return // 等待剩余 HTTP Body
        }

        let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
        buffer.removeSubrange(buffer.startIndex..<(bodyStart + contentLength))

        let req = LANHTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
        server?.handleHTTPRequest(req, on: self)

        // 若刚刚升级成了 WebSocket 且同包紧跟着客户端 WS 帧，立刻处理
        if isWebSocket, !buffer.isEmpty {
            drainWebSocketFrames()
        }
    }

    private func consumeStreamingUploadData(_ incoming: Data) {
        guard let ctx = streamingUpload else { return }
        let remaining = ctx.expectedBytes - ctx.writtenBytes
        if remaining <= 0 {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
            return
        }
        let take = Int(min(Int64(incoming.count), remaining))
        let slice = take == incoming.count ? incoming : incoming.prefix(take)
        do {
            try ctx.fileHandle.write(contentsOf: slice)
            ctx.writtenBytes += Int64(slice.count)
        } catch {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: false, on: self)
            sendJSON(status: 500, object: ["ok": false, "error": "disk write error"])
            return
        }
        if ctx.writtenBytes >= ctx.expectedBytes {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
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
