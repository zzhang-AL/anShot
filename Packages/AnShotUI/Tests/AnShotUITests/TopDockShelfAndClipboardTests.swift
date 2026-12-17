//
//  TopDockShelfAndClipboardTests.swift
//  AnShotUITests
//
//  P2 顶边灵动暂存坞 + 轻量剪贴板历史回归测试：
//    * 六类资产识别（色值 / 链接 / 文本 / 文件 / 图片 / 便签）；
//    * 隐私窗口黑名单（内置 1Password / 钥匙串 + 自定义 Adobe 模糊匹配）；
//    * 去重置顶、容量淘汰保护置顶与便签、标签 / 关键词筛选、JSON 无损往返；
//    * 回写剪贴板的自触发防护；
//    * 控制器窗口与 Timer 生命周期（关闭总开关 0 窗口、悬停展开 / 移出收起、
//      15s（注入短延时）缩略图清理、discard 后可 deinit）。
//
//  这些行为里最容易「读起来对、跑起来错」的是三处：
//    1. 图片一旦进了 JSON，索引会从几百字节膨胀到几十 MB——必须用真实
//       PNG 数据验证索引里找不到原始字节；
//    2. 去重置顶若丢了置顶状态 / 标签，用户会以为「我的置顶怎么没了」；
//    3. 收起后的清理定时器如果没在重新展开时取消，用户第二次拉下暂存坞
//       会看到一排灰块。这里逐条钉死。
//

import AnShotCore
import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import AnShotUI

@Suite("顶边暂存坞与剪贴板历史", .serialized)
@MainActor
struct TopDockShelfAndClipboardTests {

    // MARK: - 测试辅助

    /// 可推进的固定时钟，保证去重置顶 / 排序断言稳定。
    @MainActor
    private final class MutableClock {
        var now: Date

