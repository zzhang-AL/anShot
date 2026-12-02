//
//  ToastAndHistoryUXTests.swift
//  AnShotUITests
//
//  用户体验第一批修复（C 组）：
//    - P0-3 Toast 动态停留时长（短文案 / 长文案 / 带动作 / 显式传参）与
//      合并矩形悬停命中（胶囊、按钮面板、接缝、外部）；
//    - P0-7 键盘 Delete 与行内垃圾桶共用缓存副本删除确认门禁；
//    - P1-12 历史列表后台刷新保持滚动位置，不再强制跳回第 0 行。
//
//  这些行为在代码里读起来都「像是对的」：时长只是几个常数、确认弹窗
//  只有一条路径、滚动恢复只是记录原点。只有把它们逐个跑一遍，才能确认
//  取消确认时绝不误删、刷新后不会把用户正在浏览的列表拽回顶部。
//

import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@Suite("Toast 通知与历史记录 UX", .serialized)
@MainActor
struct ToastAndHistoryUXTests {

    // MARK: - 工具

    private func makeTemporaryHistoryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-toast-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeEntry(
        index: Int,
        root: URL,
        isCached: Bool = false
    ) -> HistoryEntry {
        HistoryEntry(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)),
            filePath: root.appendingPathComponent("shot-\(index).png").path,
            pixelWidth: 2880,
            pixelHeight: 1800,
            isCached: isCached
        )
    }

    // MARK: - P0-3 停留时长

    @Test("短文案默认停留 2.0 秒")
    func resolvedDurationShortMessage() {
        #expect(ToastPresenter.resolvedDuration(
            message: "已复制到剪贴板",
            hasAction: false,
            explicitDuration: nil
        ) == 2.0)
    }

    @Test("长文案（≥ 22 字符）默认停留 3.2 秒，21 字符仍按短提示处理")
    func resolvedDurationLongMessage() {
        let longMessage = "这是一条比较长的提示文案，需要留出足够的阅读时间"
        #expect(longMessage.count >= 22)
        #expect(ToastPresenter.resolvedDuration(
            message: longMessage,
            hasAction: false,
            explicitDuration: nil
        ) == 3.2)

        // 边界：21 个字符差一个字符，仍应走短提示的 2 秒档。
        let boundaryMessage = "一二三四五六七八九十一二三四五六七八九十甲"
        #expect(boundaryMessage.count == 21)
        #expect(ToastPresenter.resolvedDuration(
            message: boundaryMessage,
            hasAction: false,
            explicitDuration: nil
        ) == 2.0)
    }

    @Test("带动作按钮默认停留 6.0 秒，且优先于长文案")
    func resolvedDurationActionToast() {
        #expect(ToastPresenter.resolvedDuration(
            message: "已保存",
            hasAction: true,
            explicitDuration: nil
        ) == 6.0)

        let longMessage = "长截图已保存到文件，可以在历史记录中找到它"
        #expect(ToastPresenter.resolvedDuration(
            message: longMessage,
            hasAction: true,
            explicitDuration: nil
        ) == 6.0)
    }

    @Test("显式时长优先于一切，并夹到 0.5 秒下限")
    func resolvedDurationExplicitValue() {
        #expect(ToastPresenter.resolvedDuration(
            message: "已复制到剪贴板",
            hasAction: true,
            explicitDuration: 2.6
        ) == 2.6)
        #expect(ToastPresenter.resolvedDuration(
            message: "已复制到剪贴板",
            hasAction: false,
            explicitDuration: 10
        ) == 10)
        #expect(ToastPresenter.resolvedDuration(
            message: "已复制到剪贴板",
            hasAction: false,
            explicitDuration: 0.1
        ) == 0.5)
        #expect(ToastPresenter.resolvedDuration(
            message: "已复制到剪贴板",
            hasAction: false,
            explicitDuration: -3
        ) == 0.5)
    }

    // MARK: - P0-3 合并矩形悬停命中

    @Test("悬停命中：胶囊本体与按钮面板为真，空隙与外部为假")
    func toastRegionHitTesting() {
        let capsule = NSRect(x: 100, y: 100, width: 200, height: 40)
        let button = NSRect(x: 310, y: 108, width: 36, height: 24)
        let frames = [capsule, button]

        // 胶囊本体与按钮面板内部都算悬停。
        #expect(ToastPresenter.isPointInsideToastRegions(NSPoint(x: 150, y: 120), frames: frames))
        #expect(ToastPresenter.isPointInsideToastRegions(NSPoint(x: 328, y: 120), frames: frames))

        // 胶囊与按钮之间 10pt 的空隙：外扩 2pt 后仍不重叠，不应算命中。
        #expect(!ToastPresenter.isPointInsideToastRegions(NSPoint(x: 305, y: 120), frames: frames))
        // 远离提示的位置。
        #expect(!ToastPresenter.isPointInsideToastRegions(NSPoint(x: 500, y: 400), frames: frames))
        // 没有任何可见窗口（例如提示已关闭）时恒为假。
        #expect(!ToastPresenter.isPointInsideToastRegions(NSPoint(x: 150, y: 120), frames: []))
    }

    @Test("胶囊与按钮面板只隔 1pt 时，默认外扩 2pt 会命中接缝，避免悬停闪断")
    func toastRegionSeamTolerance() {
        let capsule = NSRect(x: 100, y: 100, width: 200, height: 40)
        let button = NSRect(x: 301, y: 100, width: 30, height: 20)
        let seamPoint = NSPoint(x: 300.5, y: 110)

        #expect(ToastPresenter.isPointInsideToastRegions(seamPoint, frames: [capsule, button]))
        // 显式取消外扩时，缝隙不属于任何一个窗口。
        #expect(!ToastPresenter.isPointInsideToastRegions(
            seamPoint,
            frames: [capsule, button],
            inset: 0
        ))
    }

    // MARK: - P0-7 删除确认门禁

    @Test("键盘删除缓存条目：取消确认绝不回调 onDelete，确认后才删除")
    func keyboardDeleteCachedEntryRequiresConfirmation() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let cachedEntry = makeEntry(index: 0, root: root, isCached: true)
        panel.showForTesting([cachedEntry])

        var promptedEntries: [HistoryEntry] = []
        var deletedEntries: [HistoryEntry] = []
        panel.onDelete = { deletedEntries.append($0) }
        panel.confirmCachedDeleteOverride = { entry in
            promptedEntries.append(entry)
            return false
        }

        // 第一次：用户点「取消」——确认门禁被走到，但删除绝不能发生。
        panel.triggerKeyboardDeleteForTesting()
        #expect(promptedEntries.map(\.id) == [cachedEntry.id])
        #expect(deletedEntries.isEmpty)

        // 第二次：用户点「删除」——此时才允许回调 onDelete。
        panel.confirmCachedDeleteOverride = { entry in
            promptedEntries.append(entry)
            return true
        }
        panel.triggerKeyboardDeleteForTesting()
        #expect(promptedEntries.map(\.id) == [cachedEntry.id, cachedEntry.id])
        #expect(deletedEntries.map(\.id) == [cachedEntry.id])
    }

    @Test("键盘删除非缓存条目：不弹确认，直接回调 onDelete")
    func keyboardDeleteUserFileSkipsConfirmation() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let plainEntry = makeEntry(index: 0, root: root, isCached: false)
        panel.showForTesting([plainEntry])

        var promptCount = 0
        var deletedEntries: [HistoryEntry] = []
        panel.onDelete = { deletedEntries.append($0) }
        panel.confirmCachedDeleteOverride = { _ in
            promptCount += 1
            return false
        }

        panel.triggerKeyboardDeleteForTesting()
        #expect(promptCount == 0)
        #expect(deletedEntries.map(\.id) == [plainEntry.id])
    }

    // MARK: - P1-12 刷新保持滚动位置

    @Test("列表滚到中段后 refresh 增删条目，滚动偏移保持原位而不跳回顶部")
    func refreshPreservesScrollOffset() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let entries = (0..<80).map { makeEntry(index: $0, root: root) }
        panel.showForTesting(entries)

        // 先滚到接近列表中部（80 行远高于视口）。
        panel.scrollListForTesting(toOffsetY: 2000)
        let before = panel.scrollOffsetYForTesting
        #expect(before > 0, "前置条件：列表已成功滚动离开顶部")

        // 模拟删除一条后的后台刷新。
        panel.refresh(Array(entries.dropFirst()))
        panel.layoutForTesting()
        // 先确认刷新真的重建了列表（窗口不可见时 `refresh` 会直接返回，测试不能空转）。
        #expect(panel.debugRowCountForDiagnostics == 79)
        let afterDelete = panel.scrollOffsetYForTesting
        #expect(afterDelete > 0, "删除后刷新不应把列表强制拽回第 0 行")
        #expect(abs(afterDelete - before) < 1, "删除后滚动偏移应保持在原位置附近")

        // 模拟新增一条后的后台刷新。
        panel.refresh(entries)
        panel.layoutForTesting()
        #expect(panel.debugRowCountForDiagnostics == 80)
        let afterInsert = panel.scrollOffsetYForTesting
        #expect(afterInsert > 0, "新增后刷新不应把列表强制拽回第 0 行")
        #expect(abs(afterInsert - before) < 1, "新增后滚动偏移应保持在原位置附近")
    }
}
