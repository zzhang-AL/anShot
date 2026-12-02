//
//  HistoryAndWindowPickerUXTests.swift
//  AnShotUITests
//
//  用户体验第三批打磨（B 组）：
//    - 历史预览 Quick Look：`↑` / `↓` 连续切换条目并同步刷新预览内容；
//    - 历史失效记录：存在打不开的条目时出现「清理 N 条失效」，取消不回调、
//      确认后才回调；全部文件都在（或没有接清理回调）时按钮隐藏；
//    - 窗口选择器缩略图并发闸门：同时提交 10 个任务时并发峰值不超过 3，
//      取消后排队的任务再也不会执行。
//
//  ── 为什么值得单测 ────────────────────────────────────────
//
//  这三处行为都依赖「主线程 + 异步」的时序：方向键是否在预览窗里被正确
//  转发、失效按钮是否只在真有打不开的条目时出现、缩略图并发是否被闸门
//  压在 3 个以内、关窗后排队任务是否还会继续跑。只读代码都能读出「看起来
//  对」，只有真的按键、真的等一轮后台校验、真的并发提交 10 个任务，才能
//  确认行为没有在边界上滑坡。
//

import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@Suite("历史预览与窗口选择器 UX", .serialized)
@MainActor
struct HistoryAndWindowPickerUXTests {

    // MARK: - 工具

