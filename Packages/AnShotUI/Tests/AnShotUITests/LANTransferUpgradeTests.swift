//
//  LANTransferUpgradeTests.swift
//  AnShotUITests
//
//  覆盖局域网多端同步与直传升级核心能力：
//  - 代理/虚拟机假网卡过滤、公网 IPv6 (2000::/3) 识别与 URL 格式化；
//  - RFC 7233 HTTP Range 解析、安全文件名清洗、按 IP 鉴权防爆破限流；
//  - 纯 Swift 零临时磁盘流式 ZIP 生成与系统 unzip 完整性校验；
//  - ShelfLANRelayServer 真实 Socket 流式 Range 下载、流式目录 ZIP、8 MB 分片断点续传与防休眠释放；
//  - LocalSendClient 按需文本（204）与文件流式上传端到端闭环。
//

import CryptoKit
import Foundation
import Network
import XCTest
@testable import AnShotUI

final class LANTransferUpgradeTests: XCTestCase {

    // MARK: 1. 假网卡过滤与公网 IPv6 识别

    func testVirtualAndProxyInterfacesAreFilteredOut() {
        // 代理 Fake-IP 198.18.0.0/15 与 VirtualBox Host-Only 必须被剔除
        XCTAssertTrue(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("198.18.0.1"))
        XCTAssertTrue(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("198.19.254.1"))
        XCTAssertTrue(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("169.254.10.20"))
        XCTAssertTrue(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("127.0.0.1"))
        XCTAssertTrue(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("192.168.56.1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isNonRoutableOrProxyIPv4("192.168.31.25"))

        XCTAssertNil(ShelfLANNetworkInspector.classifyIPv4Candidate(name: "utun3", ip: "198.18.0.1"))
        XCTAssertNil(ShelfLANNetworkInspector.classifyIPv4Candidate(name: "vmnet8", ip: "192.168.100.1"))
        XCTAssertNil(ShelfLANNetworkInspector.classifyIPv4Candidate(name: "vnic0", ip: "10.211.55.2"))
        XCTAssertNil(ShelfLANNetworkInspector.classifyIPv4Candidate(name: "feth100", ip: "192.168.1.9"))
        XCTAssertNil(ShelfLANNetworkInspector.classifyIPv4Candidate(name: "en0", ip: "100.88.1.2"))

        // 物理 Wi-Fi / 以太网 / 共享热点正确分类并排序
        let wifi = ShelfLANNetworkInspector.classifyIPv4Candidate(name: "en0", ip: "192.168.1.25", hardwareKind: .wifi)
        let hotspot = ShelfLANNetworkInspector.classifyIPv4Candidate(name: "bridge100", ip: "192.168.2.1")
        let eth = ShelfLANNetworkInspector.classifyIPv4Candidate(name: "en5", ip: "192.168.1.26", hardwareKind: .ethernet)
        XCTAssertEqual(wifi?.kind, .wifi)
        XCTAssertEqual(hotspot?.kind, .hotspot)
        XCTAssertEqual(eth?.kind, .ethernet)
        XCTAssertLessThan(wifi!.priority, hotspot!.priority)
        XCTAssertLessThan(hotspot!.priority, eth!.priority)
    }

    func testGlobalUnicastIPv6DetectionAndURLFormatting() {
        XCTAssertTrue(ShelfLANNetworkInspector.isGlobalUnicastIPv6("240e:390:1234::1"))
        XCTAssertTrue(ShelfLANNetworkInspector.isGlobalUnicastIPv6("2001:4860:4860::8888"))
        XCTAssertTrue(ShelfLANNetworkInspector.isGlobalUnicastIPv6("[240e:390:1234::1%en0]"))

        // Teredo / 6to4 / 文档保留 / 链路本地 / ULA / 回环 必须拒绝
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("2001:0000::1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("2002:c0a8::1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("2001:db8::1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("fe80::1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("fd12:3456::1"))
        XCTAssertFalse(ShelfLANNetworkInspector.isGlobalUnicastIPv6("::1"))

        XCTAssertEqual(ShelfLANNetworkInspector.formatHostForURL("240e:390::1"), "[240e:390::1]")
        XCTAssertEqual(ShelfLANNetworkInspector.formatHostForURL("192.168.1.10"), "192.168.1.10")
        XCTAssertEqual(ShelfSyncCrypto.normalizeServerURLString("240e:390::1"), "http://[240e:390::1]")
        XCTAssertEqual(ShelfSyncCrypto.normalizeServerURLString("http://[240e:390::1]:8787/"), "http://[240e:390::1]:8787")
    }

    @MainActor
    func testIPv6FallbackPreferenceAffectsLANPairingEndpoints() {
        let suiteName = "com.anshot.test.ipv6.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = ShelfSyncPreferences(defaults: defaults)
        prefs.mode = .lan
        prefs.lanPort = 8787

        let v4 = [ShelfLANInterface(name: "en0", displayName: "Wi-Fi (en0)", ipAddress: "192.168.1.25", priority: 0, kind: .wifi)]
        let v6 = [ShelfLANInterface(name: "en0", displayName: "公网 IPv6 (en0)", ipAddress: "240e:390::88", priority: 30, kind: .globalIPv6, isIPv6: true)]

        // 默认关闭时不改变原有纯局域网行为
        let epOff = prefs.resolvePairingEndpoints(activeLANPort: 8787, interfaces: v4, tailscaleInterfaces: [], ipv6Interfaces: v6)
        XCTAssertEqual(epOff?.primaryURL, "http://192.168.1.25:8787")
        XCTAssertNil(epOff?.fallbackURL)

        // 开启公网 IPv6 兜底后自动写入合法方括号 URL
        prefs.enableIPv6Fallback = true
        let epOn = prefs.resolvePairingEndpoints(activeLANPort: 8787, interfaces: v4, tailscaleInterfaces: [], ipv6Interfaces: v6)
        XCTAssertEqual(epOn?.primaryURL, "http://192.168.1.25:8787")
        XCTAssertEqual(epOn?.fallbackURL, "http://[240e:390::88]:8787")
    }

    // MARK: 2. HTTP Range 解析、文件名清洗与防爆破限流

    func testHTTPRangeParserAndFileNameSanitizer() {
        XCTAssertEqual(LANHTTPRangeParser.parse(header: nil, fileSize: 100), .full)
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=0-9", fileSize: 100), .partial(start: 0, end: 9))
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=50-", fileSize: 100), .partial(start: 50, end: 99))
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=-20", fileSize: 100), .partial(start: 80, end: 99))
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=90-999999", fileSize: 100), .partial(start: 90, end: 99))
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=100-120", fileSize: 100), .unsatisfiable)
        // RFC 7233 语法非法区间（反转起止、非数字）优雅回退完整文件而非误报 416
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=50-20", fileSize: 100), .full)
        XCTAssertEqual(LANHTTPRangeParser.parse(header: "bytes=abc-def", fileSize: 100), .full)

        XCTAssertTrue(LANFileTransferUtilities.isSafeInlinePreviewMime("image/png"))
        XCTAssertTrue(LANFileTransferUtilities.isSafeInlinePreviewMime("image/webp; charset=binary"))
        XCTAssertFalse(LANFileTransferUtilities.isSafeInlinePreviewMime("image/svg+xml"))
        XCTAssertFalse(LANFileTransferUtilities.isSafeInlinePreviewMime("text/html"))

        XCTAssertEqual(LANFileTransferUtilities.sanitizeFileName("../../etc/passwd"), "passwd")
        XCTAssertEqual(LANFileTransferUtilities.sanitizeFileName("dir\\sub/测试:图?.png"), "测试_图_.png")
        XCTAssertEqual(LANFileTransferUtilities.sanitizeFileName("..."), "file.bin")
    }

    func testAuthRateLimiterBlocksAfterThresholdAndResetsOnSuccess() {
        let limiter = LANAuthRateLimiter(maxFailures: 3, windowSeconds: 60)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(limiter.isBlocked(ip: "192.168.1.9", now: t0))
        limiter.recordFailure(ip: "192.168.1.9", now: t0)
        limiter.recordFailure(ip: "192.168.1.9", now: t0.addingTimeInterval(1))
        XCTAssertFalse(limiter.isBlocked(ip: "192.168.1.9", now: t0.addingTimeInterval(2)))
        limiter.recordFailure(ip: "192.168.1.9", now: t0.addingTimeInterval(2))
        XCTAssertTrue(limiter.isBlocked(ip: "192.168.1.9", now: t0.addingTimeInterval(3)))
        // 超过时间窗自动解除
        XCTAssertFalse(limiter.isBlocked(ip: "192.168.1.9", now: t0.addingTimeInterval(65)))
        // 成功后立即清零
        limiter.recordFailure(ip: "10.0.0.2", now: t0)
        limiter.recordFailure(ip: "10.0.0.2", now: t0)
        limiter.recordFailure(ip: "10.0.0.2", now: t0)
        XCTAssertTrue(limiter.isBlocked(ip: "10.0.0.2", now: t0))
        limiter.reset(ip: "10.0.0.2")
        XCTAssertFalse(limiter.isBlocked(ip: "10.0.0.2", now: t0))
    }

    // MARK: 3. 纯 Swift 流式 ZIP 真实解压完整性校验

    func testStreamingZipProducesValidArchiveVerifiedBySystemUnzip() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("anshot-zip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("演示目录", isDirectory: true)
        let subDir = srcDir.appendingPathComponent("子目录", isDirectory: true)
        let emptyDir = srcDir.appendingPathComponent("空目录", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        let f1Data = Data("你好，anShot 流式 ZIP 测试！".utf8)
        let f2Data = Data((0..<40_000).map { UInt8($0 & 0xFF) })
        try f1Data.write(to: srcDir.appendingPathComponent("说明.txt"))
        try f2Data.write(to: subDir.appendingPathComponent("payload.bin"))

        let collected = LANFileTransferUtilities.collectFilesRecursively(in: srcDir, archivePrefix: "演示目录")
        XCTAssertEqual(collected.count, 3, "应包含 2 个文件与 1 个空目录条目")
        XCTAssertTrue(collected.contains { $0.isDirectory && $0.entryName == "演示目录/空目录/" })

        let zipEntries = collected.map {
            LANStreamingZipWriter.EntryInput(
                entryName: $0.entryName,
                fileURL: $0.fileURL,
                modifiedAt: $0.modifiedAt,
                size: $0.size,
                isDirectory: $0.isDirectory
            )
        }
        XCTAssertTrue(LANStreamingZipWriter.validateZip32Bounds(entries: zipEntries))
        // 验证 >4 GiB 归档会被 ZIP32 预检明确拒绝（防止静默损坏）
        let hugeEntry = LANStreamingZipWriter.EntryInput(
            entryName: "huge.bin",
            fileURL: tmp.appendingPathComponent("huge.bin"),
            modifiedAt: Date(),
            size: Int64(UInt32.max) + 1024,
            isDirectory: false
        )
        XCTAssertFalse(LANStreamingZipWriter.validateZip32Bounds(entries: [hugeEntry]))

        let zipURL = tmp.appendingPathComponent("streamed.zip")
        var zipData = Data()
        let writer = LANStreamingZipWriter()
        let ok = writer.streamArchive(
            entries: zipEntries,
            chunkSize: 8192
        ) { chunk in
            zipData.append(chunk)
            return true
        }
        XCTAssertTrue(ok)
        try zipData.write(to: zipURL)

        // 使用 macOS 系统 unzip -t 严格校验 CRC32 与目录结构
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-t", zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "系统 unzip -t 校验流式 ZIP 应完全通过")

        let outDir = tmp.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let extractProc = Process()
        extractProc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        extractProc.arguments = ["-q", zipURL.path, "-d", outDir.path]
        try extractProc.run()
        extractProc.waitUntilExit()
        XCTAssertEqual(extractProc.terminationStatus, 0)

        let restored1 = try Data(contentsOf: outDir.appendingPathComponent("演示目录/说明.txt"))
        let restored2 = try Data(contentsOf: outDir.appendingPathComponent("演示目录/子目录/payload.bin"))
        XCTAssertEqual(restored1, f1Data)
        XCTAssertEqual(restored2, f2Data)
    }

    // MARK: 4. ShelfLANRelayServer 真实 Socket 流式 Range 下载、流式 ZIP、断点续传与限流

    func testLANRelayStreamingDownloadResumeUploadAndRateLimit() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("anshot-lan-xfer-\(UUID().uuidString)", isDirectory: true)
        let blobDir = tmp.appendingPathComponent("blobs", isDirectory: true)
        let recvDir = tmp.appendingPathComponent("received", isDirectory: true)
        let shareDir = tmp.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let sampleBytes = Data((0..<262_144).map { UInt8(($0 * 7) & 0xFF) })
        let sampleFileURL = shareDir.appendingPathComponent("recording.bin")
        try sampleBytes.write(to: sampleFileURL)

        let keys = ShelfSyncCrypto.deriveKeys(passphrase: "anShot-test-pass-2026")
        let server = ShelfLANRelayServer(
            blobDirectory: blobDir,
            receiveDirectory: recvDir,
            bonjourServiceName: nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken
        )
        server.setRateLimitExemptLoopbackForTesting(false)

        final class ReceivedCollector: @unchecked Sendable {
            private let lock = NSLock()
            var received: LANReceivedFileInfo?
            func set(_ info: LANReceivedFileInfo) {
                lock.lock(); defer { lock.unlock() }
                received = info
            }
            func get() -> LANReceivedFileInfo? {
                lock.lock(); defer { lock.unlock() }
                return received
            }
        }
        let collector = ReceivedCollector()
        server.onFileReceived = { info in collector.set(info) }

        let port = try await server.start(preferredPort: 0)
        defer { server.stop() }
        let baseURL = "http://127.0.0.1:\(port)"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        func authedRequest(_ path: String, method: String = "GET") -> URLRequest {
            var req = URLRequest(url: URL(string: baseURL + path)!)
            req.httpMethod = method
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            return req
        }

        // 4.1 校验 /api/v1/shortcuts/profile 声明了局域网大文件直传能力
        let (profData, profResp) = try await session.data(from: URL(string: "\(baseURL)/api/v1/shortcuts/profile")!)
        XCTAssertEqual((profResp as? HTTPURLResponse)?.statusCode, 200)
        let profObj = try JSONSerialization.jsonObject(with: profData) as? [String: Any]
        XCTAssertEqual(profObj?["lanFileTransfer"] as? Bool, true)
        XCTAssertEqual((profObj?["chunkSize"] as? NSNumber)?.intValue, ShelfLANRelayServer.recommendedUploadChunkBytes)

        // 4.2 登记文件与目录并测试 Range 206 下载、416 越界与目录流式 ZIP
        let sharedFile = try XCTUnwrap(server.shareLocalFile(at: sampleFileURL))
        let sharedFolder = try XCTUnwrap(server.shareLocalFile(at: shareDir))

        let (listData, listResp) = try await session.data(for: authedRequest("/api/v1/transfer/files"))
        let listHTTP = try XCTUnwrap(listResp as? HTTPURLResponse)
        XCTAssertEqual(listHTTP.statusCode, 200)
        // 确认已移除宽泛 CORS 通配头并补齐 nosniff 安全头
        XCTAssertNil(listHTTP.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        XCTAssertEqual(listHTTP.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        let listObj = try JSONSerialization.jsonObject(with: listData) as? [String: Any]
        let listItems = listObj?["items"] as? [[String: Any]] ?? []
        XCTAssertEqual(listItems.count, 2)
        // P1-7: 列表响应严禁泄露 Mac 本机绝对路径，且应签发短时下载票据
        for itemDict in listItems {
            XCTAssertNil(itemDict["path"], "共享文件列表严禁泄露宿主机绝对路径")
            XCTAssertFalse((itemDict["downloadTicket"] as? String ?? "").isEmpty)
        }
        let bundleTicket = try XCTUnwrap(listObj?["bundleTicket"] as? String)
        XCTAssertFalse(bundleTicket.isEmpty)

        // 验证仅凭短时 ?ticket=（无需携带 Authorization）即可下载，且伪造 ticket 被拒绝
        let fileEntryDict = try XCTUnwrap(listItems.first { ($0["id"] as? String) == sharedFile.id })
        let fileTicket = try XCTUnwrap(fileEntryDict["downloadTicket"] as? String)
        var ticketRangeReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/download/\(sharedFile.id)?ticket=\(fileTicket)")!)
        ticketRangeReq.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (ticketBytes, ticketResp) = try await session.data(for: ticketRangeReq)
        XCTAssertEqual((ticketResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(ticketBytes, sampleBytes.subdata(in: 0..<16))

        let (_, badTicketResp) = try await session.data(from: URL(string: "\(baseURL)/api/v1/transfer/download/\(sharedFile.id)?ticket=forged_ticket")!)
        XCTAssertEqual((badTicketResp as? HTTPURLResponse)?.statusCode, 401)

        var rangeReq = authedRequest("/api/v1/transfer/download/\(sharedFile.id)")
        rangeReq.setValue("bytes=1024-2047", forHTTPHeaderField: "Range")
        let (partData, partResp) = try await session.data(for: rangeReq)
        let partHTTP = try XCTUnwrap(partResp as? HTTPURLResponse)
        XCTAssertEqual(partHTTP.statusCode, 206)
        XCTAssertEqual(partHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 1024-2047/\(sampleBytes.count)")
        XCTAssertEqual(partData, sampleBytes.subdata(in: 1024..<2048))

        var badRangeReq = authedRequest("/api/v1/transfer/download/\(sharedFile.id)")
        badRangeReq.setValue("bytes=9999999-", forHTTPHeaderField: "Range")
        let (_, badRangeResp) = try await session.data(for: badRangeReq)
        XCTAssertEqual((badRangeResp as? HTTPURLResponse)?.statusCode, 416)

        let (zipData, zipResp) = try await session.data(for: authedRequest("/api/v1/transfer/download/\(sharedFolder.id)"))
        XCTAssertEqual((zipResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(zipData.starts(with: [0x50, 0x4B, 0x03, 0x04]), "目录下载应输出合法 ZIP 流")

        // 4.3 分片断点续传完整闭环（init -> chunk1 -> 二次 init 命中续传偏移 -> chunk2 -> finish）
        let uploadPayload = Data((0..<120_000).map { UInt8(($0 * 13 + 5) & 0xFF) })
        let expectedSHA = SHA256.hash(data: uploadPayload).map { String(format: "%02x", $0) }.joined()
        let fixedMtimeMs: Int64 = 1_764_000_000_000

        var initReq = authedRequest("/api/v1/transfer/upload/init", method: "POST")
        initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        initReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": "vacation_clip.mp4",
            "size": uploadPayload.count,
            "lastModified": fixedMtimeMs,
        ])
        let (initData, initResp) = try await session.data(for: initReq)
        XCTAssertEqual((initResp as? HTTPURLResponse)?.statusCode, 200)
        let initObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: initData) as? [String: Any])
        let uploadId = try XCTUnwrap(initObj["uploadId"] as? String)
        XCTAssertEqual((initObj["offset"] as? NSNumber)?.intValue, 0)

        let part1 = uploadPayload.subdata(in: 0..<50_000)
        let part2 = uploadPayload.subdata(in: 50_000..<uploadPayload.count)

        var chunk1Req = authedRequest("/api/v1/transfer/upload/chunk?uploadId=\(uploadId)&offset=0", method: "PUT")
        chunk1Req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, chunk1Resp) = try await session.upload(for: chunk1Req, from: part1)
        XCTAssertEqual((chunk1Resp as? HTTPURLResponse)?.statusCode, 200)

        // 模拟网络断开后重发 init：服务端必须返回精确断点 offset=50000 与同一 uploadId
        let (resumeData, resumeResp) = try await session.data(for: initReq)
        XCTAssertEqual((resumeResp as? HTTPURLResponse)?.statusCode, 200)
        let resumeObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: resumeData) as? [String: Any])
        XCTAssertEqual(resumeObj["uploadId"] as? String, uploadId)
        XCTAssertEqual((resumeObj["offset"] as? NSNumber)?.intValue, part1.count)

        var chunk2Req = authedRequest("/api/v1/transfer/upload/chunk?uploadId=\(uploadId)&offset=\(part1.count)", method: "PUT")
        chunk2Req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, chunk2Resp) = try await session.upload(for: chunk2Req, from: part2)
        XCTAssertEqual((chunk2Resp as? HTTPURLResponse)?.statusCode, 200)

        let (finData, finResp) = try await session.data(for: authedRequest("/api/v1/transfer/upload/finish?uploadId=\(uploadId)", method: "POST"))
        XCTAssertEqual((finResp as? HTTPURLResponse)?.statusCode, 200)
        let finObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: finData) as? [String: Any])
        XCTAssertEqual(finObj["sha256"] as? String, expectedSHA)
        XCTAssertEqual(finObj["fileName"] as? String, "vacation_clip.mp4")

        let savedURL = recvDir.appendingPathComponent("vacation_clip.mp4")
        XCTAssertEqual(try Data(contentsOf: savedURL), uploadPayload)

        // 等待异步回调触达并确认传输结束后防休眠声明归零
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(collector.get()?.sha256, expectedSHA)
        XCTAssertFalse(server.hasActiveSleepAssertionForTesting)

        // 4.4 校验鉴权失败滑动窗口防爆破（15 次 401 后第 16 次应返回 429）
        // 重置前序测试中伪造 ticket 触发的 1 次失败记录，精确断言阈值边界
        server.setRateLimitExemptLoopbackForTesting(false)
        var badAuthReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/files")!)
        badAuthReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        badAuthReq.setValue("Bearer wrong_token_value_123456", forHTTPHeaderField: "Authorization")
        for _ in 0..<15 {
            let (_, r) = try await session.data(for: badAuthReq)
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 401)
        }
        let (_, blockedResp) = try await session.data(for: badAuthReq)
        XCTAssertEqual((blockedResp as? HTTPURLResponse)?.statusCode, 429)
    }

    // MARK: 4.5 安全加固专项回归（P0-1 越权隔离 / P0-2 Int64 溢出 / P0-3 挑战证明 / P1-10 IPv6 入口拦截 / P2-3 防跳洞）

    func testSecurityHardeningPreventsUnauthorizedAccessOverflowAndPublicIPv6() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("anshot-sec-test-\(UUID().uuidString)", isDirectory: true)
        let blobDir = tmp.appendingPathComponent("blobs", isDirectory: true)
        let recvDir = tmp.appendingPathComponent("received", isDirectory: true)
        let shareDir = tmp.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let svgURL = shareDir.appendingPathComponent("xss_probe.svg")
        try Data("<svg xmlns='http://www.w3.org/2000/svg'><script>alert(1)</script></svg>".utf8).write(to: svgURL)

        let keys = ShelfSyncCrypto.deriveKeys(passphrase: "anShot-sec-pass-2026")
        let server = ShelfLANRelayServer(
            blobDirectory: blobDir,
            receiveDirectory: recvDir,
            bonjourServiceName: nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken,
            allowPublicIPv6Connections: false
        )
        let sharedSVG = try XCTUnwrap(server.shareLocalFile(at: svgURL))

        // P1-10: 默认关闭公网 IPv6 时，服务端必须在接入层拒绝 2000::/3 来源，放行私网 IPv4 与回环
        XCTAssertFalse(server.shouldAcceptConnectionForTesting(remoteIP: "240e:390:1234::1"))
        XCTAssertTrue(server.shouldAcceptConnectionForTesting(remoteIP: "192.168.1.50"))
        XCTAssertTrue(server.shouldAcceptConnectionForTesting(remoteIP: "127.0.0.1"))
        server.allowPublicIPv6Connections = true
        XCTAssertTrue(server.shouldAcceptConnectionForTesting(remoteIP: "240e:390:1234::1"))

        let port = try await server.start(preferredPort: 0)
        defer { server.stop() }
        let baseURL = "http://127.0.0.1:\(port)"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // P0-1: 攻击者自编任意合法格式新房间与令牌，必须被全部 /api/v1/transfer/* 接口 401 拒绝
        var rogueListReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/files")!)
        rogueListReq.setValue("rogue_room_12345678", forHTTPHeaderField: "X-Sync-Room")
        rogueListReq.setValue("Bearer rogue_token_1234567890abcdef", forHTTPHeaderField: "Authorization")
        let (_, rogueListResp) = try await session.data(for: rogueListReq)
        XCTAssertEqual((rogueListResp as? HTTPURLResponse)?.statusCode, 401)

        var rogueInitReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/upload/init")!)
        rogueInitReq.httpMethod = "POST"
        rogueInitReq.setValue("rogue_room_12345678", forHTTPHeaderField: "X-Sync-Room")
        rogueInitReq.setValue("Bearer rogue_token_1234567890abcdef", forHTTPHeaderField: "Authorization")
        rogueInitReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        rogueInitReq.httpBody = Data("{\"name\":\"evil.txt\",\"size\":10}".utf8)
        let (_, rogueInitResp) = try await session.data(for: rogueInitReq)
        XCTAssertEqual((rogueInitResp as? HTTPURLResponse)?.statusCode, 401)

        // P0-3: /healthz 挑战-响应发现证明：已配对房间返回精确 HMAC，陌生房间绝不返回 roomProof
        let nonce = "a1b2c3d4e5f60708"
        let (hData, hResp) = try await session.data(from: URL(string: "\(baseURL)/healthz?room=\(keys.roomID)&nonce=\(nonce)")!)
        XCTAssertEqual((hResp as? HTTPURLResponse)?.statusCode, 200)
        let hObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: hData) as? [String: Any])
        XCTAssertEqual(hObj["roomActive"] as? Bool, true)
        XCTAssertEqual(
            hObj["roomProof"] as? String,
            ShelfLANRelayServer.computeDiscoveryProof(roomID: keys.roomID, authToken: keys.authToken, nonce: nonce)
        )

        let (hRogueData, _) = try await session.data(from: URL(string: "\(baseURL)/healthz?room=rogue_room_12345678&nonce=\(nonce)")!)
        let hRogueObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: hRogueData) as? [String: Any])
        XCTAssertEqual(hRogueObj["roomActive"] as? Bool, false)
        XCTAssertNil(hRogueObj["roomProof"])

        // P2-5: SVG 请求 ?inline=1 时必须强制 Content-Disposition: attachment 防止同源 XSS
        var svgReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/download/\(sharedSVG.id)?inline=1")!)
        svgReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        svgReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        let (_, svgResp) = try await session.data(for: svgReq)
        let svgHTTP = try XCTUnwrap(svgResp as? HTTPURLResponse)
        XCTAssertEqual(svgHTTP.statusCode, 200)
        XCTAssertTrue((svgHTTP.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasPrefix("attachment;"))

        // P0-2: Int64.max 溢出测试（init 与 chunk offset 必须平稳返回 400 而非崩溃）
        var overflowInitReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/upload/init")!)
        overflowInitReq.httpMethod = "POST"
        overflowInitReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        overflowInitReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        overflowInitReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        overflowInitReq.httpBody = Data("{\"name\":\"boom.bin\",\"size\":\(Int64.max)}".utf8)
        let (_, overflowInitResp) = try await session.data(for: overflowInitReq)
        XCTAssertEqual((overflowInitResp as? HTTPURLResponse)?.statusCode, 400)

        // 创建正常 100 字节上传会话，测试 chunk offset=Int64.max 溢出与跳洞 offset=50 均返回 400
        var okInitReq = overflowInitReq
        okInitReq.httpBody = Data("{\"name\":\"normal.bin\",\"size\":100}".utf8)
        let (okInitData, okInitResp) = try await session.data(for: okInitReq)
        XCTAssertEqual((okInitResp as? HTTPURLResponse)?.statusCode, 200)
        let upId = try XCTUnwrap((try JSONSerialization.jsonObject(with: okInitData) as? [String: Any])?["uploadId"] as? String)

        var overflowChunkReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/upload/chunk?uploadId=\(upId)&offset=\(Int64.max)")!)
        overflowChunkReq.httpMethod = "PUT"
        overflowChunkReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        overflowChunkReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        let (_, overflowChunkResp) = try await session.upload(for: overflowChunkReq, from: Data("abcd".utf8))
        XCTAssertEqual((overflowChunkResp as? HTTPURLResponse)?.statusCode, 400)

        var sparseChunkReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/upload/chunk?uploadId=\(upId)&offset=50")!)
        sparseChunkReq.httpMethod = "PUT"
        sparseChunkReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        sparseChunkReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        let (_, sparseChunkResp) = try await session.upload(for: sparseChunkReq, from: Data(repeating: 0x41, count: 10))
        XCTAssertEqual((sparseChunkResp as? HTTPURLResponse)?.statusCode, 400)

        // 0 字节文件完整上传闭环
        var zeroInitReq = overflowInitReq
        zeroInitReq.httpBody = Data("{\"name\":\"empty.txt\",\"size\":0}".utf8)
        let (zeroData, zeroResp) = try await session.data(for: zeroInitReq)
        XCTAssertEqual((zeroResp as? HTTPURLResponse)?.statusCode, 200)
        let zeroId = try XCTUnwrap((try JSONSerialization.jsonObject(with: zeroData) as? [String: Any])?["uploadId"] as? String)
        var zeroFinReq = URLRequest(url: URL(string: "\(baseURL)/api/v1/transfer/upload/finish?uploadId=\(zeroId)")!)
        zeroFinReq.httpMethod = "POST"
        zeroFinReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        zeroFinReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        let (_, zeroFinResp) = try await session.data(for: zeroFinReq)
        XCTAssertEqual((zeroFinResp as? HTTPURLResponse)?.statusCode, 200)

        // P2-9 & P2-10: 裸 IPv6 严格判定与 LocalSend 端口合法性校验
        XCTAssertEqual(ShelfSyncCrypto.normalizeServerURLString("example.com:8787"), "http://example.com:8787")
        XCTAssertEqual(ShelfSyncCrypto.normalizeServerURLString("foo:bar:baz"), "http://foo:bar:baz")
        XCTAssertNil(LocalSendClient.validPort(0))
        XCTAssertNil(LocalSendClient.validPort(70_000))
        XCTAssertEqual(LocalSendClient.validPort(53317), 53317)
    }

    // MARK: 5. LocalSendClient 按需发送文本（204）与文件流式上传端到端测试

    func testLocalSendClientSendsTextAndFileToMockReceiver() async throws {
        final class MockLocalSendReceiver: @unchecked Sendable {
            private let queue = DispatchQueue(label: "com.anshot.test.mock-localsend")
            private var listener: NWListener?
            private let lock = NSLock()
            var receivedText: String?
            var receivedFileBytes: Data?

            func start() async throws -> UInt16 {
                let l = try NWListener(using: .tcp)
                listener = l
                return try await withCheckedThrowingContinuation { cont in
                    final class Once: @unchecked Sendable { var done = false }
                    let once = Once()
                    l.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            guard !once.done else { return }
                            once.done = true
                            cont.resume(returning: l.port?.rawValue ?? 0)
                        case .failed(let err):
                            guard !once.done else { return }
                            once.done = true
                            cont.resume(throwing: err)
                        default:
                            break
                        }
                    }
                    l.newConnectionHandler = { [weak self] conn in
                        self?.handle(conn)
                    }
                    l.start(queue: queue)
                }
            }

            func stop() {
                listener?.cancel()
                listener = nil
            }

            private func handle(_ conn: NWConnection) {
                conn.start(queue: queue)
                final class RecvBox: @unchecked Sendable { var buf = Data() }
                let box = RecvBox()
                @Sendable func readMore() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
                        guard let self else { return }
                        if let data { box.buf.append(data) }
                        let sep = Data("\r\n\r\n".utf8)
                        if let range = box.buf.range(of: sep) {
                            let headStr = String(data: box.buf.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
                            let lines = headStr.components(separatedBy: "\r\n")
                            let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                            var cl = 0
                            for line in lines.dropFirst() {
                                if line.lowercased().hasPrefix("content-length:") {
                                    cl = Int(line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
                                }
                            }
                            let bodyStart = range.upperBound
                            if box.buf.count - bodyStart >= cl {
                                let body = box.buf.subdata(in: bodyStart..<(bodyStart + cl))
                                let resp = self.route(target: target, body: body)
                                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                                return
                            }
                        }
                        if isComplete { conn.cancel(); return }
                        readMore()
                    }
                }
                readMore()
            }

            private func route(target: String, body: Data) -> Data {
                if target.hasPrefix("/api/localsend/v2/prepare-upload") {
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                       let files = obj["files"] as? [String: [String: Any]]
                    {
                        if files.count == 1, let only = files.values.first,
                           (only["fileType"] as? String) == "text/plain",
                           let preview = only["preview"] as? String
                        {
                            lock.lock(); receivedText = preview; lock.unlock()
                            return Data("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                        }
                        var tokMap: [String: String] = [:]
                        for k in files.keys { tokMap[k] = "tok-\(k)" }
                        let json = (try? JSONSerialization.data(withJSONObject: ["sessionId": "sess-1", "files": tokMap])) ?? Data()
                        var raw = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n".utf8)
                        raw.append(json)
                        return raw
                    }
                }
                if target.hasPrefix("/api/localsend/v2/upload") {
                    lock.lock(); receivedFileBytes = body; lock.unlock()
                    return Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                }
                return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
        }

        let mock = MockLocalSendReceiver()
        let port = try await mock.start()
        defer { mock.stop() }

        let peer = LocalSendPeer(
            fingerprint: "mock-peer-fp",
            alias: "测试手机",
            ip: "127.0.0.1",
            port: Int(port),
            protocolScheme: "http"
        )
        let client = LocalSendClient(deviceAlias: "TestMac")

        // 1. 文本直推（204 No Content）
        try await client.sendText("验证码 918273", to: peer)
        XCTAssertEqual(mock.receivedText, "验证码 918273")

        // 2. 文件流式发送
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("ls-send-\(UUID().uuidString).png")
        let filePayload = Data((0..<16_384).map { UInt8($0 & 0xFF) })
        try filePayload.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        try await client.sendFiles([tmpFile], to: peer)
        XCTAssertEqual(mock.receivedFileBytes, filePayload)
    }

    // MARK: 6. 脱敏演示数据种子验证

    @MainActor
    func testSeedDemoItemsPopulatesSanitizedShelfCards() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("anshot-demo-seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardHistoryStore(directory: dir, automaticallyStartsMonitoring: false)
        let seeded = store.seedDemoItems()
        XCTAssertEqual(seeded.count, 3)
        XCTAssertTrue(store.items.contains { $0.kind == .link })
        XCTAssertTrue(store.items.contains { $0.kind == .color })
        XCTAssertTrue(store.items.contains { $0.kind == .text })
    }

    // MARK: 7. 多网卡直连路由下发与 .local 主机名规范化

    func testLocalHostNameNormalizationAndDirectEndpointsGeneration() throws {
        XCTAssertEqual(ShelfLANRelayServer.normalizeLocalHostName("AnLins-MacBook-Pro.local."), "AnLins-MacBook-Pro.local")
        XCTAssertEqual(ShelfLANRelayServer.normalizeLocalHostName("Studio-Mac"), "Studio-Mac.local")
        XCTAssertNil(ShelfLANRelayServer.normalizeLocalHostName("localhost"))
        XCTAssertNil(ShelfLANRelayServer.normalizeLocalHostName("127.0.0.1"))
        XCTAssertNil(ShelfLANRelayServer.normalizeLocalHostName("192.168.31.15"))
        XCTAssertNil(ShelfLANRelayServer.normalizeLocalHostName("sync.example.com"))
        XCTAssertNil(ShelfLANRelayServer.normalizeLocalHostName("bad host!"))

        XCTAssertTrue(ShelfLANRelayServer.currentAdvertisedLanEndpoints(port: 0).isEmpty)
        let advertised = ShelfLANRelayServer.currentAdvertisedLanEndpoints(port: 8787)
        for url in advertised {
            XCTAssertTrue(url.hasPrefix("http://"))
            XCTAssertTrue(url.hasSuffix(":8787"))
        }
    }

    func testWebSocketHelloIncludesLearnedLanMetadataAndRefreshDoesNotCrash() async throws {
        let keys = ShelfSyncCrypto.deriveKeys(passphrase: "hello-direct-endpoints-test-pass")
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("anshot-ws-hello-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let server = ShelfLANRelayServer(
            blobDirectory: tmpDir.appendingPathComponent("blobs", isDirectory: true),
            receiveDirectory: tmpDir.appendingPathComponent("recv", isDirectory: true),
            bonjourServiceName: nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken
        )
        let port = try await server.start(preferredPort: 0)
        defer { server.stop() }

        let wsURL = URL(string: "ws://127.0.0.1:\(port)/ws?room=\(keys.roomID)&token=\(keys.authToken)&since=0&deviceId=test-dev&deviceName=TestPhone&platform=android")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: wsURL)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }

        let firstMsg = try await task.receive()
        guard case .string(let jsonText) = firstMsg,
              let data = jsonText.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            XCTFail("应收到合法 JSON hello 消息")
            return
        }
        XCTAssertEqual(obj["type"] as? String, "hello")
        if let expectedHost = ShelfLANRelayServer.currentLocalHostName() {
            XCTAssertEqual(obj["lanHostName"] as? String, expectedHost)
        }
        let expectedEndpoints = ShelfLANRelayServer.currentAdvertisedLanEndpoints(port: port)
        if !expectedEndpoints.isEmpty {
            XCTAssertEqual(obj["directEndpoints"] as? [String], expectedEndpoints)
        }

        // 调用刷新广播与推送多网卡端点，验证不会崩溃且能安全推送 presence
        server.refreshNetworkAdvertisement()
    }
}
