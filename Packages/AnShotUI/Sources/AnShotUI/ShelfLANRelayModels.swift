//
//  ShelfLANRelayModels.swift
//  AnShotUI
//
//  内置局域网中继内部协议模型、房间状态与分片上传会话结构。
//

import Foundation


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

internal struct LANShortcutParsedItem {
    let contentType: String
    let data: Data
    let text: String?
    let isImage: Bool
    let fingerprint: LANShortcutFingerprint
}

internal struct LANPreparedShortcutTicket {
    let data: Data
    let filename: String
    let expiresAt: Date
}

internal struct LANShortcutLastPush {
    let fingerprint: LANShortcutFingerprint
    let envelope: SyncEnvelopeDTO
    let updatedAtMs: Int64
}

internal struct LANRoomState {
    let roomID: String
    let authToken: String
    var nextSeq: Int64 = 0
    var envelopes: [SyncEnvelopeDTO] = []
    var lastSyncedFingerprint: LANShortcutFingerprint?
    var lastShortcutPush: LANShortcutLastPush?
}

internal struct LANHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    func header(_ lowerName: String) -> String? {
        headers[lowerName.lowercased()]
    }
}

internal struct LANManifestEntry: Decodable {
    let id: String
    let updatedAt: Int64?
    let op: String?
}

internal struct LANWSOutbound: Encodable {
    let type: String
    let seq: Int64?
    let peers: Int?
    let item: SyncEnvelopeDTO?
    let items: [SyncEnvelopeDTO]?
    let ts: Int64?
    var missingIds: [String]? = nil
    var directEndpoints: [String]? = nil
    var lanHostName: String? = nil
    var hostDeviceId: String? = nil
}

internal struct LANItemsResponse: Encodable {
    let seq: Int64
    let peers: Int
    let items: [SyncEnvelopeDTO]
}

internal struct LANWSInbound: Decodable {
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
    let manifest: [LANManifestEntry]?
}

internal struct LANTransferDownloadTicket {
    let roomID: String
    let fileID: String?
    let expiresAt: Date
}

internal struct LANTransferListItemDTO: Encodable {
    let id: String
    let name: String
    let size: Int64
    let isDirectory: Bool
    let fileCount: Int
    let mime: String
    let createdAtMs: Int64
    let downloadTicket: String
}

internal struct LANTransferListResponse: Encodable {
    let ok: Bool
    let chunkSize: Int
    let bundleTicket: String
    let items: [LANTransferListItemDTO]
}

internal final class LANActiveUploadSession {
    let uploadId: String
    let roomID: String
    let fileName: String
    let tempURL: URL
    let totalBytes: Int64
    let lastModifiedMs: Int64
    var receivedBytes: Int64 = 0
    var isWritingChunk: Bool = false
    var lastActivityAt = Date()

    init(
        uploadId: String,
        roomID: String,
        fileName: String,
        tempURL: URL,
        totalBytes: Int64,
        lastModifiedMs: Int64
    ) {
        self.uploadId = uploadId
        self.roomID = roomID
        self.fileName = fileName
        self.tempURL = tempURL
        self.totalBytes = totalBytes
        self.lastModifiedMs = lastModifiedMs
    }
}

internal final class LANStreamingUploadContext {
    let uploadId: String
    let offset: Int64
    let expectedBytes: Int64
    var writtenBytes: Int64 = 0
    let fileHandle: FileHandle

    init(uploadId: String, offset: Int64, expectedBytes: Int64, fileHandle: FileHandle) {
        self.uploadId = uploadId
        self.offset = offset
        self.expectedBytes = expectedBytes
        self.fileHandle = fileHandle
    }
}