        init(_ now: Date) {
            self.now = now
        }

        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }
    }

    /// 可变的前台应用上下文（隐私黑名单测试用）。
    @MainActor
    private final class ContextBox {
        var context: ClipboardForegroundContext

        init(_ context: ClipboardForegroundContext) {
            self.context = context
        }
    }

    private func makeTemporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-shelf-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.anshot.tests.shelf.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    /// 私有剪贴板：绝不污染系统剪贴板，也不受用户当前剪贴板影响。
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("anshot.shelf.tests.\(UUID().uuidString)"))
    }

    private func makeStore(
        root: URL,
        defaults: UserDefaults,
        pasteboard: NSPasteboard? = nil,
        maximumEntries: Int = ClipboardHistoryStore.defaultMaximumEntries,
        blacklistKeywords: [String] = [],
        clock: MutableClock? = nil,
        context: ContextBox? = nil
    ) -> (store: ClipboardHistoryStore, pasteboard: NSPasteboard) {
        let board = pasteboard ?? makePasteboard()
        let fixedClock = clock ?? MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let fixedContext = context ?? ContextBox(.empty)
        let store = ClipboardHistoryStore(
            directory: root,
            maximumEntries: maximumEntries,
            userDefaults: defaults,
            pasteboard: board,
            blacklistKeywords: blacklistKeywords,
            foregroundProvider: { fixedContext.context },
            clock: { fixedClock.now }
        )
        return (store, board)
    }

    /// 生成一张有足够熵的 PNG，确保「索引不内嵌图片」的断言不是侥幸。
    private func makeNoisePNG(width: Int = 128, height: Int = 96) throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
        let bytesPerRow = rep.bytesPerRow
        let pixels = try #require(rep.bitmapData)
        // 线性同余伪随机填充：规则图案会被 PNG 压到 1KB 级，噪声才能压不动，
        // 「索引没有内嵌图片」的体积断言才有意义。
        var seed: UInt32 = 0x9E37_79B9
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                seed = seed &* 1_664_525 &+ 1_013_904_223
                pixels[offset] = UInt8(truncatingIfNeeded: seed >> 24)
                seed = seed &* 1_664_525 &+ 1_013_904_223
                pixels[offset + 1] = UInt8(truncatingIfNeeded: seed >> 24)
                seed = seed &* 1_664_525 &+ 1_013_904_223
                pixels[offset + 2] = UInt8(truncatingIfNeeded: seed >> 24)
                pixels[offset + 3] = 255
            }
        }
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private func makeController(
        root: URL,
        defaults: UserDefaults,
        isEnabled: Bool,
        autoHoverExpand: Bool = true,
        autoAddScreenshots: Bool = true,
        hoverExpandDelay: TimeInterval = 0.05,
        hoverCollapseDelay: TimeInterval = 0.06,
        thumbnailPurgeDelay: TimeInterval = 0.12
    ) -> (controller: TopDockShelfController, store: ClipboardHistoryStore, preferences: TopDockShelfPreferences) {
        let preferences = TopDockShelfPreferences(userDefaults: defaults)
        preferences.isEnabled = isEnabled
        preferences.autoHoverExpand = autoHoverExpand
        preferences.autoAddScreenshots = autoAddScreenshots

        let (store, _) = makeStore(root: root, defaults: defaults)
        let controller = TopDockShelfController(
            store: store,
            preferences: preferences,
            hoverExpandDelay: hoverExpandDelay,
            hoverCollapseDelay: hoverCollapseDelay,
            thumbnailPurgeDelay: thumbnailPurgeDelay
        )
        controller.shelfAnimationDuration = 0
        controller.suppressesToast = true
        return (controller, store, preferences)
    }

    /// 让主线程事件循环多跑几轮（AppKit 延迟销毁 / autorelease 需要下一拍）。
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<3 {
            await Task.yield()
        }
    }

    /// 抗 CI 调度抖动条件等待：满足即返回，避免硬编码 100ms sleep 在虚拟化环境下偶发误判。
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    // MARK: - 色值解析

    @Test("色值解析：#RGB / #RRGGBB / #RRGGBBAA / rgb() / rgba() 全部精准")
    func parsesColorFormats() throws {
        let green = try #require(ClipboardColorParser.parse("#34C759"))
        #expect(green.hex == "#34C759")
        #expect(abs(green.color.r - 52.0 / 255.0) < 0.000001)
        #expect(abs(green.color.g - 199.0 / 255.0) < 0.000001)
        #expect(abs(green.color.b - 89.0 / 255.0) < 0.000001)
        #expect(abs(green.color.a - 1.0) < 0.000001)

        let blue = try #require(ClipboardColorParser.parse("rgb(22, 119, 255)"))
        #expect(blue.hex == "#1677FF")
        #expect(abs(blue.color.r - 22.0 / 255.0) < 0.000001)
        #expect(abs(blue.color.g - 119.0 / 255.0) < 0.000001)
        #expect(abs(blue.color.b - 255.0 / 255.0) < 0.000001)

        // 简写逐位展开。
        let short = try #require(ClipboardColorParser.parse("#abc"))
        #expect(short.hex == "#AABBCC")

        // 带透明度保留两位 alpha。
        let translucent = try #require(ClipboardColorParser.parse("#34C75980"))
        #expect(translucent.hex == "#34C75980")
        #expect(abs(translucent.color.a - 128.0 / 255.0) < 0.000001)

        // rgba() 的 0…1 alpha 写法。
        let rgba = try #require(ClipboardColorParser.parse("rgba(0, 0, 0, 0.5)"))
        #expect(rgba.hex == "#00000080")

        // 整串必须是色值：正文里出现 # 不算。
        #expect(ClipboardColorParser.parse("颜色是 #34C759 那一行") == nil)
        #expect(ClipboardColorParser.parse("rgb(300, 0, 0)") == nil)
        #expect(ClipboardColorParser.parse("#xyz") == nil)
        #expect(ClipboardColorParser.parse("") == nil)
    }

    // MARK: - 六类资产识别

    @Test("六类资产精准识别：色值 / 链接 / 文本 / 文件 / 图片 / 便签")
    func classifiesAllSixKinds() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let context = ContextBox(
            ClipboardForegroundContext(
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari"
            ))
        let (store, pasteboard) = makeStore(
            root: root,
            defaults: defaults,
            clock: clock,
            context: context
        )

        // 1. 色值 #34C759
        let green = try #require(store.addText("#34C759"))
        #expect(green.kind == .color)
        #expect(green.colorHex == "#34C759")
        #expect(green.title == "#34C759")

        // 2. 色值 rgb(22, 119, 255)
        let blue = try #require(store.addText("rgb(22, 119, 255)"))
        #expect(blue.kind == .color)
        #expect(blue.colorHex == "#1677FF")

        // 3. 链接：识别域名副标（去 www.）
        let link = try #require(store.addText("https://www.apple.com/cn/shop"))
        #expect(link.kind == .link)
        #expect(link.title == "apple.com")
        #expect(link.linkDomain == "apple.com")
        #expect(link.textContent == "https://www.apple.com/cn/shop")

        // 4. 文本：标题截断预览、正文保留全文
        let longText = String(repeating: "这是用于验证预览截断的较长正文。", count: 20)
        let text = try #require(store.addText(longText))
        #expect(text.kind == .text)
        #expect(text.textContent == longText)
        #expect(text.title.hasSuffix("…"))
        #expect(text.title.count == ClipboardHistoryStore.maximumPreviewLength + 1)

        // 5. 文件：只记录路径，不拷贝文件
        let fileURL = root.appendingPathComponent("季度报告.pdf")
        try Data("%PDF-1.4".utf8).write(to: fileURL)
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([fileURL as NSURL]))
        let fileItem = try #require(store.pollNow())
        #expect(fileItem.kind == .file)
        #expect(fileItem.fileURLs == [fileURL.standardizedFileURL.path])
        #expect(fileItem.title == "季度报告.pdf")
        #expect(fileItem.sourceAppName == "Safari", "采集路径必须记录前台来源应用")
        #expect(
            !FileManager.default.fileExists(
                atPath: root.appendingPathComponent("季度报告.pdf").appendingPathExtension("copy").path))

        // 6. 图片：像素落成独立小副本，JSON 里只有路径
        let png = try makeNoisePNG()
        #expect(png.count > 4_096, "噪声 PNG 必须足够大，才能证明索引没有内嵌图片")
        pasteboard.clearContents()
        #expect(pasteboard.setData(png, forType: .png))
        let imageItem = try #require(store.pollNow())
        #expect(imageItem.kind == .image)
        let imagePath = try #require(imageItem.imagePath)
        #expect(FileManager.default.fileExists(atPath: imagePath))
        #expect(try Data(contentsOf: URL(fileURLWithPath: imagePath)) == png)
        #expect(imageItem.title == "图片 128×96")
        #expect(imageItem.textContent == nil)

        // 7. 便签
        let note = try #require(store.addNote("灵感：把截图挂在屏幕顶上"))
        #expect(note.kind == .note)
        #expect(note.textContent == "灵感：把截图挂在屏幕顶上")
        #expect(note.title == "灵感：把截图挂在屏幕顶上")

        // 索引文件必须远小于图片本体，且完全找不到 PNG 字节 / base64 头。
        let indexData = try Data(contentsOf: root.appendingPathComponent("index.json"))
        #expect(indexData.count < png.count, "索引不得内嵌图片数据")
        #expect(indexData.range(of: png) == nil, "JSON 中不得出现原始 PNG 字节")
        let json = String(decoding: indexData, as: UTF8.self)
        #expect(!json.contains("iVBOR"), "JSON 中不得出现 base64 PNG 头")

        let kinds = Set(store.items.map(\.kind))
        #expect(kinds == Set(ClipboardItemKind.allCases))
    }

    // MARK: - 隐私黑名单

    @Test("默认黑名单覆盖 1Password / 钥匙串 / 密码等敏感应用")
    func defaultBlacklistCoversPasswordManagers() {
        let matcher = ClipboardBlacklistMatcher()
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("1Password"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("Bitwarden"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("KeePassXC"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("Passwords"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("密码"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("Keychain Access"))
        #expect(ClipboardBlacklistMatcher.defaultKeywords.contains("钥匙串访问"))

        #expect(matcher.isBlocked(appName: "1Password 8", bundleIdentifier: nil, windowTitle: nil))
        #expect(matcher.isBlocked(appName: nil, bundleIdentifier: "com.1password.1password", windowTitle: nil))
        #expect(matcher.isBlocked(appName: "钥匙串访问", bundleIdentifier: nil, windowTitle: nil))
        #expect(matcher.isBlocked(appName: "Keychain Access", bundleIdentifier: nil, windowTitle: "登录"))
        #expect(!matcher.isBlocked(appName: "Safari", bundleIdentifier: "com.apple.Safari", windowTitle: "Apple"))
        #expect(
            matcher.firstMatchedKeyword(
                appName: "1Password 8",
                bundleIdentifier: nil,
                windowTitle: nil
            ) == "1Password")
    }

    @Test("自定义关键词大小写不敏感、子串匹配应用名 / BundleID / 窗口标题")
    func customBlacklistMatchesFuzzily() {
        let matcher = ClipboardBlacklistMatcher(customKeywords: ["Adobe", "  ", "adobe"])
        // 大小写去重只保留一个 Adobe，空白关键词被忽略。
        #expect(matcher.keywords.filter { $0.caseInsensitiveCompare("Adobe") == .orderedSame }.count == 1)

        #expect(matcher.isBlocked(appName: "Adobe Photoshop 2026", bundleIdentifier: nil, windowTitle: nil))
        #expect(matcher.isBlocked(appName: nil, bundleIdentifier: "com.adobe.Photoshop", windowTitle: nil))
        #expect(
            matcher.isBlocked(
                appName: "Safari", bundleIdentifier: "com.apple.Safari", windowTitle: "Adobe Illustrator 文档"))
        #expect(!matcher.isBlocked(appName: "Figma", bundleIdentifier: "com.figma.Desktop", windowTitle: nil))
        #expect(!matcher.isBlocked(appName: nil, bundleIdentifier: nil, windowTitle: nil))
    }

    @Test("命中黑名单时静默跳过：不读内容、不记录、不重复处理")
    func blacklistedPasteboardIsSkipped() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let blockedContext = ContextBox(ClipboardForegroundContext(appName: "1Password 8"))
        let (blockedStore, blockedBoard) = makeStore(
            root: root,
            defaults: defaults,
            context: blockedContext
        )
        blockedStore.blacklistMatcher = ClipboardBlacklistMatcher(customKeywords: ["Adobe"])

        blockedBoard.clearContents()
        #expect(blockedBoard.setString("hunter2-主密码", forType: .string))
        #expect(blockedStore.pollNow() == nil)
        #expect(blockedStore.items.isEmpty)
        #expect(blockedStore.trash.isEmpty)

        // 同一次 changeCount 不会被反复处理。
        #expect(blockedStore.pollNow() == nil)

        // Adobe 全家桶同样命中（自定义关键词）。
        blockedContext.context = ClipboardForegroundContext(appName: "Adobe Photoshop 2026")
        blockedBoard.clearContents()
        #expect(blockedBoard.setString("Adobe 设计稿", forType: .string))
        #expect(blockedStore.pollNow() == nil)
        #expect(blockedStore.items.isEmpty)

        // 换到普通应用后，新内容正常入库。
        blockedContext.context = ClipboardForegroundContext(appName: "Safari")
        blockedBoard.clearContents()
        #expect(blockedBoard.setString("正常的公开文本", forType: .string))
        let recorded = try #require(blockedStore.pollNow())
        #expect(recorded.kind == .text)
        #expect(recorded.textContent == "正常的公开文本")
        #expect(blockedStore.items.count == 1)
    }

    // MARK: - 去重 / 容量 / 筛选

    @Test("相同内容去重并置顶：保留 id 与置顶标签，只刷新时间")
    func deduplicatesAndLiftsToTop() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (store, _) = makeStore(root: root, defaults: defaults, clock: clock)

        let first = try #require(store.addText("相同内容", tags: ["工作"]))
        let firstID = first.id
        store.togglePin(id: firstID)
        clock.advance(30)
        _ = try #require(store.addText("另一条"))
        clock.advance(30)
        let lifted = try #require(store.addText("相同内容"))

        #expect(store.items.count == 2, "相同内容不得产生第二条")
        #expect(store.items.first?.id == firstID, "重复复制必须把旧条目顶到最前")
        #expect(lifted.id == firstID)
        #expect(lifted.createdAt == clock.now)
        #expect(lifted.isPinned, "去重不得丢掉置顶状态")
        #expect(lifted.tags == ["工作"], "去重不得丢掉标签")
    }

    @Test("容量上限淘汰最旧普通条目，置顶与便签优先保留")
    func capacityPreservesPinnedAndNotes() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (store, _) = makeStore(root: root, defaults: defaults, maximumEntries: 3, clock: clock)

        let pinned = try #require(store.addText("置顶条目"))
        store.togglePin(id: pinned.id)
        clock.advance(10)
        let note = try #require(store.addNote("便签条目"))
        clock.advance(10)
        let evictable1 = try #require(store.addText("可淘汰 1"))
        clock.advance(10)
        let evictable2 = try #require(store.addText("可淘汰 2"))

        #expect(store.items.count <= 3, "普通条目必须被淘汰回上限")
        let ids = Set(store.items.map(\.id))
        #expect(ids.contains(pinned.id), "置顶条目绝不能被容量淘汰")
        #expect(ids.contains(note.id), "便签绝不能被容量淘汰")
        #expect(!ids.contains(evictable1.id), "最旧普通条目应先离开列表")
        #expect(ids.contains(evictable2.id))
        #expect(store.trash.count == 1, "被淘汰条目应进入回收站而不是直接消失")
        #expect(store.trash.first?.isTrash == true)

        clock.advance(10)
        _ = try #require(store.addText("可淘汰 3"))
        #expect(store.items.count <= 3)
        #expect(store.items.map(\.id).contains(pinned.id))
        #expect(store.items.map(\.id).contains(note.id))
        #expect(store.trash.count == 2)
    }

    @Test("按类型 / 标签 / 关键词实时筛选，标签增删即刻生效")
    func filtersByKindTagAndKeyword() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (store, _) = makeStore(root: root, defaults: defaults)
        let tech = try #require(store.addText("苹果发布新系统", tags: ["科技"]))
        let work = try #require(store.addText("https://developer.apple.com", tags: ["工作"]))
        _ = try #require(store.addText("#FF8800"))
        let life = try #require(store.addNote("买牛奶", tags: ["生活"]))

        #expect(store.filteredItems(kind: .link).map(\.id) == [work.id])
        #expect(store.filteredItems(kind: .color).first?.colorHex == "#FF8800")
        #expect(store.filteredItems(query: "apple").map(\.id) == [work.id])
        #expect(store.filteredItems(query: "牛奶").map(\.id) == [life.id])
        #expect(store.filteredItems(query: "科技").map(\.id) == [tech.id], "关键词也要命中标签")
        #expect(store.filteredItems(tag: "科技").map(\.id) == [tech.id])
        #expect(store.filteredItems(query: "苹果", tag: "科技").map(\.id) == [tech.id])
        #expect(store.filteredItems(tag: "不存在").isEmpty)

        for tag in ["科技", "工作", "生活"] {
            #expect(store.allTags.contains(tag), "条目上的标签必须出现在标签目录里")
        }

        store.addTag("重要", to: tech.id)
        #expect(store.filteredItems(tag: "重要").map(\.id) == [tech.id])
        #expect(store.allTags.contains("重要"))

        store.removeTag("科技", from: tech.id)
        #expect(store.filteredItems(tag: "科技").isEmpty)
        #expect(store.filteredItems(tag: "科技").isEmpty)
    }

    // MARK: - 持久化 / 回写

    @Test("JSON 持久化无损往返：条目、回收站、标签目录全部相等")
    func persistenceRoundTripsLosslessly() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_123.456789))
        let (store, pasteboard) = makeStore(root: root, defaults: defaults, clock: clock)

        let text = try #require(store.addText("无损往返的正文", tags: ["保留"]))
        clock.advance(5)
        let link = try #require(store.addText("https://example.com/path?q=1"))
        clock.advance(5)
        let color = try #require(store.addText("#34C759"))
        clock.advance(5)
        let note = try #require(store.addNote("记得把便签也存下来"))
        store.togglePin(id: note.id)
        store.moveToTrash(id: color.id)

        let png = try makeNoisePNG()
        pasteboard.clearContents()
        #expect(pasteboard.setData(png, forType: .png))
        _ = try #require(store.pollNow())

        let snapshotItems = store.items
        let snapshotTrash = store.trash
        let snapshotTags = store.knownTags
        #expect(snapshotItems.contains { $0.id == text.id })
        #expect(snapshotItems.contains { $0.id == link.id })
        #expect(snapshotTrash.contains { $0.id == color.id })

        let (reloaded, _) = makeStore(
            root: root,
            defaults: defaults,
            pasteboard: pasteboard,
            clock: clock
        )
        #expect(reloaded.items == snapshotItems, "条目（含日期毫秒精度）必须无损往返")
        #expect(reloaded.trash == snapshotTrash)
        #expect(reloaded.knownTags == snapshotTags)

        let raw = try Data(contentsOf: root.appendingPathComponent("index.json"))
        #expect(raw.range(of: png) == nil, "持久化文件不得内嵌图片")
    }

    @Test("回写剪贴板后 changeCount 对齐，不会把自己再记一条")
    func copyBackDoesNotSelfTrigger() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (store, pasteboard) = makeStore(root: root, defaults: defaults)
        let text = try #require(store.addText("复制我"))
        let color = try #require(store.addText("rgb(22, 119, 255)"))

        #expect(store.copyItemToPasteboard(text))
        #expect(pasteboard.string(forType: .string) == "复制我")
        #expect(store.lastChangeCount == pasteboard.changeCount)
        #expect(store.pollNow() == nil, "自写入不得被轮询再次记录")
        #expect(store.items.count == 2)

        #expect(store.copyItemToPasteboard(color))
        #expect(pasteboard.string(forType: .string) == "#1677FF")
        #expect(store.pollNow() == nil)
        #expect(store.items.count == 2)
    }

    @Test("回收站支持还原、清空；清空暂存坞保留置顶")
    func trashRestoreAndClearRespectPins() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (store, _) = makeStore(root: root, defaults: defaults)
        let pinned = try #require(store.addText("钉住"))
        store.togglePin(id: pinned.id)
        let other = try #require(store.addText("普通"))

        store.moveToTrash(id: other.id)
        #expect(store.items.map(\.id) == [pinned.id])
        #expect(store.trash.first?.id == other.id)
        #expect(store.trash.first?.isTrash == true)

        let restored = try #require(store.restore(id: other.id))
        #expect(restored.isTrash == false)
        #expect(store.items.contains { $0.id == other.id })

        store.clearAllUnpinned()
        #expect(store.items.map(\.id) == [pinned.id], "清空暂存坞必须保留置顶条目")
        #expect(store.trash.contains { $0.id == other.id })

        store.emptyTrash()
        #expect(store.trash.isEmpty)
    }

    @Test("偏好默认值与持久化：默认关闭、悬停开、液态玻璃、自动收截图")
    func preferencesDefaultsAndRoundTrip() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(ClipboardHistoryStore.defaultPollInterval == 0.8)
        #expect(ClipboardHistoryStore.defaultMaximumEntries == 100)

        let preferences = TopDockShelfPreferences(userDefaults: defaults)
        #expect(preferences.isEnabled == false, "改变屏幕顶部行为的功能必须默认关闭")
        #expect(preferences.autoHoverExpand)
        #expect(preferences.theme == .liquidGlass)
        #expect(preferences.autoAddScreenshots)
        #expect(preferences.blacklistKeywords.isEmpty)

        preferences.isEnabled = true
        preferences.autoHoverExpand = false
        preferences.theme = .clothesline
        preferences.autoAddScreenshots = false
        preferences.blacklistKeywords = ["Adobe"]

        let reloaded = TopDockShelfPreferences(userDefaults: defaults)
        #expect(reloaded.isEnabled)
        #expect(reloaded.autoHoverExpand == false)
        #expect(reloaded.theme == .clothesline)
        #expect(reloaded.autoAddScreenshots == false)
        #expect(reloaded.blacklistKeywords == ["Adobe"])

        #expect(TopDockShelfTheme.allCases.count == 3)
        #expect(TopDockShelfTheme(rawValue: "liquidGlass") == .liquidGlass)
        #expect(TopDockShelfTheme(rawValue: "clothesline") == .clothesline)
        #expect(TopDockShelfTheme(rawValue: "obsidian") == .obsidian)
    }

    // MARK: - 控制器生命周期

    @Test("总开关关闭：0 窗口、0 Timer、0 轮询；toggleShelf 也是空操作")
    func disabledControllerOwnsNoWindowsOrTimers() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, _) = makeController(root: root, defaults: defaults, isEnabled: false)
        defer { controller.discard() }

        controller.syncWithPreferences()
        #expect(controller.windowCountForTesting == 0, "关闭总开关时不得创建触发条或面板")
        #expect(!controller.hasActiveTimersForTesting, "关闭总开关时不得存在任何 Timer")
        #expect(!store.isMonitoring)
        #expect(!controller.isShelfVisible)

        controller.toggleShelf()
        #expect(controller.windowCountForTesting == 0, "关闭总开关时快捷键也不得拉起面板")
        #expect(!controller.isShelfVisible)
    }

    @Test("悬停 180ms 展开、移出 350ms 收起（测试注入短延时）")
    func hoverExpandsAfterDelayAndCollapsesAfterExit() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, _) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            hoverExpandDelay: 0.05,
            hoverCollapseDelay: 0.06,
            thumbnailPurgeDelay: 0.12
        )
        defer { controller.discard() }

        controller.syncWithPreferences()
        #expect(controller.windowCountForTesting == 1, "顶边悬停开启时应只有触发条一个窗口")
        #expect(controller.triggerWindowForTesting?.isVisible == true)
        #expect(controller.panelWindowForTesting == nil)
        #expect(store.isMonitoring, "启用后应开始低功耗轮询")

        // 快速滑过：进入后立刻离开，180ms 计时被取消，不得展开。
        controller.simulateTriggerHoverForTesting(true)
        controller.simulateTriggerHoverForTesting(false)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!controller.isShelfVisible, "滑过菜单栏不应误触发展开")

        // 停留够久：展开。
        controller.simulateTriggerHoverForTesting(true)
        await waitUntil { controller.isShelfVisible }
        #expect(controller.isShelfVisible)
        #expect(controller.panelWindowForTesting?.isVisible == true)
        #expect(controller.windowCountForTesting == 2)

        // 移出面板：350ms（注入 60ms）后自动收起。
        controller.simulatePanelHoverForTesting(false)
        await waitUntil { !controller.isShelfVisible }
        #expect(!controller.isShelfVisible)
        #expect(controller.panelWindowForTesting?.isVisible == false)
    }

    @Test("收起 15s（注入 120ms）后清空缩略图并触发堆回收；重新展开取消清理")
    func thumbnailCachePurgesAfterCollapseAndIsCancelledOnReexpand() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, _) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            hoverExpandDelay: 0.04,
            hoverCollapseDelay: 0.05,
            thumbnailPurgeDelay: 0.12
        )
        defer { controller.discard() }

        controller.syncWithPreferences()
        controller.toggleShelf()
        #expect(controller.isShelfVisible)

        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        #expect(controller.hasPendingThumbnailPurgeForTesting)

        controller.primeThumbnailCacheForTesting(count: 4)
        #expect(controller.thumbnailCacheCountForTesting == 4)

        await waitUntil { controller.thumbnailCacheCountForTesting == 0 && controller.purgeCountForTesting >= 1 }
        #expect(controller.thumbnailCacheCountForTesting == 0, "收起 15s 后缩略图缓存必须清空")
        #expect(controller.thumbnailCacheForTesting.countLimit == 48)
        #expect(controller.purgeCountForTesting == 1)
        #expect(controller.didRequestIdleReclaimForTesting, "清理后必须调度 IdleMemoryReclaimer")
        #expect(!controller.hasPendingThumbnailPurgeForTesting)

        // 重新展开：清理定时器必须被取消，刚缓存的缩略图不能被扫掉。
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        controller.primeThumbnailCacheForTesting(count: 2)
        try await Task.sleep(for: .milliseconds(260))
        #expect(controller.thumbnailCacheCountForTesting == 2, "重新展开后旧清理定时器不得再触发")
        #expect(controller.purgeCountForTesting == 1)
    }

    @Test("主题切换写入偏好并即时应用到面板")
    func themeSwitchAppliesToShelf() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, preferences) = makeController(root: root, defaults: defaults, isEnabled: true)
        defer { controller.discard() }

        controller.syncWithPreferences()
        controller.toggleShelf()
        #expect(controller.currentThemeForTesting == .liquidGlass)

        controller.selectTheme(.clothesline)
        #expect(preferences.theme == .clothesline)
        #expect(controller.currentThemeForTesting == .clothesline)
        #expect(controller.panelWindowForTesting?.contentView is ShelfRootView)

        controller.selectTheme(.obsidian)
        #expect(controller.currentThemeForTesting == .obsidian)
        #expect(preferences.theme == .obsidian)
    }

    @Test("截图入坞与钉屏回调；autoAddScreenshots 关闭时不再入坞")
    func pushScreenshotAndPinCallback() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, preferences) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            autoHoverExpand: false
        )
        defer { controller.discard() }

        controller.syncWithPreferences()
        #expect(controller.windowCountForTesting == 0, "关闭顶边悬停时不得创建透明触发条")

        let png = try makeNoisePNG()
        let shotURL = root.appendingPathComponent("shot-1.png")
        try png.write(to: shotURL)
        controller.pushScreenshot(fileURL: shotURL, title: "测试截图")

        let imageItem = try #require(store.items.first)
        #expect(imageItem.kind == .image)
        #expect(imageItem.imagePath == shotURL.path)
        #expect(imageItem.title == "测试截图")

        var pinnedImage: CGImage?
        var pinnedURL: URL?
        controller.onPinImage = { image, url in
            pinnedImage = image
            pinnedURL = url
        }
        controller.pinImageOnScreen(imageItem)
        #expect(pinnedImage != nil, "钉屏必须把解码后的 CGImage 交给主程序")
        #expect(pinnedURL?.path == shotURL.path)

        preferences.autoAddScreenshots = false
        let secondPNG = try makeNoisePNG(width: 96, height: 64)
        let secondURL = root.appendingPathComponent("shot-2.png")
        try secondPNG.write(to: secondURL)
        controller.pushScreenshot(fileURL: secondURL, title: nil)
        #expect(store.items.count == 1, "关闭自动收截图后 pushScreenshot 不得入坞")

        preferences.autoAddScreenshots = true
        controller.pushScreenshot(fileURL: secondURL, title: "第二张")
        #expect(store.items.count == 2)
        #expect(store.items.first?.title == "第二张")
    }

    @Test("关闭总开关立即销毁全部窗口 / Timer；discard 后控制器可 deinit")
    func syncOffAndDiscardReleaseEverything() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 只用可选强引用持有控制器：否则测试自身的局部常量会让 weak 永远不归零，
        // 验证到的就不是控制器是否泄漏，而是测试代码是否记得放手。
        let preferences = TopDockShelfPreferences(userDefaults: defaults)
        preferences.isEnabled = true
        let (store, _) = makeStore(root: root, defaults: defaults)
        var controller: TopDockShelfController? = TopDockShelfController(
            store: store,
            preferences: preferences,
            hoverExpandDelay: 0.05,
            hoverCollapseDelay: 0.06,
            thumbnailPurgeDelay: 0.12
        )
        controller?.shelfAnimationDuration = 0
        controller?.suppressesToast = true
        weak let weakController = controller

        controller?.syncWithPreferences()
        controller?.toggleShelf()
        #expect(controller?.isShelfVisible == true)
        #expect(controller?.windowCountForTesting == 2)
        #expect(store.isMonitoring)

        // 关闭总开关：0 窗口、0 Timer。
        preferences.isEnabled = false
        controller?.syncWithPreferences()
        #expect(controller?.windowCountForTesting == 0)
        #expect(controller?.hasActiveTimersForTesting == false)
        #expect(!store.isMonitoring)
        #expect(controller?.isShelfVisible == false)

        // 重新开启，验证二次装配；再 discard 并释放最后一个强引用，weak 必须归零。
        preferences.isEnabled = true
        controller?.syncWithPreferences()
        #expect(controller?.windowCountForTesting == 1)
        controller?.discard()
        #expect(controller?.windowCountForTesting == 0)
        #expect(!store.isMonitoring)

        controller = nil
        await settle()
        #expect(weakController == nil, "discard() 后控制器必须能 deinit（无 Timer / 窗口 / 闭包循环）")
    }

    @Test("展开动画进行中 discard：迟到的完成回调不得重建 Timer")
    func discardDuringAnimationLeavesNoTimers() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, _) = makeController(root: root, defaults: defaults, isEnabled: true)
        // 保留一段真实动画，让 hide 的 completionHandler 在 discard 之后才可能落地。
        controller.shelfAnimationDuration = 0.15
        controller.syncWithPreferences()

        controller.toggleShelf()
        controller.toggleShelf()
        controller.discard()

        #expect(controller.windowCountForTesting == 0)
        #expect(!controller.hasActiveTimersForTesting)
        #expect(!store.isMonitoring)

        try await Task.sleep(for: .milliseconds(300))
        #expect(!controller.hasActiveTimersForTesting, "迟到的动画完成回调不得重建缩略图清理 Timer")
        #expect(controller.windowCountForTesting == 0)
    }

    @Test("防误触偏好：默认关闭且默认修饰键为 ⌥ Option，四键持久化往返无损")
    func antiAccidentalTouchPreferencesRoundTrip() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = TopDockShelfPreferences(userDefaults: defaults)
        #expect(prefs.antiAccidentalTouch == false)
        #expect(prefs.antiAccidentalModifier == .option)

        prefs.antiAccidentalTouch = true
        for key in TopDockShelfModifierKey.allCases {
            prefs.antiAccidentalModifier = key
            let reloaded = TopDockShelfPreferences(userDefaults: defaults)
            #expect(reloaded.antiAccidentalTouch == true)
            #expect(reloaded.antiAccidentalModifier == key)
        }
    }

    @Test("刘海悬停防误触：未按键不展开、按错键不展开、按对键或悬停中补按键即展开，离开清监听")
    func antiAccidentalTouchRequiresModifierKey() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, preferences) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            hoverExpandDelay: 0.04,
            hoverCollapseDelay: 0.05,
            thumbnailPurgeDelay: 0.12
        )
        defer { controller.discard() }

        preferences.antiAccidentalTouch = true
        preferences.antiAccidentalModifier = .option
        @MainActor
        final class FlagBox {
            var flags: NSEvent.ModifierFlags = []
        }
        let flagBox = FlagBox()
        controller.modifierFlagsProvider = { flagBox.flags }
        controller.syncWithPreferences()

        // 1. 普通滑入停留：未按 ⌥，绝不展开，但挂起轻量修饰键监听等待补按键。
        controller.simulateTriggerHoverForTesting(true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!controller.isShelfVisible, "防误触开启且未按修饰键时不得误触弹出")
        #expect(controller.hasActiveModifierMonitorsForTesting, "悬停待命期间应监听修饰键变化")

        // 2. 离开触发区：立即卸载修饰键监听（空闲零功耗）。
        controller.simulateTriggerHoverForTesting(false)
        #expect(!controller.hasActiveModifierMonitorsForTesting, "离开刘海区后必须立刻移除修饰键监听")

        // 3. 按错键（⇧ Shift）移入：仍不得展开。
        flagBox.flags = [.shift]
        controller.simulateTriggerHoverForTesting(true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!controller.isShelfVisible, "按下非指定修饰键时不得展开")

        // 4. 仍在刘海区内时补按正确键（⌥ Option）：立刻展开并卸掉监听！
        flagBox.flags = [.option]
        controller.handleModifierFlagsChanged([.option])
        #expect(controller.isShelfVisible, "悬停在刘海期间按下指定配合键必须立即展开")
        #expect(!controller.hasActiveModifierMonitorsForTesting, "展开后应立刻释放修饰键监听")

        // 5. 收起后直接按住 ⌥ Option 移入：极速展开。
        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        controller.simulateTriggerHoverForTesting(false)
        flagBox.flags = [.option]
        controller.simulateTriggerHoverForTesting(true)
        await waitUntil { controller.isShelfVisible }
        #expect(controller.isShelfVisible, "按住指定配合键移入刘海应迅速展开")
    }

    @Test("刘海几何：外翻凹弧轮廓完整包覆壳体，收缩变换矩阵保持顶缘中点纹丝不动")
    func notchSilhouetteAndCollapsedTransformGeometry() {
        let stageSize = CGSize(width: 884, height: 272)
        let notchSize = CGSize(width: 196, height: 34)
        let path = TopDockNotchGeometry.dockSilhouettePath(
            in: CGRect(origin: .zero, size: stageSize),
            earRadius: 12,
            bottomRadius: 20
        )
        let bbox = path.boundingBox
        #expect(abs(bbox.minX) < 0.01)
        #expect(abs(bbox.minY) < 0.01)
        #expect(abs(bbox.width - stageSize.width) < 0.01)
        #expect(abs(bbox.height - stageSize.height) < 0.01)

        // 验证 flipped 与 unflipped 两种图层坐标系下，缩放后顶缘中点位置 0 漂移、尺寸精确对齐刘海。
        for flipped in [true, false] {
            let t = TopDockNotchGeometry.collapsedTransform(
                stageSize: stageSize,
                notchSize: notchSize,
                isGeometryFlipped: flipped
            )
            let sx = t.m11
            let sy = t.m22
            let ty = t.m42
            #expect(abs(stageSize.width * sx - notchSize.width) < 0.01)
            #expect(abs(stageSize.height * sy - notchSize.height) < 0.01)
            let topEdgeOffset: CGFloat = flipped ? -stageSize.height * 0.5 : stageSize.height * 0.5
            let transformedTopY = topEdgeOffset * sy + ty
            #expect(abs(transformedTopY - topEdgeOffset) < 0.01, "缩进刘海时顶缘中点必须死死对齐屏幕顶沿")
        }

        // 验证 120Hz 实时几何形变在每一帧都严格以物理刘海居中、顶缘 0px 贴屏，绝不漂移到左侧或半空。
        for progress in [CGFloat(0), 0.25, 0.5, 0.75, 1.0] {
            let morphed = TopDockNotchGeometry.morphedSilhouette(
                stageSize: stageSize,
                notchSize: notchSize,
                widthProgress: progress,
                heightProgress: progress
            )
            #expect(abs(morphed.rect.minY) < 0.001, "任意帧顶缘必须严格贴齐屏幕最顶沿 y=0")
            #expect(abs(morphed.rect.midX - stageSize.width * 0.5) < 0.001, "任意帧必须严格居中于物理刘海正中")
            if progress == 0 {
                #expect(abs((morphed.rect.width - morphed.earRadius * 2) - notchSize.width) < 0.01)
                #expect(abs(morphed.rect.height - notchSize.height) < 0.01)
            } else if progress == 1 {
                #expect(abs(morphed.rect.width - stageSize.width) < 0.01)
                #expect(abs(morphed.rect.height - stageSize.height) < 0.01)
            }
        }
    }

    @Test("疾速指针响应：顶边 y==maxY 精准命中、果断移出 0ms 瞬收、外部点击瞬收、自动收起中途移回无缝弹回")
    func snappyPointerTrackingQuickCollapseAndInterruptReopen() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, preferences) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            hoverExpandDelay: 0.06,
            hoverCollapseDelay: 0.30,
            thumbnailPurgeDelay: 0.12
        )
        defer { controller.discard() }

        // 1. 顶部包容边界：鼠标死顶屏幕最上沿 y == rect.maxY 必须准确命中，绝不因 CGRect.contains 开区间漏判。
        let sampleRect = NSRect(x: 500, y: 866, width: 224, height: 34)
        #expect(TopDockShelfController.rectContainsInclusiveTop(sampleRect, point: NSPoint(x: 612, y: 900)))
        #expect(!TopDockShelfController.rectContainsInclusiveTop(sampleRect, point: NSPoint(x: 612, y: 860)))

        // 2. 防误触已按住配合键移入刘海：0ms 瞬发长出，无需傻等延时。
        preferences.antiAccidentalTouch = true
        preferences.antiAccidentalModifier = .option
        controller.modifierFlagsProvider = { [.option] }
        controller.syncWithPreferences()
        guard let triggerFrame = controller.triggerWindowForTesting?.frame else {
            Issue.record("触发条窗口应已创建")
            return
        }
        controller.simulatePointerMoveForTesting(to: NSPoint(x: triggerFrame.midX, y: triggerFrame.maxY))
        #expect(controller.isShelfVisible, "按住配合键顶入刘海最上沿应 0ms 瞬发长出")

        // 3. 面板命中区剔除透明阴影留白（visiblePanelHitRect 应严格窄于带 18pt/22pt 阴影留白的 panelWindow.frame）。
        guard let panelWindow = controller.panelWindowForTesting,
            let hitRect = controller.visiblePanelHitRect()
        else {
            Issue.record("面板窗口及可见命中区应已就绪")
            return
        }
        #expect(hitRect.width < panelWindow.frame.width - 10, "面板命中区必须剔除左右透明阴影留白")
        #expect(hitRect.minY > panelWindow.frame.minY + 10, "面板命中区必须剔除底部透明阴影留白")

        // 4. 开启真实动画测试：果断移出可见壳体 > 28pt 应 0ms 立刻开始收回（不等 300ms 延迟），且中途移回立刻无缝弹回。
        controller.shelfAnimationDuration = 0.2
        controller.simulatePointerMoveForTesting(to: NSPoint(x: hitRect.midX, y: hitRect.minY - 40))
        #expect(!controller.isShelfVisible, "果断移出可见壳体 > 28pt 应 0ms 立即开始收回")

        // 收起动画尚在进行中，把鼠标移回可见壳体 → 立刻无缝打断收起反转弹回！
        controller.simulatePointerMoveForTesting(to: NSPoint(x: hitRect.midX, y: hitRect.midY))
        #expect(controller.isShelfVisible, "自动收起中途移回壳体必须立刻无缝打断收起反弹展开")

        // 5. 点击外部桌面/其他窗口：0ms 立即收起。
        controller.simulateExternalClickForTesting(at: NSPoint(x: hitRect.midX, y: hitRect.minY - 80))
        #expect(!controller.isShelfVisible, "点击面板外部应 0ms 立即收回刘海")

        // 6. 主动快捷键关闭途中微动鼠标在面板区内：绝不误弹回。
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        controller.simulatePointerMoveForTesting(to: NSPoint(x: hitRect.midX, y: hitRect.midY))
        #expect(!controller.isShelfVisible, "用户主动快捷键关闭途中微动鼠标绝不得误弹回")
    }

    // MARK: - 直接粘贴、最近使用置前、分组收藏与存储治理

    @Test("点击直接输入到用户输入框：支持自动粘贴、无权限优雅降级、⌥ 仅复制与开关关闭")
    func clickDirectlyPastesAndRespectsFallbackAndCopyOnly() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (store, pasteboard) = makeStore(root: root, defaults: defaults, clock: clock)
        let preferences = TopDockShelfPreferences(userDefaults: defaults)
        preferences.isEnabled = true
        preferences.autoHoverExpand = false
        #expect(preferences.autoPasteOnClick == true, "点击直接输入默认应开启")

        let controller = TopDockShelfController(store: store, preferences: preferences)
        controller.shelfAnimationDuration = 0
        controller.suppressesToast = true
        defer { controller.discard() }

        let first = try #require(store.addText("第一段文案"))
        clock.advance(10)
        let second = try #require(store.addText("https://example.com/docs"))
        clock.advance(10)
        let imgURL = root.appendingPathComponent("demo.png")
        try makeNoisePNG(width: 32, height: 32).write(to: imgURL)
        let imgItem = store.addImage(filePath: imgURL.path, title: "演示图片")

        // 1. 已授权辅助功能：单击直接输入，自动收起面板并派发 ⌘V，且无论图片还是文本使用后立刻排到最前！
        var pasteCount = 0
        controller.accessibilityTrustProvider = { true }
        controller.pasteCommandDispatcher = { _ in
            pasteCount += 1
            return true
        }
        controller.syncWithPreferences()
        controller.toggleShelf()
        #expect(controller.isShelfVisible)

        clock.advance(20)
        let outcome1 = controller.activateCardWithOutcome(first)
        #expect(outcome1 == .pastedDirectly)
        #expect(pasteCount == 1)
        #expect(!controller.isShelfVisible, "触发直接粘贴后非锁定面板应自动收起以免遮挡目标输入框")
        #expect(pasteboard.string(forType: .string) == "第一段文案")
        #expect(controller.filteredItemsForDisplay().first?.id == first.id, "点击使用文本后必须排到最前")

        // 点击使用链接：同样排到最前
        clock.advance(20)
        let outcome2 = controller.activateCardWithOutcome(second)
        #expect(outcome2 == .pastedDirectly)
        #expect(pasteCount == 2)
        #expect(controller.filteredItemsForDisplay().first?.id == second.id, "点击使用链接后必须排到最前")

        // 点击使用图片：同样排到最前
        clock.advance(20)
        let outcome3 = controller.activateCardWithOutcome(imgItem)
        #expect(outcome3 == .pastedDirectly)
        #expect(pasteCount == 3)
        #expect(controller.filteredItemsForDisplay().first?.id == imgItem.id, "点击使用图片后必须排到最前")

        // 2. ⌥+单击（forceCopyOnly）：仅复制不派发粘贴，依然记为最近使用置前
        clock.advance(20)
        let copyOnlyOutcome = controller.activateCardWithOutcome(first, forceCopyOnly: true)
        #expect(copyOnlyOutcome == .copiedOnly)
        #expect(pasteCount == 3)
        #expect(controller.filteredItemsForDisplay().first?.id == first.id)

        // 3. 关闭自动粘贴开关：仅复制不派发粘贴
        preferences.autoPasteOnClick = false
        clock.advance(20)
        let disabledPasteOutcome = controller.activateCardWithOutcome(second)
        #expect(disabledPasteOutcome == .copiedOnly)
        #expect(pasteCount == 3)

        // 4. 开启自动粘贴但未授权辅助功能：安全降级为仅复制并返回 needsAccessibility
        preferences.autoPasteOnClick = true
        controller.accessibilityTrustProvider = { false }
        clock.advance(20)
        let fallbackOutcome = controller.activateCardWithOutcome(first)
        #expect(fallbackOutcome == .copiedNeedsAccessibility)
        #expect(pasteCount == 3)
        #expect(pasteboard.string(forType: .string) == "第一段文案")
    }

    @Test("置顶优先 + 最近点击使用排序 + 星标收藏与自定义分组 CRUD 及无损往返")
    func pinnedRecentUsedAndCollectionsManagement() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (store, _) = makeStore(root: root, defaults: defaults, clock: clock)

        let pinnedA = try #require(store.addText("置顶 A"))
        store.togglePin(id: pinnedA.id)
        clock.advance(10)
        let pinnedB = try #require(store.addText("置顶 B"))
        store.togglePin(id: pinnedB.id)
        clock.advance(10)
        let normal1 = try #require(store.addText("普通 1"))
        clock.advance(10)
        let normal2 = try #require(store.addText("普通 2"))

        // 初始：置顶 B > 置顶 A > 普通 2 > 普通 1
        #expect(store.filteredItems().map(\.id) == [pinnedB.id, pinnedA.id, normal2.id, normal1.id])

        // 点击使用普通 1 → 置顶仍在最前，普通 1 跃居普通区第一
        clock.advance(10)
        _ = store.markItemUsed(id: normal1.id)
        #expect(store.filteredItems().map(\.id) == [pinnedB.id, pinnedA.id, normal1.id, normal2.id])

        // 点击使用置顶 A → 置顶 A 跃居置顶区第一
        clock.advance(10)
        _ = store.markItemUsed(id: pinnedA.id)
        #expect(store.filteredItems().map(\.id) == [pinnedA.id, pinnedB.id, normal1.id, normal2.id])

        // 收藏与自定义分组
        store.toggleFavorite(id: normal1.id)
        #expect(store.filteredItems(favoritesOnly: true).map(\.id) == [normal1.id])
        #expect(store.filteredItems(pinnedOnly: true).map(\.id) == [pinnedA.id, pinnedB.id])

        let designGroup = try #require(store.createCollection(name: "设计规范", colorHex: "#3B82F6"))
        let dupGroup = try #require(store.createCollection(name: "设计规范"))
        #expect(designGroup.id == dupGroup.id, "同名分组应自动去重")

        store.addItem(normal1.id, toCollection: designGroup.id)
        store.addItem(normal2.id, toCollection: designGroup.id)
        #expect(store.itemCount(inCollection: designGroup.id) == 2)
        #expect(store.filteredItems(collectionID: designGroup.id).map(\.id) == [normal1.id, normal2.id])
        #expect(store.filteredItems(query: "设计规范").count == 2, "关键词搜索应能命中分组名称")

        #expect(store.updateCollection(id: designGroup.id, name: "品牌资产", colorHex: "#10B981"))
        #expect(store.collection(for: designGroup.id)?.name == "品牌资产")

        // 持久化无损往返
        let (reloaded, _) = makeStore(root: root, defaults: defaults, clock: clock)
        #expect(reloaded.collections.count == 1)
        #expect(reloaded.collections.first?.name == "品牌资产")
        #expect(reloaded.filteredItems(favoritesOnly: true).map(\.id) == [normal1.id])
        #expect(reloaded.filteredItems(collectionID: designGroup.id).count == 2)
        #expect(reloaded.filteredItems().first?.id == pinnedA.id)

        // 删除分组仅解绑关系，绝不删条目本身
        reloaded.deleteCollection(id: designGroup.id)
        #expect(reloaded.collections.isEmpty)
        #expect(reloaded.items.count == 4)
        #expect(reloaded.items.allSatisfy { $0.collectionIDs.isEmpty })
    }

    @Test("存储治理：保留时长/空间/单图上限、一键整理+5分钟撤回快照、目录迁移与导入导出")
    func storageGovernanceOrganizeUndoMigrateAndBackup() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let migratedRoot = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: migratedRoot) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let board = makePasteboard()
        let policy = ShelfRetentionPolicy(
            retentionDays: 7,
            maximumEntries: 50,
            maximumStorageBytes: 500 * 1024 * 1024,
            maximumImageBytes: 8_000, // 8 KB 单图上限，用于断言拦截大图
            protectPinnedAndFavorites: true
        )
        let store = ClipboardHistoryStore(
            directory: root,
            policy: policy,
            userDefaults: defaults,
            pasteboard: board,
            foregroundProvider: { .empty },
            clock: { clock.now }
        )

        // 1. 超过单图上限的剪贴板噪声 PNG 应被跳过
        let largePNG = try makeNoisePNG(width: 128, height: 128)
        #expect(Int64(largePNG.count) > policy.maximumImageBytes)
        board.clearContents()
        #expect(board.setData(largePNG, forType: .png))
        #expect(store.pollNow() == nil, "超过单图上限的剪贴板图片应被跳过缓存")

        // 放宽单图上限后正常收录小图
        var relaxedPolicy = policy
        relaxedPolicy.maximumImageBytes = 5 * 1024 * 1024
        store.updatePolicy(relaxedPolicy)
        let smallPNG = try makeNoisePNG(width: 40, height: 40)
        board.clearContents()
        #expect(board.setData(smallPNG, forType: .png))
        let cachedImage = try #require(store.pollNow())
        #expect(cachedImage.kind == .image)

        // 2. 构造过期普通条目、过期收藏条目、过期分组条目与孤儿图片
        let expiredPlain = try #require(store.addText("10 天前的普通文本"))
        let expiredFav = try #require(store.addText("10 天前的收藏文本"))
        store.toggleFavorite(id: expiredFav.id)
        let group = try #require(store.createCollection(name: "重要资料"))
        let expiredGrouped = try #require(store.addText("10 天前的分组文本"))
        store.addItem(expiredGrouped.id, toCollection: group.id)

        let orphanFile = root.appendingPathComponent("images", isDirectory: true)
            .appendingPathComponent("orphan-leftover.png")
        try FileManager.default.createDirectory(at: orphanFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try smallPNG.write(to: orphanFile)

        // 推进 10 天（超过 7 天保留期）：先测 organizeAndClean 清理过期项，再测未过期但文件已丢失的条目。
        clock.advance(10 * 86_400)
        // 在推进时间后添加一条丢失文件的未过期图片（不会触发旧普通项提前被 record 淘汰前先验证 organizeAndClean）。
        let missingImgPath = root.appendingPathComponent("deleted-by-user.png").path
        let missingImgItem = store.addImage(filePath: missingImgPath, title: "已丢失的图片")
        let fresh = try #require(store.addText("今天的新文本"))
        // 再放一条 10 天前的过期条目以验证 organizeAndClean 也能独立清理过期项（通过调整保留期为 1 天前）
        clock.advance(2 * 86_400)
        var oneDayPolicy = relaxedPolicy
        oneDayPolicy.retentionDays = 1
        store.updatePolicy(oneDayPolicy)

        // 统计检查
        let statsBefore = store.storageStats()
        #expect(statsBefore.orphanImageCount == 1)
        #expect(statsBefore.missingFileItemCount == 1)

        // 3. 一键整理 + 5 分钟撤回快照
        let report = store.organizeAndClean()
        #expect(report.didCleanAnything)
        #expect(report.expiredRemovedCount >= 1, "一键整理必须清理超过保留时长的普通记录")
        #expect(report.missingRemovedCount == 1 || !store.items.contains { $0.id == missingImgItem.id })
        #expect(report.orphanFilesRemovedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: orphanFile.path), "孤儿缓存应已被移出回收")
        #expect(store.canUndoLastOrganize, "整理后 5 分钟内必须支持撤回")

        let remainingIDs = Set(store.items.map(\.id))
        #expect(!remainingIDs.contains(expiredPlain.id), "过期普通条目应被清理")
        #expect(!remainingIDs.contains(fresh.id), "2 天前的普通条目超过 1 天保留期后应被整理清理")
        #expect(remainingIDs.contains(expiredFav.id), "收藏条目应受保护不被过期清理")
        #expect(remainingIDs.contains(expiredGrouped.id), "已分组条目应受保护不被过期清理")

        // 撤回整理 → 孤儿文件与已清理记录无损恢复
        #expect(store.undoLastOrganize())
        #expect(!store.canUndoLastOrganize)
        #expect(FileManager.default.fileExists(atPath: orphanFile.path), "撤回整理应恢复已移出的缓存文件")
        #expect(store.items.contains { $0.id == fresh.id })
        #expect(store.items.contains { $0.id == expiredFav.id })

        // 恢复 30 天保留期并验证空间上限自动回收孤儿与最旧受管图片、保留最新图
        let secondPNG = try makeNoisePNG(width: 48, height: 48)
        var tightSpacePolicy = relaxedPolicy
        tightSpacePolicy.retentionDays = 30
        tightSpacePolicy.maximumStorageBytes = Int64(secondPNG.count) + 6_000
        store.updatePolicy(tightSpacePolicy)
        board.clearContents()
        #expect(board.setData(secondPNG, forType: .png))
        let secondImg = try #require(store.pollNow())
        #expect(store.items.contains { $0.id == secondImg.id })
        #expect(!store.items.contains { $0.id == cachedImage.id }, "超出空间上限时应优先回收更旧的非保护缓存图片")

        // 4. 目录迁移（复制到新目录并保留原目录）
        try store.migrateStorage(to: migratedRoot)
        #expect(store.directory.standardizedFileURL == migratedRoot.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: migratedRoot.appendingPathComponent("index.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("index.json").path), "原目录数据必须保留")
        if let migratedImg = store.items.first(where: { $0.id == secondImg.id })?.imagePath {
            #expect(migratedImg.hasPrefix(migratedRoot.standardizedFileURL.path), "受管图片路径应同步切换到新目录")
            #expect(FileManager.default.fileExists(atPath: migratedImg))
        }

        // 5. 导出与导入备份
        let backupURL = root.appendingPathComponent("shelf-backup.json")
        try store.exportArchive(to: backupURL)
        let (importTarget, _) = makeStore(root: try makeTemporaryRoot(), defaults: defaults, clock: clock)
        defer { try? FileManager.default.removeItem(at: importTarget.directory) }
        let importedCount = try importTarget.importArchive(from: backupURL)
        #expect(importedCount == store.items.count)
        #expect(importTarget.collections.contains { $0.name == "重要资料" })
        // 再次合并导入不产生重复条目
        let secondImport = try importTarget.importArchive(from: backupURL)
        #expect(secondImport == 0)

        // 6. 彻底清除所有数据
        importTarget.clearAllDataPermanently()
        #expect(importTarget.items.isEmpty)
        #expect(importTarget.trash.isEmpty)
        #expect(importTarget.collections.isEmpty)
    }

    @Test("暂存坞扩展存储偏好默认值与持久化往返无损")
    func extendedShelfPreferencesRoundTrip() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = TopDockShelfPreferences(userDefaults: defaults)
        #expect(prefs.autoPasteOnClick == true)
        #expect(prefs.monitorClipboard == true)
        #expect(prefs.retentionDays == 30)
        #expect(prefs.maximumEntries == 100)
        #expect(prefs.maximumStorageMB == 500)
        #expect(prefs.maximumImageSizeMB == 20)
        #expect(prefs.protectPinnedAndFavorites == true)
        #expect(prefs.usesCustomStorageDirectory == false)
        #expect(prefs.customStoragePath == nil)

        prefs.autoPasteOnClick = false
        prefs.monitorClipboard = false
        prefs.retentionDays = 7
        prefs.maximumEntries = 500
        prefs.maximumStorageMB = 1024
        prefs.maximumImageSizeMB = 50
        prefs.protectPinnedAndFavorites = false
        prefs.usesCustomStorageDirectory = true
        prefs.customStoragePath = "/tmp/anshot-custom-shelf"

        let reloaded = TopDockShelfPreferences(userDefaults: defaults)
        #expect(reloaded.autoPasteOnClick == false)
        #expect(reloaded.monitorClipboard == false)
        #expect(reloaded.retentionDays == 7)
        #expect(reloaded.maximumEntries == 500)
        #expect(reloaded.maximumStorageMB == 1024)
        #expect(reloaded.maximumImageSizeMB == 50)
        #expect(reloaded.protectPinnedAndFavorites == false)
        #expect(reloaded.usesCustomStorageDirectory == true)
        #expect(reloaded.resolvedStorageDirectory.path == "/tmp/anshot-custom-shelf")
    }

    @Test("截图复制双入口（剪贴板轮询 + pushScreenshot）与重复图片复制严格按内容哈希去重")
    func screenshotCopyAndPasteboardPollDeduplicateWithoutUUIDTitleOrExtraFiles() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_750_000_000))
        let contextBox = ContextBox(ClipboardForegroundContext(appName: "Linger", bundleIdentifier: "com.test.linger"))
        let (store, board) = makeStore(
            root: root,
            defaults: defaults,
            clock: clock,
            context: contextBox
        )

        var syncPushCount = 0
        store.onLocalItemUpserted = { _ in
            syncPushCount += 1
        }

        // 1) 模拟截图复制：PNG 写入系统剪贴板后被轮询捕获
        let png = try makeNoisePNG(width: 120, height: 80)
        board.clearContents()
        #expect(board.setData(png, forType: .png))
        let polled = try #require(store.pollNow())
        #expect(polled.title == "图片 120×80")
        #expect(polled.sourceAppName == "Linger")
        #expect(polled.imageContentHash != nil)
        #expect(syncPushCount == 1)

        // 2) 紧接着（0.2 秒后）AppDelegate.cacheArtifact 把同一份 PNG 存到 history/cache/<UUID>.png 并调 addImage
        clock.now = clock.now.addingTimeInterval(0.2)
        let cacheURL = root.appendingPathComponent("\(UUID().uuidString).png")
        try png.write(to: cacheURL)
        let pushed = store.addImage(filePath: cacheURL.path, title: nil, sourceAppName: nil)

        #expect(store.items.count == 1, "同一份截图 PNG 双入口入库必须合并为 1 条，不得产生双份")
        #expect(pushed.id == polled.id, "合并后应复用原条目稳定 ID")
        #expect(pushed.title == "图片 120×80", "不得用 UUID 文件名覆盖已有可读尺寸标题")
        #expect(pushed.sourceAppName == "Linger", "不得丢失原有来源应用名")
        #expect(syncPushCount == 1, "5 秒内双入口汇合到顶部的同图不得重复触发多端同步上行")

        // 3) 再次重复复制完全相同的图片到剪贴板，不新增条目也不多落盘受管副本
        let imagesDir = root.appendingPathComponent("images", isDirectory: true)
        let filesBefore = (try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path)) ?? []
        clock.now = clock.now.addingTimeInterval(10)
        board.clearContents()
        #expect(board.setData(png, forType: .png))
        _ = store.pollNow()
        let filesAfter = (try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path)) ?? []
        #expect(store.items.count == 1, "重复复制同一张图不得产生第二条卡片")
        #expect(filesAfter.count == filesBefore.count, "重复复制同一张图不得在 images/ 产生多余副本")

        // 4) 不同画面的新截图正常保留为第二条
        let secondPNG = try makeNoisePNG(width: 100, height: 70)
        let secondUUIDURL = root.appendingPathComponent("\(UUID().uuidString).png")
        try secondPNG.write(to: secondUUIDURL)
        let secondItem = store.addImage(filePath: secondUUIDURL.path, title: nil, sourceAppName: "T3 Code")
        #expect(store.items.count == 2)
        #expect(secondItem.title == "图片 100×70", "无显式标题的 UUID 截图文件应自动生成可读像素尺寸标题")
    }

    @Test("文本换行空白规范化、跨类型归一去重与历史遗留重复一键整理合并")
    func normalizedTextCrossKindAndExistingHistoryDeduplication() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_750_000_500))
        let (store, _) = makeStore(root: root, defaults: defaults, clock: clock)

        // 1) \r\n 与 \n、首尾空白差异应归一为同一条文本
        let first = try #require(store.addText("第一行\r\n第二行  ", sourceAppName: "Safari"))
        clock.now = clock.now.addingTimeInterval(2)
        let second = try #require(store.addText("  第一行\n第二行\n", sourceAppName: "Safari"))
        #expect(store.items.count == 1)
        #expect(first.id == second.id)

        // 2) 本地链接 + 远端误标为 text 的同一链接必须合并去重
        let localLink = try #require(store.addText("https://github.com/zzhang-AL/anShot", sourceAppName: "Safari"))
        #expect(localLink.kind == .link)
        let remoteAsText = ShelfClipboardItem(
            kind: .text,
            createdAt: clock.now.addingTimeInterval(5),
            title: "https://github.com/zzhang-AL/anShot",
            textContent: "https://github.com/zzhang-AL/anShot\n",
            sourceAppName: "iPhone"
        )
        let mergedLink = store.applyRemoteSyncedItem(remoteAsText, copyToPasteboard: false)
        #expect(mergedLink.id == localLink.id)
        #expect(store.items.filter { $0.textContent == "https://github.com/zzhang-AL/anShot" }.count == 1)

        // 3) 历史遗留的旧版无哈希双份图片，调用 deduplicateExistingItems / organizeAndClean 自动合并
        let png = try makeNoisePNG(width: 88, height: 66)
        let pathA = root.appendingPathComponent("legacy-a.png")
        let pathB = root.appendingPathComponent("legacy-b.png")
        try png.write(to: pathA)
        try png.write(to: pathB)
        // 手动构造旧版未带 imageContentHash 的双份落盘索引后重新加载
        let legacyArchive = """
        {
          "collections": [],
          "items": [
            {
              "collectionIDs": [],
              "createdAt": 760000100,
              "fileURLs": [],
              "id": "\(UUID().uuidString)",
              "imagePath": "\(pathA.path)",
              "isFavorite": false,
              "isPinned": false,
              "isTrash": false,
              "kind": "image",
              "sourceAppName": "Linger",
              "tags": [],
              "title": "图片 88×66",
              "useCount": 0
            },
            {
              "collectionIDs": [],
              "createdAt": 760000090,
              "fileURLs": [],
              "id": "\(UUID().uuidString)",
              "imagePath": "\(pathB.path)",
              "isFavorite": true,
              "isPinned": false,
              "isTrash": false,
              "kind": "image",
              "tags": ["旧标签"],
              "title": "\(UUID().uuidString).png",
              "useCount": 0
            }
          ],
          "knownTags": [],
          "trash": [],
          "version": 2
        }
        """
        try Data(legacyArchive.utf8).write(to: root.appendingPathComponent("index.json"))
        store.reloadFromDisk()
        #expect(store.items.count == 2)

        let mergedCount = store.deduplicateExistingItems()
        #expect(mergedCount == 1, "历史遗留的同图双份必须合并移除 1 条")
        #expect(store.items.count == 1)
        #expect(store.items.first?.title == "图片 88×66")
        #expect(store.items.first?.sourceAppName == "Linger")
        #expect(store.items.first?.isFavorite == true, "合并重复项时不得丢失旧条目的收藏状态")
        #expect(store.items.first?.tags.contains("旧标签") == true, "合并重复项时不得丢失旧条目的标签")
    }

    @Test("暂存坞横向滚动支持触控板双指左右滑、惯性滑行、斜向防抽搐与鼠标离散滚轮")
    func shelfHorizontalScrollSupportsTrackpadMomentumAndDiscreteWheel() throws {
        _ = NSApplication.shared

        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        func makeScrollEvent(
            dx: Int32,
            dy: Int32,
            precise: Bool,
            phase: Int64 = 0,
            momentumPhase: Int64 = 0
        ) throws -> NSEvent {
            guard let cg = CGEvent(
                scrollWheelEvent2Source: nil,
                units: precise ? .pixel : .line,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) else {
                struct EventCreationError: Error {}
                throw EventCreationError()
            }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            guard let event = NSEvent(cgEvent: cg) else {
                struct EventConversionError: Error {}
                throw EventConversionError()
            }
            return event
        }

        let scrollView = ShelfHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 170))
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.scrollerStyle = .overlay
        let doc = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 3200, height: 170))
        scrollView.documentView = doc
        scrollView.layoutSubtreeIfNeeded()

        var scrollCallbackCount = 0
        scrollView.onDidScroll = { scrollCallbackCount += 1 }

        // 1. 触控板双指横向滑动（began -> changed -> 斜向抖动帧 -> ended -> momentum 惯性）
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 1))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -45, dy: 4, precise: true, phase: 2))
        #expect(abs(scrollView.contentView.bounds.origin.x - 45) < 0.5, "触控板双指左滑必须直接驱动横向滚动")

        // 手势中途出现轻微反向纵向抖动（|dy| > |dx|），已锁定横轴绝不能反向抽搐或卡死
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -12, dy: 20, precise: true, phase: 2))
        #expect(abs(scrollView.contentView.bounds.origin.x - 57) < 0.5, "已锁定横轴手势必须继续按 dx 滑动而非跳去读 dy")

        // 松手后的系统原生惯性滑行（momentumPhase = changed -> ended）
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 4))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -30, dy: 0, precise: true, phase: 0, momentumPhase: 2))
        #expect(abs(scrollView.contentView.bounds.origin.x - 87) < 0.5, "系统惯性滑行帧必须无缝续滑")
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 0, momentumPhase: 3))

        // 2. 外接鼠标机械滚轮（纵向离散滚轮按行放大为舒适横向步长）
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: -3, precise: false))
        let expectedAfterVerticalWheel = 87 + 3 * ShelfHorizontalScrollView.discreteLineStep
        #expect(abs(scrollView.contentView.bounds.origin.x - expectedAfterVerticalWheel) < 0.5, "普通鼠标纵向滚轮必须按步长映射横向滚动")

        // 3. 外接鼠标横向滚轮 / Shift+滚轮回滚
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 2, dy: 0, precise: false))
        let expectedAfterHorizontalWheel = expectedAfterVerticalWheel - 2 * ShelfHorizontalScrollView.discreteLineStep
        #expect(abs(scrollView.contentView.bounds.origin.x - expectedAfterHorizontalWheel) < 0.5, "鼠标横向滚轮必须反向流畅回滚")

        // 4. 左右边界严格夹紧，不越界
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 500, dy: 0, precise: false))
        #expect(scrollView.contentView.bounds.origin.x == 0, "左边界必须夹紧在 0")
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -500, dy: 0, precise: false))
        #expect(abs(scrollView.contentView.bounds.origin.x - 2400) < 0.5, "右边界必须夹紧在 maxX")
        #expect(scrollCallbackCount >= 5)
    }

    @Test("暂存坞百卡视口虚拟化：仅挂载可见缓冲区卡片并随滚动动态回收离屏视图")
    func shelfCardsContainerVirtualizesVisibleWindow() throws {
        _ = NSApplication.shared
        let container = ShelfCardsContainerView(frame: NSRect(x: 0, y: 0, width: 17000, height: 170))
        let now = Date()
        let cards = (0..<100).map { index in
            ShelfCardView(
                item: ShelfClipboardItem(
                    kind: .text,
                    createdAt: now.addingTimeInterval(TimeInterval(-index)),
                    title: "文本条目 \(index)",
                    textContent: "内容 \(index)"
                ),
                theme: .liquidGlass,
                rotationDegrees: 0,
                controller: nil
            )
        }
        container.setCards(cards)

        container.syncVisibleCards(for: NSRect(x: 0, y: 0, width: 812, height: 170))
        #expect(container.cardViews.count == 100)
        #expect(container.subviews.count <= 10, "首屏仅应挂载可见与缓冲区的少量卡片，实际为 \(container.subviews.count)")
        #expect(container.mountedIndexRange.lowerBound == 0)

        container.syncVisibleCards(for: NSRect(x: 5040, y: 0, width: 812, height: 170))
        #expect(container.subviews.count <= 12, "滚动到中部时挂载卡片数应保持恒定，实际为 \(container.subviews.count)")
        #expect(container.mountedIndexRange.lowerBound >= 25)
        #expect(cards[0].superview == nil, "滑出视口缓冲区的卡片必须被卸载")
        #expect(cards[0].layer?.contents == nil, "卸载后的屏外卡片必须释放离屏纹理内存")
    }

    @Test("暂存坞 120Hz 物理惯性滚动：鼠标滚轮平滑追赶 + 触控板离手无系统惯性时自动指数减速滑行")
    func shelfHorizontalScrollPhysicsMomentumAndSmoothWheel() throws {
        _ = NSApplication.shared

        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        func makeScrollEvent(
            dx: Int32,
            dy: Int32,
            precise: Bool,
            phase: Int64 = 0,
            momentumPhase: Int64 = 0
        ) throws -> NSEvent {
            guard let cg = CGEvent(
                scrollWheelEvent2Source: nil,
                units: precise ? .pixel : .line,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) else {
                struct EventCreationError: Error {}
                throw EventCreationError()
            }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            guard let event = NSEvent(cgEvent: cg) else {
                struct EventConversionError: Error {}
                throw EventConversionError()
            }
            return event
        }

        let scrollView = ShelfHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 170))
        scrollView.forcePhysicsInHeadlessForTesting = true
        let doc = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 6000, height: 170))
        scrollView.documentView = doc
        scrollView.layoutSubtreeIfNeeded()

        // 1. 外接鼠标离散滚轮：不瞬移，经由 120Hz 平滑目标追赶丝滑滑到目标位并停稳
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: -4, precise: false))
        #expect(scrollView.isPhysicsAnimatingForTesting, "鼠标滚轮应启动 120Hz 平滑目标滚动")
        let afterZeroFrames = scrollView.contentView.bounds.origin.x
        #expect(afterZeroFrames == 0, "首帧应交由平滑引擎逐帧插值而非生硬瞬移")

        scrollView.stepScrollPhysicsForTesting(dt: 1.0 / 120.0)
        let afterOneFrame = scrollView.contentView.bounds.origin.x
        #expect(afterOneFrame > 5 && afterOneFrame < 128, "单帧应平滑前进一小步，实际为 \(afterOneFrame)")

        for _ in 0..<180 where scrollView.isPhysicsAnimatingForTesting {
            scrollView.stepScrollPhysicsForTesting(dt: 1.0 / 120.0)
        }
        #expect(!scrollView.isPhysicsAnimatingForTesting, "到达目标后必须停止驱动器，保持空闲 0 唤醒")
        #expect(abs(scrollView.contentView.bounds.origin.x - 128) < 1.0)

        // 2. 触控板快速扫动离手（系统未发 momentumPhase）：自动以离手速度启动指数惯性滑行并自然减速停稳
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 1))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -40, dy: 0, precise: true, phase: 2))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -45, dy: 0, precise: true, phase: 2))
        let releaseX = scrollView.contentView.bounds.origin.x
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 4))
        #expect(scrollView.isPhysicsAnimatingForTesting, "快扫离手后应自动启动 120Hz 物理惯性滑行")
        #expect(scrollView.isActivelyScrolling, "惯性滑行期间应标记活跃滚动态以冻结卡片悬停抢镜")

        // 惯性途中遇到空位移的 momentumPhase (.began/.ended) 或 .mayBegin，绝不能误杀正在进行的惯性！
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 0, momentumPhase: 1))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 32, momentumPhase: 0))
        #expect(scrollView.isPhysicsAnimatingForTesting, "空位移 momentumPhase 与 mayBegin 不得误杀惯性滑行")

        for _ in 0..<300 where scrollView.isPhysicsAnimatingForTesting {
            scrollView.stepScrollPhysicsForTesting(dt: 1.0 / 120.0)
        }
        let settledX = scrollView.contentView.bounds.origin.x
        #expect(settledX > releaseX + 150, "离手惯性应继续向前自然滑行显著距离（从 \(releaseX) 滑至 \(settledX)）")
        #expect(!scrollView.isPhysicsAnimatingForTesting, "惯性衰减完成后必须自动停止驱动器")
    }

    @Test("暂存坞横向滚动防中断：起手斜偏不锁死纵轴、无 phase 平滑鼠标不锁轴、系统惯性提前取消时 120Hz 引擎无缝接力")
    func shelfHorizontalScrollRecoversFromDiagonalStartAndCancelledSystemMomentum() throws {
        _ = NSApplication.shared

        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        func makeScrollEvent(
            dx: Int32,
            dy: Int32,
            precise: Bool,
            phase: Int64 = 0,
            momentumPhase: Int64 = 0
        ) throws -> NSEvent {
            guard let cg = CGEvent(
                scrollWheelEvent2Source: nil,
                units: precise ? .pixel : .line,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) else {
                struct EventCreationError: Error {}
                throw EventCreationError()
            }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            guard let event = NSEvent(cgEvent: cg) else {
                struct EventConversionError: Error {}
                throw EventConversionError()
            }
            return event
        }

        let scrollView = ShelfHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 170))
        scrollView.forcePhysicsInHeadlessForTesting = true
        let doc = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 6000, height: 170))
        scrollView.documentView = doc
        scrollView.layoutSubtreeIfNeeded()

        // 1. 起手前 2.5pt 轻微斜偏（|dy| > |dx|），紧接着明确横向滑动：绝不能被旧的 2pt 纵轴锁死导致吞掉 dx！
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 1))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -2, dy: -5, precise: true, phase: 2))
        let beforeHorizontal = scrollView.contentView.bounds.origin.x
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -42, dy: 0, precise: true, phase: 2))
        let afterHorizontal = scrollView.contentView.bounds.origin.x
        #expect(afterHorizontal >= beforeHorizontal + 40, "起手轻微斜偏后明确左右滑动必须立刻响应 dx，实际增量 \(afterHorizontal - beforeHorizontal)")

        // 2. 快扫离手后，系统只发 1 帧 momentumPhase(.began=1) 便立刻发 .ended(=3) 提前截断（模拟卡片区/非激活面板系统惯性被掐断）：
        //    自研 120Hz 物理惯性引擎必须无缝接力继续滑行，绝不「一滑动就停止」！
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -48, dy: 0, precise: true, phase: 2))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 4))
        scrollView.scrollWheel(with: try makeScrollEvent(dx: -16, dy: 0, precise: true, phase: 0, momentumPhase: 1))
        let xBeforePrematureEnd = scrollView.contentView.bounds.origin.x
        // CoreGraphics kCGMomentumScrollPhaseEnd = 3
        scrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: 0, precise: true, phase: 0, momentumPhase: 3))
        #expect(scrollView.isPhysicsAnimatingForTesting, "系统惯性在高速中被提前 .ended 截断时，120Hz 物理引擎必须无缝接力")

        for _ in 0..<320 where scrollView.isPhysicsAnimatingForTesting {
            scrollView.stepScrollPhysicsForTesting(dt: 1.0 / 120.0)
        }
        let xAfterHandoff = scrollView.contentView.bounds.origin.x
        #expect(xAfterHandoff > xBeforePrematureEnd + 150, "接力惯性必须继续流畅滑行显著距离（从 \(xBeforePrematureEnd) 滑至 \(xAfterHandoff)）")
        #expect(!scrollView.isPhysicsAnimatingForTesting, "接力惯性停稳后必须释放驱动器")

        // 3. 无 phase 的高精度平滑鼠标（如罗技横滚轮 / 平滑滚动工具）：先纵滑再横滑绝不能永久锁死纵轴！
        let mouseScrollView = ShelfHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 170))
        mouseScrollView.documentView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 6000, height: 170))
        mouseScrollView.layoutSubtreeIfNeeded()
        mouseScrollView.scrollWheel(with: try makeScrollEvent(dx: 0, dy: -12, precise: true, phase: 0, momentumPhase: 0))
        let afterVerticalMouse = mouseScrollView.contentView.bounds.origin.x
        #expect(abs(afterVerticalMouse - 12) < 0.5)
        mouseScrollView.scrollWheel(with: try makeScrollEvent(dx: -36, dy: 0, precise: true, phase: 0, momentumPhase: 0))
        let afterHorizontalMouse = mouseScrollView.contentView.bounds.origin.x
        #expect(abs(afterHorizontalMouse - 48) < 0.5, "高精度无 phase 鼠标先纵滑后横滑不得锁死纵轴，实际为 \(afterHorizontalMouse)")
    }

    @Test("暂存坞四层出现与关闭编排：卡片中心向外错峰揭幕、落定零残留、收起干脆归位")
    func shelfExpandAndCollapseChoreographyResetsCleanly() throws {
        _ = NSApplication.shared
        // CI 无头 runner 可能默认开启系统「减弱动态效果」，显式锁定常规动效分支以确定性验证 120Hz 形变编排。
        AnShotMotion.reduceMotionOverride = false
        defer { AnShotMotion.reduceMotionOverride = nil }
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (store, _) = makeStore(root: root, defaults: defaults)
        for idx in 0..<8 {
            store.addText("编排测试卡片 \(idx)")
        }
        let preferences = TopDockShelfPreferences(userDefaults: defaults)
        preferences.isEnabled = true
        preferences.autoHoverExpand = false

        let controller = TopDockShelfController(store: store, preferences: preferences)
        controller.suppressesToast = true
        controller.shelfAnimationDuration = 0.28
        defer { controller.discard() }

        controller.syncWithPreferences()
        controller.toggleShelf()
        let shelfRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        #expect(shelfRoot.isMorphAnimatingForTesting, "开启展开动画后应进入 120Hz 形变编排态")

        // 推进展开至自然停泊（约 400ms 预算内必须平稳落定）
        for _ in 0..<80 where shelfRoot.isMorphAnimatingForTesting {
            shelfRoot.stepMorphForTesting(dt: 1.0 / 120.0)
        }
        #expect(!shelfRoot.isMorphAnimatingForTesting, "展开动画应在合理时长内平滑落定并释放驱动器")

        // 触发关闭并验证收起比展开更干脆，且完成后触发回收回调
        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        var collapseSteps = 0
        for _ in 0..<80 where shelfRoot.isMorphAnimatingForTesting {
            shelfRoot.stepMorphForTesting(dt: 1.0 / 120.0)
            collapseSteps += 1
        }
        #expect(!shelfRoot.isMorphAnimatingForTesting, "关闭动画必须平滑归回刘海并释放驱动器")
        #expect(collapseSteps < 60, "关闭动画应干脆利落（<500ms），实际步数：\(collapseSteps)")
    }

    @Test("暂存坞性能红线：百条数据按需懒建 <= 12 张卡片视图，收起空闲休眠彻底销毁面板窗口并可秒速重建")
    func shelfLazyCardVirtualizationAndIdlePanelRelease() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, _) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            autoHoverExpand: false,
            thumbnailPurgeDelay: 0.10
        )
        defer { controller.discard() }

        for idx in 0..<60 {
            store.addText("性能虚拟化测试条目 \(idx)")
        }

        controller.syncWithPreferences()
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        let firstRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        #expect(
            firstRoot.liveCardViewCountForTesting > 0 && firstRoot.liveCardViewCountForTesting <= 12,
            "60 条数据展开时内存仅应按需实例化可见缓冲区卡片，实际为 \(firstRoot.liveCardViewCountForTesting)"
        )

        // 收起并等待空闲休眠到期：面板窗口必须彻底销毁归还显存与视图树（0 常驻窗口）。
        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        await waitUntil { controller.purgeCountForTesting >= 1 && controller.panelWindowForTesting == nil }
        #expect(controller.panelWindowForTesting == nil, "空闲休眠到期后必须销毁隐藏的 ShelfPanelWindow")
        #expect(controller.windowCountForTesting == 0, "未开顶边悬停且休眠后窗口总数必须归零")

        // 再次展开：按需重建面板并恢复正常展示，依旧保持 O(可见数) 卡片实例。
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        let reopenedRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        #expect(controller.panelWindowForTesting?.isVisible == true)
        #expect(reopenedRoot.liveCardViewCountForTesting > 0 && reopenedRoot.liveCardViewCountForTesting <= 12)
    }

    @Test("暂存坞性能红线：缩略图解码严格限流并发 <= 2、懒生成 320px 磁盘轻缩略图并随删除同步清理")
    func thumbnailQueueCapsConcurrencyAndCreatesDiskThumbnailCache() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, _) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            autoHoverExpand: false,
            thumbnailPurgeDelay: 15
        )
        defer { controller.discard() }

        #expect(controller.thumbnailQueueMaxConcurrentForTesting == 2, "缩略图后台解码队列最大并发必须严格封顶为 2")

        // 生成一张 800x600 的真实 PNG 原图入库。
        let pngData = try makeNoisePNG(width: 800, height: 600)
        let sourceURL = root.appendingPathComponent("big-shot.png")
        try pngData.write(to: sourceURL)
        let saved = store.addImage(filePath: sourceURL.path, title: "大图缩略图测试")
        let diskThumbURL = store.diskThumbnailURL(for: saved.id)
        #expect(!FileManager.default.fileExists(atPath: diskThumbURL.path))

        // 首次异步请求：懒生成 320px 磁盘轻缩略图并写入内存缓存。
        var loaded = false
        controller.requestThumbnailAsync(for: saved) { ok in
            loaded = ok
        }
        await waitUntil { loaded }
        #expect(loaded)
        #expect(FileManager.default.fileExists(atPath: diskThumbURL.path), "首次加载后必须自动落盘 320px 轻量 JPEG 缩略图")
        #expect(controller.cachedThumbnail(for: saved) != nil)

        // 永久删除条目时必须同步清理磁盘缩略图，避免遗留孤儿缓存文件。
        store.clearAllDataPermanently()
        #expect(!FileManager.default.fileExists(atPath: diskThumbURL.path), "彻底清空数据后必须移除磁盘缩略图")
    }

    @Test("暂存坞性能红线：悬停与按压全程走 GPU CALayer 合成，0 次整卡 CPU 重光栅")
    func hoverAndPressAnimateOnGPUWithoutCardRerasterization() {
        _ = NSApplication.shared
        let item = ShelfClipboardItem(kind: .text, title: "GPU 拆层测试", textContent: "悬停期间禁止重画 430KB 整卡位图")
        let card = ShelfCardView(item: item, theme: .clothesline, rotationDegrees: 1.5, controller: nil)

        // 首次光栅化静态底图（恰好 1 次）。
        card.updateLayer()
        #expect(card.cardRasterizeCountForTesting == 1)

        // 模拟 60Hz 悬停抬升/回正与按压微缩：全程不得再触发任何整卡 CPU 光栅化。
        for step in stride(from: CGFloat(0.1), through: 1.0, by: 0.1) {
            card.simulateHoverAndPressForTesting(hover: step, press: step * 0.5)
            card.updateLayer()
        }
        card.simulateHoverAndPressForTesting(hover: 0, press: 0)
        card.updateLayer()

        #expect(card.cardRasterizeCountForTesting == 1, "悬停与按压动画期间整卡 CPU 光栅次数必须维持 1 次（增量 0）")
    }

    // MARK: - 多停靠形态（底部托盘 / 居中浮窗 / 左右侧边抽屉）与全局快捷键

    @Test("暂存坞五种停靠形态持久化往返与语义属性完整")
    func placementPreferencePersistenceAndAllModes() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = TopDockShelfPreferences(userDefaults: defaults)
        #expect(prefs.placement == .topNotch, "默认必须保持顶部刘海兼容既有用户")
        #expect(TopDockShelfPlacement.allCases.count == 5)

        for option in TopDockShelfPlacement.allCases {
            prefs.placement = option
            let reloaded = TopDockShelfPreferences(userDefaults: defaults)
            #expect(reloaded.placement == option)
            #expect(!option.displayName.isEmpty)
            #expect(!option.symbolName.isEmpty)
        }

        #expect(TopDockShelfPlacement.leftEdge.isVerticalLayout)
        #expect(TopDockShelfPlacement.rightEdge.isVerticalLayout)
        #expect(!TopDockShelfPlacement.topNotch.isVerticalLayout)
        #expect(!TopDockShelfPlacement.bottomDock.isVerticalLayout)
        #expect(!TopDockShelfPlacement.floatingCenter.isVerticalLayout)
        #expect(TopDockShelfPlacement.topNotch.supportsEdgeHover, "仅顶部刘海支持鼠标边缘悬停")
        #expect(!TopDockShelfPlacement.bottomDock.supportsEdgeHover)
        #expect(!TopDockShelfPlacement.floatingCenter.supportsEdgeHover)
        #expect(!TopDockShelfPlacement.leftEdge.supportsEdgeHover)
        #expect(!TopDockShelfPlacement.rightEdge.supportsEdgeHover)
    }

    @Test("五种停靠形态的面板几何、Dock 避让、侧边贴壁与轮廓形变精准")
    func multiPlacementGeometryAndTriggerFrames() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, _) = makeController(root: root, defaults: defaults, isEnabled: true)
        defer { controller.discard() }

        // 模拟一台 1440×900 带 36pt 刘海 + 60pt 常驻底部系统 Dock 的 MacBook
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = CGRect(x: 0, y: 60, width: 1440, height: 804)
        let notchRect = CGRect(x: 622, y: 864, width: 196, height: 36)
        let geometry = TopDockNotchGeometry(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            hasNotch: true,
            notchRect: notchRect
        )

        // 1. 底部悬浮托盘：壳体底沿严格在系统 Dock 上方，且不创建底边鼠标触发条（仅快捷键/菜单栏呼出）
        let bottomFrame = TopDockShelfController.panelFrame(for: geometry, placement: .bottomDock)
        let bottomShadow = ShelfShadowInsets.forPlacement(.bottomDock)
        #expect(bottomFrame.minY + bottomShadow.bottom >= visibleFrame.minY + 8, "底部悬浮托盘可见壳体必须避开系统常驻 Dock")
        #expect(controller.triggerFrame(for: .bottomDock, geometry: geometry) == .zero, "非刘海位置不得占用鼠标边缘热区")

        // 2. 居中独立浮窗：水平居中且无边缘触发条
        let centerFrame = TopDockShelfController.panelFrame(for: geometry, placement: .floatingCenter)
        #expect(abs(centerFrame.midX - visibleFrame.midX) <= 1.0)
        #expect(controller.triggerFrame(for: .floatingCenter, geometry: geometry) == .zero)

        // 3. 左侧边 / 右侧边抽屉：严格贴壁且高度适配屏幕可见区，且同样不创建边缘鼠标触发条
        let leftFrame = TopDockShelfController.panelFrame(for: geometry, placement: .leftEdge)
        let rightFrame = TopDockShelfController.panelFrame(for: geometry, placement: .rightEdge)
        #expect(leftFrame.minX == screenFrame.minX, "左侧抽屉必须零缝隙贴齐左物理壁")
        #expect(rightFrame.maxX == screenFrame.maxX, "右侧抽屉必须零缝隙贴齐右物理壁")
        #expect(leftFrame.height > leftFrame.width, "侧边抽屉必须为竖向比例")
        #expect(controller.triggerFrame(for: .leftEdge, geometry: geometry) == .zero)
        #expect(controller.triggerFrame(for: .rightEdge, geometry: geometry) == .zero)
        #expect(controller.triggerFrame(for: .topNotch, geometry: geometry).width > 100)

        // 4. 五种形态的 120Hz 形变轮廓在起止点均有效闭合
        for placement in TopDockShelfPlacement.allCases {
            let size = TopDockShelfController.panelWindowSize(for: geometry, placement: placement)
            let start = TopDockNotchGeometry.morphedSilhouette(
                for: placement,
                stageSize: size,
                notchSize: notchRect.size,
                widthProgress: 0,
                heightProgress: 0
            )
            let end = TopDockNotchGeometry.morphedSilhouette(
                for: placement,
                stageSize: size,
                notchSize: notchRect.size,
                widthProgress: 1,
                heightProgress: 1
            )
            #expect(!start.path.boundingBoxOfPath.isEmpty)
            #expect(!end.path.boundingBoxOfPath.isEmpty)
            if placement == .leftEdge {
                #expect(abs(end.rect.minX) < 0.01)
            } else if placement == .rightEdge {
                #expect(abs(end.rect.maxX - size.width) < 0.01)
            }
        }
    }

    @Test("居中浮窗 0 边缘触发条不因鼠标移动误收，展开态可无缝切换五种形态")
    func floatingCenterHasZeroTriggerWindowAndLivePlacementSwitch() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, _, preferences) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            autoHoverExpand: true
        )
        defer { controller.discard() }

        var notifiedPlacements: [TopDockShelfPlacement] = []
        controller.onPlacementChanged = { notifiedPlacements.append($0) }

        preferences.placement = .floatingCenter
        controller.syncWithPreferences()
        #expect(controller.triggerWindowForTesting == nil, "居中浮窗即使开启自动悬停也绝不创建边缘触发条")

        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        #expect(controller.currentPlacementForTesting == .floatingCenter)

        // 鼠标移到面板远端绝不误收居中浮窗
        let hitRect = try #require(controller.visiblePanelHitRect())
        controller.simulatePointerMoveForTesting(to: NSPoint(x: hitRect.minX - 200, y: hitRect.minY - 200))
        #expect(controller.isShelfVisible, "居中浮窗不得因鼠标位于外部而自动收起")

        // 展开态实时切换全部形态：非刘海形态始终 0 边缘触发条，仅切回顶部刘海才恢复刘海触发条
        controller.selectPlacement(.bottomDock)
        #expect(controller.isShelfVisible)
        #expect(controller.currentPlacementForTesting == .bottomDock)
        #expect(controller.triggerWindowForTesting == nil, "底部悬浮托盘不得创建鼠标边缘触发条")

        controller.selectPlacement(.leftEdge)
        #expect(controller.isShelfVisible)
        #expect(controller.currentPlacementForTesting == .leftEdge)
        #expect(controller.triggerWindowForTesting == nil, "左侧边抽屉不得创建鼠标边缘触发条")
        let drawerFrame = try #require(controller.panelWindowForTesting?.frame)
        #expect(drawerFrame.height > drawerFrame.width, "侧边抽屉展开态必须自动切为竖向尺寸")

        controller.selectPlacement(.topNotch)
        #expect(controller.isShelfVisible)
        #expect(controller.triggerWindowForTesting != nil, "切回顶部刘海且开启自动悬停后应恢复刘海触发条")

        controller.selectPlacement(.floatingCenter)
        #expect(controller.isShelfVisible)
        #expect(controller.triggerWindowForTesting == nil, "切回居中浮窗必须立即销毁刘海触发条")
        #expect(notifiedPlacements == [.bottomDock, .leftEdge, .topNotch, .floatingCenter])

        // 外部点击立即收起居中浮窗
        let latestHit = try #require(controller.visiblePanelHitRect())
        controller.simulateExternalClickForTesting(at: NSPoint(x: latestHit.minX - 100, y: latestHit.minY - 100))
        #expect(!controller.isShelfVisible, "点击居中浮窗外部必须立即收起")
    }

    @Test("左右侧边抽屉支持双列竖向虚拟化排版与 120Hz 纵向滚动")
    func sideDrawerVerticalGridVirtualizationAndVerticalScroll() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, preferences) = makeController(root: root, defaults: defaults, isEnabled: true)
        defer { controller.discard() }

        for idx in 0..<50 {
            store.addText("侧边抽屉条目 \(idx)")
        }

        preferences.placement = .rightEdge
        controller.syncWithPreferences()
        controller.toggleShelf()
        #expect(controller.isShelfVisible)

        let shelfRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        #expect(shelfRoot.liveCardViewCountForTesting > 0 && shelfRoot.liveCardViewCountForTesting <= 14)

        // 独立验证容器双列排布与纵向虚拟化窗口推进
        let container = ShelfCardsContainerView(frame: NSRect(x: 0, y: 0, width: 360, height: 1000))
        container.layoutMode = .verticalGrid(columns: 2)
        let items = (0..<40).map { ShelfClipboardItem(kind: .text, title: "卡片 \($0)", textContent: "内容 \($0)") }
        container.setItems(items, theme: .liquidGlass, controller: nil) { _ in 0 }
        container.frame = NSRect(x: 0, y: 0, width: 360, height: container.requiredHeight())

        let card0 = container.frameForCard(at: 0)
        let card1 = container.frameForCard(at: 1)
        let card2 = container.frameForCard(at: 2)
        #expect(abs(card0.minY - card1.minY) < 0.01, "双列同排卡片必须顶对齐")
        #expect(card1.minX > card0.maxX, "第 2 列必须位于第 1 列右侧")
        #expect(card2.minY > card0.maxY, "第 2 行必须位于第 1 行下方")

        let scroll = ShelfHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        scroll.scrollAxis = .vertical
        scroll.documentView = container
        container.syncVisibleCards(for: scroll.contentView.bounds)
        let initialRange = container.mountedIndexRange
        #expect(initialRange.lowerBound == 0)
        #expect(container.liveCardViewCountForTesting <= 10)

        let moved = scroll.scrollVertically(by: 700)
        #expect(moved)
        #expect(scroll.contentView.bounds.origin.y >= 699)
        container.syncVisibleCards(for: scroll.contentView.bounds)
        #expect(container.mountedIndexRange.lowerBound > 0, "纵向滚离顶部后必须回收上方离屏卡片")
        #expect(container.liveCardViewCountForTesting <= 14, "纵向虚拟化内存卡片数必须始终受控")
    }

    @Test("暂存坞全局快捷键（toggleShelf）默认 ⌥V，支持自定义、清空解绑与恢复默认")
    func toggleShelfGlobalShortcutPersistence() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(store: defaults)
        #expect(settings.optionalShortcut(for: .toggleShelf) == AppSettings.defaultToggleShelfShortcut)
        #expect(settings.optionalShortcut(for: .toggleShelf)?.displayName == "⌥V")
        #expect(settings.toggleShelfShortcut?.displayName == "⌥V")

        let custom = Shortcut(keyCode: 0x09, modifiers: Shortcut.carbonModifiers(from: [.control, .shift]))
        settings.setShortcut(custom, for: .toggleShelf)
        #expect(settings.optionalShortcut(for: .toggleShelf) == custom)
        #expect(settings.toggleShelfShortcut == custom)

        let reloaded = AppSettings(store: defaults)
        #expect(reloaded.optionalShortcut(for: .toggleShelf) == custom, "快捷键必须无损持久化")

        reloaded.clearShortcut(for: .toggleShelf)
        #expect(reloaded.optionalShortcut(for: .toggleShelf) == nil)
        #expect(AppSettings(store: defaults).optionalShortcut(for: .toggleShelf) == nil)

        reloaded.resetShortcut(.toggleShelf)
        #expect(reloaded.optionalShortcut(for: .toggleShelf)?.displayName == "⌥V")
    }

    @Test("动效与交互精修：五形态收起快于展开、双段 Esc 先清搜索、expandShelf 幂等及窄宽筛选防截断")
    func polishedMotionDirectionsTwoStageEscAndNarrowFilter() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, preferences) = makeController(root: root, defaults: defaults, isEnabled: true)
        controller.shelfAnimationDuration = 0.26
        defer { controller.discard() }

        for idx in 0..<8 {
            store.addText("精修验证条目 \(idx)")
        }

        // 1. 验证五种形态的 120Hz 物理弹簧均平稳收敛，且收起步数严格少于或快于展开（Impeccable 退出更快原则）
        for placement in TopDockShelfPlacement.allCases {
            preferences.placement = placement
            preferences.theme = .clothesline
            controller.syncWithPreferences()
            controller.toggleShelf()
            #expect(controller.isShelfVisible)

            let shelfRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
            var expandSteps = 0
            for _ in 0..<90 where shelfRoot.isMorphAnimatingForTesting {
                shelfRoot.stepMorphForTesting(dt: 1.0 / 120.0)
                expandSteps += 1
            }
            #expect(!shelfRoot.isMorphAnimatingForTesting, "\(placement.rawValue) 展开动画应在预算内平稳落定")

            controller.toggleShelf()
            var collapseSteps = 0
            for _ in 0..<90 where shelfRoot.isMorphAnimatingForTesting {
                shelfRoot.stepMorphForTesting(dt: 1.0 / 120.0)
                collapseSteps += 1
            }
            #expect(!shelfRoot.isMorphAnimatingForTesting, "\(placement.rawValue) 收起动画应在预算内平稳落定")
            #expect(collapseSteps < expandSteps, "\(placement.rawValue) 收起步数(\(collapseSteps))应快于展开(\(expandSteps))")
        }

        // 2. 验证幂等 expandShelf() 与双段 Esc（先清空搜索词，再按一次收起）
        controller.shelfAnimationDuration = 0
        preferences.placement = .floatingCenter
        controller.syncWithPreferences()
        controller.expandShelf()
        #expect(controller.isShelfVisible)
        controller.expandShelf()
        #expect(controller.isShelfVisible, "已展开态调用 expandShelf() 不得反手关闭")

        controller.updateSearchQuery("精修")
        #expect(controller.searchQuery == "精修")
        controller.handleEscapeKey()
        #expect(controller.searchQuery.isEmpty, "首次 Esc 应先清空搜索词")
        #expect(controller.isShelfVisible, "清空搜索词时面板应保持展开")
        controller.handleEscapeKey()
        #expect(!controller.isShelfVisible, "搜索词为空后再按 Esc 应立即收起面板")

        // 3. 验证纯图标 7 分段筛选条：窄宽与均分满宽模式均无溢出，且每个图标段保留完整中文 Tooltip 与无障碍标签
        let filterBar = ShelfFilterBarView(frame: NSRect(x: 0, y: 0, width: 290, height: ShelfFilterBarView.controlHeight))
        filterBar.layoutSubtreeIfNeeded()
        #expect(filterBar.subviews.count == ShelfFilterBarView.definitions.count)
        for (idx, subview) in filterBar.subviews.enumerated() {
            #expect(subview.frame.maxX <= filterBar.bounds.width + 0.5, "窄宽下分段按钮绝不得溢出右边界")
            #expect(subview.toolTip == ShelfFilterBarView.definitions[idx].title)
            #expect(subview.accessibilityLabel() == ShelfFilterBarView.definitions[idx].title)
        }

        filterBar.distributesEqually = true
        filterBar.frame = NSRect(x: 0, y: 0, width: 348, height: ShelfFilterBarView.controlHeight)
        filterBar.layoutSubtreeIfNeeded()
        let firstSeg = try #require(filterBar.subviews.first)
        let lastSeg = try #require(filterBar.subviews.last)
        #expect(abs(firstSeg.frame.minX - 3) < 0.5)
        #expect(abs(lastSeg.frame.maxX - (348 - 3)) <= 1.5, "侧边抽屉均分模式应严丝合缝铺满轨道")

        // 4. 验证设置页可视化位置选择器与主题选择器交互与禁用门禁
        var pickedPlacement: TopDockShelfPlacement?
        let placementPicker = ShelfPlacementVisualPicker(selected: .topNotch)
        placementPicker.onSelect = { pickedPlacement = $0 }
        placementPicker.simulateSelectForTesting(.rightEdge)
        #expect(placementPicker.selectedPlacement == .rightEdge)
        #expect(pickedPlacement == .rightEdge)
        placementPicker.isEnabled = false
        placementPicker.simulateSelectForTesting(.bottomDock)
        #expect(placementPicker.selectedPlacement == .rightEdge, "禁用态下点击示意图不得触发切换")

        var pickedTheme: TopDockShelfTheme?
        let themePicker = ShelfThemeVisualPicker(selected: .liquidGlass)
        themePicker.onSelect = { pickedTheme = $0 }
        themePicker.simulateSelectForTesting(.clothesline)
        #expect(themePicker.selectedTheme == .clothesline)
        #expect(pickedTheme == .clothesline)
        themePicker.isEnabled = false
        themePicker.simulateSelectForTesting(.obsidian)
        #expect(themePicker.selectedTheme == .clothesline, "禁用态下点击主题预览卡不得触发切换")
    }

    @Test("纯键盘秒贴流、空格快速预览、主题同步、分组渐隐遮罩与居中拖拽钳制全闭环")
    func keyboardWorkflowQuickPreviewFadeMaskAndSync() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, prefs) = makeController(root: root, defaults: defaults, isEnabled: true)
        prefs.placement = .rightEdge
        prefs.autoPasteOnClick = true
        controller.syncWithPreferences()
        for i in 1...6 {
            store.addText("快捷条目-\(i)")
        }

        controller.shelfAnimationDuration = 0
        controller.suppressesToast = true
        controller.accessibilityTrustProvider = { true }
        var pasteCount = 0
        controller.pasteCommandDispatcher = { _ in
            pasteCount += 1
            return true
        }
        var syncedThemes: [TopDockShelfTheme] = []
        controller.onThemeChanged = { syncedThemes.append($0) }
        defer { controller.discard() }

        // 1. 显式呼出（模拟 ⌥V）自动选中首条卡片，双列抽屉支持 ↑↓←→ 二维导航
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        #expect(controller.selectedCardIndexForTesting == 0, "显式呼出应自动高亮第 0 张卡片")
        #expect(controller.simulateKeyboardActionForTesting(.moveSelection(dx: 1, dy: 0)))
        #expect(controller.selectedCardIndexForTesting == 1)
        #expect(controller.simulateKeyboardActionForTesting(.moveSelection(dx: 0, dy: 1)))
        #expect(controller.selectedCardIndexForTesting == 3, "双列抽屉向下应步进 2 格到下一行同列")
        #expect(controller.simulateKeyboardActionForTesting(.moveSelection(dx: 0, dy: -1)))
        #expect(controller.selectedCardIndexForTesting == 1)

        // 2. ⌘1~9 映射与按住 ⌥ 仅复制不触发粘贴
        #expect(ShelfPanelWindow.numberSlot(forKeyCode: 18) == 1)
        #expect(ShelfPanelWindow.numberSlot(forKeyCode: 25) == 9)
        #expect(controller.simulateKeyboardActionForTesting(.quickActivate(slot: 2, forceCopyOnly: true)))
        #expect(pasteCount == 0, "⌥+⌘2 应仅复制而不派发 ⌘V")
        #expect(controller.isShelfVisible)

        // 3. Space 切换快速预览，首次 Esc 先关预览保持暂存坞展开
        #expect(controller.simulateKeyboardActionForTesting(.toggleQuickPreview))
        #expect(controller.isQuickPreviewVisibleForTesting, "按 Space 应打开当前选中卡片的快速预览浮层")
        controller.handleEscapeKey()
        #expect(!controller.isQuickPreviewVisibleForTesting, "首次 Esc 应优先关闭快速预览浮层")
        #expect(controller.isShelfVisible, "关闭快速预览时暂存坞应保持展开")

        // 4. 快速预览智能定位验证：五种形态均严守屏幕可见工作区
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let anchor = NSRect(x: 1120, y: 400, width: 158, height: 170)
        for placement in TopDockShelfPlacement.allCases {
            let previewFrame = ShelfQuickPreviewController.resolvedFrame(
                size: NSSize(width: 440, height: 286),
                anchorRect: anchor,
                placement: placement,
                visibleFrame: visible
            )
            #expect(visible.contains(previewFrame), "形态 \(placement.rawValue) 的快速预览浮层不得越出屏幕可见区")
        }

        // 5. Enter 直接自动粘贴当前选中卡片
        #expect(controller.simulateKeyboardActionForTesting(.activateSelected(forceCopyOnly: false)))
        #expect(pasteCount == 1, "按 Enter 应自动输入粘贴当前选中卡片")
        #expect(!controller.isShelfVisible, "自动粘贴后暂存坞应立即收起")

        // 6. 顶栏切换主题实时触发 onThemeChanged 同步设置页
        controller.selectTheme(.clothesline)
        controller.selectTheme(.obsidian)
        #expect(syncedThemes == [.clothesline, .obsidian])

        // 7. 灵动分类栏：仅当前选中项展示「图标 + 短名」，其余 6 段为纯图标，348pt 与 290pt 均无溢出
        let filterBar = ShelfFilterBarView(frame: NSRect(x: 0, y: 0, width: 348, height: ShelfFilterBarView.controlHeight))
        filterBar.distributesEqually = true
        filterBar.apply(selectedKind: .image, animated: false)
        filterBar.layoutSubtreeIfNeeded()
        let pills = filterBar.subviews.compactMap { $0 as? ShelfPillButton }
        #expect(pills.count == 7)
        #expect(pills.filter { !$0.title.isEmpty }.count == 1, "仅当前选中的分类段应展开短标签")
        #expect(pills[1].title == "图片")
        #expect(pills.allSatisfy { $0.frame.maxX <= 348.5 })

        // 8. 分组胶囊条窄宽溢出时启用左右渐隐遮罩，宽容器不溢出时自动关闭
        let collectionBar = ShelfCollectionBarView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let cols = (1...5).map { idx in
            (collection: ShelfCollection(name: "分组项目\(idx)"), count: idx)
        }
        collectionBar.update(selectedScope: .all, favoritesCount: 2, pinnedCount: 1, collections: cols)
        collectionBar.layoutSubtreeIfNeeded()
        #expect(collectionBar.hasEdgeFadeMaskForTesting, "窄宽超出内容时应启用边缘渐隐遮罩提示可横滑")
        collectionBar.frame = NSRect(x: 0, y: 0, width: 1200, height: 24)
        collectionBar.layoutSubtreeIfNeeded()
        #expect(!collectionBar.hasEdgeFadeMaskForTesting, "内容完整可见时应自动撤掉遮罩以保持零合成开销")

        // 9. 设置页位置选择器联动快捷键摘要与外观主题
        let picker = ShelfPlacementVisualPicker(selected: .rightEdge, theme: .obsidian, shortcutDisplayText: "⌥V")
        #expect(picker.summaryTextForTesting.contains("⌥V"))
        picker.shortcutDisplayText = nil
        #expect(!picker.summaryTextForTesting.contains("⌥V"))
        picker.previewTheme = .clothesline
        #expect(picker.previewTheme == .clothesline)

        // 10. 居中浮窗拖拽坐标钳制不跑出屏幕
        controller.selectPlacement(.floatingCenter)
        let clamped = controller.clampedFloatingOrigin(
            for: NSPoint(x: -5000, y: 9000),
            windowSize: NSSize(width: 820, height: 254)
        )
        #expect(clamped.x > -100 && clamped.y < 5000, "极端拖拽坐标应被钳制在屏幕工作区内")

        // 11. 回归：显式呼出保持 becomesKeyOnlyIfNeeded == true 且焦点落在专用非文本键盘宿主（不吞左右键与 Space）
        controller.selectPlacement(.rightEdge)
        controller.toggleShelf()
        let panel = try #require(controller.panelWindowForTesting as? ShelfPanelWindow)
        #expect(panel.becomesKeyOnlyIfNeeded, "暂存坞必须全程保持 becomesKeyOnlyIfNeeded == true 防止点卡片误聚焦搜索框")
        #expect(!(panel.firstResponder is NSText), "显式呼出绝不得自动把焦点塞进搜索框导致左右键和空格键失效")
        let responderView = try #require(panel.firstResponder as? NSView)
        #expect(responderView.needsPanelToBecomeKey, "键盘导航宿主必须声明 needsPanelToBecomeKey 才能在非激活面板中稳定接管键盘")

        // 12. 回归：即便焦点在空搜索框内，左右方向键也能无缝移动卡片选中焦点；文字中间则保留文本编辑光标
        let shelfRoot = try #require(panel.contentView as? ShelfRootView)
        let dummyTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        dummyTextView.string = ""
        let searchField = try #require(findFirstSearchField(in: shelfRoot))
        #expect(controller.selectedCardIndexForTesting == 0)
        #expect(shelfRoot.control(searchField, textView: dummyTextView, doCommandBy: #selector(NSResponder.moveRight(_:))))
        #expect(controller.selectedCardIndexForTesting == 1, "空搜索框按右方向键应顺畅切到右侧卡片")
        #expect(shelfRoot.control(searchField, textView: dummyTextView, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        #expect(controller.selectedCardIndexForTesting == 0, "空搜索框按左方向键应顺畅切回左侧卡片")
        dummyTextView.string = "hello"
        dummyTextView.selectedRange = NSRange(location: 2, length: 0)
        #expect(!shelfRoot.control(searchField, textView: dummyTextView, doCommandBy: #selector(NSResponder.moveLeft(_:))), "搜索词中间按左键应保留正常文字光标移动")

        controller.toggleShelf()
        #expect(panel.becomesKeyOnlyIfNeeded, "收起面板后应立即恢复 becomesKeyOnlyIfNeeded 保护底层焦点")
    }

    @Test("回归：收起与休眠销毁重建后彻底清理搜索词，防止幽灵搜索词隐藏新复制内容，且过滤空态精准提示")
    func hideAndIdlePurgeClearsGhostSearchQueryAndSyncsEmptyState() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controller, store, prefs) = makeController(
            root: root,
            defaults: defaults,
            isEnabled: true,
            thumbnailPurgeDelay: 0.04
        )
        prefs.placement = .rightEdge
        controller.shelfAnimationDuration = 0
        controller.suppressesToast = true
        controller.syncWithPreferences()
        defer { controller.discard() }

        store.addText("早期旧条目-Alpha")
        store.addText("早期旧条目-Beta")

        // 1. 展开后搜索一个无匹配关键词，确认空态区分「过滤无命中」而非「暂无内容」
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        controller.updateSearchQuery("不存在的关键词")
        #expect(controller.filteredItemsForDisplay().isEmpty)
        let firstRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        let firstEmptyView = try #require(findFirstEmptyStateView(in: firstRoot))
        #expect(!firstEmptyView.isHidden)
        #expect(firstEmptyView.hasActiveFilter, "存在搜索词时应标记为过滤空态")
        #expect(firstEmptyView.totalStoredCount == 2)

        // 2. 不按 Esc 直接关闭面板，并等待超过休眠阈值销毁 panelWindow 与 rootView
        controller.toggleShelf()
        #expect(!controller.isShelfVisible)
        #expect(controller.searchQuery.isEmpty, "收起面板时必须清空临时搜索词")

        for _ in 0..<20 {
            if controller.panelWindowForTesting == nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.panelWindowForTesting == nil, "空闲休眠后面板窗口应已释放")

        // 3. 休眠期间用户新复制内容，再重新呼出暂存坞：不得被幽灵搜索词隐藏
        let latest = try #require(store.addText("刚刚新复制的重要内容"))
        controller.toggleShelf()
        #expect(controller.isShelfVisible)
        let rebuiltRoot = try #require(controller.panelWindowForTesting?.contentView as? ShelfRootView)
        let rebuiltSearchField = try #require(findFirstSearchField(in: rebuiltRoot))
        #expect(rebuiltSearchField.stringValue.isEmpty)
        #expect(controller.filteredItemsForDisplay().first?.id == latest.id, "重新展开后应立即可见最近复制条目")

        // 4. 双保险防脱节：即使代码路径带着非空 searchQuery 重建视图，搜索框文本也必须与控制器严格同步
        controller.updateSearchQuery("Alpha")
        #expect(rebuiltSearchField.stringValue == "Alpha", "reloadContent 应同步回填 searchField 杜绝空框隐形过滤")
    }

    @Test("回归：剪贴板采集防御空 PNG 截胡、支持 JPEG 图片兜底，且切换轮询频率保留 changeCount 不漏采")
    func clipboardCaptureResistsEmptyPNGSupportsJPEGAndPreservesChangeCountOnIntervalChange() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_710_000_000))
        let (store, board) = makeStore(root: root, defaults: defaults, clock: clock)
        defer { store.stopMonitoring() }

        // 1. 空 PNG 占位 + 有效纯文本：不得被 0 字节 PNG 截胡导致文本漏采
        let emptyPNGAndText = NSPasteboardItem()
        emptyPNGAndText.setData(Data(), forType: .png)
        emptyPNGAndText.setString("空PNG占位后的真实文本", forType: .string)
        board.clearContents()
        #expect(board.writeObjects([emptyPNGAndText]))

        let capturedText = try #require(store.pollNow())
        #expect(capturedText.kind == .text)
        #expect(capturedText.textContent == "空PNG占位后的真实文本")

        // 2. 仅写入 public.jpeg（无 .png / .tiff）：应自动通过 ImageIO 转存为图片条目
        let pngData = try makeNoisePNG(width: 48, height: 32)
        let bitmapRep = try #require(NSBitmapImageRep(data: pngData))
        let jpegData = try #require(bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
        let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        let jpegItem = NSPasteboardItem()
        jpegItem.setData(jpegData, forType: jpegType)
        board.clearContents()
        #expect(board.writeObjects([jpegItem]))

        clock.advance(5)
        let capturedJPEG = try #require(store.pollNow())
        #expect(capturedJPEG.kind == .image)
        #expect(capturedJPEG.imagePixelWidth == 48)
        #expect(capturedJPEG.imagePixelHeight == 32)
        let savedPath = try #require(capturedJPEG.imagePath)
        #expect(FileManager.default.fileExists(atPath: savedPath))

        // 3. 监听中切换轮询频率：未及被旧 Timer 采集的变化不得因切频重置 lastChangeCount 而丢失
        store.startMonitoring()
        clock.advance(5)
        board.clearContents()
        #expect(board.setString("切频窗口内的关键复制", forType: .string))
        store.setPollInterval(0.35)
        #expect(
            store.items.first?.textContent == "切频窗口内的关键复制",
            "setPollInterval 必须保留既有 changeCount 并即时补采"
        )
    }

    private func findFirstEmptyStateView(in root: NSView) -> ShelfEmptyStateView? {
        if let view = root as? ShelfEmptyStateView { return view }
        for child in root.subviews {
            if let found = findFirstEmptyStateView(in: child) {
                return found
            }
        }
        return nil
    }

    private func findFirstSearchField(in root: NSView) -> NSSearchField? {
        if let field = root as? NSSearchField { return field }
        for child in root.subviews {
            if let found = findFirstSearchField(in: child) {
                return found
            }
        }
        return nil
    }
}
