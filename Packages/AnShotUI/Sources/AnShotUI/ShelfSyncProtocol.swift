//
//  ShelfSyncProtocol.swift
//  AnShotUI
//
//  多端同步连接状态与跨端 Wire 协议 DTO 模型。
//

import Foundation

// MARK: - 连接状态与跨端协议载荷

/// 多端同步实时连接状态。
public enum ShelfSyncConnectionState: Equatable, Sendable {
    case disabled
    case unconfigured(String)
    case connecting
    case connected(peers: Int, rttMs: Int?)
    case reconnecting(attempt: Int, reason: String)
    case error(String)

    public var displayText: String {
        switch self {
        case .disabled:
            return "未开启（后台零占用）"
        case .unconfigured(let hint):
            return hint
        case .connecting:
            return "正在建立加密通道…"
        case .connected(let peers, let rttMs):
            if let rttMs {
                return "已连接 · \(peers) 台设备在线 · 延迟 \(rttMs) ms"
            }
            return "已连接 · \(peers) 台设备在线"
        case .reconnecting(let attempt, let reason):
            return "重连中（第 \(attempt) 次）· \(reason)"
        case .error(let message):
            return "连接异常：\(message)"
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 跨端同步明文 JSON 载荷（经 AES-256-GCM 加密后装入 `SyncEnvelopeDTO.payload`）。
public struct SyncedItemPayload: Codable, Sendable, Equatable {
    public var v: Int?
    public var id: String?
    public var kind: String
    public var title: String?
    public var textContent: String?
    public var sourceAppName: String?
    public var colorHex: String?
    public var imageMime: String?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var blobId: String?
    public var contentHash: String?
    public var isPinned: Bool?
    public var isFavorite: Bool?
    public var createdAtMs: Int64?
    public var lastUsedAtMs: Int64?

    public init(
        v: Int? = 1,
        id: String? = nil,
        kind: String,
        title: String? = nil,
        textContent: String? = nil,
        sourceAppName: String? = nil,
        colorHex: String? = nil,
        imageMime: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        blobId: String? = nil,
        contentHash: String? = nil,
        isPinned: Bool? = nil,
        isFavorite: Bool? = nil,
        createdAtMs: Int64? = nil,
        lastUsedAtMs: Int64? = nil
    ) {
        self.v = v
        self.id = id
        self.kind = kind
        self.title = title
        self.textContent = textContent
        self.sourceAppName = sourceAppName
        self.colorHex = colorHex
        self.imageMime = imageMime
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.blobId = blobId
        self.contentHash = contentHash
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.createdAtMs = createdAtMs
        self.lastUsedAtMs = lastUsedAtMs
    }
}

/// 服务端信封 DTO（与 `sync-server/store.go` 的 `SyncEnvelope` 字段 1:1 对齐）。
public struct SyncEnvelopeDTO: Codable, Sendable {
    public var seq: Int64?
    public var id: String
    public var room: String?
    public var originDeviceId: String?
    public var originDeviceName: String?
    public var platform: String?
    public var op: String?
    public var encrypted: Bool
    public var payload: String?
    public var blobId: String?
    public var blobSize: Int64?
    public var contentType: String?
    public var createdAt: Int64?
}

internal struct WSManifestEntryDTO: Codable, Sendable, Equatable {
    let id: String
    let updatedAt: Int64
    let op: String
}

internal struct WSManifestMessageDTO: Encodable, Sendable {
    let type: String
    let manifest: [WSManifestEntryDTO]
}

internal struct WSAnnounceMessageDTO: Encodable, Sendable {
    let type: String
    let lanEndpoints: [String]
}

internal struct WSPeerLanInfoDTO: Decodable, Sendable, Equatable {
    let deviceId: String?
    let deviceName: String?
    let platform: String?
    let endpoints: [String]?
}

internal struct WSServerMessageDTO: Decodable, Sendable {
    let type: String
    let seq: Int64?
    let peers: Int?
    let item: SyncEnvelopeDTO?
    let items: [SyncEnvelopeDTO]?
    let missingIds: [String]?
    let peerLanEndpoints: [WSPeerLanInfoDTO]?
    let ts: Int64?
    let error: String?
    let hostDeviceId: String?
}

internal struct WSPushMessageDTO: Encodable, Sendable {
    let type: String
    let item: SyncEnvelopeDTO
}

internal struct WSControlMessageDTO: Encodable, Sendable {
    let type: String
    let ts: Int64?
    let since: Int64?
}