    private func makeTemporaryHistoryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-batch-ux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// 造一条历史记录；`exists` 为真时同时落一个真实文件，供存在性校验使用。
    private func makeEntry(
        index: Int,
        root: URL,
        exists: Bool = true
    ) throws -> HistoryEntry {
        let url = root.appendingPathComponent("shot-\(index).png")
        if exists {
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        }
        return HistoryEntry(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)),
            filePath: url.path,
            pixelWidth: 2880,
            pixelHeight: 1800
        )
    }

    /// 构造一个方向键按键事件：`125` = ↓，`126` = ↑。
    private func makeArrowKeyEvent(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent? {
        let character = keyCode == 125 ? "\u{F701}" : "\u{F700}"
        return NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        )
    }

    // MARK: - 历史预览 ↑↓ 切条

    @Test("预览窗收到 ↓/↑ 时上报 +1/-1；带 ⌘ 等修饰键时不算切条")
    func previewWindowForwardsArrowKeys() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let entry = try makeEntry(index: 0, root: root, exists: false)
        let preview = HistoryPreviewPanel()
        // 预览开合会占用前台策略令牌，测试结束必须复位，避免影响同进程的其它用例。
        defer {
            preview.close()
            ForegroundPolicyCoordinator.resetForTesting()
        }

        var deltas: [Int] = []
        preview.onMoveSelection = { deltas.append($0) }
        preview.show(entry, thumbnail: nil, relativeTo: nil, makeKey: false)

        let down = try #require(makeArrowKeyEvent(keyCode: 125))
        let up = try #require(makeArrowKeyEvent(keyCode: 126))
        preview.handleKeyEventForTesting(down)
        preview.handleKeyEventForTesting(down)
        preview.handleKeyEventForTesting(up)
        #expect(deltas == [1, 1, -1])

        // 带修饰键的组合键（例如 ⌘↓）保留系统默认行为，不应当被当成切条。
        let commandDown = try #require(makeArrowKeyEvent(keyCode: 125, modifiers: .command))
        preview.handleKeyEventForTesting(commandDown)
        #expect(deltas == [1, 1, -1])
    }

    @Test("预览窗连续按 ↓/↑：列表选中与预览条目同步切换且不会越界")
    func previewArrowKeysDriveContinuousSwitching() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer {
            panel.hideForTesting()
            ForegroundPolicyCoordinator.resetForTesting()
        }

        let entries = try (0..<3).map { try makeEntry(index: $0, root: root) }
        panel.showForTesting(entries)
        panel.togglePreviewForTesting()

        // 打开预览后默认停在第 1 条。
        #expect(panel.previewEntryIDForTesting == entries[0].id)
        #expect(panel.selectedEntryIDForTesting == entries[0].id)

        let down = try #require(makeArrowKeyEvent(keyCode: 125))
        let up = try #require(makeArrowKeyEvent(keyCode: 126))

        panel.handlePreviewKeyEventForTesting(down)
        #expect(panel.previewEntryIDForTesting == entries[1].id)
        #expect(panel.selectedEntryIDForTesting == entries[1].id)

        panel.handlePreviewKeyEventForTesting(down)
        #expect(panel.previewEntryIDForTesting == entries[2].id)
        #expect(panel.selectedEntryIDForTesting == entries[2].id)

        // 到底之后再按 ↓ 必须停在最后一条，不能把选中挤到列表之外。
        panel.handlePreviewKeyEventForTesting(down)
        #expect(panel.previewEntryIDForTesting == entries[2].id)
        #expect(panel.selectedEntryIDForTesting == entries[2].id)

        panel.handlePreviewKeyEventForTesting(up)
        #expect(panel.previewEntryIDForTesting == entries[1].id)
        #expect(panel.selectedEntryIDForTesting == entries[1].id)
    }

    // MARK: - 历史失效记录清理

    @Test("存在失效条目时出现「清理 N 条失效」；取消不回调、确认后才回调")
    func cleanupMissingFilesConfirmationFlow() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let presentEntries = try (0..<2).map { try makeEntry(index: $0, root: root) }
        let missingEntry = try makeEntry(index: 2, root: root, exists: false)

        var cleanupCalls = 0
        panel.onCleanupMissingFiles = { cleanupCalls += 1 }
        panel.showForTesting(presentEntries + [missingEntry])
        await panel.awaitPresenceRefreshForTesting()

        // 后台存在性校验落地后，按钮才以「清理 1 条失效」出现。
        #expect(panel.isCleanupMissingButtonVisibleForTesting)
        #expect(panel.cleanupMissingButtonTitleForTesting == "清理 1 条失效")

        // 第一次：用户点「取消」——确认门禁被走到，但清理回调绝不能触发。
        var prompts: [Int] = []
        panel.confirmCleanupMissingOverride = { count in
            prompts.append(count)
            return false
        }
        panel.triggerCleanupMissingForTesting()
        #expect(prompts == [1])
        #expect(cleanupCalls == 0)

        // 第二次：用户点「清理」——此时才允许回调集成方。
        panel.confirmCleanupMissingOverride = { count in
            prompts.append(count)
            return true
        }
        panel.triggerCleanupMissingForTesting()
        #expect(prompts == [1, 1])
        #expect(cleanupCalls == 1)
    }

    @Test("全部文件都在时不显示「清理失效」按钮")
    func cleanupButtonHiddenWhenAllFilesPresent() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let entries = try (0..<3).map { try makeEntry(index: $0, root: root) }
        panel.onCleanupMissingFiles = {}
        panel.showForTesting(entries)
        await panel.awaitPresenceRefreshForTesting()

        #expect(!panel.isCleanupMissingButtonVisibleForTesting)
    }

    @Test("没有接清理回调时，即使存在失效条目也不显示按钮")
    func cleanupButtonHiddenWithoutCallback() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(directory: root)
        let panel = HistoryPanel(store: store)
        defer { panel.hideForTesting() }

        let presentEntry = try makeEntry(index: 0, root: root)
        let missingEntry = try makeEntry(index: 1, root: root, exists: false)
        panel.showForTesting([presentEntry, missingEntry])
        await panel.awaitPresenceRefreshForTesting()

        #expect(panel.debugMissingCountForDiagnostics == 1)
        #expect(!panel.isCleanupMissingButtonVisibleForTesting)
    }

    // MARK: - 缩略图并发闸门

    @Test("同时提交 10 个缩略图任务，峰值并发严格不超过 3")
    func thumbnailGateCapsConcurrencyAtThree() async {
        let gate = ThumbnailConcurrencyGate(maxConcurrency: 3)
        let probe = ConcurrencyProbe()

        var tasks: [Task<Void, Never>] = []
        for _ in 0..<10 {
            tasks.append(Task { @MainActor in
                guard await gate.acquireSlot() else { return }
                probe.begin()
                // 每个任务都在槽位上停留一会儿：没有闸门时 10 个任务会同时
                // 停在挂起点，峰值就是 10。
                try? await Task.sleep(for: .milliseconds(20))
                probe.end()
                gate.releaseSlot()
            })
        }
        for task in tasks {
            await task.value
        }

        #expect(probe.peak <= 3)
        #expect(probe.peak == 3, "10 个任务应把 3 个槽位全部用满，而不是退化成串行")
        #expect(probe.total == 10)
        #expect(gate.debugActiveSlotCount == 0)
        #expect(gate.debugWaitingCount == 0)
    }

    @Test("取消闸门后，排队中的任务不再开始执行")
    func thumbnailGateCancelDropsQueuedJobs() async {
        let gate = ThumbnailConcurrencyGate(maxConcurrency: 2)
        let probe = ConcurrencyProbe()
        let barrier = AsyncBarrier()

        var tasks: [Task<Void, Never>] = []
        for _ in 0..<10 {
            tasks.append(Task { @MainActor in
                guard await gate.acquireSlot() else { return }
                probe.begin()
                // 占住槽位直到测试放行，把「2 个在跑、8 个排队」的形态钉死。
                await barrier.wait()
                probe.end()
                gate.releaseSlot()
            })
        }

        // 让前 2 个任务拿到槽位并停在屏障上；其余 8 个在闸门里排队。
        var spins = 0
        while gate.debugActiveSlotCount < 2 && spins < 2000 {
            await Task.yield()
            spins += 1
        }
        #expect(gate.debugActiveSlotCount == 2)
        #expect(probe.total == 2)

        gate.cancelAll()
        barrier.open()
        for task in tasks {
            await task.value
        }

        // 排队中的 8 个任务以 granted=false 返回，从未开始执行。
        #expect(probe.total == 2)
        #expect(gate.debugWaitingCount == 0)
        #expect(gate.debugActiveSlotCount == 0)

        // 取消之后新提交的申请也必须立即被拒绝。
        let grantedAfterCancel = await gate.acquireSlot()
        #expect(grantedAfterCancel == false)
    }
}

// MARK: - 测试替身

/// 记录「同时进行中」的任务数与历史峰值。
@MainActor
private final class ConcurrencyProbe {

    private(set) var active = 0
    private(set) var peak = 0
    private(set) var total = 0

    func begin() {
        active += 1
        total += 1
        peak = max(peak, active)
    }

    func end() {
        active = max(0, active - 1)
    }
}

/// 主线程异步屏障：`wait()` 挂起，`open()` 一次性放行所有等待者。
@MainActor
private final class AsyncBarrier {

    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
