import AnShotCore
import AppKit
import CryptoKit
import Foundation
import Network
import Testing

@testable import AnShotUI

@MainActor
private final class SyncTestShortcutHost: ShortcutHosting {
    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendCaptureShortcut() -> Bool { true }
    func resumeCaptureShortcut() -> String? { nil }
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? { nil }
    func suspendPinToggleShortcut() -> Bool { true }
    func resumePinToggleShortcut() -> String? { nil }
}

@Suite("暂存坞优化与多端实时加密同步")
@MainActor
struct ShelfSyncAndPolishTests {

    private func makeTemporaryRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-sync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "com.anshot.test.sync.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    private func makeSmallPNG() throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 32,
                pixelsHigh: 24,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        for y in 0..<24 {
            for x in 0..<32 {
                rep.setColor(NSColor(srgbRed: CGFloat(x) / 31, green: CGFloat(y) / 23, blue: 0.65, alpha: 1), atX: x, y: y)
            }
        }
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: 1. 跨端端到端加密协议字节级一致性（macOS CryptoKit ↔ PWA WebCrypto / 纯 JS / OpenSSL）

    @Test("HKDF-SHA256 与 AES-256-GCM 与移动端 JS / OpenSSL 100% 字节级互通")
    func crossPlatformCryptoVectorExactMatch() throws {
        let passphrase = "anShot-demo-口令-2026!"
        let keys = ShelfSyncCrypto.deriveKeys(passphrase: passphrase)

        // 与 Node OpenSSL + sync-server/web/crypto.js 交叉核对过的确定性向量
        #expect(keys.roomID == "d8da41e948ad8d8bcde6fc08907c4620")
        #expect(keys.authToken == "4165a009eae37d727f3ca59af5382cbb6c7500f56a7a93aa46f334facaef0f7d")

        // 直接使用 Swift CryptoKit 解密由移动端 JS 生成的 AES-256-GCM 密文
        let jsCipherB64 = "AQIDBAUGBwgJCgsMfw/eCrmlqmfosPIX4Gk0eYYT8MJhHHLmnQODsZzOGTVS4jj2B3sOcQtgq1SJjClCJCx2Hh0HG81eFDRI+DeNn1vbem/rrnbAO7SE39MLHzDPe3CUq5CvaTmKwQdwD9oNig=="
        let jsCombined = try #require(Data(base64Encoded: jsCipherB64))
        let decrypted = try ShelfSyncCrypto.decrypt(jsCombined, using: keys.aesKey)
        let text = String(data: decrypted, encoding: .utf8)
        #expect(text == "你好 anShot 跨端加密同步测试 🚀 1234567890 abcdefghijklmnopqrstuvwxyz")

        // 反向：使用相同固定 nonce 在 Swift 加密，密文必须与 JS/OpenSSL 完全逐字节一致
        let nonce = try AES.GCM.Nonce(data: Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]))
        let swiftCombined = try ShelfSyncCrypto.encrypt(
            Data("你好 anShot 跨端加密同步测试 🚀 1234567890 abcdefghijklmnopqrstuvwxyz".utf8),
            using: keys.aesKey,
            nonce: nonce
        )
        #expect(swiftCombined.base64EncodedString() == jsCipherB64)

        // 篡改密文任意 1 bit 必须抛错拒绝
        var tampered = swiftCombined
        tampered[15] ^= 0xFF
        #expect(throws: (any Error).self) {
            _ = try ShelfSyncCrypto.decrypt(tampered, using: keys.aesKey)
        }
    }

    @Test("智能扫码引导链接使用 /pair#s= 片段编码，原生客户端协议使用 anshot-sync://pair 且均可生成清晰二维码")
    func pairingURLAndQRCodeGeneration() throws {
        _ = NSApplication.shared
        let url = try #require(
            ShelfSyncCrypto.smartPairingURL(
                serverURL: "https://sync.example.com/",
                passphrase: "abcd-efgh-2345",
                accessKey: "my-key"
            )
        )
        #expect(url.absoluteString.hasPrefix("https://sync.example.com/pair#s="))
        let fragment = try #require(url.fragment)
        #expect(fragment.hasPrefix("s="))

        // 解码 base64url 验证参数无损
        var b64 = String(fragment.dropFirst(2))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        let jsonData = try #require(Data(base64Encoded: b64))
        let obj = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: String])
        #expect(obj["u"] == "https://sync.example.com")
        #expect(obj["p"] == "abcd-efgh-2345")
        #expect(obj["k"] == "my-key")

        let qr = ShelfSyncCrypto.generateQRCodeImage(for: url.absoluteString, size: 180)
        #expect(qr != nil)
        #expect(qr?.size.width == 180)
        #expect(qr?.size.height == 180)

        // 原生手机客户端扫码协议（anshot-sync://pair?s=...）
        let appURL = try #require(
            ShelfSyncCrypto.appPairingURL(
                serverURL: "http://192.168.1.25:8788",
                passphrase: "abcd-efgh-2345",
                accessKey: "my-key"
            )
        )
        #expect(appURL.scheme == "anshot-sync")
        #expect(appURL.host == "pair")
        #expect(appURL.query?.hasPrefix("s=") == true)

        // 验证单一智能双向 iOS 快捷指令 plist 构造合法（无菜单弹窗、带智能双向同步接口与防覆盖哨兵）
        let scConfig = IOSShortcutConfig(
            serverURL: "http://192.168.1.25:8788",
            roomID: "room_demo_123",
            authToken: "token_demo_456"
        )
        let rawPlist = try IOSShortcutGenerator.buildUnsignedWorkflowData(kind: .sync, config: scConfig)
        let parsed = try PropertyListSerialization.propertyList(from: rawPlist, format: nil) as? [String: Any]
        let actions = try #require(parsed?["WFWorkflowActions"] as? [[String: Any]])
        let actionIDs = actions.compactMap { $0["WFWorkflowActionIdentifier"] as? String }
        #expect(!actionIDs.isEmpty)
        #expect(!actionIDs.contains("is.workflow.actions.choosefrommenu"), "智能同步快捷指令不得弹出啰嗦的拉取/推送选择菜单")
        #expect(actionIDs.contains("is.workflow.actions.getitemtype"), "必须先识别剪贴板本地类型，避免 URL 走 File Body 被自动抓成 HTML 网页源码")
        #expect(actionIDs.contains("is.workflow.actions.text.match"))
        #expect(actionIDs.contains("is.workflow.actions.downloadurl"))
        #expect(actionIDs.contains("is.workflow.actions.setvariable"), "必须显式写入 AnShotResp 变量，避免跨版本嵌套 End If 输出丢失")
        #expect(actionIDs.contains("is.workflow.actions.conditional"))
        #expect(actionIDs.contains("is.workflow.actions.setclipboard"))
        #expect(actionIDs.contains("is.workflow.actions.notification"), "执行完成必须给出静默横幅反馈，避免用户感知为无反应")
        let bodyTypes = actions.compactMap { ($0["WFWorkflowActionParameters"] as? [String: Any])?["WFHTTPBodyType"] as? String }
        #expect(bodyTypes.contains("JSON"), "URL 与纯文本必须走 JSON Body，彻底杜绝网页 HTML 抓取")
        #expect(bodyTypes.contains("File"), "图片分支仍需保留 File 二进制上传")
        let urlValues = actions.compactMap { ($0["WFWorkflowActionParameters"] as? [String: Any])?["WFURL"] as? String }
        #expect(urlValues.contains(where: { $0.contains("/api/v1/shortcuts/sync") && $0.contains("v=2") }))
        #expect(urlValues.contains(where: { $0.contains("force=push") }))

        // 验证通用导入版模板（单源 Swift 生成器）同样合法并携带 1 步导入问题、空配置守卫与词典解析动作
        let templatePlist = try IOSShortcutGenerator.buildUnsignedTemplateWorkflowData(kind: .sync)
        let templateParsed = try PropertyListSerialization.propertyList(from: templatePlist, format: nil) as? [String: Any]
        let templateActions = try #require(templateParsed?["WFWorkflowActions"] as? [[String: Any]])
        let templateQuestions = try #require(templateParsed?["WFWorkflowImportQuestions"] as? [[String: Any]])
        #expect(templateQuestions.count == 1)
        let templateActionIDs = templateActions.compactMap { $0["WFWorkflowActionIdentifier"] as? String }
        #expect(templateActionIDs.contains("is.workflow.actions.detect.dictionary"))
        #expect(templateActionIDs.contains("is.workflow.actions.getvalueforkey"))
        #expect(templateActionIDs.contains("is.workflow.actions.exit"))
        #expect(templateActionIDs.contains("is.workflow.actions.setvariable"))
        #expect(templateActionIDs.contains("is.workflow.actions.downloadurl"))
        #expect(templateActionIDs.contains("is.workflow.actions.setclipboard"))
        #expect(templateActionIDs.contains("is.workflow.actions.notification"))
    }

    // MARK: 2. 暂存坞本轮交互修复验证（一键新建分组、设置页搜索与状态栏快照）

    @Test("一键新建分组自动递增命名、避开重名并轮换色标")
    func autoNamedCollectionCreation() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pb = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.pb.\(UUID().uuidString)"))
        let store = ClipboardHistoryStore(directory: root, userDefaults: defaults, pasteboard: pb)

        let c1 = store.createAutoNamedCollection()
        let c2 = store.createAutoNamedCollection()
        #expect(c1.name == "分组 1")
        #expect(c2.name == "分组 2")
        #expect(c1.colorHex != c2.colorHex)

        // 手动改名与纯色圆点换色
        #expect(store.updateCollection(id: c1.id, name: "工作常用", colorHex: "#EF4444"))
        #expect(store.collection(for: c1.id)?.name == "工作常用")
        #expect(store.collection(for: c1.id)?.colorHex == "#EF4444")

        // 若「分组 3」已存在，下一个自动命名应跳过并生成「分组 4」
        _ = store.createCollection(name: "分组 3")
        let c4 = store.createAutoNamedCollection()
        #expect(c4.name == "分组 4")
    }

    @Test("多端同步设置页可正常渲染与搜索命中，状态栏快照支持暂存坞展开与条数三态")
    func syncSettingsPageAndStatusBarSnapshot() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(store: defaults)
        let host = SyncTestShortcutHost()
        let controller = SettingsWindowController(settings: settings, shortcutHost: host)
        let window = try #require(controller.window)
        defer { window.close() }

        controller.showPageForDiagnostics(.sync)
        #expect(controller.currentPageForDiagnostics == .sync)
        controller.applySearchForTesting("Android")
        #expect(controller.visibleSidebarPagesForTesting.contains(.sync))
        controller.applySearchForTesting("自部署")
        #expect(controller.visibleSidebarPagesForTesting.contains(.sync))
        controller.applySearchForTesting("skill")
        #expect(controller.visibleSidebarPagesForTesting.contains(.general))
        controller.applySearchForTesting("mcp")
        #expect(controller.visibleSidebarPagesForTesting.contains(.general))

        // 验证内置 Agent Skill 单源可读且内容完整
        let bundledSkill = try #require(SettingsWindowController.loadBundledAgentSkillMarkdown())
        #expect(bundledSkill.contains("ocr_screenshot"))
        #expect(bundledSkill.contains("inspect_window_elements"))
        #expect(bundledSkill.contains("record_screen"))
        #expect(bundledSkill.utf8.count < 4096)

        // 验证同源原生 MCP / Skill 详情 Sheet 可正常构造并响应 Esc 关闭
        var mcpClosed = false
        let mcpSheet = SettingsDetailSheetPanel.makeMCPGuideSheet(onCopyConfig: {}, onClose: { mcpClosed = true })
        mcpSheet.cancelOperation(nil)
        #expect(mcpClosed == true)

        var skillClosed = false
        let skillSheet = SettingsDetailSheetPanel.makeSkillPreviewSheet(
            skillMarkdown: bundledSkill,
            onCopyAll: {},
            onInstallToFolder: {},
            onClose: { skillClosed = true }
        )
        skillSheet.cancelOperation(nil)
        #expect(skillClosed == true)

        let menuController = StatusBarMenuPopoverController()
        let actions = StatusBarMenuActions(
            onRequestPermission: {}, onOpenScreenRecordingSettings: {},
            onDisableClickThrough: {}, onStopRecording: {},
            onToggleRecordingPause: {}, onCancelRecording: {},
            onCapture: {}, onWindowCapture: {}, onLongScreenshot: {},
            onRecording: {}, onFullScreenRecording: {}, onOCR: {},
            onOCRTranslate: {}, onSelectionTranslate: {},
            onToggleSelectionTranslateFloating: {}, onToggleTopDockShelf: {},
            onOpenImageStudio: {}, onStartDemoWhiteboard: {}, onOpenHistory: {},
            makePinSubmenu: { NSMenu() }, makeMoreMenu: { NSMenu() },
            onOpenSettings: {}, onQuit: {}
        )
        func labels(for snapshot: StatusBarMenuSnapshot) -> Set<String> {
            let view = menuController.makeAuditViewForTesting(snapshot: snapshot, actions: actions)
            var out: [String] = []
            func walk(_ v: NSView) {
                if let tf = v as? NSTextField { out.append(tf.stringValue) }
                for child in v.subviews { walk(child) }
            }
            walk(view)
            return Set(out)
        }

        let snapCollapsed = StatusBarMenuSnapshot(
            permission: .granted, isRecording: false, isRecordingPaused: false,
            recordingElapsedText: "", exportProgressPercent: nil, clickThroughPinCount: 0,
            pinCount: 0, pinLimit: 8, historyCount: 12,
            isTopDockShelfEnabled: true, isTopDockShelfVisible: false, shelfItemCount: 9,
            isSelectionTranslateFloatingEnabled: false,
            captureShortcut: "⌃1", windowCaptureShortcut: "⌃S", longScreenshotShortcut: "⌃D",
            ocrShortcut: "⌃F", ocrTranslateShortcut: "⌥S", selectionTranslateShortcut: nil, recordingShortcut: "⌃R"
        )
        #expect(labels(for: snapCollapsed).contains("展开 · 9 条"))

        var snapExpanded = snapCollapsed
        snapExpanded.isTopDockShelfVisible = true
        #expect(labels(for: snapExpanded).contains("已展开 · 点击收起"))

        let snapDisabled = StatusBarMenuSnapshot(
            permission: .granted, isRecording: false, isRecordingPaused: false,
            recordingElapsedText: "", exportProgressPercent: nil, clickThroughPinCount: 0,
            pinCount: 0, pinLimit: 8, historyCount: 12,
            isTopDockShelfEnabled: false, isTopDockShelfVisible: false, shelfItemCount: 0,
            isSelectionTranslateFloatingEnabled: false,
            captureShortcut: "⌃1", windowCaptureShortcut: "⌃S", longScreenshotShortcut: "⌃D",
            ocrShortcut: "⌃F", ocrTranslateShortcut: "⌥S", selectionTranslateShortcut: nil, recordingShortcut: "⌃R"
        )
        #expect(labels(for: snapDisabled).contains("已关闭 · 点击开启"))
    }

    // MARK: 3. 真实端到端联调：macOS ShelfSyncService ↔ Go 自部署中继服务端

    @Test("端到端真实 WebSocket 实时加密同步：文本、图片 Blob、置顶收藏与 iOS 快捷指令")
    func endToEndRealtimeEncryptedSyncWithGoServer() async throws {
        // 定位仓库 sync-server 目录；若测试环境无 go 工具链则安全跳过。
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AnShotUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let syncServerDir = repoRoot.appendingPathComponent("sync-server")
        guard FileManager.default.fileExists(atPath: syncServerDir.appendingPathComponent("go.mod").path) else {
            return
        }

        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let binaryURL = workDir.appendingPathComponent("anshot-sync-server")
        let dataDir = workDir.appendingPathComponent("server-data")

        // 1) 探测 Go 工具链（CI 会通过 setup-go 预装；本地纯无 Go 环境安全跳过）
        let goExecutable: URL? = {
            let candidates = [
                ProcessInfo.processInfo.environment["GO_BIN"],
                "/opt/homebrew/bin/go",
                "/usr/local/go/bin/go",
                "/usr/local/bin/go",
            ].compactMap { $0 }
            for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            let whichProc = Process()
            whichProc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            whichProc.arguments = ["go"]
            let outPipe = Pipe()
            whichProc.standardOutput = outPipe
            whichProc.standardError = FileHandle.nullDevice
            try? whichProc.run()
            whichProc.waitUntilExit()
            guard whichProc.terminationStatus == 0 else { return nil }
            let resolved = String(
                data: outPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return resolved.isEmpty ? nil : URL(fileURLWithPath: resolved)
        }()
        guard let goExecutable else {
            return
        }

        // 编译 Go 同步服务端单二进制
        let buildProc = Process()
        buildProc.executableURL = goExecutable
        buildProc.arguments = ["build", "-o", binaryURL.path, "."]
        buildProc.currentDirectoryURL = syncServerDir
        try buildProc.run()
        buildProc.waitUntilExit()
        try #require(buildProc.terminationStatus == 0, "编译 sync-server 失败")

        // 2) 找一个本地空闲端口启动服务端
        let port = Int.random(in: 28000...48000)
        let serverURLString = "http://127.0.0.1:\(port)"
        let serverProc = Process()
        serverProc.executableURL = binaryURL
        serverProc.arguments = ["-addr", "127.0.0.1:\(port)", "-data", dataDir.path]
        serverProc.standardOutput = Pipe()
        serverProc.standardError = Pipe()
        try serverProc.run()
        defer {
            if serverProc.isRunning {
                serverProc.terminate()
                serverProc.waitUntilExit()
            }
        }

        // 等待 /healthz 就绪（最多 3 秒）
        var serverReady = false
        for _ in 0..<30 {
            if let (_, resp) = try? await URLSession.shared.data(from: URL(string: "\(serverURLString)/healthz")!),
               (resp as? HTTPURLResponse)?.statusCode == 200
            {
                serverReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(serverReady, "本地同步服务端未在规定时间内就绪")

        // 3) 构造两套完全隔离的客户端（模拟 MacBook 与另一台设备）
        let (defaultsA, suiteA) = try makeDefaults()
        let (defaultsB, suiteB) = try makeDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }
        let pbA = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.syncA.\(UUID().uuidString)"))
        let pbB = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.syncB.\(UUID().uuidString)"))
        let storeA = ClipboardHistoryStore(directory: workDir.appendingPathComponent("storeA"), userDefaults: defaultsA, pasteboard: pbA)
        let storeB = ClipboardHistoryStore(directory: workDir.appendingPathComponent("storeB"), userDefaults: defaultsB, pasteboard: pbB)

        let sharedPass = ShelfSyncCrypto.generateStrongPassphrase()
        let prefsA = ShelfSyncPreferences(defaults: defaultsA)
        prefsA.isEnabled = true
        prefsA.serverURL = serverURLString
        prefsA.passphrase = sharedPass
        prefsA.deviceName = "MacBook Pro"
        prefsA.autoCopyRemoteToPasteboard = false

        let prefsB = ShelfSyncPreferences(defaults: defaultsB)
        #expect(prefsB.allowPlaintextShortcuts, "iOS 快捷指令通道应默认开启，避免 iPhone 扫码安装后收不到内容或推送被静默丢弃")
        prefsB.isEnabled = true
        prefsB.serverURL = serverURLString
        prefsB.passphrase = sharedPass
        prefsB.deviceName = "iMac Studio"
        prefsB.autoCopyRemoteToPasteboard = true

        let serviceA = ShelfSyncService(preferences: prefsA, store: storeA)
        let serviceB = ShelfSyncService(preferences: prefsB, store: storeB)
        defer {
            serviceA.stop()
            serviceB.stop()
        }

        // 4) 验证 testConnection 探测
        let probe = await serviceA.testConnection()
        guard case .success(let probeInfo) = probe else {
            Issue.record("测试连接应成功")
            return
        }
        #expect(probeInfo.rttMs < 1000)

        // 5) 双端建立实时 WebSocket 长连接
        serviceA.applyPreferences()
        serviceB.applyPreferences()
        for _ in 0..<30 {
            if serviceA.state.isConnected && serviceB.state.isConnected { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(serviceA.state.isConnected)
        #expect(serviceB.state.isConnected)

        // 6) 设备 A 新增文本 → 设备 B 实时解密落库并写入剪贴板（无自回环）
        let textItem = try #require(storeA.addText("来自 MacBook 的端到端加密消息 9527"))
        storeA.togglePin(id: textItem.id)
        storeA.toggleFavorite(id: textItem.id)

        var syncedTextOnB: ShelfClipboardItem?
        for _ in 0..<40 {
            if let found = storeB.items.first(where: { $0.textContent == "来自 MacBook 的端到端加密消息 9527" }),
               found.isPinned && found.isFavorite
            {
                syncedTextOnB = found
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(syncedTextOnB != nil, "设备 B 必须毫秒级收到加密文本及置顶/收藏状态")
        #expect(pbB.string(forType: .string) == "来自 MacBook 的端到端加密消息 9527")
        #expect(storeA.items.count == 1, "设备 A 绝不能出现自回环重复条目")

        // 7) 设备 A 写入图片 → 加密 Blob 上传 → 设备 B 下载解密落盘
        let pngData = try makeSmallPNG()
        let imgURL = workDir.appendingPathComponent("sample.png")
        try pngData.write(to: imgURL)
        _ = storeA.addImage(filePath: imgURL.path, title: "测试截图")

        var syncedImageOnB: ShelfClipboardItem?
        for _ in 0..<60 {
            if let img = storeB.items.first(where: { $0.kind == .image }) {
                syncedImageOnB = img
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let receivedImage = try #require(syncedImageOnB, "设备 B 必须收到加密图片 Blob 并落盘")
        let receivedPath = try #require(receivedImage.imagePath)
        #expect(FileManager.default.fileExists(atPath: receivedPath))

        // 8) 模拟 iOS 快捷指令推送明文 → 设备 B 实时接收
        let keys = ShelfSyncCrypto.deriveKeys(passphrase: sharedPass)
        var shortcutReq = URLRequest(url: URL(string: "\(serverURLString)/api/v1/shortcuts/push")!)
        shortcutReq.httpMethod = "POST"
        shortcutReq.httpBody = Data("来自 iPhone 快捷指令的实时文字".utf8)
        shortcutReq.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        shortcutReq.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        shortcutReq.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        shortcutReq.setValue("iPhone", forHTTPHeaderField: "X-Device-Name")
        let (_, scResp) = try await URLSession.shared.data(for: shortcutReq)
        #expect((scResp as? HTTPURLResponse)?.statusCode == 200)

        var shortcutReceived = false
        for _ in 0..<40 {
            if storeB.items.contains(where: { $0.textContent == "来自 iPhone 快捷指令的实时文字" }) {
                shortcutReceived = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(shortcutReceived, "macOS 应实时收到来自 iOS 快捷指令通道的推送")

        // 9) 关闭同步 → 状态归零、Store 钩子彻底解绑（后台零占用）
        serviceA.stop()
        serviceB.stop()
        #expect(serviceA.state == .disabled)
        #expect(storeA.onLocalItemUpserted == nil)
        #expect(storeB.onLocalItemDeleted == nil)
    }

    // MARK: 4. 局域网直连（免部署）内置中继全链路端到端验证

    @Test("局域网免部署直连：自动起本机中继、提供智能配对引导页与快捷指令、历史预热、图文双向同步与关闭即停")
    func lanDirectZeroDeployEndToEndSync() async throws {
        // 1) 智能引导页、官方预签名快捷指令与局域网 IP 过滤校验
        let webRoot = try #require(ShelfLANNetworkInspector.locateBundledWebRoot())
        #expect(FileManager.default.fileExists(atPath: webRoot.appendingPathComponent("pair.html").path))
        #expect(FileManager.default.fileExists(atPath: webRoot.appendingPathComponent("crypto.js").path))
        #expect(FileManager.default.fileExists(atPath: webRoot.appendingPathComponent("shortcuts/anShot-Sync.shortcut").path))
        #expect(!FileManager.default.fileExists(atPath: webRoot.appendingPathComponent("index.html").path))
        for iface in ShelfLANNetworkInspector.detectLocalIPv4Interfaces() {
            #expect(!iface.ipAddress.hasPrefix("127."))
            #expect(!iface.ipAddress.hasPrefix("169.254."))
        }

        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let (defaultsMac, suiteMac) = try makeDefaults()
        let (defaultsPhone, suitePhone) = try makeDefaults()
        defer {
            defaultsMac.removePersistentDomain(forName: suiteMac)
            defaultsPhone.removePersistentDomain(forName: suitePhone)
        }

        let pbMac = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.lanMac.\(UUID().uuidString)"))
        let pbPhone = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.lanPhone.\(UUID().uuidString)"))
        let storeMac = ClipboardHistoryStore(directory: workDir.appendingPathComponent("mac"), userDefaults: defaultsMac, pasteboard: pbMac)
        let storePhone = ClipboardHistoryStore(directory: workDir.appendingPathComponent("phone"), userDefaults: defaultsPhone, pasteboard: pbPhone)

        // Mac 启动前暂存坞里已有历史记录 → 启用局域网直连后应自动预热给新连上来的手机
        _ = storeMac.addText("Mac 预先存在的历史记录 6688")

        let sharedPass = ShelfSyncCrypto.generateStrongPassphrase()
        let prefsMac = ShelfSyncPreferences(defaults: defaultsMac)
        prefsMac.mode = .lan
        prefsMac.isEnabled = true
        prefsMac.passphrase = sharedPass
        prefsMac.deviceName = "My Mac"
        prefsMac.autoCopyRemoteToPasteboard = true
        prefsMac.allowPlaintextShortcuts = true

        let serviceMac = ShelfSyncService(preferences: prefsMac, store: storeMac)
        serviceMac.bonjourEnabledForLAN = false
        serviceMac.lanPortOverrideForTesting = 0 // 系统分配空闲端口，杜绝测试端口冲突
        defer { serviceMac.stop() }

        serviceMac.applyPreferences()
        for _ in 0..<40 {
            if serviceMac.state.isConnected && serviceMac.activeLANPort > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let lanPort = serviceMac.activeLANPort
        #expect(lanPort > 0, "局域网直连应自动启动内置中继并绑定有效端口")
        #expect(serviceMac.state.isConnected)
        #expect(serviceMac.primaryWebSocketSessionCreateCountForTesting == 0, "局域网直连宿主必须走进程内直连桥，严禁建立 127.0.0.1 自回环 WebSocket")
        #expect(!serviceMac.hasActivePrimaryWebSocketSessionForTesting)

        let lanBase = "http://127.0.0.1:\(lanPort)"

        // 2) 验证内置局域网服务提供智能配对引导页 /pair、crypto.js、GitHub APK 外链配置与 iOS 快捷指令实时拉取 Mac 最新剪贴板
        let (pairData, pairResp) = try await URLSession.shared.data(from: URL(string: "\(lanBase)/pair")!)
        #expect((pairResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: pairData, encoding: .utf8)?.contains("anShot") == true)

        let (_, cryptoResp) = try await URLSession.shared.data(from: URL(string: "\(lanBase)/crypto.js")!)
        #expect((cryptoResp as? HTTPURLResponse)?.statusCode == 200)

        let (profileData, profileResp) = try await URLSession.shared.data(from: URL(string: "\(lanBase)/api/v1/shortcuts/profile")!)
        #expect((profileResp as? HTTPURLResponse)?.statusCode == 200)
        let profileObj = try #require(try JSONSerialization.jsonObject(with: profileData) as? [String: Any])
        #expect((profileObj["androidApkUrl"] as? String)?.contains("github.com/zzhang-AL/anShot") == true)

        // 验证 iOS 快捷指令在局域网模式下能实时拉取 Mac 本机最新文本（不再因房间加密而返回 204）
        let lanKeys = ShelfSyncCrypto.deriveKeys(passphrase: sharedPass)
        var latestReq = URLRequest(url: URL(string: "\(lanBase)/api/v1/shortcuts/latest?room=\(lanKeys.roomID)")!)
        latestReq.setValue("Bearer \(lanKeys.authToken)", forHTTPHeaderField: "Authorization")
        let (latestData, latestResp) = try await URLSession.shared.data(for: latestReq)
        #expect((latestResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: latestData, encoding: .utf8) == "Mac 预先存在的历史记录 6688")

        // 3) 模拟同一 Wi-Fi 下的手机连接 Mac 局域网中继，应立即收到预热的 Mac 历史记录
        let prefsPhone = ShelfSyncPreferences(defaults: defaultsPhone)
        prefsPhone.mode = .selfHosted
        prefsPhone.isEnabled = true
        prefsPhone.serverURL = lanBase
        prefsPhone.passphrase = sharedPass
        prefsPhone.deviceName = "Android 15"
        prefsPhone.autoCopyRemoteToPasteboard = false

        let servicePhone = ShelfSyncService(preferences: prefsPhone, store: storePhone)
        defer { servicePhone.stop() }
        servicePhone.applyPreferences()

        var gotPreseeded = false
        for _ in 0..<40 {
            if storePhone.items.contains(where: { $0.textContent == "Mac 预先存在的历史记录 6688" }) {
                gotPreseeded = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(gotPreseeded, "手机扫码接入局域网中继后应立即看到 Mac 预热的暂存坞历史")

        // 4) 手机推送一条新文本 → Mac 毫秒级收到并自动写入 Mac 剪贴板
        _ = storePhone.addText("来自同 Wi-Fi 手机的验证码 314159")
        var macGotPhoneText = false
        for _ in 0..<40 {
            if storeMac.items.contains(where: { $0.textContent == "来自同 Wi-Fi 手机的验证码 314159" }) {
                macGotPhoneText = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(macGotPhoneText)
        #expect(pbMac.string(forType: .string) == "来自同 Wi-Fi 手机的验证码 314159")

        // 5) Mac 发图片 → 经内置局域网中继加密 Blob → 手机下载解密落盘
        let pngData = try makeSmallPNG()
        let imgURL = workDir.appendingPathComponent("lan-shot.png")
        try pngData.write(to: imgURL)
        _ = storeMac.addImage(filePath: imgURL.path, title: "局域网截图")

        var phoneGotImage: ShelfClipboardItem?
        for _ in 0..<60 {
            if let img = storePhone.items.first(where: { $0.kind == .image }) {
                phoneGotImage = img
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let receivedLANImage = try #require(phoneGotImage, "手机端必须收到局域网加密图片并落盘")
        #expect(FileManager.default.fileExists(atPath: receivedLANImage.imagePath ?? ""))

        // 6) 关闭同步 → 局域网中继立即停止、端口清零、彻底释放
        servicePhone.stop()
        serviceMac.stop()
        #expect(serviceMac.activeLANPort == 0)
        #expect(serviceMac.state == .disabled)
    }

    @Test("回归：点击多端同步总开关与模式切换器不得被刷新逻辑弹回，端口被占时自动顺延")
    func syncToggleAndModeSwitchDoNotBounceBackAndPortAutoAdvances() async throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 备份并还原 standard 中多端同步状态，避免单测污染用户本机配置
        let stdPrefs = ShelfSyncPreferences(defaults: .standard)
        let savedEnabled = stdPrefs.isEnabled
        let savedMode = stdPrefs.mode
        defer {
            stdPrefs.isEnabled = savedEnabled
            stdPrefs.mode = savedMode
        }
        stdPrefs.isEnabled = false
        stdPrefs.mode = .lan

        let settings = AppSettings(store: defaults)
        let controller = SettingsWindowController(settings: settings, shortcutHost: SyncTestShortcutHost())
        let window = try #require(controller.window)
        defer { window.close() }

        controller.showPageForDiagnostics(.sync)
        #expect(!controller.isSyncToggleOnForTesting)

        // 模拟用户打开总开关：必须真正变为开启且不被弹回
        controller.simulateSyncToggleForTesting(enabled: true)
        #expect(controller.isSyncToggleOnForTesting, "点击启用多端同步开关不得被弹回关闭")
        #expect(stdPrefs.isEnabled == true)

        // 模拟在全部 4 种模式间切换：两套引导必须严格互斥分离且不弹回
        #expect(controller.isSyncLANGuideVisibleForTesting)
        #expect(!controller.isSyncSelfHostedGuideVisibleForTesting)

        controller.simulateSyncModeSelectForTesting(.lanWithSelfHosted)
        #expect(stdPrefs.mode == .lanWithSelfHosted)
        #expect(controller.selectedSyncModeIndexForTesting == ShelfSyncMode.allCases.firstIndex(of: .lanWithSelfHosted))
        #expect(!controller.isSyncLANGuideVisibleForTesting)
        #expect(controller.isSyncSelfHostedGuideVisibleForTesting)

        controller.simulateSyncModeSelectForTesting(.lanWithTailscale)
        #expect(stdPrefs.mode == .lanWithTailscale)
        #expect(controller.selectedSyncModeIndexForTesting == ShelfSyncMode.allCases.firstIndex(of: .lanWithTailscale))
        #expect(controller.isSyncLANGuideVisibleForTesting)
        #expect(!controller.isSyncSelfHostedGuideVisibleForTesting)

        controller.simulateSyncModeSelectForTesting(.selfHosted)
        #expect(stdPrefs.mode == .selfHosted)
        #expect(controller.selectedSyncModeIndexForTesting == ShelfSyncMode.allCases.firstIndex(of: .selfHosted))
        #expect(!controller.isSyncLANGuideVisibleForTesting)
        #expect(controller.isSyncSelfHostedGuideVisibleForTesting)

        controller.simulateSyncModeSelectForTesting(.lan)
        #expect(stdPrefs.mode == .lan)
        #expect(controller.selectedSyncModeIndexForTesting == 0)
        #expect(controller.isSyncLANGuideVisibleForTesting)
        #expect(!controller.isSyncSelfHostedGuideVisibleForTesting)

        controller.simulateSyncToggleForTesting(enabled: false)
        #expect(!controller.isSyncToggleOnForTesting)
        #expect(stdPrefs.isEnabled == false)

        // 端口冲突顺延验证：先启动一个局域网服务占住端口 P，再以首选端口 P 启动第二个服务必须自动顺延到 P+1
        let relay1 = ShelfLANRelayServer(bonjourServiceName: nil)
        let relay2 = ShelfLANRelayServer(bonjourServiceName: nil)
        defer {
            relay1.stop()
            relay2.stop()
        }
        let port1 = try await relay1.start(preferredPort: 0)
        #expect(ShelfLANRelayServer.isPortInUseLocally(port1))
        let port2 = try await relay2.start(preferredPort: port1)
        #expect(port2 != port1, "首选端口已被占用时必须自动顺延避冲突")
    }

    @Test("回归：暂存坞面板必须按需获取焦点且点击卡片自动粘贴前立即撤出搜索框焦点与窗口")
    func shelfClickAutoPasteNeverTargetsSearchField() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pb = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.pb.\(UUID().uuidString)"))
        let store = ClipboardHistoryStore(directory: root, userDefaults: defaults, pasteboard: pb)
        let item = try #require(store.addText("需要直接输入到外部输入框的文本"))

        let prefs = TopDockShelfPreferences(userDefaults: defaults)
        prefs.isEnabled = true
        prefs.autoPasteOnClick = true

        let controller = TopDockShelfController(store: store, preferences: prefs)
        controller.shelfAnimationDuration = 0.25
        controller.accessibilityTrustProvider = { true }
        defer { controller.discard() }

        controller.syncWithPreferences()
        controller.toggleShelf()

        let panel = try #require(controller.panelWindowForTesting as? NSPanel)
        #expect(panel.becomesKeyOnlyIfNeeded == true, "暂存坞 NSPanel 必须设置 becomesKeyOnlyIfNeeded 防止点击卡片时误聚焦搜索框")

        // 模拟用户此前在暂存坞搜索框里输入过内容导致搜索框持有 firstResponder
        func findSearchField(in view: NSView?) -> NSSearchField? {
            guard let view else { return nil }
            if let sf = view as? NSSearchField { return sf }
            for sub in view.subviews {
                if let found = findSearchField(in: sub) { return found }
            }
            return nil
        }
        let searchField = try #require(findSearchField(in: panel.contentView))
        panel.makeFirstResponder(searchField)

        var dispatched = false
        var wasVisibleAtDispatch = true
        var wasKeyAtDispatch = true
        var firstResponderWasTextAtDispatch = true

        controller.pasteCommandDispatcher = { (_: NSRunningApplication?) in
            dispatched = true
            wasVisibleAtDispatch = panel.isVisible || controller.isShelfVisible
            wasKeyAtDispatch = panel.isKeyWindow
            firstResponderWasTextAtDispatch = (panel.firstResponder is NSText) || (panel.firstResponder === searchField)
            return true
        }

        let outcome = controller.activateCardWithOutcome(item, forceCopyOnly: false)
        #expect(outcome == .pastedDirectly)
        #expect(dispatched == true)
        #expect(wasVisibleAtDispatch == false, "投递 ⌘V 瞬间暂存坞必须已立刻 orderOut 隐藏，绝不能等动画结束")
        #expect(wasKeyAtDispatch == false, "投递 ⌘V 瞬间暂存坞绝不能仍是 keyWindow")
        #expect(firstResponderWasTextAtDispatch == false, "投递 ⌘V 瞬间搜索框绝不能仍持有焦点，防止粘贴进搜索框")
        #expect(pb.string(forType: .string) == "需要直接输入到外部输入框的文本")
    }

    @Test("智能双向同步端点（局域网中继）与同源品牌菜单栏图标验证")
    func smartShortcutSyncAndBrandMenuBarIcon() async throws {
        _ = NSApplication.shared

        // 1) 验证同源菜单栏图标：Template 模板态、18×18pt 尺寸且实际绘制出居中对称图腾墨水
        let menuIcon = AnShotBrandIcon.makeMenuBarIcon()
        #expect(menuIcon.isTemplate == true)
        #expect(menuIcon.size == NSSize(width: 18, height: 18))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 36,
            pixelsHigh: 36,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        menuIcon.draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
        NSGraphicsContext.restoreGraphicsState()
        // 正中央应有实心快门星芒像素，四周角标区域也应有墨水像素
        let centerAlpha = rep.colorAt(x: 18, y: 18)?.alphaComponent ?? 0
        #expect(centerAlpha > 0.8, "同源菜单栏图标正中必须绘制出居中快门星芒")
        var opaqueCount = 0
        for y in 0..<36 {
            for x in 0..<36 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                opaqueCount += 1
            }
        }
        #expect(opaqueCount > 120 && opaqueCount < 700, "菜单栏图标视觉墨水密度应适中通透，实际 \(opaqueCount)")

        // 2) 验证局域网中继 POST /api/v1/shortcuts/sync 的智能双向同步：拉取 → noop → 推送 → 再拉取
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let relay = ShelfLANRelayServer(blobDirectory: workDir.appendingPathComponent("blobs"), bonjourServiceName: nil)
        let port = try await relay.start(preferredPort: 0)
        defer { relay.stop() }

        final class SnapshotBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: LANShortcutClipboardSnapshot?
            func set(_ v: LANShortcutClipboardSnapshot?) { lock.lock(); value = v; lock.unlock() }
            func get() -> LANShortcutClipboardSnapshot? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let snapBox = SnapshotBox()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        snapBox.set(LANShortcutClipboardSnapshot(
            contentType: "text/plain; charset=utf-8",
            data: Data("Mac 初始文本 1001".utf8),
            createdAtMs: nowMs
        ))
        relay.latestClipboardProvider = { snapBox.get() }

        let keys = ShelfSyncCrypto.deriveKeys(passphrase: ShelfSyncCrypto.generateStrongPassphrase())
        let base = "http://127.0.0.1:\(port)"

        func callSync(_ body: Data, contentType: String = "text/plain; charset=utf-8", extraQuery: String = "") async throws -> (Int, String, Data) {
            var req = URLRequest(url: URL(string: "\(base)/api/v1/shortcuts/sync?room=\(keys.roomID)\(extraQuery)")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = try #require(resp as? HTTPURLResponse)
            return (http.statusCode, http.value(forHTTPHeaderField: "X-AnShot-Action") ?? "", data)
        }

        // 2a) 空剪贴板（含 {"text":""} JSON 形态）同步 → 拉取 Mac 初始文本，绝不误推送 {"text":""}
        let r1 = try await callSync(Data("{\"text\":\"\"}".utf8), contentType: "application/json")
        #expect(r1.0 == 200)
        #expect(r1.1 == "pulled")
        #expect(String(data: r1.2, encoding: .utf8) == "Mac 初始文本 1001")

        // 2b) 手机未变再触发 → noop 哨兵
        let r2 = try await callSync(Data("{\"text\":\"Mac 初始文本 1001\"}".utf8), contentType: "application/json")
        #expect(r2.0 == 200)
        #expect(r2.1 == "noop")
        #expect(String(data: r2.2, encoding: .utf8) == "__ANSHOT_SYNCED__")

        // 2c) 手机复制 URL 通过 JSON 推送 → 原样保存 URL，不出现 HTML
        let r3 = try await callSync(Data("{\"text\":\"https://example.com/demo?id=1\"}".utf8), contentType: "application/json")
        #expect(r3.0 == 200)
        #expect(r3.1 == "pushed")
        #expect(String(data: r3.2, encoding: .utf8) == "__ANSHOT_SYNCED__")

        // 2d) Mac 产生新文本 3003，手机仍停留 URL → 自动拉取 3003
        snapBox.set(LANShortcutClipboardSnapshot(
            contentType: "text/plain; charset=utf-8",
            data: Data("Mac 新文本 3003".utf8),
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000) + 2000
        ))
        let r4 = try await callSync(Data("{\"text\":\"https://example.com/demo?id=1\"}".utf8), contentType: "application/json")
        #expect(r4.0 == 200)
        #expect(r4.1 == "pulled")
        #expect(String(data: r4.2, encoding: .utf8) == "Mac 新文本 3003")

        // 3) 验证扫码引导页已清理用户不关心的内部术语，移除失效的 shortcuts://import-shortcut 并改为签名文件直下安装
        let (pairHTMLData, _) = try await URLSession.shared.data(from: URL(string: "\(base)/pair")!)
        let pairHTML = try #require(String(data: pairHTMLData, encoding: .utf8))
        #expect(!pairHTML.contains("$99"))
        #expect(!pairHTML.contains("证书"))
        #expect(!pairHTML.contains("认证"))
        #expect(!pairHTML.contains("shortcuts://import-shortcut"), "不再使用 iOS 上会导致导入失败的 shortcuts://import-shortcut")
        #expect(pairHTML.contains("自动同步"))
        #expect(pairHTML.contains("anShot-Sync.shortcut"))
        #expect(pairHTML.contains("/api/v1/shortcuts/prepare"))

        // 4) 验证签名磁盘缓存秒回 + /api/v1/shortcuts/prepare 非阻塞快速响应 + GET/HEAD 返回 attachment 下载头
        let cacheDir = workDir.appendingPathComponent("shortcut-cache", isDirectory: true)
        IOSShortcutGenerator.setCacheDirectoryOverrideForTesting(cacheDir)
        defer { IOSShortcutGenerator.setCacheDirectoryOverrideForTesting(nil) }

        let scConfig = IOSShortcutConfig(serverURL: base, roomID: keys.roomID, authToken: keys.authToken)
        // 4a) 缓存未命中且 waitMs=0 时必须立即非阻塞返回 pending + fallbackPath（绝不阻塞用户 17 秒）
        var missReq = URLRequest(url: URL(string: "\(base)/api/v1/shortcuts/prepare")!)
        missReq.httpMethod = "POST"
        missReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        missReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "kind": "sync",
            "url": base,
            "room": keys.roomID,
            "token": keys.authToken,
            "waitMs": 0,
        ])
        let missStart = Date()
        let (missData, missResp) = try await URLSession.shared.data(for: missReq)
        let missElapsed = Date().timeIntervalSince(missStart)
        #expect((missResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(missElapsed < 3.0, "缓存未命中且 waitMs=0 必须毫秒级返回，实际耗时 \(missElapsed)s")
        let missObj = try #require(try JSONSerialization.jsonObject(with: missData) as? [String: Any])
        #expect((missObj["fallbackPath"] as? String) == "/shortcuts/anShot-Sync.shortcut")

        // 4b) 写入有效 AEA1 签名缓存后，/api/v1/shortcuts/prepare 必须 0ms 命中并返回 attachment + HEAD
        let fakeSignedAEA = Data("AEA1".utf8) + Data(repeating: 0x42, count: 64)
        IOSShortcutGenerator.seedCachedShortcutForTesting(kind: .sync, config: scConfig, data: fakeSignedAEA)
        #expect(IOSShortcutGenerator.cachedSignedShortcut(kind: .sync, config: scConfig) == fakeSignedAEA)

        var prepReq = URLRequest(url: URL(string: "\(base)/api/v1/shortcuts/prepare")!)
        prepReq.httpMethod = "POST"
        prepReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        prepReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "kind": "sync",
            "url": base,
            "room": keys.roomID,
            "token": keys.authToken,
        ])
        let (prepData, prepResp) = try await URLSession.shared.data(for: prepReq)
        #expect((prepResp as? HTTPURLResponse)?.statusCode == 200)
        let prepObj = try #require(try JSONSerialization.jsonObject(with: prepData) as? [String: Any])
        #expect((prepObj["ready"] as? Bool) == true)
        let ticketPath = try #require(prepObj["path"] as? String)
        #expect(ticketPath.hasPrefix("/api/v1/shortcuts/file/"))
        #expect(ticketPath.hasSuffix(".shortcut"))

        let (fileData, fileResp) = try await URLSession.shared.data(from: URL(string: "\(base)\(ticketPath)")!)
        let fileHTTP = try #require(fileResp as? HTTPURLResponse)
        #expect(fileHTTP.statusCode == 200)
        #expect(fileHTTP.value(forHTTPHeaderField: "Content-Type") == "application/x-apple-shortcut")
        #expect(fileHTTP.value(forHTTPHeaderField: "Content-Disposition")?.contains("attachment") == true)
        #expect(fileData == fakeSignedAEA)

        var headReq = URLRequest(url: URL(string: "\(base)\(ticketPath)")!)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headData.isEmpty)
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Disposition")?.contains("attachment") == true)
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == "\(fakeSignedAEA.count)")
    }

    @Test("Tailscale CGNAT 探测、双通道配对协议编码与端点解析")
    func tailscaleDetectionAndDualChannelPairingEndpoints() throws {
        // 1) Tailscale 100.64.0.0/10 严格边界校验（绝不误将代理 Fake-IP 198.18.x / 局域网 192.168.x 认作 Tailscale）
        #expect(ShelfLANNetworkInspector.isTailscaleIPv4("100.64.0.1"))
        #expect(ShelfLANNetworkInspector.isTailscaleIPv4("100.100.100.100"))
        #expect(ShelfLANNetworkInspector.isTailscaleIPv4("100.127.255.254"))
        #expect(!ShelfLANNetworkInspector.isTailscaleIPv4("100.63.255.255"))
        #expect(!ShelfLANNetworkInspector.isTailscaleIPv4("100.128.0.1"))
        #expect(!ShelfLANNetworkInspector.isTailscaleIPv4("198.18.0.1"))
        #expect(!ShelfLANNetworkInspector.isTailscaleIPv4("198.19.0.1"))
        #expect(!ShelfLANNetworkInspector.isTailscaleIPv4("192.168.1.25"))

        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ShelfSyncPreferences(defaults: defaults)
        prefs.passphrase = "abcd-efgh-2345-6789"
        prefs.lanPort = 8787

        let mockLAN = [ShelfLANInterface(name: "en0", displayName: "主网络 (en0)", ipAddress: "192.168.31.20", priority: 0)]
        let mockTS = [ShelfLANInterface(name: "utun5", displayName: "Tailscale (utun5)", ipAddress: "100.88.12.34", priority: 0)]

        // 2) 服务器为中心 + 局域网直传：公网服务器必须作为主中心，二维码页面宿主为公网域名（支持 5G/外网与局域网扫码）
        prefs.mode = .lanWithSelfHosted
        prefs.serverURL = "https://sync.example.com"
        prefs.serverAccessKey = "secret-key-01"
        let shEndpoints = try #require(prefs.resolvePairingEndpoints(activeLANPort: 8788, interfaces: mockLAN, tailscaleInterfaces: []))
        #expect(shEndpoints.primaryURL == "https://sync.example.com")
        #expect(shEndpoints.primaryAccessKey == "secret-key-01")
        #expect(shEndpoints.fallbackURL == "http://192.168.31.20:8788")
        #expect(shEndpoints.fallbackAccessKey == "")

        let smartURL = try #require(ShelfSyncCrypto.smartPairingURL(
            serverURL: shEndpoints.primaryURL,
            passphrase: prefs.passphrase,
            accessKey: shEndpoints.primaryAccessKey,
            fallbackServerURL: shEndpoints.fallbackURL,
            fallbackAccessKey: shEndpoints.fallbackAccessKey
        ))
        #expect(smartURL.absoluteString.hasPrefix("https://sync.example.com/pair#s="), "有公网服务器时扫码引导页必须托管在公网域名以支持外网扫码")

        // 即使传入私网主地址 + 公网兜底地址，smartPairingURL 也必须自动将公网域名作为页面宿主
        let legacyOrderSmart = try #require(ShelfSyncCrypto.smartPairingURL(
            serverURL: "http://192.168.31.20:8788",
            passphrase: prefs.passphrase,
            fallbackServerURL: "https://sync.example.com",
            fallbackAccessKey: "secret-key-01"
        ))
        #expect(legacyOrderSmart.absoluteString.hasPrefix("https://sync.example.com/pair#s="))

        let appURL = try #require(ShelfSyncCrypto.appPairingURL(
            serverURL: shEndpoints.primaryURL,
            passphrase: prefs.passphrase,
            accessKey: shEndpoints.primaryAccessKey,
            fallbackServerURL: shEndpoints.fallbackURL,
            fallbackAccessKey: shEndpoints.fallbackAccessKey
        ))
        let comps = try #require(URLComponents(url: appURL, resolvingAgainstBaseURL: false))
        let rawS = try #require(comps.queryItems?.first(where: { $0.name == "s" })?.value)
        var b64 = rawS.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        let jsonData = try #require(Data(base64Encoded: b64))
        let obj = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: String])
        #expect(obj["u"] == "https://sync.example.com")
        #expect(obj["k"] == "secret-key-01")
        #expect(obj["f"] == "http://192.168.31.20:8788")
        #expect(obj["fk"] == nil)

        // 3) 局域网优先 + Tailscale 兜底（自动探测 + 自定义 MagicDNS / HTTPS）
        prefs.mode = .lanWithTailscale
        prefs.tailscaleHost = ""
        let tsAuto = try #require(prefs.resolvePairingEndpoints(activeLANPort: 8789, interfaces: mockLAN, tailscaleInterfaces: mockTS))
        #expect(tsAuto.primaryURL == "http://192.168.31.20:8789")
        #expect(tsAuto.fallbackURL == "http://100.88.12.34:8789")

        prefs.tailscaleHost = "macbook.tail1234.ts.net"
        #expect(prefs.resolveTailscaleServerURL(activeLANPort: 8789, tailscaleInterfaces: []) == "http://macbook.tail1234.ts.net:8789")

        prefs.tailscaleHost = "https://macbook.tail1234.ts.net/"
        #expect(prefs.resolveTailscaleServerURL(activeLANPort: 8789, tailscaleInterfaces: []) == "https://macbook.tail1234.ts.net")
    }

    @Test("双活模式端到端联调：Mac 局域网优先+自部署兜底同时与局域网设备和 5G 自部署设备双向互通且零重复")
    func hybridLanAndSelfHostedDualTransportEndToEnd() async throws {
        _ = NSApplication.shared
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1) 启动一个独立中继模拟公网自部署兜底服务器
        let remoteRelay = ShelfLANRelayServer(
            blobDirectory: workDir.appendingPathComponent("remote-blobs"),
            bonjourServiceName: nil
        )
        let remotePort = try await remoteRelay.start(preferredPort: 0)
        defer { remoteRelay.stop() }
        let remoteURL = "http://127.0.0.1:\(remotePort)"

        let (defMac, suiteMac) = try makeDefaults()
        let (defLanPhone, suiteLanPhone) = try makeDefaults()
        let (def5GPhone, suite5GPhone) = try makeDefaults()
        defer {
            defMac.removePersistentDomain(forName: suiteMac)
            defLanPhone.removePersistentDomain(forName: suiteLanPhone)
            def5GPhone.removePersistentDomain(forName: suite5GPhone)
        }

        let pbMac = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.hybrid.mac.\(UUID().uuidString)"))
        let pbLan = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.hybrid.lan.\(UUID().uuidString)"))
        let pb5G = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.hybrid.5g.\(UUID().uuidString)"))
        let storeMac = ClipboardHistoryStore(directory: workDir.appendingPathComponent("mac"), userDefaults: defMac, pasteboard: pbMac)
        let storeLanPhone = ClipboardHistoryStore(directory: workDir.appendingPathComponent("lan-phone"), userDefaults: defLanPhone, pasteboard: pbLan)
        let store5GPhone = ClipboardHistoryStore(directory: workDir.appendingPathComponent("5g-phone"), userDefaults: def5GPhone, pasteboard: pb5G)

        let sharedPass = ShelfSyncCrypto.generateStrongPassphrase()

        // 2) Mac 启动「局域网优先 + 自部署兜底」双活模式
        let prefsMac = ShelfSyncPreferences(defaults: defMac)
        prefsMac.isEnabled = true
        prefsMac.mode = .lanWithSelfHosted
        prefsMac.serverURL = remoteURL
        prefsMac.passphrase = sharedPass
        prefsMac.deviceName = "Mac 双活主机"
        prefsMac.autoCopyRemoteToPasteboard = false

        let serviceMac = ShelfSyncService(preferences: prefsMac, store: storeMac)
        serviceMac.bonjourEnabledForLAN = false
        serviceMac.lanPortOverrideForTesting = 0
        serviceMac.applyPreferences()
        defer { serviceMac.stop() }

        for _ in 0..<80 {
            if serviceMac.state.isConnected && serviceMac.activeLANPort > 0 && serviceMac.fallbackConnected {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceMac.activeLANPort > 0, "双活模式必须启动本机局域网中继")
        try #require(serviceMac.fallbackConnected, "双活模式必须同时连接自部署兜底服务器")

        // 3) 局域网手机连 Mac 内置局域网端口；5G 手机连自部署兜底服务器
        let prefsLanPhone = ShelfSyncPreferences(defaults: defLanPhone)
        prefsLanPhone.isEnabled = true
        prefsLanPhone.mode = .selfHosted
        prefsLanPhone.serverURL = "http://127.0.0.1:\(serviceMac.activeLANPort)"
        prefsLanPhone.passphrase = sharedPass
        prefsLanPhone.deviceName = "Wi-Fi 手机"
        prefsLanPhone.autoCopyRemoteToPasteboard = false
        let serviceLanPhone = ShelfSyncService(preferences: prefsLanPhone, store: storeLanPhone)
        serviceLanPhone.applyPreferences()
        defer { serviceLanPhone.stop() }

        let prefs5GPhone = ShelfSyncPreferences(defaults: def5GPhone)
        prefs5GPhone.isEnabled = true
        prefs5GPhone.mode = .selfHosted
        prefs5GPhone.serverURL = remoteURL
        prefs5GPhone.passphrase = sharedPass
        prefs5GPhone.deviceName = "5G 手机"
        prefs5GPhone.autoCopyRemoteToPasteboard = false
        let service5GPhone = ShelfSyncService(preferences: prefs5GPhone, store: store5GPhone)
        service5GPhone.applyPreferences()
        defer { service5GPhone.stop() }

        for _ in 0..<60 {
            if serviceLanPhone.state.isConnected && service5GPhone.state.isConnected { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceLanPhone.state.isConnected && service5GPhone.state.isConnected)

        // 4) Mac 复制一条文本 -> Wi-Fi 局域网手机与 5G 自部署手机必须同时收到
        let macText = "双活广播校验-\(UUID().uuidString.prefix(8))"
        _ = storeMac.addText(macText)
        for _ in 0..<60 {
            let lanGot = storeLanPhone.items.contains { $0.textContent == macText }
            let remoteGot = store5GPhone.items.contains { $0.textContent == macText }
            if lanGot && remoteGot { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(storeLanPhone.items.contains { $0.textContent == macText }, "同 Wi-Fi 手机必须经局域网通道收到 Mac 文本")
        #expect(store5GPhone.items.contains { $0.textContent == macText }, "外出 5G 手机必须经自部署兜底通道收到 Mac 文本")

        // 5) 5G 手机经自部署通道推送文本 -> Mac 立即收到并桥接给局域网手机，且任何一端均不重复入库
        let fiveGText = "5G兜底回传-\(UUID().uuidString.prefix(8))"
        _ = store5GPhone.addText(fiveGText)
        for _ in 0..<60 {
            let macGot = storeMac.items.contains { $0.textContent == fiveGText }
            let lanGot = storeLanPhone.items.contains { $0.textContent == fiveGText }
            if macGot && lanGot { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(storeMac.items.filter { $0.textContent == fiveGText }.count == 1, "Mac 必须收到且仅收到 1 条 5G 兜底文本")
        #expect(storeLanPhone.items.filter { $0.textContent == fiveGText }.count == 1, "局域网手机必须经桥接收到且仅收到 1 条")
    }

    // MARK: 7. WebSocket 长连接防 60 秒强断与重连会话零泄漏回归测试

    @Test("WebSocket 专属配置与短请求配置彻底隔离，且重连与停止时旧 URLSession 100% 销毁")
    func webSocketSessionAvoids60sTimeoutAndReclaimsOldSessions() async throws {
        let wsConfig = ShelfSyncService.makeWebSocketSessionConfiguration()
        #expect(wsConfig.timeoutIntervalForResource >= 7 * 24 * 60 * 60, "WebSocket 长连接不得受 60 秒资源超时强断")
        #expect(wsConfig.timeoutIntervalForRequest == 30)
        #expect(wsConfig.urlCache == nil)
        #expect(wsConfig.httpCookieStorage == nil)
        #expect(wsConfig.urlCredentialStorage == nil)

        let shortConfig = ShelfSyncService.makeShortRequestSessionConfiguration(timeout: 30)
        #expect(shortConfig.timeoutIntervalForResource == 60, "有界短请求仍需保留 60 秒资源超时兜底")
        #expect(shortConfig.urlCache == nil)

        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let relay = ShelfLANRelayServer(bonjourServiceName: nil)
        let port = try await relay.start(preferredPort: 0)
        defer { relay.stop() }

        let pb = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.wsreclaim.\(UUID().uuidString)"))
        let store = ClipboardHistoryStore(directory: workDir, userDefaults: defaults, pasteboard: pb)
        let prefs = ShelfSyncPreferences(defaults: defaults)
        prefs.isEnabled = true
        prefs.mode = .selfHosted
        prefs.serverURL = "http://127.0.0.1:\(port)"
        prefs.passphrase = ShelfSyncCrypto.generateStrongPassphrase()
        prefs.autoCopyRemoteToPasteboard = false

        let service = ShelfSyncService(preferences: prefs, store: store)
        service.applyPreferences()
        defer { service.stop() }

        for _ in 0..<60 {
            if service.state.isConnected { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(service.state.isConnected, "初始自部署 WebSocket 应当连接成功")
        #expect(service.primaryWebSocketSessionCreateCountForTesting == 1)
        #expect(service.primaryWebSocketSessionInvalidateCountForTesting == 0)
        #expect(service.hasActivePrimaryWebSocketSessionForTesting)

        // 连续触发 3 次重启，验证每次旧 WebSocket URLSession 均被立即 invalidateAndCancel，绝不堆积
        for round in 1...3 {
            service.restart()
            for _ in 0..<60 {
                if service.state.isConnected { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(service.state.isConnected, "第 \(round) 次重启后应当恢复连接")
            let created = service.primaryWebSocketSessionCreateCountForTesting
            let invalidated = service.primaryWebSocketSessionInvalidateCountForTesting
            #expect(created == round + 1)
            #expect(invalidated == created - 1, "每次重建必须同步销毁前一个 WebSocket URLSession，活跃数恒为 1")
        }

        service.stop()
        #expect(!service.hasActivePrimaryWebSocketSessionForTesting)
        #expect(
            service.primaryWebSocketSessionInvalidateCountForTesting == service.primaryWebSocketSessionCreateCountForTesting,
            "停止服务后全部 WebSocket URLSession 必须 100% 回收"
        )
    }

    // MARK: 8. 跨端稳定 UUID 映射、PNG↔JPEG 重编码防重与快捷指令去重回归测试

    @Test("确定性 UUID 映射与跨端图片重编码/文本分类归一防重复，且远端改置顶不覆盖剪贴板")
    func stableUUIDAndCrossEncodingImageAndTextDedup() async throws {
        // 1) 确定性 UUID 映射：32 位 hex 与非 UUID 字符串每次映射一致
        let hexID = "0123456789abcdef0123456789abcdef"
        let mapped1 = ShelfSyncService.stableUUID(for: hexID)
        let mapped2 = ShelfSyncService.stableUUID(for: hexID)
        #expect(mapped1 == mapped2)
        #expect(mapped1.uuidString.lowercased() == "01234567-89ab-cdef-0123-456789abcdef")

        let custom1 = ShelfSyncService.stableUUID(for: "shortcut-custom-item-99")
        let custom2 = ShelfSyncService.stableUUID(for: "shortcut-custom-item-99")
        #expect(custom1 == custom2)

        // 2) 搭建局域网中继 + Mac 同步端，验证跨端文本归一、PNG↔JPEG 重编码回环去重与快捷指令连点去重
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pb = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.syncdedup.\(UUID().uuidString)"))
        let store = ClipboardHistoryStore(directory: workDir, userDefaults: defaults, pasteboard: pb)
        let prefs = ShelfSyncPreferences(defaults: defaults)
        prefs.isEnabled = true
        prefs.mode = .lan
        prefs.passphrase = ShelfSyncCrypto.generateStrongPassphrase()
        prefs.autoCopyRemoteToPasteboard = true
        prefs.allowPlaintextShortcuts = true

        let service = ShelfSyncService(preferences: prefs, store: store)
        service.bonjourEnabledForLAN = false
        service.lanPortOverrideForTesting = 0
        service.applyPreferences()
        defer { service.stop() }

        for _ in 0..<80 {
            if service.state.isConnected, service.activeLANPort > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(service.state.isConnected && service.activeLANPort > 0)

        let keys = try #require(prefs.derivedKeys)
        let baseURL = URL(string: "http://127.0.0.1:\(service.activeLANPort)")!

        // 2A) Mac 已有链接，iOS 快捷指令以纯文本推同一链接（并连续连点两次）→ 合并为同一条链接，绝不出两条
        let localLink = try #require(store.addText("https://example.com/sync-dedup", sourceAppName: "Safari"))
        #expect(localLink.kind == .link)

        func postShortcut(body: Data, contentType: String) async throws -> (Int, Data) {
            var req = URLRequest(url: baseURL.appendingPathComponent("api/v1/shortcuts/push"))
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            req.setValue("iPhone", forHTTPHeaderField: "X-Device-Name")
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? -1, data)
        }

        let (st1, _) = try await postShortcut(
            body: Data("https://example.com/sync-dedup\r\n".utf8),
            contentType: "text/plain; charset=utf-8"
        )
        let (st2, _) = try await postShortcut(
            body: Data("https://example.com/sync-dedup".utf8),
            contentType: "text/plain; charset=utf-8"
        )
        #expect(st1 == 200 && st2 == 200)
        try await Task.sleep(for: .milliseconds(250))
        #expect(store.items.filter { $0.textContent == "https://example.com/sync-dedup" }.count == 1)

        // 2B) Mac 有一张 PNG 截图，远端快捷指令推回同一画面的 JPEG 重编码版 → 感知去重合并，不出第二张图也不多落盘
        let width = 96
        let height = 64
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                if x < 48 && y < 32 {
                    rgba[off] = 30; rgba[off + 1] = 56; rgba[off + 2] = 115; rgba[off + 3] = 255
                } else if x >= 48 && y < 32 {
                    rgba[off] = 216; rgba[off + 1] = 76; rgba[off + 2] = 64; rgba[off + 3] = 255
                } else {
                    rgba[off] = 235; rgba[off + 1] = 240; rgba[off + 2] = 245; rgba[off + 3] = 255
                }
            }
        }
        let cgImage: CGImage = try rgba.withUnsafeMutableBytes { buf in
            let ctx = try #require(CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            return try #require(ctx.makeImage())
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let pngData = try #require(rep.representation(using: .png, properties: [:]))
        let jpgData = try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.84]))

        let localImgURL = workDir.appendingPathComponent("mac-shot.png")
        try pngData.write(to: localImgURL)
        _ = store.addImage(filePath: localImgURL.path, title: "图片 96×64", sourceAppName: "Linger")
        let imageCountBefore = store.items.filter { $0.kind == .image }.count
        #expect(imageCountBefore == 1)

        let (imgSt, _) = try await postShortcut(body: jpgData, contentType: "image/jpeg")
        #expect(imgSt == 200)
        try await Task.sleep(for: .milliseconds(350))
        #expect(store.items.filter { $0.kind == .image }.count == 1, "跨端 JPEG 重编码回传同图必须合并，不得出现双份图片")
        #expect(store.items.first(where: { $0.kind == .image })?.title == "图片 96×64")

        // 2C) 远端仅修改历史条目的置顶/收藏状态，不得覆写 Mac 当前剪贴板内容
        pb.clearContents()
        #expect(pb.setString("用户当前剪贴板正文", forType: .string))
        let existingText = try #require(store.addText("待置顶的历史文本", sourceAppName: "Notes"))
        pb.clearContents()
        #expect(pb.setString("用户当前剪贴板正文", forType: .string))
        store.acknowledgeExternalPasteboardWrite()

        var toggled = existingText
        toggled.isPinned = true
        toggled.isFavorite = true
        _ = store.applyRemoteSyncedItem(toggled, copyToPasteboard: true)
        #expect(pb.string(forType: .string) == "用户当前剪贴板正文", "远端仅变更置顶/收藏不得覆盖本机系统剪贴板")
    }

    @Test("macOS 配对二维码支持高清放大 Sheet、Esc 关闭，以及反向解析导入移动端配对码")
    func macOSQRCodeZoomSheetAndPairingImport() throws {
        _ = NSApplication.shared

        // 1. 跨端配对码解析（同时兼容原生 anshot-sync://pair?s= 与网页 /pair#s=，含双通道字段）
        let appURL = try #require(
            ShelfSyncCrypto.appPairingURL(
                serverURL: "https://sync.example.com/",
                passphrase: "abcd-efgh-2345-6789-mnpq",
                accessKey: "ak-main",
                fallbackServerURL: "http://100.88.12.34:8787",
                fallbackAccessKey: "ak-fb"
            )
        )
        let parsedApp = try #require(ShelfSyncCrypto.parsePairingString(appURL.absoluteString))
        #expect(parsedApp.serverURL == "https://sync.example.com")
        #expect(parsedApp.passphrase == "abcd-efgh-2345-6789-mnpq")
        #expect(parsedApp.accessKey == "ak-main")
        #expect(parsedApp.fallbackServerURL == "http://100.88.12.34:8787")
        #expect(parsedApp.fallbackAccessKey == "ak-fb")

        let smartURL = try #require(
            ShelfSyncCrypto.smartPairingURL(
                serverURL: "http://192.168.31.66:8787",
                passphrase: "wxyz-2345-6789-abcd-efgh"
            )
        )
        let parsedSmart = try #require(ShelfSyncCrypto.parsePairingString(smartURL.absoluteString))
        #expect(parsedSmart.serverURL == "http://192.168.31.66:8787")
        #expect(parsedSmart.passphrase == "wxyz-2345-6789-abcd-efgh")
        #expect(ShelfSyncCrypto.parsePairingString("not-a-valid-code") == nil)

        // 2. 二维码高清放大 Sheet 与导入配对码 Sheet 均正常构造并响应 Esc 关闭
        var qrClosed = false
        let qrSheet = SettingsDetailSheetPanel.makeQRCodePreviewSheet(
            title: "扫码配对 · 自部署服务器",
            subtitle: "手机扫码 1 秒连接",
            qrPayload: smartURL.absoluteString,
            addressLines: ["服务器地址：http://192.168.31.66:8787/pair"],
            onCopyPrimary: {},
            onCopySecondary: {},
            onClose: { qrClosed = true }
        )
        qrSheet.cancelOperation(nil)
        #expect(qrClosed == true)

        var importClosed = false
        let importSheet = SettingsDetailSheetPanel.makeImportPairingSheet(
            initialValue: appURL.absoluteString,
            onImport: { _ in },
            onClose: { importClosed = true }
        )
        importSheet.cancelOperation(nil)
        #expect(importClosed == true)

        // 3. SettingsWindowController 集成验证：未开启同步时阻止放大，导入移动端配对码后自动启用并允许弹出高清放大 Sheet
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(store: defaults)
        let host = SyncTestShortcutHost()
        let controller = SettingsWindowController(settings: settings, shortcutHost: host)
        let window = try #require(controller.window)
        defer { window.close() }

        controller.showPageForDiagnostics(.sync)
        controller.simulateSyncToggleForTesting(enabled: false)
        #expect(controller.presentSyncQRPreviewForTesting(selfHosted: true) == false)

        #expect(controller.importSyncPairingStringForTesting(appURL.absoluteString) == true)
        #expect(controller.isSyncToggleOnForTesting == true)
        #expect(controller.isSyncSelfHostedGuideVisibleForTesting == true)
        #expect(controller.presentSyncQRPreviewForTesting(selfHosted: true) == true)
        #expect(controller.isDetailSheetPresentedForTesting == true)
    }

    @Test("纯局域网去中心化网状互联：两台无服务器 Mac 对等节点通过 Seed 发现并双向同步且零重复")
    func decentralizedLanPeerMeshBidirectionalSync() async throws {
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let (defA, suiteA) = try makeDefaults()
        let (defB, suiteB) = try makeDefaults()
        defer {
            defA.removePersistentDomain(forName: suiteA)
            defB.removePersistentDomain(forName: suiteB)
        }

        let pbA = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.meshA.\(UUID().uuidString)"))
        let pbB = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.meshB.\(UUID().uuidString)"))
        let storeA = ClipboardHistoryStore(directory: workDir.appendingPathComponent("meshA"), userDefaults: defA, pasteboard: pbA)
        let storeB = ClipboardHistoryStore(directory: workDir.appendingPathComponent("meshB"), userDefaults: defB, pasteboard: pbB)

        let sharedPass = ShelfSyncCrypto.generateStrongPassphrase()
        let prefsA = ShelfSyncPreferences(defaults: defA)
        prefsA.isEnabled = true
        prefsA.mode = .lan
        prefsA.passphrase = sharedPass
        prefsA.deviceName = "Mac Peer A"
        prefsA.autoCopyRemoteToPasteboard = false

        let prefsB = ShelfSyncPreferences(defaults: defB)
        prefsB.isEnabled = true
        prefsB.mode = .lan
        prefsB.passphrase = sharedPass
        prefsB.deviceName = "Mac Peer B"
        prefsB.autoCopyRemoteToPasteboard = false

        let serviceA = ShelfSyncService(preferences: prefsA, store: storeA)
        serviceA.bonjourEnabledForLAN = false
        serviceA.lanPortOverrideForTesting = 0
        let serviceB = ShelfSyncService(preferences: prefsB, store: storeB)
        serviceB.bonjourEnabledForLAN = false
        serviceB.lanPortOverrideForTesting = 0
        defer {
            serviceA.stop()
            serviceB.stop()
        }

        serviceA.applyPreferences()
        serviceB.applyPreferences()
        for _ in 0..<60 {
            if serviceA.activeLANPort > 0 && serviceB.activeLANPort > 0 && serviceA.state.isConnected && serviceB.state.isConnected {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceA.activeLANPort > 0 && serviceB.activeLANPort > 0)

        // 双向添加对等 Seed（模拟 Bonjour 互发现，两节点无主从之分）
        serviceA.addLANSeedPeerURL("http://127.0.0.1:\(serviceB.activeLANPort)")
        serviceB.addLANSeedPeerURL("http://127.0.0.1:\(serviceA.activeLANPort)")

        for _ in 0..<80 {
            if serviceA.connectedLANMeshPeersForTesting.count + serviceB.connectedLANMeshPeersForTesting.count >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(
            serviceA.connectedLANMeshPeersForTesting.count + serviceB.connectedLANMeshPeersForTesting.count >= 1,
            "同房间对等节点应通过 HMAC 校验自动建立去中心化长连接"
        )

        let textFromA = "去中心化节点A消息-\(UUID().uuidString.prefix(8))"
        _ = storeA.addText(textFromA)
        for _ in 0..<60 {
            if storeB.items.contains(where: { $0.textContent == textFromA }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(storeB.items.filter { $0.textContent == textFromA }.count == 1)

        let textFromB = "去中心化节点B消息-\(UUID().uuidString.prefix(8))"
        _ = storeB.addText(textFromB)
        for _ in 0..<60 {
            if storeA.items.contains(where: { $0.textContent == textFromB }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(storeA.items.filter { $0.textContent == textFromB }.count == 1)
    }

    @Test("服务器断网自动局域网兜底与恢复对账：无需手动切换模式，断网自动拉起局域网网格，恢复后 Manifest 自动回补离线条目")
    func serverOutageAutoFailoverToLanMeshAndReconcileOnRecovery() async throws {
        _ = NSApplication.shared
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1) 启动独立中继模拟公网中心服务器
        let centralRelay1 = ShelfLANRelayServer(
            blobDirectory: workDir.appendingPathComponent("central-1"),
            bonjourServiceName: nil
        )
        let centralPort = try await centralRelay1.start(preferredPort: 0)
        var centralRelay1Stopped = false
        defer { if !centralRelay1Stopped { centralRelay1.stop() } }
        let centralURL = "http://127.0.0.1:\(centralPort)"

        let (defMac, suiteMac) = try makeDefaults()
        let (defPeer, suitePeer) = try makeDefaults()
        let (def5G, suite5G) = try makeDefaults()
        defer {
            defMac.removePersistentDomain(forName: suiteMac)
            defPeer.removePersistentDomain(forName: suitePeer)
            def5G.removePersistentDomain(forName: suite5G)
        }

        let pbMac = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.failover.mac.\(UUID().uuidString)"))
        let pbPeer = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.failover.peer.\(UUID().uuidString)"))
        let pb5G = NSPasteboard(name: NSPasteboard.Name("com.anshot.test.failover.5g.\(UUID().uuidString)"))
        let storeMac = ClipboardHistoryStore(directory: workDir.appendingPathComponent("mac"), userDefaults: defMac, pasteboard: pbMac)
        let storePeer = ClipboardHistoryStore(directory: workDir.appendingPathComponent("peer"), userDefaults: defPeer, pasteboard: pbPeer)
        let store5G = ClipboardHistoryStore(directory: workDir.appendingPathComponent("5g"), userDefaults: def5G, pasteboard: pb5G)

        let sharedPass = ShelfSyncCrypto.generateStrongPassphrase()

        // 2) 启动同局域网对等节点（模拟 Wi-Fi 下的另一台 Mac / Android 兜底节点）
        let prefsPeer = ShelfSyncPreferences(defaults: defPeer)
        prefsPeer.isEnabled = true
        prefsPeer.mode = .lan
        prefsPeer.passphrase = sharedPass
        prefsPeer.deviceName = "同网段兜底节点"
        prefsPeer.autoCopyRemoteToPasteboard = false
        let servicePeer = ShelfSyncService(preferences: prefsPeer, store: storePeer)
        servicePeer.bonjourEnabledForLAN = false
        servicePeer.lanPortOverrideForTesting = 0
        servicePeer.applyPreferences()
        defer { servicePeer.stop() }

        for _ in 0..<60 {
            if servicePeer.activeLANPort > 0 && servicePeer.state.isConnected { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(servicePeer.activeLANPort > 0)

        // 3) 主 Mac 以「服务器中心 + 自动局域网加速与断网兜底」启动
        let prefsMac = ShelfSyncPreferences(defaults: defMac)
        prefsMac.isEnabled = true
        prefsMac.mode = .lanWithSelfHosted
        prefsMac.serverURL = centralURL
        prefsMac.passphrase = sharedPass
        prefsMac.deviceName = "主 Mac"
        prefsMac.autoCopyRemoteToPasteboard = false
        let serviceMac = ShelfSyncService(preferences: prefsMac, store: storeMac)
        serviceMac.bonjourEnabledForLAN = false
        serviceMac.lanPortOverrideForTesting = 0
        serviceMac.addLANSeedPeerURL("http://127.0.0.1:\(servicePeer.activeLANPort)")
        serviceMac.applyPreferences()
        defer { serviceMac.stop() }

        for _ in 0..<80 {
            if serviceMac.fallbackConnected && serviceMac.activeLANPort > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceMac.fallbackConnected, "服务器在线时应建立服务器中心长连接")
        #expect(!serviceMac.isLANFailoverActive, "服务器在线时不得误触发局域网兜底网格")

        // 4) 模拟公网中心服务器宕机 -> 主 Mac 应自动切入局域网兜底网格并连上同网段节点（零手动切换）
        centralRelay1.stop()
        centralRelay1Stopped = true

        for _ in 0..<100 {
            if serviceMac.isLANFailoverActive && !serviceMac.connectedLANMeshPeersForTesting.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceMac.isLANFailoverActive, "服务器断连后应自动激活局域网兜底")
        try #require(!serviceMac.connectedLANMeshPeersForTesting.isEmpty, "兜底网格应自动连上同网段节点")

        // 断网期间在主 Mac 和对等节点各自新增离线内容，验证局域网内即时互通
        let offlineMacText = "断网期间Mac消息-\(UUID().uuidString.prefix(8))"
        _ = storeMac.addText(offlineMacText)
        let offlinePeerText = "断网期间对等消息-\(UUID().uuidString.prefix(8))"
        _ = storePeer.addText(offlinePeerText)

        for _ in 0..<80 {
            let peerGot = storePeer.items.contains { $0.textContent == offlineMacText }
            let macGot = storeMac.items.contains { $0.textContent == offlinePeerText }
            if peerGot && macGot { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(storePeer.items.contains { $0.textContent == offlineMacText }, "断网兜底期间对等节点应实时收到 Mac 文本")
        #expect(storeMac.items.contains { $0.textContent == offlinePeerText }, "断网兜底期间 Mac 应实时收到对等节点文本")

        // 5) 模拟公网中心服务器重启恢复（全新空房间）-> 主 Mac 应自动回切服务器、退出局域网兜底并通过 Manifest 自动回补断网期间的离线记录
        let centralRelay2 = ShelfLANRelayServer(
            blobDirectory: workDir.appendingPathComponent("central-2"),
            bonjourServiceName: nil
        )
        let recoveredPort = try await centralRelay2.startOnExactPortForTesting(centralPort)
        defer { centralRelay2.stop() }
        try #require(recoveredPort == centralPort, "测试恢复中继应绑定回原端口")

        // 等待主 Mac 自动探测并回切（或由退避重连自动恢复）
        for _ in 0..<160 {
            if serviceMac.fallbackConnected && !serviceMac.isLANFailoverActive {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(serviceMac.fallbackConnected, "服务器恢复后应自动重连回服务器中心")
        #expect(!serviceMac.isLANFailoverActive, "服务器恢复后应自动关闭局域网兜底网格")

        // 启动第 3 台纯公网 5G 设备连上恢复后的服务器，验证断网期间的离线数据已由 Manifest 自动补齐到服务器
        let prefs5G = ShelfSyncPreferences(defaults: def5G)
        prefs5G.isEnabled = true
        prefs5G.mode = .selfHosted
        prefs5G.serverURL = centralURL
        prefs5G.passphrase = sharedPass
        prefs5G.deviceName = "5G 验证手机"
        prefs5G.autoCopyRemoteToPasteboard = false
        let service5G = ShelfSyncService(preferences: prefs5G, store: store5G)
        service5G.applyPreferences()
        defer { service5G.stop() }

        for _ in 0..<100 {
            let gotMacOffline = store5G.items.contains { $0.textContent == offlineMacText }
            let gotPeerOffline = store5G.items.contains { $0.textContent == offlinePeerText }
            if gotMacOffline && gotPeerOffline { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store5G.items.contains { $0.textContent == offlineMacText }, "服务器恢复后 5G 设备应自动拿到断网期间 Mac 的离线消息")
        #expect(store5G.items.contains { $0.textContent == offlinePeerText }, "服务器恢复后 5G 设备应自动拿到断网期间同局域网对等节点的消息")
    }

    @Test("粘性删除墓碑、大小写无关 UUID 匹配与客户端孤立删除跳过")
    func stickyDeleteTombstoneAndCaseInsensitiveManifestReconcile() async throws {
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let relay = ShelfLANRelayServer(
            blobDirectory: workDir.appendingPathComponent("sticky-blobs"),
            bonjourServiceName: nil
        )
        let port = try await relay.start(preferredPort: 0)
        defer { relay.stop() }

        let keys = ShelfSyncCrypto.deriveKeys(passphrase: ShelfSyncCrypto.generateStrongPassphrase())
        let wsURL = try #require(URL(string: "ws://127.0.0.1:\(port)/ws?room=\(keys.roomID)&token=\(keys.authToken)&deviceId=test-sticky-a&platform=macos"))
        let ws = URLSession.shared.webSocketTask(with: wsURL)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        func readJSON() async throws -> [String: Any] {
            let msg = try await ws.receive()
            let data: Data
            switch msg {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: data = Data()
            }
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 读取初始 hello
        let hello = try await readJSON()
        #expect((hello["type"] as? String) == "hello")

        let sharedUpper = "550E8400-E29B-41D4-A716-4466554400AA"
        let deletedID = "deleted-sticky-item"

        // 推送 1 条正常记录 + 1 条删除墓碑 + 1 次更高时间戳尝试复活已删条目
        let push1 = try JSONSerialization.data(withJSONObject: [
            "type": "push",
            "item": ["id": sharedUpper, "op": "upsert", "encrypted": false, "payload": "ok", "createdAt": 1000]
        ])
        try await ws.send(.string(String(decoding: push1, as: UTF8.self)))

        let pushDel = try JSONSerialization.data(withJSONObject: [
            "type": "push",
            "item": ["id": deletedID, "op": "delete", "encrypted": false, "payload": "", "createdAt": 2500]
        ])
        try await ws.send(.string(String(decoding: pushDel, as: UTF8.self)))

        let pushZombie = try JSONSerialization.data(withJSONObject: [
            "type": "push",
            "item": ["id": deletedID, "op": "upsert", "encrypted": false, "payload": "zombie", "createdAt": 9999]
        ])
        try await ws.send(.string(String(decoding: pushZombie, as: UTF8.self)))

        // 等服务端顺序处理后再发送 manifest（使用小写 UUID + 更高时间戳的已删项 + 客户端孤立 delete + 客户端独有 upsert）
        try await Task.sleep(for: .milliseconds(80))
        let manifestReq = try JSONSerialization.data(withJSONObject: [
            "type": "manifest",
            "manifest": [
                ["id": sharedUpper.lowercased(), "updatedAt": 1000, "op": "upsert"],
                ["id": deletedID, "updatedAt": 9999, "op": "upsert"],
                ["id": "client-orphan-del", "updatedAt": 4000, "op": "delete"],
                ["id": "client-only-live", "updatedAt": 3000, "op": "upsert"],
            ]
        ])
        try await ws.send(.string(String(decoding: manifestReq, as: UTF8.self)))

        var reconcileResp: [String: Any]?
        for _ in 0..<8 {
            let msg = try await readJSON()
            if (msg["type"] as? String) == "reconcile" {
                reconcileResp = msg
                break
            }
        }
        let rec = try #require(reconcileResp, "应收到 reconcile 响应")
        let items = rec["items"] as? [[String: Any]] ?? []
        let byID = Dictionary(uniqueKeysWithValues: items.compactMap { obj -> (String, [String: Any])? in
            guard let id = obj["id"] as? String else { return nil }
            return (id, obj)
        })
        #expect(byID[sharedUpper] == nil, "大小写无关已同步条目不应重复下发")
        #expect((byID[deletedID]?["op"] as? String) == "delete", "粘性删除墓碑即使面对更高时间戳也不得复活")

        let missingIDs = rec["missingIds"] as? [String] ?? []
        #expect(missingIDs == ["client-only-live"], "客户端孤立 delete 墓碑不得进入 missingIds")
    }

    @Test("回归：SyncWebSocketClient 心跳看门狗在服务端无 pong 回包时精准超时断开，正常回 pong 保持稳定")
    func webSocketClientHeartbeatWatchdogDisconnectsStaleConnectionAndPreservesHealthyOne() async throws {
        // 1. 构造静默黑洞 WebSocket 服务端：完成握手后忽略客户端所有 ping 不回复 pong
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = false
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        let listener = try NWListener(using: params, on: .any)
        let queue = DispatchQueue(label: "com.anshot.test.silent-ws")
        final class ConnectionHolder: @unchecked Sendable {
            let lock = NSLock()
            var connections: [NWConnection] = []
            func append(_ c: NWConnection) {
                lock.lock()
                connections.append(c)
                lock.unlock()
            }
            func cancelAll() {
                lock.lock()
                let snapshot = connections
                connections.removeAll()
                lock.unlock()
                snapshot.forEach { $0.cancel() }
            }
        }
        let holder = ConnectionHolder()
        listener.newConnectionHandler = { conn in
            holder.append(conn)
            conn.start(queue: queue)
            // 仅静默吞掉客户端帧而不回复任何 pong，模拟半开/卡死连接
            @Sendable func drain(_ c: NWConnection) {
                c.receiveMessage { _, _, _, error in
                    if error == nil {
                        drain(c)
                    }
                }
            }
            drain(conn)
        }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            final class ResumeOnce: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func run(_ block: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    block()
                }
            }
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue {
                        once.run { cont.resume(returning: p) }
                    }
                case .failed(let err):
                    once.run { cont.resume(throwing: err) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        defer {
            holder.cancelAll()
            listener.cancel()
        }

        let staleClient = SyncWebSocketClient()
        var disconnectErrors: [NSError] = []
        staleClient.onDisconnected = { error in
            disconnectErrors.append(error as NSError)
        }
        let silentURL = try #require(URL(string: "ws://127.0.0.1:\(boundPort)/ws"))
        staleClient.connect(
            request: URLRequest(url: silentURL),
            heartbeatIntervalSeconds: 0.08,
            heartbeatTimeoutSeconds: 0.12
        )

        for _ in 0..<40 {
            if !disconnectErrors.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(disconnectErrors.count == 1, "心跳超时应幂等触发恰好 1 次断连回调")
        #expect(disconnectErrors.first?.code == NSURLErrorTimedOut, "无 pong 回包应以超时错误码上报重连")
        #expect(!staleClient.hasActiveSession && !staleClient.hasActiveTask, "超时后旧会话与任务应立即销毁")

        // 2. 对接真实 ShelfLANRelayServer（正常响应 pong）：跨越多个心跳周期不得误断
        let workDir = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let relay = ShelfLANRelayServer(
            blobDirectory: workDir.appendingPathComponent("ws-pong-blobs"),
            bonjourServiceName: nil
        )
        let relayPort = try await relay.start(preferredPort: 0)
        defer { relay.stop() }

        let keys = ShelfSyncCrypto.deriveKeys(passphrase: ShelfSyncCrypto.generateStrongPassphrase())
        let baseURL = try #require(URL(string: "http://127.0.0.1:\(relayPort)"))
        let wsURL = try #require(
            SyncWebSocketClient.buildWebSocketURL(
                baseURL: baseURL,
                keys: keys,
                sinceSeq: 0,
                deviceID: "test-pong-client",
                deviceName: "PongTester"
            )
        )
        let req = SyncWebSocketClient.buildWebSocketRequest(wsURL: wsURL, keys: keys)

        let healthyClient = SyncWebSocketClient()
        defer { healthyClient.disconnect() }
        var pongCount = 0
        var healthyDisconnects = 0
        healthyClient.onMessage = { data in
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["type"] as? String) == "pong"
            {
                pongCount += 1
            }
        }
        healthyClient.onDisconnected = { _ in
            healthyDisconnects += 1
        }
        healthyClient.connect(
            request: req,
            heartbeatIntervalSeconds: 0.08,
            heartbeatTimeoutSeconds: 0.25
        )
        try await Task.sleep(for: .milliseconds(360))
        #expect(pongCount >= 2, "正常服务端应在多个心跳周期内持续返回 pong（实得 \(pongCount) 次）")
        #expect(healthyDisconnects == 0, "正常回包连接绝不得被看门狗误杀")
        #expect(healthyClient.isTaskRunning)
    }
}
