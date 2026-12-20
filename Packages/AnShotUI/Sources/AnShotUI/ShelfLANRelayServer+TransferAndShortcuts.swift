//
//  ShelfLANRelayServer+TransferAndShortcuts.swift
//  AnShotUI
//
//  局域网零内存流式文件直传（Range 206 / 流式 ZIP / 8 MB 分片续传）与 iOS 快捷指令端点。
//

import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

extension ShelfLANRelayServer {

    // MARK: 局域网零内存流式文件直传（Range 206 下载 / 流式 ZIP / 8 MB 分片断点续传）

    internal func handleTransferFilesList(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "GET" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        let existing = sharedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.count != sharedFiles.count {
            sharedFiles = existing
        }
        let dtoItems = existing.map { item in
            LANTransferListItemDTO(
                id: item.id,
                name: item.name,
                size: item.size,
                isDirectory: item.isDirectory,
                fileCount: item.fileCount,
                mime: item.mime,
                createdAtMs: item.createdAtMs,
                downloadTicket: issueDownloadTicket(roomID: roomID, fileID: item.id)
            )
        }
        let bundleTicket = existing.isEmpty ? "" : issueDownloadTicket(roomID: roomID, fileID: nil)
        let payload = LANTransferListResponse(
            ok: true,
            chunkSize: Self.recommendedUploadChunkBytes,
            bundleTicket: bundleTicket,
            items: dtoItems
        )
        if let body = try? JSONEncoder().encode(payload) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "application/json; charset=utf-8",
                body: body,
                extraHeaders: ["Cache-Control": "no-store"]
            )
        }
    }

    internal func handleTransferDownload(_ req: LANHTTPRequest, fileID: String, on client: LANConnection) {
        guard req.method == "GET" || req.method == "HEAD" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard authorizeTransferDownload(req, fileID: fileID, on: client) else { return }
        guard let item = sharedFiles.first(where: { $0.id == fileID }) else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "shared file not found"])
            return
        }

        let targetURL = URL(fileURLWithPath: item.path)
        var isDirObj: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDirObj) else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "file missing on disk"])
            return
        }

        if isDirObj.boolValue {
            let zipName = "\(item.name).zip"
            if req.method == "HEAD" {
                client.sendHTTP(
                    status: 200,
                    reason: "OK",
                    contentType: "application/zip",
                    body: Data(),
                    extraHeaders: [
                        "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
                        "Cache-Control": "no-store",
                    ]
                )
                return
            }
            guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                return
            }
            let archivePrefix = item.name
            transferIOQueue.async { [weak self] in
                let collected = LANFileTransferUtilities.collectFilesRecursively(in: targetURL, archivePrefix: archivePrefix)
                let entries = collected.map {
                    LANStreamingZipWriter.EntryInput(
                        entryName: $0.entryName,
                        fileURL: $0.fileURL,
                        modifiedAt: $0.modifiedAt,
                        size: $0.size,
                        isDirectory: $0.isDirectory
                    )
                }
                let boundsOK = LANStreamingZipWriter.validateZip32Bounds(entries: entries)
                self?.queue.async { [weak self] in
                    guard let self, !client.isClosed else { return }
                    guard boundsOK else {
                        client.sendJSON(status: 413, object: ["ok": false, "error": "zip archive exceeds 4 GiB or 65535 entry ZIP32 limit"])
                        return
                    }
                    guard self.activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                        client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                        return
                    }
                    self.streamZipEntries(entries, zipName: zipName, on: client)
                }
            }
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        // 仅允许安全栅格图片内联预览，严禁 HTML / SVG / 脚本文件以 inline 方式在同源域执行
        let inlinePreview = (req.query["inline"] == "1") && LANFileTransferUtilities.isSafeInlinePreviewMime(item.mime)
        let rangeResult = LANHTTPRangeParser.parse(header: req.header("range"), fileSize: fileSize)

        let startOffset: Int64
        let endOffset: Int64
        let isPartial: Bool
        switch rangeResult {
        case .full:
            startOffset = 0
            endOffset = max(0, fileSize - 1)
            isPartial = false
        case .partial(let s, let e):
            startOffset = s
            endOffset = e
            isPartial = true
        case .unsatisfiable:
            client.sendHTTP(
                status: 416,
                reason: "Range Not Satisfiable",
                contentType: "text/plain",
                body: Data(),
                extraHeaders: ["Content-Range": "bytes */\(fileSize)"]
            )
            return
        }

        let sendLen = fileSize == 0 ? 0 : (endOffset - startOffset + 1)
        var headers: [String: String] = [
            "Content-Type": item.mime,
            "Content-Length": String(sendLen),
            "Accept-Ranges": "bytes",
            "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: inlinePreview, fileName: item.name),
            "Cache-Control": "no-cache",
        ]
        if isPartial {
            headers["Content-Range"] = "bytes \(startOffset)-\(endOffset)/\(fileSize)"
        }

        if req.method == "HEAD" || sendLen == 0 {
            client.sendHTTPHeadOnly(
                status: isPartial ? 206 : 200,
                reason: isPartial ? "Partial Content" : "OK",
                headers: headers
            )
            return
        }

        guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
            client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: targetURL) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot open file"])
            return
        }
        do {
            if startOffset > 0 {
                try handle.seek(toOffset: UInt64(startOffset))
            }
        } catch {
            try? handle.close()
            client.sendJSON(status: 500, object: ["ok": false, "error": "seek failed"])
            return
        }

        beginStreamTransferActivity()
        client.sendFileStream(
            status: isPartial ? 206 : 200,
            reason: isPartial ? "Partial Content" : "OK",
            headers: headers,
            fileHandle: handle,
            remainingBytes: sendLen
        ) { [weak self] in
            self?.endStreamTransferActivity()
        }
    }

    internal func handleTransferBundleZip(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "GET" || req.method == "HEAD" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard authorizeTransferDownload(req, fileID: nil, on: client) else { return }
        let items = sharedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !items.isEmpty else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "no shared files"])
            return
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let zipName = "anShot_Bundle_\(formatter.string(from: Date())).zip"
        if req.method == "HEAD" {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "application/zip",
                body: Data(),
                extraHeaders: [
                    "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
                    "Cache-Control": "no-store",
                ]
            )
            return
        }

        guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
            client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
            return
        }

        let snapshotItems = items
        transferIOQueue.async { [weak self] in
            var entries: [LANStreamingZipWriter.EntryInput] = []
            var usedNames = Set<String>()
            func dedupe(_ desired: String, isDir: Bool) -> String {
                let cleanKey = desired.lowercased()
                if usedNames.insert(cleanKey).inserted { return desired }
                let trimmed = isDir && desired.hasSuffix("/") ? String(desired.dropLast()) : desired
                let ext = isDir ? "" : URL(fileURLWithPath: trimmed).pathExtension
                let stem = ext.isEmpty ? trimmed : String(trimmed.dropLast(ext.count + 1))
                for n in 1..<10_000 {
                    let base = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                    let candidate = isDir ? base + "/" : base
                    if usedNames.insert(candidate.lowercased()).inserted { return candidate }
                }
                let fallback = "\(UUID().uuidString.prefix(8))_\(trimmed)"
                return isDir ? fallback + "/" : fallback
            }

            for item in snapshotItems {
                let url = URL(fileURLWithPath: item.path)
                if item.isDirectory {
                    let sub = LANFileTransferUtilities.collectFilesRecursively(in: url, archivePrefix: item.name)
                    for s in sub {
                        entries.append(
                            LANStreamingZipWriter.EntryInput(
                                entryName: dedupe(s.entryName, isDir: s.isDirectory),
                                fileURL: s.fileURL,
                                modifiedAt: s.modifiedAt,
                                size: s.size,
                                isDirectory: s.isDirectory
                            )
                        )
                    }
                } else {
                    let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    let mtime = vals?.contentModificationDate ?? Date()
                    let fsize = Int64(vals?.fileSize ?? 0)
                    entries.append(
                        LANStreamingZipWriter.EntryInput(
                            entryName: dedupe(item.name, isDir: false),
                            fileURL: url,
                            modifiedAt: mtime,
                            size: fsize,
                            isDirectory: false
                        )
                    )
                }
            }
            let zipEntries = entries
            let boundsOK = LANStreamingZipWriter.validateZip32Bounds(entries: zipEntries)
            self?.queue.async { [weak self] in
                guard let self, !client.isClosed else { return }
                guard boundsOK else {
                    client.sendJSON(status: 413, object: ["ok": false, "error": "zip archive exceeds 4 GiB or 65535 entry ZIP32 limit"])
                    return
                }
                guard self.activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                    client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                    return
                }
                self.streamZipEntries(zipEntries, zipName: zipName, on: client)
            }
        }
    }

    internal func streamZipEntries(
        _ entries: [LANStreamingZipWriter.EntryInput],
        zipName: String,
        on client: LANConnection
    ) {
        let headers: [String: String] = [
            "Content-Type": "application/zip",
            "Transfer-Encoding": "chunked",
            "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
            "Cache-Control": "no-store",
        ]
        beginStreamTransferActivity()
        client.sendStreamingZip(headers: headers, entries: entries, ioQueue: transferIOQueue) { [weak self] in
            self?.queue.async { [weak self] in
                self?.endStreamTransferActivity()
            }
        }
    }

    internal func handleTransferUploadInit(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        pruneStaleUploads()
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let rawName = obj["name"] as? String,
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let sizeNum = obj["size"] as? NSNumber
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "missing name or size"])
            return
        }
        let totalSize = sizeNum.int64Value
        guard totalSize >= 0, totalSize <= Self.maxUploadFileBytes else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "invalid or oversized file size"])
            return
        }
        let lastModifiedMs = (obj["lastModified"] as? NSNumber)?.int64Value ?? 0
        let safeName = LANFileTransferUtilities.sanitizeFileName(rawName)

        // 若同房间同文件已有未完成的 .part 分片，直接返回已落盘偏移量支持断点续传
        if let existing = activeUploads.values.first(where: {
            $0.roomID == roomID
                && $0.fileName == safeName
                && $0.totalBytes == totalSize
                && $0.lastModifiedMs == lastModifiedMs
                && FileManager.default.fileExists(atPath: $0.tempURL.path)
        }) {
            let diskSize = ((try? FileManager.default.attributesOfItem(atPath: existing.tempURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let safeOffset = min(max(0, min(diskSize, existing.receivedBytes)), totalSize)
            existing.receivedBytes = safeOffset
            existing.lastActivityAt = Date()
            client.sendJSON(
                status: 200,
                object: [
                    "ok": true,
                    "uploadId": existing.uploadId,
                    "offset": safeOffset,
                    "chunkSize": Self.recommendedUploadChunkBytes,
                ]
            )
            return
        }

        guard activeUploads.count < Self.maxActiveUploads else {
            client.sendJSON(status: 429, object: ["ok": false, "error": "too many active upload sessions"])
            return
        }

        do {
            try FileManager.default.createDirectory(at: receiveDirectory, withIntermediateDirectories: true)
        } catch {
            client.sendJSON(status: 500, object: ["ok": false, "error": "failed to prepare receive directory"])
            return
        }

        // 预检目标卷剩余可用空间（保留 32 MB 安全余量，防 Int64 溢出），不足返回 HTTP 507
        if let values = try? receiveDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let avail = values.volumeAvailableCapacityForImportantUsage
        {
            let required = (totalSize <= Int64.max - Self.uploadDiskMarginBytes)
                ? (totalSize + Self.uploadDiskMarginBytes)
                : Int64.max
            if avail < required {
                client.sendJSON(status: 507, object: ["ok": false, "error": "insufficient disk space"])
                return
            }
        }

        let uploadId = "up_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let tempURL = receiveDirectory.appendingPathComponent(".\(uploadId).part")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: Data()) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot create staging file"])
            return
        }

        let session = LANActiveUploadSession(
            uploadId: uploadId,
            roomID: roomID,
            fileName: safeName,
            tempURL: tempURL,
            totalBytes: totalSize,
            lastModifiedMs: lastModifiedMs
        )
        activeUploads[uploadId] = session
        client.sendJSON(
            status: 200,
            object: [
                "ok": true,
                "uploadId": uploadId,
                "offset": 0,
                "chunkSize": Self.recommendedUploadChunkBytes,
            ]
        )
    }

    /// 供 `LANConnection` 在收到 `PUT /api/v1/transfer/upload/chunk` 请求头后立即切入零内存流式直写模式。
    internal func prepareStreamingUploadChunk(
        headerReq: LANHTTPRequest,
        contentLength: Int64,
        on client: LANConnection
    ) -> LANStreamingUploadContext? {
        guard let (roomID, _) = authorizeRoomWithRateLimit(headerReq, on: client, allowAutoCreate: false) else {
            return nil
        }
        guard let uploadId = headerReq.query["uploadId"],
              let offsetStr = headerReq.query["offset"],
              let offset = Int64(offsetStr),
              offset >= 0
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "invalid chunk params"])
            return nil
        }
        guard let session = activeUploads[uploadId], session.roomID == roomID else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "upload session not found"])
            return nil
        }
        guard !session.isWritingChunk else {
            client.sendJSON(status: 409, object: ["ok": false, "error": "concurrent chunk write in progress"])
            return nil
        }
        // 使用减法替代加法，彻底杜绝 Int64.max 溢出 trap
        guard contentLength >= 0,
              contentLength <= Int64(Self.maxSingleUploadChunkBytes),
              contentLength <= session.totalBytes,
              offset <= session.totalBytes - contentLength
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "chunk out of declared bounds"])
            return nil
        }
        // 禁止跳跃偏移制造稀疏空洞文件，确保每字节均经过顺序写入或幂等重传
        guard offset <= session.receivedBytes else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "non-contiguous chunk offset"])
            return nil
        }
        guard let handle = try? FileHandle(forWritingTo: session.tempURL) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot open staging file"])
            return nil
        }
        do {
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            try? handle.close()
            client.sendJSON(status: 500, object: ["ok": false, "error": "seek failed"])
            return nil
        }
        session.isWritingChunk = true
        session.lastActivityAt = Date()
        beginStreamTransferActivity()
        return LANStreamingUploadContext(
            uploadId: uploadId,
            offset: offset,
            expectedBytes: contentLength,
            fileHandle: handle
        )
    }

    internal func completeStreamingUploadChunk(
        _ ctx: LANStreamingUploadContext,
        succeeded: Bool,
        on client: LANConnection
    ) {
        try? ctx.fileHandle.synchronize()
        try? ctx.fileHandle.close()
        endStreamTransferActivity()
        if let session = activeUploads[ctx.uploadId] {
            session.isWritingChunk = false
            session.lastActivityAt = Date()
            if succeeded {
                let receivedEnd = ctx.offset + ctx.writtenBytes
                session.receivedBytes = max(session.receivedBytes, receivedEnd)
            }
        }
        guard succeeded else { return }
        let receivedEnd = ctx.offset + ctx.writtenBytes
        client.sendJSON(status: 200, object: ["ok": true, "received": receivedEnd])
    }

    internal func handleTransferUploadFinish(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        guard let uploadId = req.query["uploadId"], !uploadId.isEmpty else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "missing uploadId"])
            return
        }
        guard let session = activeUploads[uploadId], session.roomID == roomID else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "upload session not found"])
            return
        }
        guard !session.isWritingChunk else {
            client.sendJSON(status: 409, object: ["ok": false, "error": "upload chunk still writing"])
            return
        }
        activeUploads.removeValue(forKey: uploadId)

        let diskSize = ((try? FileManager.default.attributesOfItem(atPath: session.tempURL.path)[.size]) as? NSNumber)?.int64Value ?? -1
        guard diskSize == session.totalBytes, session.receivedBytes == session.totalBytes else {
            try? FileManager.default.removeItem(at: session.tempURL)
            client.sendJSON(status: 400, object: ["ok": false, "error": "incomplete upload byte count"])
            return
        }

        let targetDir = receiveDirectory
        let safeName = session.fileName
        let tempURL = session.tempURL
        let totalBytes = session.totalBytes
        let lastModMs = session.lastModifiedMs
        let receivedCallback = onFileReceivedStorage

        transferIOQueue.async { [weak self] in
            let sha256 = (try? LANFileTransferUtilities.computeFileSHA256Hex(at: tempURL)) ?? ""
            guard let self else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            self.queue.async { [weak self] in
                guard self != nil else { return }
                let finalURL = LANFileTransferUtilities.resolveCollisionSafeURL(in: targetDir, fileName: safeName)
                do {
                    try FileManager.default.moveItem(at: tempURL, to: finalURL)
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    client.sendJSON(status: 500, object: ["ok": false, "error": "failed to finalize file"])
                    return
                }
                if lastModMs > 946_684_800_000 && lastModMs < 4_102_444_800_000 {
                    let modDate = Date(timeIntervalSince1970: Double(lastModMs) / 1000.0)
                    try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: finalURL.path)
                }
                let finalName = finalURL.lastPathComponent
                let info = LANReceivedFileInfo(
                    uploadId: uploadId,
                    fileURL: finalURL,
                    fileName: finalName,
                    size: totalBytes,
                    sha256: sha256,
                    mime: LANFileTransferUtilities.guessMimeType(forFileName: finalName)
                )
                client.sendJSON(
                    status: 200,
                    object: [
                        "ok": true,
                        "fileName": finalName,
                        "size": totalBytes,
                        "sha256": sha256,
                    ]
                )
                if let cb = receivedCallback {
                    DispatchQueue.global(qos: .userInitiated).async {
                        cb(info)
                    }
                }
            }
        }
    }

    internal func handleTransferUploadCancel(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        if let uploadId = req.query["uploadId"],
           let session = activeUploads[uploadId],
           session.roomID == roomID
        {
            activeUploads.removeValue(forKey: uploadId)
            try? FileManager.default.removeItem(at: session.tempURL)
        }
        client.sendJSON(status: 200, object: ["ok": true])
    }

    internal func parseShortcutRequestConfig(_ req: LANHTTPRequest) -> (kind: IOSShortcutKind, roomID: String, authToken: String, config: IOSShortcutConfig)? {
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

    /// 极速准备快捷指令下载票据：
    /// - 命中内存/磁盘缓存时 0ms 直接返回预填版 `.shortcut` 票据；
    /// - 未命中缓存时在后台静默预热签名，仅等待极短窗口（默认 1200ms，可通过 `waitMs` 覆盖），
    ///   超时立即返回 `pending: true` 与 0ms 可用的预签名通用模板路径，绝不让 iPhone 卡在「正在准备快捷指令…」15~30 秒。
    internal func handleShortcutPrepare(_ req: LANHTTPRequest, on client: LANConnection) {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(status: 429, reason: "Too Many Requests", contentType: "text/plain; charset=utf-8", body: Data("too many attempts".utf8), extraHeaders: ["Retry-After": "60"])
            return
        }
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }
        authRateLimiter.reset(ip: ip)

        let kind = parsed.kind
        let config = parsed.config

        // 1) 0ms 缓存直出（内存 + 磁盘持久化缓存）
        if let cached = IOSShortcutGenerator.cachedSignedShortcut(kind: kind, config: config) {
            let ticket = storePreparedShortcutTicket(data: cached, filename: kind.filename)
            client.sendJSON(status: 200, object: [
                "ready": true,
                "cached": true,
                "ticket": ticket,
                "path": "/api/v1/shortcuts/file/\(ticket).shortcut",
                "filename": kind.filename,
            ])
            return
        }

        // 2) 解析可选短等待窗口（默认 1200ms，兼容单元测试传 waitMs=0 或更长超时）
        var waitMs = 1200
        if let rawWait = req.query["waitMs"], let parsedWait = Int(rawWait) {
            waitMs = min(max(parsedWait, 0), 25_000)
        } else if !req.body.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let jsonWait = obj["waitMs"] as? Int
        {
            waitMs = min(max(jsonWait, 0), 25_000)
        }

        let fallbackPath = "/shortcuts/\(kind.filename)"
        guard IOSShortcutGenerator.isSystemSignerAvailable else {
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": false,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
            return
        }

        // 3) 若 waitMs == 0，仅触发后台预热并立刻返回 pending，不阻塞等待也不持有连接
        if waitMs <= 0 {
            IOSShortcutGenerator.prewarmSignedShortcut(kind: kind, config: config)
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": true,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
            return
        }

        // 4) 触发后台非阻塞签名预热（落盘缓存），仅在短窗口内等待；未完成则立即返回通用模板路径零等待
        final class ReplyGate: @unchecked Sendable {
            private let lock = NSLock()
            private var replied = false
            func tryClaim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if replied { return false }
                replied = true
                return true
            }
        }
        let gate = ReplyGate()

        IOSShortcutGenerator.prewarmSignedShortcut(kind: kind, config: config) { [weak self, weak client] signedData in
            guard gate.tryClaim(), let server = self, let client else { return }
            server.queue.async { [weak server, weak client] in
                guard let server, let client else { return }
                if let signedData, !signedData.isEmpty {
                    let ticket = server.storePreparedShortcutTicket(data: signedData, filename: kind.filename)
                    client.sendJSON(status: 200, object: [
                        "ready": true,
                        "cached": false,
                        "ticket": ticket,
                        "path": "/api/v1/shortcuts/file/\(ticket).shortcut",
                        "filename": kind.filename,
                    ])
                } else {
                    client.sendJSON(status: 200, object: [
                        "ready": false,
                        "pending": false,
                        "fallbackPath": fallbackPath,
                        "filename": kind.filename,
                    ])
                }
            }
        }

        queue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak client] in
            guard gate.tryClaim(), let client else { return }
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": true,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
        }
    }

    /// 供 iPhone Safari 下载已预热签名的 `.shortcut` 二进制（支持 HEAD/GET，attachment 头确保 Safari 弹出原生下载而非乱码预览）。
    internal func handleShortcutTicketFile(_ req: LANHTTPRequest, filePart: String, on client: LANConnection) {
        let ticket = filePart.hasSuffix(".shortcut")
            ? String(filePart.dropLast(".shortcut".count))
            : filePart
        pruneExpiredShortcutTickets()
        guard !ticket.isEmpty, let entry = preparedShortcutTickets[ticket] else {
            client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("ticket expired".utf8))
            return
        }
        let headers: [String: String] = [
            "Content-Type": "application/x-apple-shortcut",
            "Content-Length": "\(entry.data.count)",
            "Content-Disposition": "attachment; filename=\"\(entry.filename)\"",
            "Cache-Control": "no-store",
        ]
        if req.method == "HEAD" {
            client.sendHTTPHeadOnly(status: 200, reason: "OK", headers: headers)
            return
        }
        client.sendHTTP(
            status: 200,
            reason: "OK",
            contentType: "application/x-apple-shortcut",
            body: entry.data,
            extraHeaders: [
                "Content-Disposition": "attachment; filename=\"\(entry.filename)\"",
                "Cache-Control": "no-store",
            ]
        )
    }

    internal func storePreparedShortcutTicket(data: Data, filename: String) -> String {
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

    internal func pruneExpiredShortcutTickets() {
        let now = Date()
        preparedShortcutTickets = preparedShortcutTickets.filter { $0.value.expiresAt > now }
    }

    internal func handleShortcutDownload(_ req: LANHTTPRequest, on client: LANConnection) {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(status: 429, reason: "Too Many Requests", contentType: "text/plain; charset=utf-8", body: Data("too many attempts".utf8), extraHeaders: ["Retry-After": "60"])
            return
        }
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }
        authRateLimiter.reset(ip: ip)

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
                        "Content-Disposition": "attachment; filename=\"\(kind.filename)\"",
                        "Cache-Control": "no-store",
                    ]
                )
            }
        }
    }

    private static let shortcutSyncedSentinel = "__ANSHOT_SYNCED__"
    private static let shortcutPushedSentinel = "__ANSHOT_PUSHED__"
    private static let shortcutNoopSentinel = "__ANSHOT_NOOP__"
    private static let shortcutDisabledSentinel = "__ANSHOT_DISABLED__"
    private static let shortcutColdPullWindowMs: Int64 = 10 * 60 * 1000

    internal func handleShortcutSmartSync(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }

        let protocolV2 = (req.query["v"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "2"
        if !allowPlaintextShortcuts {
            let bodyStr = protocolV2 ? Self.shortcutDisabledSentinel : "iOS 快捷指令接入已在 Mac 端关闭"
            client.sendHTTP(
                status: protocolV2 ? 200 : 403,
                reason: protocolV2 ? "OK" : "Forbidden",
                contentType: "text/plain; charset=utf-8",
                body: Data(bodyStr.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": "disabled",
                ]
            )
            return
        }

        let forcePush = (req.query["force"] ?? "").lowercased() == "push"
        let deviceName = req.header("x-device-name") ?? req.query["device"] ?? "iPhone"
        let platform = req.header("x-platform") ?? req.query["platform"] ?? "ios"
        let clientItem = parseShortcutInboundBody(req: req)
        let serverLatest = resolveLatestShortcutSnapshot(roomID: roomID)
        let lastSynced = rooms[roomID]?.lastSyncedFingerprint

        func sendSyncedSentinel(action: String) {
            let sentinelBody: String
            if protocolV2 {
                sentinelBody = (action == "pushed") ? Self.shortcutPushedSentinel : Self.shortcutNoopSentinel
            } else {
                sentinelBody = Self.shortcutSyncedSentinel
            }
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "text/plain; charset=utf-8",
                body: Data(sentinelBody.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": action,
                ]
            )
        }

        func sendPulledSnapshot(_ snap: LANShortcutClipboardSnapshot, precomputedFP: LANShortcutFingerprint? = nil) {
            let fp = precomputedFP ?? Self.computeShortcutFingerprint(contentType: snap.contentType, data: snap.data)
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
                sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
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
            sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
            return
        }

        // 6) 首次同步且 Mac 在最近 10 分钟内刚产生新截图/复制 → 优先拉取 Mac 最新内容，避免手机旧剪贴板反盖 Mac
        let nowMs = Self.epochMsNow()
        if lastSynced == nil, serverLatest.createdAtMs > 0, (nowMs - serverLatest.createdAtMs) <= Self.shortcutColdPullWindowMs {
            sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
            return
        }

        // 7) 手机复制了新内容 → 自动推送到 Mac
        pushClientItem(clientItem)
    }

    internal func handleShortcutPush(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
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

    internal func parseShortcutInboundBody(req: LANHTTPRequest) -> LANShortcutParsedItem? {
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

    internal func persistShortcutInboundItem(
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
            let (saved, changed) = appendEnvelope(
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
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
                notifyLocalHostExternalEnvelopeIfNeeded(roomID: roomID, saved: saved)
            }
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
        let (saved, changed) = appendEnvelope(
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
        if changed {
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            notifyLocalHostExternalEnvelopeIfNeeded(roomID: roomID, saved: saved)
        }
        return saved
    }

    internal func recordLastShortcutPush(roomID: String, fingerprint: LANShortcutFingerprint, envelope: SyncEnvelopeDTO) {
        guard var room = rooms[roomID] else { return }
        room.lastShortcutPush = LANShortcutLastPush(
            fingerprint: fingerprint,
            envelope: envelope,
            updatedAtMs: Self.epochMsNow()
        )
        rooms[roomID] = room
    }

    internal func updateLastSyncedFingerprint(roomID: String, fingerprint: LANShortcutFingerprint) {
        guard var room = rooms[roomID] else { return }
        room.lastSyncedFingerprint = fingerprint
        rooms[roomID] = room
    }

    internal func resolveLatestShortcutSnapshot(roomID: String) -> LANShortcutClipboardSnapshot? {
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

    internal func handleShortcutLatest(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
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

    internal static func computeImageAverageHash(_ data: Data) -> (hash: UInt64, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: 32,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        if width <= 0 { width = cgImage.width }
        if height <= 0 { height = cgImage.height }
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

}
