//
//  ShelfSyncService+Transfer.swift
//  AnShotUI
//
//  多端同步数据平面：远端信封处理、双活镜像、Manifest 差集对账、快捷指令快照与加密图片 Blob 收发。
//

import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ShelfSyncService {

    internal func handleRemoteEnvelope(
        _ env: SyncEnvelopeDTO,
        allowAutoCopy: Bool,
        channel: TransportChannel,
        sourceServerURLOverride: URL? = nil,
        fromLANMeshPeer: Bool = false
    ) {
        var ignored: [ShelfClipboardItem] = []
        handleRemoteEnvelope(
            env,
            allowAutoCopy: allowAutoCopy,
            channel: channel,
            sourceServerURLOverride: sourceServerURLOverride,
            fromLANMeshPeer: fromLANMeshPeer,
            batchBuffer: &ignored,
            commitImmediately: true
        )
    }

    internal func handleRemoteEnvelope(
        _ env: SyncEnvelopeDTO,
        allowAutoCopy: Bool,
        channel: TransportChannel,
        sourceServerURLOverride: URL? = nil,
        fromLANMeshPeer: Bool = false,
        batchBuffer: inout [ShelfClipboardItem],
        commitImmediately: Bool = false
    ) {
        if !fromLANMeshPeer, let seq = env.seq {
            switch channel {
            case .primary:
                if seq > preferences.lastSyncedSeq { preferences.lastSyncedSeq = seq }
            case .fallback:
                if seq > preferences.fallbackLastSyncedSeq { preferences.fallbackLastSyncedSeq = seq }
            }
        }
        // 严格防自回环：忽略由本机发出的事件。
        if env.originDeviceId == preferences.deviceID {
            return
        }

        let sourceServerURL: URL? = sourceServerURLOverride ?? ((channel == .fallback) ? fallbackServerURL : activeServerURL)
        let sourceAccessKey: String = (sourceServerURLOverride != nil)
            ? ""
            : ((channel == .fallback || activeMode == .selfHosted) ? preferences.serverAccessKey : "")

        if env.op == "delete" {
            let deleteKey = "\(env.id)#delete"
            guard insertSeenKey(deleteKey) else { return }
            let delUUID = Self.stableUUID(for: env.id)
            recordRemoteItemMetadata(uuid: delUUID, rawID: env.id, timestampMs: env.createdAt ?? Self.epochMsNow())
            recordDeletedTombstone(id: delUUID, timestampMs: env.createdAt ?? Self.epochMsNow())
            store?.applyRemoteDeletedItem(id: delUUID)
            bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
            if fromLANMeshPeer {
                if let localURL = activeServerURL, let keys = activeKeys {
                    var forwarded = env
                    forwarded.seq = nil
                    transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
                }
                lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
            } else if lanPeerMesh != nil {
                lanPeerMesh?.broadcastEnvelope(env)
            }
            return
        }

        if !env.encrypted, !preferences.allowPlaintextShortcuts {
            return
        }

        guard let keys = activeKeys, let rawPayload = env.payload, !rawPayload.isEmpty else {
            return
        }

        let payloadData: Data
        if env.encrypted {
            guard let combined = Data(base64Encoded: rawPayload),
                  let plain = try? ShelfSyncCrypto.decrypt(combined, using: keys.aesKey)
            else {
                return
            }
            payloadData = plain
        } else {
            payloadData = Data(rawPayload.utf8)
        }

        // 跨通道语义内容指纹去重（对明文 JSON 做 SHA-256）：
        // - 同毫秒内连续修改置顶/收藏 → 明文不同、指纹不同，绝不误丢更新；
        // - 同一条事件经局域网与自部署双通道到达（seq 与 AES nonce 均不同）→ 明文相同、指纹相同，100% 去重。
        let payloadDigest = SHA256.hash(data: payloadData).prefix(16).map { String(format: "%02x", $0) }.joined()
        let dedupKey = "\(env.id)#\(env.op ?? "upsert")#\(payloadDigest)"
        guard insertSeenKey(dedupKey) else { return }

        guard let payload = try? JSONDecoder().decode(SyncedItemPayload.self, from: payloadData) else {
            return
        }

        let itemUUID = Self.stableUUID(for: env.id)
        let envTs = max(env.createdAt ?? 0, payload.lastUsedAtMs ?? payload.createdAtMs ?? Self.epochMsNow())
        // 粘性墓碑防复活：重连 hello/snapshot 若携带本地已删除条目的旧 upsert，严格拦截并保留墓碑待 reconcile 回补
        if recentDeletedItemTimestamps[itemUUID] != nil {
            return
        }
        recordRemoteItemMetadata(uuid: itemUUID, rawID: env.id, timestampMs: envTs)
        let createdAt = Date(timeIntervalSince1970: Double(payload.createdAtMs ?? env.createdAt ?? Self.epochMsNow()) / 1000.0)
        let lastUsedAt = payload.lastUsedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        let sourceName = payload.sourceAppName ?? env.originDeviceName ?? "远端设备"
        let isPinned = preferences.syncPinnedAndFavorites ? (payload.isPinned ?? false) : false
        let isFavorite = preferences.syncPinnedAndFavorites ? (payload.isFavorite ?? false) : false

        if payload.kind == ClipboardItemKind.image.rawValue || (payload.blobId ?? env.blobId) != nil {
            guard preferences.syncImages,
                  let blobID = payload.blobId ?? env.blobId,
                  !blobID.isEmpty,
                  let serverURL = sourceServerURL
            else { return }

            // 先检查本地是否已有同 ID 或同精确内容哈希的完好图片（如远端仅修改置顶/收藏或历史重放），
            // 命中时直接合并元数据，避免重复下载 Blob 与重复落盘产生孤儿文件。
            if let existing = store?.findMatchingRemoteImageItem(
                id: itemUUID,
                contentHash: payload.contentHash,
                allowPerceptualMatch: false
            ) {
                let resolvedTitle = Self.resolvedRemoteImageTitle(
                    payloadTitle: payload.title,
                    pixelWidth: payload.pixelWidth ?? existing.imagePixelWidth,
                    pixelHeight: payload.pixelHeight ?? existing.imagePixelHeight
                )
                let mergedItem = ShelfClipboardItem(
                    id: existing.id,
                    kind: .image,
                    createdAt: createdAt,
                    lastUsedAt: lastUsedAt,
                    title: resolvedTitle,
                    imagePath: existing.imagePath,
                    imageContentHash: existing.imageContentHash ?? payload.contentHash,
                    imagePerceptualHash: existing.imagePerceptualHash,
                    imagePixelWidth: existing.imagePixelWidth ?? payload.pixelWidth,
                    imagePixelHeight: existing.imagePixelHeight ?? payload.pixelHeight,
                    sourceAppName: sourceName,
                    isPinned: isPinned,
                    isFavorite: isFavorite
                )
                if commitImmediately {
                    store?.applyRemoteSyncedItem(mergedItem, copyToPasteboard: allowAutoCopy)
                } else {
                    batchBuffer.append(mergedItem)
                }
                // 仅元数据变化（如置顶/收藏）：若目标通道已有同一 blobID 则直接转发轻量信封，避免重复读盘/加密/上传整张大图。
                let targetAlreadyHasBlob: Bool = {
                    switch channel {
                    case .primary:
                        return uploadedFallbackBlobByItemID[existing.id]?.blobId == blobID
                    case .fallback:
                        return uploadedBlobByItemID[existing.id]?.blobId == blobID
                    }
                }()
                if targetAlreadyHasBlob {
                    bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
                } else if let existingPath = existing.imagePath {
                    let pathURL = URL(fileURLWithPath: existingPath)
                    let gen = sessionGeneration
                    Task.detached(priority: .utility) { [weak self] in
                        guard let plainData = try? Data(contentsOf: pathURL) else { return }
                        await MainActor.run { [weak self] in
                            guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                            self.bridgeImageEnvelopeToOtherChannelIfHybrid(
                                env,
                                plainImageData: plainData,
                                blobID: blobID,
                                from: channel,
                                keys: keys
                            )
                        }
                    }
                }
                if fromLANMeshPeer {
                    if let localURL = activeServerURL {
                        var forwarded = env
                        forwarded.seq = nil
                        transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
                    }
                    lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
                } else if lanPeerMesh != nil {
                    lanPeerMesh?.broadcastEnvelope(env)
                }
                return
            }

            guard !downloadingBlobIDs.contains(blobID) else { return }
            downloadingBlobIDs.insert(blobID)
            let encrypted = env.encrypted
            let mime = payload.imageMime ?? env.contentType ?? "image/jpeg"
            let ext = mime.contains("png") ? "png" : "jpg"
            let originID = env.originDeviceId ?? ""
            let lanRaceURLs: [URL] = (sourceServerURLOverride == nil && !originID.isEmpty)
                ? Array((peerLanEndpointsByDeviceID[originID] ?? []).prefix(2))
                : []
            let gen = sessionGeneration

            Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.downloadingBlobIDs.remove(blobID)
                    }
                }
                let (sharedSession, localRelay) = await MainActor.run {
                    (self?.urlSession, self?.lanRelayServer)
                }
                // Tier 0: 后台读取本机局域网中继缓存（0ms，不阻塞 MainActor）
                var downloaded: Data? = await Task.detached(priority: .utility) {
                    guard let cached = localRelay?.readLocalEncryptedBlob(roomID: keys.roomID, blobID: blobID) else {
                        return nil
                    }
                    return encrypted ? (try? ShelfSyncCrypto.decrypt(cached, using: keys.aesKey)) : cached
                }.value

                // Tier 1: 同 Wi-Fi 大图直拉竞速（必须先过 /healthz HMAC roomProof 验签，严防向陌生同网段泄露 authToken）
                if downloaded == nil, !lanRaceURLs.isEmpty {
                    downloaded = await self?.raceVerifiedLANBlobDownload(
                        candidateURLs: lanRaceURLs,
                        expectedDeviceID: originID,
                        blobID: blobID,
                        encrypted: encrypted,
                        keys: keys
                    )
                }
                // Tier 2: 中心服务器/来源节点兜底下载
                if downloaded == nil {
                    downloaded = await Self.downloadAndDecryptBlob(
                        blobID: blobID,
                        encrypted: encrypted,
                        serverURL: serverURL,
                        keys: keys,
                        accessKey: sourceAccessKey,
                        timeout: 30,
                        session: sharedSession
                    )
                }
                guard let self, self.isRunning, self.sessionGeneration == gen, let imageData = downloaded, let store = self.store else { return }
                let fp = await Task.detached(priority: .utility) {
                    ClipboardHistoryStore.computeImageFingerprint(data: imageData)
                }.value
                guard self.isRunning, self.sessionGeneration == gen else { return }
                let pixelW = (payload.pixelWidth ?? 0) > 0 ? payload.pixelWidth! : fp.pixelWidth
                let pixelH = (payload.pixelHeight ?? 0) > 0 ? payload.pixelHeight! : fp.pixelHeight
                let resolvedTitle = Self.resolvedRemoteImageTitle(
                    payloadTitle: payload.title,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH
                )

                // 落盘前先基于下载字节的 SHA-256 与严格感知哈希查重（拦截 PNG↔JPEG 跨端重编码回环）。
                let existingMatch = store.findMatchingRemoteImageItem(
                    id: itemUUID,
                    contentHash: payload.contentHash,
                    perceptualHash: nil,
                    allowPerceptualMatch: false
                ) ?? store.findMatchingRemoteImageItem(
                    id: itemUUID,
                    contentHash: fp.sha256,
                    perceptualHash: fp.perceptualHash,
                    pixelWidth: pixelW > 0 ? pixelW : nil,
                    pixelHeight: pixelH > 0 ? pixelH : nil,
                    allowPerceptualMatch: true
                )

                let localURL: URL
                let targetItemID: UUID
                let targetHash: String?
                let targetPerceptualHash: UInt64?
                let finalTitle: String
                let finalSourceName: String
                if let existingMatch, let existingPath = existingMatch.imagePath {
                    localURL = URL(fileURLWithPath: existingPath)
                    targetItemID = existingMatch.id
                    targetHash = existingMatch.imageContentHash ?? fp.sha256
                    targetPerceptualHash = existingMatch.imagePerceptualHash ?? fp.perceptualHash
                    finalTitle = ShelfClipboardItem.isGeneratedUUIDImageTitle(existingMatch.title)
                        ? resolvedTitle
                        : existingMatch.title
                    finalSourceName = (existingMatch.sourceAppName?.isEmpty == false)
                        ? existingMatch.sourceAppName!
                        : sourceName
                } else {
                    guard let savedURL = store.storeRemoteImageData(imageData, fileExtension: ext) else { return }
                    localURL = savedURL
                    targetItemID = itemUUID
                    targetHash = fp.sha256
                    targetPerceptualHash = fp.perceptualHash
                    finalTitle = resolvedTitle
                    finalSourceName = sourceName
                }

                let item = ShelfClipboardItem(
                    id: targetItemID,
                    kind: .image,
                    createdAt: createdAt,
                    lastUsedAt: lastUsedAt,
                    title: finalTitle,
                    imagePath: localURL.path,
                    imageContentHash: targetHash,
                    imagePerceptualHash: targetPerceptualHash,
                    imagePixelWidth: pixelW > 0 ? pixelW : nil,
                    imagePixelHeight: pixelH > 0 ? pixelH : nil,
                    sourceAppName: finalSourceName,
                    isPinned: isPinned,
                    isFavorite: isFavorite
                )
                store.applyRemoteSyncedItem(item, copyToPasteboard: allowAutoCopy)
                let isFromShortcut = (env.originDeviceId ?? "").hasPrefix("shortcut-")
                if self.preferences.allowPlaintextShortcuts {
                    let ts = Int64(createdAt.timeIntervalSince1970 * 1000)
                    let maxBytes = self.preferences.maxSyncImageMB * 1024 * 1024
                    self.latestShortcutSnapshotBox.setImageFile(url: localURL, maxBytes: maxBytes, createdAtMs: ts)
                    if !isFromShortcut, let remoteURL = self.selfHostedShortcutTargetURL() {
                        self.publishShortcutSnapshotToSelfHosted(
                            contentType: mime,
                            data: imageData,
                            serverURL: remoteURL,
                            keys: keys,
                            accessKey: self.preferences.serverAccessKey
                        )
                    }
                }
                // 双活桥接：把手机通过单通道发来的图片同步镜像到另一通道，确保切网后历史记录完整。
                self.bridgeImageEnvelopeToOtherChannelIfHybrid(env, plainImageData: imageData, blobID: blobID, from: channel, keys: keys)
                if fromLANMeshPeer {
                    if let localURL = self.activeServerURL {
                        self.mirrorImageToLocalRelayIfFromMesh(env, plainImageData: imageData, blobID: blobID, localURL: localURL, keys: keys)
                    }
                    if let mesh = self.lanPeerMesh, !mesh.connectedOutboundDeviceIDs.isEmpty {
                        let enc = await Task.detached(priority: .utility) {
                            try? ShelfSyncCrypto.encrypt(imageData, using: keys.aesKey)
                        }.value
                        if let enc, self.isRunning, self.sessionGeneration == gen {
                            mesh.broadcastImageEnvelope(env, encryptedBlobData: enc, blobID: blobID, excludePeerBaseURL: sourceServerURLOverride)
                        }
                    }
                } else if let mesh = self.lanPeerMesh, !mesh.connectedOutboundDeviceIDs.isEmpty {
                    let enc = await Task.detached(priority: .utility) {
                        try? ShelfSyncCrypto.encrypt(imageData, using: keys.aesKey)
                    }.value
                    if let enc, self.isRunning, self.sessionGeneration == gen {
                        mesh.broadcastImageEnvelope(env, encryptedBlobData: enc, blobID: blobID)
                    }
                }
            }
            return
        }

        let rawText = payload.textContent ?? payload.title ?? ""
        let normalizedText = ShelfClipboardItem.normalizedText(rawText)
        guard !normalizedText.isEmpty else { return }

        // 与本地 addText 保持完全一致的分类口径，避免 iOS 快捷指令或 Android 推来的链接/色值被记成普通 text 造成双份重复。
        let requestedKind = ClipboardItemKind(rawValue: payload.kind) ?? .text
        let resolvedKind: ClipboardItemKind
        let resolvedText: String
        let resolvedTitle: String
        let resolvedColorHex: String?
        if requestedKind == .note {
            resolvedKind = .note
            resolvedText = normalizedText
            resolvedTitle = (payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? payload.title!.trimmingCharacters(in: .whitespacesAndNewlines)
                : ShelfClipboardItem.previewTitle(for: normalizedText, maxLength: 60)
            resolvedColorHex = nil
        } else if let color = ClipboardColorParser.parse(normalizedText) {
            resolvedKind = .color
            resolvedText = normalizedText
            resolvedTitle = color.hex
            resolvedColorHex = color.hex
        } else if let link = ClipboardTextClassifier.linkMatch(in: normalizedText) {
            resolvedKind = .link
            resolvedText = link.absoluteString
            resolvedTitle = link.domain
            resolvedColorHex = nil
        } else {
            resolvedKind = .text
            resolvedText = normalizedText
            resolvedTitle = (payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? ShelfClipboardItem.previewTitle(for: payload.title!, maxLength: ClipboardHistoryStore.maximumPreviewLength)
                : ShelfClipboardItem.previewTitle(for: normalizedText, maxLength: ClipboardHistoryStore.maximumPreviewLength)
            resolvedColorHex = nil
        }

        let item = ShelfClipboardItem(
            id: itemUUID,
            kind: resolvedKind,
            createdAt: createdAt,
            lastUsedAt: lastUsedAt,
            title: resolvedTitle,
            textContent: resolvedText,
            colorHex: resolvedColorHex,
            sourceAppName: sourceName,
            isPinned: isPinned,
            isFavorite: isFavorite
        )
        if commitImmediately {
            store?.applyRemoteSyncedItem(item, copyToPasteboard: allowAutoCopy)
        } else {
            batchBuffer.append(item)
        }
        bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
        if fromLANMeshPeer {
            if let localURL = activeServerURL {
                var forwarded = env
                forwarded.seq = nil
                transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
            }
            lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
        } else if lanPeerMesh != nil {
            lanPeerMesh?.broadcastEnvelope(env)
        }

        let isFromShortcut = (env.originDeviceId ?? "").hasPrefix("shortcut-")
        if preferences.allowPlaintextShortcuts, let srvURL = selfHostedShortcutTargetURL() ?? activeServerURL {
            let ts = Int64(createdAt.timeIntervalSince1970 * 1000)
            let data = Data(resolvedText.utf8)
            if isFromShortcut {
                latestShortcutSnapshotBox.set(
                    LANShortcutClipboardSnapshot(contentType: "text/plain; charset=utf-8", data: data, createdAtMs: ts)
                )
            } else {
                recordAndPublishShortcutSnapshot(
                    contentType: "text/plain; charset=utf-8",
                    data: data,
                    createdAtMs: ts,
                    serverURL: srvURL,
                    keys: keys,
                    accessKey: preferences.serverAccessKey
                )
            }
        }
    }

    internal func selfHostedShortcutTargetURL() -> URL? {
        switch activeMode {
        case .selfHosted:
            return activeServerURL
        case .lanWithSelfHosted:
            return fallbackServerURL
        case .lan, .lanWithTailscale, .none:
            return nil
        }
    }

    /// 双活模式跨通道透传文本/删除信封（保留原始 originDeviceId 防回环；断网兜底期间跳过死服务器避免积压超时请求）。
    internal func bridgeEnvelopeToOtherChannelIfHybrid(_ env: SyncEnvelopeDTO, from source: TransportChannel) {
        guard activeMode == .lanWithSelfHosted, let keys = activeKeys else { return }
        var forwarded = env
        forwarded.seq = nil
        switch source {
        case .primary:
            if fallbackConnected, let fbURL = fallbackServerURL {
                transmitEnvelopeToFallback(forwarded, serverURL: fbURL, keys: keys, accessKey: preferences.serverAccessKey)
            }
        case .fallback:
            if let lanURL = activeServerURL {
                transmitEnvelopeToPrimary(forwarded, serverURL: lanURL, keys: keys, accessKey: "")
            }
        }
    }

    /// 双活模式跨通道镜像图片 Blob + 信封（确保手机从 Wi-Fi 切 5G 或反之历史图均可见；断网兜底期间跳过死服务器）。
    internal func bridgeImageEnvelopeToOtherChannelIfHybrid(
        _ env: SyncEnvelopeDTO,
        plainImageData: Data,
        blobID: String,
        from source: TransportChannel,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        guard activeMode == .lanWithSelfHosted else { return }
        let targetURL: URL?
        let targetAccessKey: String
        switch source {
        case .primary:
            guard fallbackConnected else { return }
            targetURL = fallbackServerURL
            targetAccessKey = preferences.serverAccessKey
        case .fallback:
            targetURL = activeServerURL
            targetAccessKey = ""
        }
        guard let dstURL = targetURL else { return }
        var forwarded = env
        forwarded.seq = nil
        let sharedSession = urlSession
        let targetLocalRelay: ShelfLANRelayServer? = (source == .fallback) ? directLocalRelay : nil
        Task.detached(priority: .utility) { [weak self] in
            let uploadBytes: Data
            if forwarded.encrypted {
                guard let enc = try? ShelfSyncCrypto.encrypt(plainImageData, using: keys.aesKey) else { return }
                uploadBytes = enc
            } else {
                uploadBytes = plainImageData
            }
            let ok = await Self.uploadEncryptedBlobBytes(
                uploadBytes,
                blobID: blobID,
                serverURL: dstURL,
                keys: keys,
                accessKey: targetAccessKey,
                session: sharedSession,
                localRelay: targetLocalRelay
            )
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                switch source {
                case .primary:
                    self.transmitEnvelopeToFallback(forwarded, serverURL: dstURL, keys: keys, accessKey: targetAccessKey)
                case .fallback:
                    self.transmitEnvelopeToPrimary(forwarded, serverURL: dstURL, keys: keys, accessKey: targetAccessKey)
                }
            }
        }
    }

    /// 同步启动时从暂存坞最新一条预热 iOS 快捷指令快照（图片仅登记路径引用，冷启动零读盘零解码）。
    internal func seedLatestShortcutSnapshotFromStore() {
        guard preferences.allowPlaintextShortcuts, let latest = store?.items.first else {
            latestShortcutSnapshotBox.set(nil)
            return
        }
        let ts = Int64(latest.lastActivityAt.timeIntervalSince1970 * 1000)
        if latest.kind == .image, preferences.syncImages, let path = latest.imagePath, !path.isEmpty {
            let maxBytes = preferences.maxSyncImageMB * 1024 * 1024
            latestShortcutSnapshotBox.setImageFile(
                url: URL(fileURLWithPath: path),
                maxBytes: maxBytes,
                createdAtMs: ts
            )
        } else if latest.kind != .file {
            let text = latest.textContent ?? latest.title
            if !text.isEmpty {
                latestShortcutSnapshotBox.set(
                    LANShortcutClipboardSnapshot(contentType: "text/plain; charset=utf-8", data: Data(text.utf8), createdAtMs: ts)
                )
            }
        }
    }

    /// 建连自部署服务器或刚打开快捷指令开关后，将本机暂存坞最新一条静默预热到服务端 `/api/v1/shortcuts/latest`，
    /// 避免 iPhone 首次执行快捷指令时服务端热槽为空而无反应。
    internal func publishSeededShortcutSnapshotToSelfHostedIfNeeded() {
        guard isRunning,
              preferences.allowPlaintextShortcuts,
              let keys = activeKeys,
              let remoteURL = selfHostedShortcutTargetURL()
        else { return }
        if activeMode == .lanWithSelfHosted, !fallbackConnected { return }
        if latestShortcutSnapshotBox.get() == nil {
            seedLatestShortcutSnapshotFromStore()
        }
        let box = latestShortcutSnapshotBox
        let accessKey = preferences.serverAccessKey
        Task.detached(priority: .utility) { [weak self] in
            guard let snap = box.get(), !snap.data.isEmpty else { return }
            await MainActor.run { [weak self] in
                self?.publishShortcutSnapshotToSelfHosted(
                    contentType: snap.contentType,
                    data: snap.data,
                    serverURL: remoteURL,
                    keys: keys,
                    accessKey: accessKey
                )
            }
        }
    }

    /// 记录最新快捷指令快照（局域网直接读本机内存；自部署模式顺手更新服务端纯内存热槽）。
    internal func recordAndPublishShortcutSnapshot(
        contentType: String,
        data: Data,
        createdAtMs: Int64,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard !data.isEmpty else { return }
        latestShortcutSnapshotBox.set(
            LANShortcutClipboardSnapshot(contentType: contentType, data: data, createdAtMs: createdAtMs)
        )
        guard let remoteURL = selfHostedShortcutTargetURL() else { return }
        publishShortcutSnapshotToSelfHosted(
            contentType: contentType,
            data: data,
            serverURL: remoteURL,
            keys: keys,
            accessKey: accessKey
        )
    }

    internal func publishShortcutSnapshotToSelfHosted(
        contentType: String,
        data: Data,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard activeMode?.usesSelfHostedServer == true, !data.isEmpty else { return }
        if activeMode == .lanWithSelfHosted, !fallbackConnected { return }
        let endpoint = serverURL.appendingPathComponent("api/v1/shortcuts/latest")
        let sharedSession = urlSession
        Task.detached(priority: .utility) {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "PUT"
            req.timeoutInterval = 12
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            req.httpBody = data
            let tempSession = sharedSession == nil ? Self.makeEphemeralSession(timeout: 12) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            _ = try? await session.data(for: req)
        }
    }

    internal func makeEncryptedEnvelope(
        itemID: String,
        payload: SyncedItemPayload,
        blobID: String?,
        blobSize: Int64?,
        contentType: String?,
        keys: ShelfSyncCrypto.DerivedKeys,
        deviceID: String,
        deviceName: String,
        createdAtMs: Int64? = nil
    ) -> SyncEnvelopeDTO? {
        guard let plain = try? JSONEncoder().encode(payload),
              let combined = try? ShelfSyncCrypto.encrypt(plain, using: keys.aesKey)
        else { return nil }
        let stamp = createdAtMs ?? max(payload.lastUsedAtMs ?? 0, Self.epochMsNow())
        recordRemoteItemMetadata(uuid: Self.stableUUID(for: itemID), rawID: itemID, timestampMs: stamp)
        return SyncEnvelopeDTO(
            seq: nil,
            id: itemID,
            room: keys.roomID,
            originDeviceId: deviceID,
            originDeviceName: deviceName,
            platform: "macos",
            op: "upsert",
            encrypted: true,
            payload: combined.base64EncodedString(),
            blobId: blobID,
            blobSize: blobSize,
            contentType: contentType,
            createdAt: stamp
        )
    }

    internal func mirrorImageToLocalRelayIfFromMesh(
        _ env: SyncEnvelopeDTO,
        plainImageData: Data,
        blobID: String,
        localURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        var forwarded = env
        forwarded.seq = nil
        let sharedSession = urlSession
        let localRelay = directLocalRelay
        Task.detached(priority: .utility) { [weak self] in
            let uploadBytes: Data
            if forwarded.encrypted {
                guard let enc = try? ShelfSyncCrypto.encrypt(plainImageData, using: keys.aesKey) else { return }
                uploadBytes = enc
            } else {
                uploadBytes = plainImageData
            }
            let ok = await Self.uploadEncryptedBlobBytes(
                uploadBytes,
                blobID: blobID,
                serverURL: localURL,
                keys: keys,
                accessKey: "",
                session: sharedSession,
                localRelay: localRelay
            )
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                self.transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
            }
        }
    }

    internal func encryptAndTransmit(
        itemID: String,
        payload: SyncedItemPayload,
        blobID: String?,
        blobSize: Int64?,
        contentType: String?,
        keys: ShelfSyncCrypto.DerivedKeys,
        deviceID: String,
        deviceName: String,
        serverURL: URL,
        accessKey: String,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true,
        createdAtMs: Int64? = nil
    ) {
        guard let env = makeEncryptedEnvelope(
            itemID: itemID,
            payload: payload,
            blobID: blobID,
            blobSize: blobSize,
            contentType: contentType,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            createdAtMs: createdAtMs
        ) else { return }
        transmitEnvelope(
            env,
            serverURL: serverURL,
            keys: keys,
            accessKey: accessKey,
            mirrorToFallback: mirrorToFallback,
            mirrorToLANMesh: mirrorToLANMesh
        )
    }

    internal func transmitEnvelope(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true
    ) {
        let primaryKey = (activeMode == .selfHosted) ? accessKey : ""
        if activeServerURL != nil {
            transmitEnvelopeToPrimary(env, serverURL: serverURL, keys: keys, accessKey: primaryKey)
        }
        if mirrorToFallback, activeMode == .lanWithSelfHosted, fallbackConnected, let fbURL = fallbackServerURL {
            transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
        }
        if mirrorToLANMesh, lanPeerMesh != nil {
            lanPeerMesh?.broadcastEnvelope(env)
        }
    }

    internal func transmitEnvelopeToPrimary(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        if let relay = directLocalRelay {
            relay.publishLocalEnvelope(roomID: keys.roomID, envelope: env)
            lastSyncDate = Date()
            return
        }
        let sent = primaryWSClient.sendEncodable(WSPushMessageDTO(type: "push", item: env)) { [weak self] error in
            if error != nil {
                Task { @MainActor [weak self] in
                    self?.fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
                }
            }
        }
        if !sent {
            fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
        }
    }

    internal func transmitEnvelopeToFallback(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        let sent = fallbackWSClient.sendEncodable(WSPushMessageDTO(type: "push", item: env)) { [weak self] error in
            if error != nil {
                Task { @MainActor [weak self] in
                    self?.fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
                }
            }
        }
        if !sent {
            fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
        }
    }

    internal func fallbackHTTPPush(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard let body = try? JSONEncoder().encode(env) else { return }
        let sharedSession = urlSession
        Task.detached(priority: .utility) {
            let tempSession = sharedSession == nil ? Self.makeEphemeralSession(timeout: 15) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            var req = URLRequest(url: serverURL.appendingPathComponent("api/v1/items"))
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            _ = try? await session.data(for: req)
        }
    }

    internal func sendControlMessage(_ msg: WSControlMessageDTO) {
        primaryWSClient.sendEncodable(msg)
    }

    internal func sendFallbackControlMessage(_ msg: WSControlMessageDTO) {
        fallbackWSClient.sendEncodable(msg)
    }

    // MARK: 无游标 Manifest 差集对账 & 局域网端点通告（跨切网/断网恢复零丢失 + 同 Wi-Fi 大图直拉）

    internal enum ReconcileTarget {
        case primary
        case fallback
        case lanMeshPeer(URL)
    }

    internal func recordDeletedTombstone(id: UUID, timestampMs: Int64) {
        recentDeletedItemTimestamps[id] = max(recentDeletedItemTimestamps[id] ?? 0, timestampMs)
        syncedTimestampByUUID[id] = max(syncedTimestampByUUID[id] ?? 0, timestampMs)
        if recentDeletedItemTimestamps.count > 128 {
            let sorted = recentDeletedItemTimestamps.sorted { $0.value < $1.value }
            for (oldKey, _) in sorted.prefix(recentDeletedItemTimestamps.count - 96) {
                recentDeletedItemTimestamps.removeValue(forKey: oldKey)
            }
        }
    }

    internal func recordRemoteItemMetadata(uuid: UUID, rawID: String, timestampMs: Int64) {
        if !rawID.isEmpty {
            rawRemoteIDByUUID[uuid] = rawID
        }
        if timestampMs > 0 {
            syncedTimestampByUUID[uuid] = max(syncedTimestampByUUID[uuid] ?? 0, timestampMs)
        }
        guard rawRemoteIDByUUID.count > 256 || syncedTimestampByUUID.count > 256 else {
            return
        }
        var protectedIDs = Set<UUID>((store?.items ?? []).map(\.id))
        protectedIDs.formUnion(recentDeletedItemTimestamps.keys)
        protectedIDs.insert(uuid)
        if rawRemoteIDByUUID.count > 256 {
            let removable = rawRemoteIDByUUID.keys.filter { !protectedIDs.contains($0) }
            for k in removable.prefix(max(0, rawRemoteIDByUUID.count - 192)) {
                rawRemoteIDByUUID.removeValue(forKey: k)
            }
        }
        if syncedTimestampByUUID.count > 256 {
            let removable = syncedTimestampByUUID
                .filter { !protectedIDs.contains($0.key) }
                .sorted { $0.value < $1.value }
            for (k, _) in removable.prefix(max(0, syncedTimestampByUUID.count - 192)) {
                syncedTimestampByUUID.removeValue(forKey: k)
            }
        }
    }

    internal func buildLocalManifest() -> [WSManifestEntryDTO] {
        var entries: [WSManifestEntryDTO] = []
        var activeUUIDs = Set<UUID>()
        if let items = store?.items {
            for item in items.prefix(64) {
                if item.kind == .file { continue }
                if item.kind == .image, !preferences.syncImages { continue }
                activeUUIDs.insert(item.id)
                let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString
                let localTs = Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
                let ts = max(localTs, syncedTimestampByUUID[item.id] ?? 0)
                entries.append(WSManifestEntryDTO(id: wireID, updatedAt: ts, op: "upsert"))
            }
        }
        // 删除墓碑按时间倒序且放在清单前部（最多 32 条最近删除），防止被活跃条目挤出 64 条回补上限
        let sortedTombstones = recentDeletedItemTimestamps
            .filter { !activeUUIDs.contains($0.key) }
            .sorted { $0.value > $1.value }
            .prefix(32)
        var tombstoneEntries: [WSManifestEntryDTO] = []
        for (delUUID, delTs) in sortedTombstones {
            let wireID = rawRemoteIDByUUID[delUUID] ?? delUUID.uuidString
            tombstoneEntries.append(WSManifestEntryDTO(id: wireID, updatedAt: delTs, op: "delete"))
        }
        return tombstoneEntries + entries
    }

    internal func sendManifestMessage(channel: TransportChannel) {
        let entries = buildLocalManifest()
        let msg = WSManifestMessageDTO(type: "manifest", manifest: entries)
        switch channel {
        case .primary:
            primaryWSClient.sendEncodable(msg)
        case .fallback:
            fallbackWSClient.sendEncodable(msg)
        }
    }

    internal func collectAnnounceableLANEndpoints() -> [String] {
        guard activeLANPort > 0, lanRelayServer?.isRunning == true else { return [] }
        let ifaces = ShelfLANNetworkInspector.detectLocalIPv4Interfaces()
        var urls: [String] = []
        for iface in ifaces {
            let ip = iface.ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ip.isEmpty else { continue }
            let urlStr = "http://\(ip):\(activeLANPort)"
            if !urls.contains(urlStr) {
                urls.append(urlStr)
            }
            if urls.count >= 4 { break }
        }
        return urls
    }

    internal func announceLocalLANEndpointsToServer() {
        guard isRunning, activeMode == .lanWithSelfHosted,
              fallbackWSClient.isTaskRunning
        else { return }
        let endpoints = collectAnnounceableLANEndpoints()
        let msg = WSAnnounceMessageDTO(type: "announce", lanEndpoints: endpoints)
        fallbackWSClient.sendEncodable(msg)
    }

    internal func updatePeerLANEndpoints(from infos: [WSPeerLanInfoDTO]) {
        var next: [String: [URL]] = [:]
        for info in infos {
            guard let devID = info.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !devID.isEmpty,
                  devID != preferences.deviceID,
                  let rawEndpoints = info.endpoints
            else { continue }
            var urls: [URL] = []
            for raw in rawEndpoints.prefix(6) {
                let norm = ShelfSyncCrypto.normalizeServerURLString(raw)
                guard let comps = URLComponents(string: norm),
                      comps.scheme?.lowercased() == "http",
                      comps.user == nil,
                      (comps.path.isEmpty || comps.path == "/"),
                      comps.query == nil,
                      comps.fragment == nil,
                      let port = comps.port, (1...65535).contains(port),
                      let host = comps.host,
                      ShelfLANNetworkInspector.isPrivateLANIPv4(host),
                      let url = comps.url
                else { continue }
                if !urls.contains(url) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                next[devID] = urls
            }
        }
        peerLanEndpointsByDeviceID = next
    }

    /// 零泄露同 Wi-Fi 大图竞速：先并发完成 `/healthz?room=...&nonce=...` HMAC `roomProof` + `deviceId` 验签，
    /// 验签通过后才发带 `Authorization` 的直拉请求，杜绝跨同名私网段向陌生主机泄露房间密钥。
    internal func raceVerifiedLANBlobDownload(
        candidateURLs: [URL],
        expectedDeviceID: String,
        blobID: String,
        encrypted: Bool,
        keys: ShelfSyncCrypto.DerivedKeys
    ) async -> Data? {
        guard !candidateURLs.isEmpty else { return nil }
        let now = Date()
        let cacheTTL: TimeInterval = 90
        var cachedResults: [URL: Bool] = [:]
        for url in candidateURLs {
            let cacheKey = "\(expectedDeviceID)|\(url.absoluteString)"
            if let entry = verifiedPeerLANBlobCache[cacheKey], now.timeIntervalSince(entry.verifiedAt) < cacheTTL {
                cachedResults[url] = entry.ok
            }
        }
        let immutableCached = cachedResults
        let result: (data: Data?, probed: [(URL, Bool)]) = await Task.detached(priority: .utility) {
            await withTaskGroup(of: (URL, Bool, Data?).self) { group in
                for url in candidateURLs {
                    group.addTask {
                        let verified: Bool
                        if let cached = immutableCached[url] {
                            verified = cached
                        } else {
                            verified = await Self.verifyPeerLANRoomProof(
                                baseURL: url,
                                expectedDeviceID: expectedDeviceID,
                                keys: keys,
                                timeout: 0.35
                            )
                        }
                        guard verified else {
                            return (url, false, nil)
                        }
                        let data = await Self.downloadAndDecryptBlob(
                            blobID: blobID,
                            encrypted: encrypted,
                            serverURL: url,
                            keys: keys,
                            accessKey: "",
                            timeout: 1.5,
                            session: nil
                        )
                        return (url, true, data)
                    }
                }
                var probedList: [(URL, Bool)] = []
                for await (url, verified, data) in group {
                    if immutableCached[url] == nil {
                        probedList.append((url, verified))
                    }
                    if let data {
                        group.cancelAll()
                        return (data, probedList)
                    }
                }
                return (nil, probedList)
            }
        }.value
        let stampedAt = Date()
        for (url, ok) in result.probed {
            verifiedPeerLANBlobCache["\(expectedDeviceID)|\(url.absoluteString)"] = (stampedAt, ok)
        }
        if verifiedPeerLANBlobCache.count > 64 {
            verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
        }
        return result.data
    }

    internal nonisolated static func verifyPeerLANRoomProof(
        baseURL: URL,
        expectedDeviceID: String,
        keys: ShelfSyncCrypto.DerivedKeys,
        timeout: TimeInterval
    ) async -> Bool {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("healthz"), resolvingAgainstBaseURL: false) else {
            return false
        }
        comps.queryItems = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "nonce", value: nonce),
        ]
        guard let url = comps.url else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let tempSession = makeEphemeralSession(timeout: timeout)
        defer { tempSession.invalidateAndCancel() }
        guard let (data, resp) = try? await tempSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              let proof = obj["roomProof"] as? String,
              !proof.isEmpty
        else {
            return false
        }
        let remoteDevID = (obj["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !expectedDeviceID.isEmpty && !remoteDevID.isEmpty && remoteDevID != expectedDeviceID {
            return false
        }
        let expected = ShelfLANRelayServer.computeDiscoveryProof(
            roomID: keys.roomID,
            authToken: keys.authToken,
            nonce: nonce
        )
        return proof.lowercased() == expected.lowercased()
    }

    internal func handleReconcileMissingIDs(_ missingIDs: [String], target: ReconcileTarget) {
        guard isRunning, let keys = activeKeys else { return }
        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024
        let accessKey = preferences.serverAccessKey

        var imagesToUpload: [(item: ShelfClipboardItem, wireID: String, updatedAtMs: Int64)] = []
        let itemsByUUID: [UUID: ShelfClipboardItem] = Dictionary(
            (store?.items ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for rawID in missingIDs.prefix(64) {
            let uuid = Self.stableUUID(for: rawID)
            if let item = itemsByUUID[uuid] {
                if item.kind == .file { continue }
                let wireID = rawRemoteIDByUUID[uuid] ?? rawID
                let updatedAtMs = max(
                    Int64(item.lastActivityAt.timeIntervalSince1970 * 1000),
                    syncedTimestampByUUID[uuid] ?? 0
                )
                if item.kind == .image {
                    guard preferences.syncImages, imagesToUpload.count < 6 else { continue }
                    imagesToUpload.append((item, wireID, updatedAtMs))
                    continue
                }
                let textValue = ShelfClipboardItem.normalizedText(item.textContent ?? item.title)
                guard !textValue.isEmpty else { continue }
                let textHash = SHA256.hash(data: Data(("text:" + textValue).utf8))
                    .map { String(format: "%02x", $0) }
                    .joined()
                let payload = SyncedItemPayload(
                    v: 1,
                    id: wireID,
                    kind: item.kind.rawValue,
                    title: item.displayTitle,
                    textContent: textValue,
                    sourceAppName: item.sourceAppName ?? deviceName,
                    colorHex: item.colorHex,
                    imageMime: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    blobId: nil,
                    contentHash: textHash,
                    isPinned: syncPinFav ? item.isPinned : false,
                    isFavorite: syncPinFav ? item.isFavorite : false,
                    createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
                    lastUsedAtMs: updatedAtMs
                )
                guard let env = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: nil,
                    blobSize: nil,
                    contentType: nil,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: updatedAtMs
                ) else { continue }
                sendReconcileEnvelope(env, to: target, keys: keys, accessKey: accessKey)
            } else if let delTs = recentDeletedItemTimestamps[uuid] {
                let wireID = rawRemoteIDByUUID[uuid] ?? rawID
                let env = SyncEnvelopeDTO(
                    seq: nil,
                    id: wireID,
                    room: keys.roomID,
                    originDeviceId: deviceID,
                    originDeviceName: deviceName,
                    platform: "macos",
                    op: "delete",
                    encrypted: true,
                    payload: nil,
                    blobId: nil,
                    blobSize: nil,
                    contentType: nil,
                    createdAt: delTs
                )
                sendReconcileEnvelope(env, to: target, keys: keys, accessKey: accessKey)
            }
        }

        guard !imagesToUpload.isEmpty else { return }
        let gen = sessionGeneration
        let previousTask = activeReconcileTasks.last
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
            let sharedSession = self.urlSession
            for entry in imagesToUpload {
                guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                let item = entry.item
                guard let path = item.imagePath, !path.isEmpty else { continue }
                let fileURL = URL(fileURLWithPath: path)
                let prepared: (data: Data, mime: String, width: Int, height: Int, encrypted: Data, blobID: String)? = await Task.detached(priority: .utility) {
                    guard let compact = Self.prepareCompactImageData(at: fileURL, maxBytes: maxImageBytes),
                          let encrypted = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    else { return nil }
                    let blobID = "mac-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
                    return (compact.data, compact.mime, compact.width, compact.height, encrypted, String(blobID))
                }.value
                guard let prepared, !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { continue }
                let payload = SyncedItemPayload(
                    v: 1,
                    id: entry.wireID,
                    kind: item.kind.rawValue,
                    title: item.displayTitle,
                    textContent: nil,
                    sourceAppName: item.sourceAppName ?? deviceName,
                    colorHex: nil,
                    imageMime: prepared.mime,
                    pixelWidth: prepared.width > 0 ? prepared.width : item.imagePixelWidth,
                    pixelHeight: prepared.height > 0 ? prepared.height : item.imagePixelHeight,
                    blobId: prepared.blobID,
                    contentHash: item.imageContentHash,
                    isPinned: syncPinFav ? item.isPinned : false,
                    isFavorite: syncPinFav ? item.isFavorite : false,
                    createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
                    lastUsedAtMs: entry.updatedAtMs
                )
                guard let env = self.makeEncryptedEnvelope(
                    itemID: entry.wireID,
                    payload: payload,
                    blobID: prepared.blobID,
                    blobSize: Int64(prepared.encrypted.count),
                    contentType: prepared.mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: entry.updatedAtMs
                ) else { continue }

                switch target {
                case .primary:
                    guard let dstURL = self.activeServerURL else { continue }
                    let dstKey = (self.activeMode == .selfHosted) ? accessKey : ""
                    let ok = await Self.uploadEncryptedBlobBytes(
                        prepared.encrypted,
                        blobID: prepared.blobID,
                        serverURL: dstURL,
                        keys: keys,
                        accessKey: dstKey,
                        session: sharedSession,
                        localRelay: (self.activeMode == .selfHosted) ? nil : self.directLocalRelay
                    )
                    guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                    if ok {
                        self.recordUploadedBlob(id: item.id, blobId: prepared.blobID, size: Int64(prepared.encrypted.count), mime: prepared.mime)
                        self.transmitEnvelopeToPrimary(env, serverURL: dstURL, keys: keys, accessKey: dstKey)
                    }
                case .fallback:
                    guard let fbURL = self.fallbackServerURL else { continue }
                    let ok = await Self.uploadEncryptedBlobBytes(
                        prepared.encrypted,
                        blobID: prepared.blobID,
                        serverURL: fbURL,
                        keys: keys,
                        accessKey: accessKey,
                        session: sharedSession
                    )
                    guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                    if ok {
                        self.recordUploadedFallbackBlob(id: item.id, blobId: prepared.blobID, size: Int64(prepared.encrypted.count), mime: prepared.mime)
                        self.transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
                    }
                case .lanMeshPeer(let peerURL):
                    self.lanPeerMesh?.sendImageEnvelope(
                        env,
                        encryptedBlobData: prepared.encrypted,
                        blobID: prepared.blobID,
                        toPeerBaseURL: peerURL
                    )
                }
            }
        }
        activeReconcileTasks.append(task)
        if activeReconcileTasks.count > 8 {
            activeReconcileTasks.removeFirst()
        }
    }

    internal func sendReconcileEnvelope(
        _ env: SyncEnvelopeDTO,
        to target: ReconcileTarget,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        switch target {
        case .primary:
            guard let dstURL = activeServerURL else { return }
            let dstKey = (activeMode == .selfHosted) ? accessKey : ""
            transmitEnvelopeToPrimary(env, serverURL: dstURL, keys: keys, accessKey: dstKey)
        case .fallback:
            guard let fbURL = fallbackServerURL else { return }
            transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
        case .lanMeshPeer(let peerURL):
            lanPeerMesh?.sendEnvelope(env, toPeerBaseURL: peerURL)
        }
    }

    internal func seedRecentItemsToLANRoom() {
        guard let store,
              isRunning,
              let serverURL = activeServerURL,
              let keys = activeKeys
        else { return }

        var textItems: [ShelfClipboardItem] = []
        var imageItems: [ShelfClipboardItem] = []
        // 按从旧到新顺序推送，保持时间线自然
        let recent = Array(store.items.prefix(24)).reversed()
        for item in recent {
            if item.kind == .file { continue }
            if item.kind == .image {
                guard preferences.syncImages, imageItems.count < 3 else { continue }
                imageItems.append(item)
            } else {
                guard textItems.count < 15 else { continue }
                textItems.append(item)
            }
        }

        // 文本轻量条目即时同步（仅预热本机新启动的局域网房间，保留条目原始活动时间戳，绝不伪造 NOW 复活远端删除墓碑）
        for item in textItems {
            let itemTs = max(Int64(item.lastActivityAt.timeIntervalSince1970 * 1000), syncedTimestampByUUID[item.id] ?? 0)
            pushLocalItemInternal(item, mirrorToFallback: false, mirrorToLANMesh: false, createdAtMsOverride: itemTs)
        }

        // 图片条目改为严格串行逐张推送（彻底消除冷启动 3 张大图并发解码叠加内存尖峰），
        // 推送完成后主动归还临时堆页给系统，保持后台常驻极低 Footprint。
        lanSeedTask?.cancel()
        guard !imageItems.isEmpty else { return }
        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let accessKey = preferences.serverAccessKey
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024

        lanSeedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for item in imageItems {
                guard !Task.isCancelled, self.isRunning else { return }
                guard let path = item.imagePath, !path.isEmpty else { continue }
                let itemTs = max(Int64(item.lastActivityAt.timeIntervalSince1970 * 1000), self.syncedTimestampByUUID[item.id] ?? 0)
                await self.pushLocalImageItem(
                    item,
                    imageURL: URL(fileURLWithPath: path),
                    maxImageBytes: maxImageBytes,
                    cachedBlob: self.uploadedBlobByItemID[item.id],
                    deviceID: deviceID,
                    deviceName: deviceName,
                    serverURL: serverURL,
                    keys: keys,
                    accessKey: accessKey,
                    syncPinFav: syncPinFav,
                    mirrorToFallback: false,
                    mirrorToLANMesh: false,
                    createdAtMsOverride: itemTs
                )
            }
            guard !Task.isCancelled else { return }
            IdleMemoryReclaimer.shared.schedule(after: 2.0)
        }
    }

    internal func insertSeenKey(_ key: String) -> Bool {
        if seenEventSet.contains(key) { return false }
        seenEventSet.insert(key)
        seenEventKeys.append(key)
        if seenEventKeys.count > 256 {
            let oldest = seenEventKeys.removeFirst()
            seenEventSet.remove(oldest)
        }
        return true
    }

    // MARK: 后台低内存图片压缩、加密上传与流式下载解密

    /// WebSocket 长连接资源存活上限（7 天，与 `URLSessionConfiguration.ephemeral` 默认值一致），
    /// 避免被短请求的 60 秒 `timeoutIntervalForResource` 定时强制掐断。
    internal nonisolated static let webSocketResourceTimeout: TimeInterval = 7 * 24 * 60 * 60

    internal nonisolated static func makeShortRequestSessionConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 60)
        return cfg
    }

    internal nonisolated static func makeWebSocketSessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = webSocketResourceTimeout
        cfg.waitsForConnectivity = false
        return cfg
    }

    internal nonisolated static func makeEphemeralSession(timeout: TimeInterval) -> URLSession {
        URLSession(configuration: makeShortRequestSessionConfiguration(timeout: timeout))
    }

    /// 将服务端任意信封 ID（标准 UUID、32 位无连字符 hex 或自定义字符串）稳定映射为确定性 UUID，
    /// 彻底杜绝旧版 `UUID(uuidString:) ?? UUID()` 在重连/重放/双活桥接时每次随机造出重复条目。
    public nonisolated static func stableUUID(for rawID: String) -> UUID {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = UUID(uuidString: trimmed) {
            return direct
        }
        if trimmed.count == 32,
           trimmed.unicodeScalars.allSatisfy({
               ($0.value >= 48 && $0.value <= 57)
                   || ($0.value >= 65 && $0.value <= 70)
                   || ($0.value >= 97 && $0.value <= 102)
           })
        {
            let chars = Array(trimmed)
            let formatted = "\(String(chars[0..<8]))-\(String(chars[8..<12]))-\(String(chars[12..<16]))-\(String(chars[16..<20]))-\(String(chars[20..<32]))"
            if let parsed = UUID(uuidString: formatted) {
                return parsed
            }
        }
        let digest = Array(SHA256.hash(data: Data(("anshot-sync-id:" + trimmed).utf8)))
        var bytes = Array(digest.prefix(16))
        // 按 RFC 4122 标记为确定性版本 5 / 变体 1
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuidTuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuidTuple)
    }

    internal nonisolated static func resolvedRemoteImageTitle(
        payloadTitle: String?,
        pixelWidth: Int?,
        pixelHeight: Int?
    ) -> String {
        if let raw = payloadTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           !ShelfClipboardItem.isGeneratedUUIDImageTitle(raw)
        {
            return raw
        }
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            return "图片 \(w)×\(h)"
        }
        return "同步图片"
    }

    internal nonisolated static func epochMsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    internal nonisolated static func uploadEncryptedBlobBytes(
        _ encrypted: Data,
        blobID: String,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        session sharedSession: URLSession? = nil,
        localRelay: ShelfLANRelayServer? = nil
    ) async -> Bool {
        if let localRelay {
            return await localRelay.saveLocalEncryptedBlobAsync(roomID: keys.roomID, blobID: blobID, data: encrypted)
        }
        let url = serverURL.appendingPathComponent("api/v1/blobs/\(blobID)")
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 30
        req.httpBody = encrypted
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        if !accessKey.isEmpty {
            req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
        }
        let tempSession = sharedSession == nil ? makeEphemeralSession(timeout: 30) : nil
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

    internal nonisolated static func prepareAndUploadEncryptedImage(
        fileURL: URL,
        maxBytes: Int,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        keepCompactDataForShortcut: Bool = false,
        keepEncryptedDataForMirror: Bool = false,
        session sharedSession: URLSession? = nil,
        localRelay: ShelfLANRelayServer? = nil
    ) async -> (blobId: String, size: Int64, mime: String, width: Int, height: Int, shortcutData: Data?, encryptedData: Data?)? {
        await Task.detached(priority: .utility) {
            guard let prepared = prepareCompactImageData(at: fileURL, maxBytes: maxBytes) else {
                return nil
            }
            guard let encrypted = try? ShelfSyncCrypto.encrypt(prepared.data, using: keys.aesKey) else {
                return nil
            }
            let blobID = "mac-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
            let ok = await uploadEncryptedBlobBytes(
                encrypted,
                blobID: String(blobID),
                serverURL: serverURL,
                keys: keys,
                accessKey: accessKey,
                session: sharedSession,
                localRelay: localRelay
            )
            guard ok else { return nil }
            let shortcutBytes = keepCompactDataForShortcut ? prepared.data : nil
            let mirrorBytes = keepEncryptedDataForMirror ? encrypted : nil
            return (String(blobID), Int64(encrypted.count), prepared.mime, prepared.width, prepared.height, shortcutBytes, mirrorBytes)
        }.value
    }

    /// 用 ImageIO 零像素读取元数据并按需降采样压缩图片：
    /// 原始 PNG/JPEG 体积已满足上限时直接透传原字节，彻底避免为读宽高白白解码 10+ MB RGBA 位图。
    internal nonisolated static func prepareCompactImageData(
        at fileURL: URL,
        maxBytes: Int
    ) -> (data: Data, mime: String, width: Int, height: Int)? {
        autoreleasepool {
            let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, srcOpts) else {
                return nil
            }

            // 1. 纯文件头读取像素尺寸（0 字节像素内存解码）
            var width = 0
            var height = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                if (5...8).contains(orientation) {
                    width = rawH
                    height = rawW
                } else {
                    width = rawW
                    height = rawH
                }
            }

            // 2. 若原文件已是标准 PNG/JPEG 且体积在上限内，直接发原图保真（完全跳过位图解码，零内存峰值）
            let ext = fileURL.pathExtension.lowercased()
            let isStandardWebFormat = (ext == "png" || ext == "jpg" || ext == "jpeg")
            if isStandardWebFormat,
               let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               fileSize > 0, fileSize <= maxBytes,
               let raw = try? Data(contentsOf: fileURL),
               raw.count <= maxBytes
            {
                let mime = (ext == "jpg" || ext == "jpeg") ? "image/jpeg" : "image/png"
                return (raw, mime, width, height)
            }

            // 3. 仅超限时才通过 ImageIO 硬件降采样并渐进压为高质量 JPEG
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
                return nil
            }
            let outW = cgImage.width
            let outH = cgImage.height

            for quality in [0.85, 0.72, 0.58] {
                let outData = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(
                    outData,
                    UTType.jpeg.identifier as CFString,
                    1,
                    nil
                ) else { continue }
                let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                CGImageDestinationAddImage(dest, cgImage, props)
                if CGImageDestinationFinalize(dest), outData.length <= maxBytes {
                    return (outData as Data, "image/jpeg", outW, outH)
                }
            }
            return nil
        }
    }

    internal nonisolated static func downloadAndDecryptBlob(
        blobID: String,
        encrypted: Bool,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        timeout: TimeInterval = 30,
        session sharedSession: URLSession? = nil
    ) async -> Data? {
        await Task.detached(priority: .utility) {
            let url = serverURL.appendingPathComponent("api/v1/blobs/\(blobID)")
            var req = URLRequest(url: url)
            req.timeoutInterval = timeout
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            let tempSession = sharedSession == nil ? makeEphemeralSession(timeout: timeout) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  http.statusCode == 200
            else {
                return nil
            }
            if encrypted {
                return try? ShelfSyncCrypto.decrypt(data, using: keys.aesKey)
            }
            return data
        }.value
    }
}
