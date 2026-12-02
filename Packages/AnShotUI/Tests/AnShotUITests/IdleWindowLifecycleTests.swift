//
//  IdleWindowLifecycleTests.swift
//  AnShotUITests
//
//  P0 空闲内存专项：守护「空闲期零窗口」与「面板销毁后可归零」两条契约。
//
//  这些测试只验证生命周期本身，不发起任何屏幕捕获或真实识别：
//  - 覆盖层控制器初始化后不得提前创建任何浮窗；
//  - 每种浮窗在 `discard()` 并释放最后引用后必须能 deinit（weak 归零）；
//  - 空闲堆回收器必须防抖、可取消，并且真的执行了回收。
//

import AppKit
import Foundation
import Testing

@testable import AnShotCapture
@testable import AnShotCore
@testable import AnShotUI

@Suite("空闲期窗口零驻留", .serialized)
@MainActor
struct IdleWindowLifecycleTests {

    // MARK: - 覆盖层初始化期零窗口

    @Test("OverlayController 刚初始化时不创建任何浮窗")
    func overlayControllerDefersPanelCreation() {
        _ = NSApplication.shared
        let controller = OverlayController()

        #expect(!controller.isOCRPanelCreatedForTesting, "OCR 浮窗必须等到真正识别文字时再创建")
        #expect(!controller.isScrollshotBarCreatedForTesting, "长截图控制栏必须等到进入长截图时再创建")
        #expect(!controller.isScrollshotRegionFrameCreatedForTesting, "长截图选区框必须等到进入长截图时再创建")
        #expect(!controller.isSetupPanelCreatedForTesting, "录制准备面板必须等到打开准备界面时再创建")
        #expect(!controller.isSetupPreviewFrameCreatedForTesting, "录制预览框必须等到打开准备界面时再创建")
    }

    // MARK: - 面板可正常 deinit

    @Test("各类浮窗 discard 并释放引用后可正常 deinit")
    func panelsDeallocateAfterLastReferenceReleased() async throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(directory: root)

        weak var weakHistory: HistoryPanel?
        weak var weakOCR: OCRResultPanel?
        weak var weakScrollBar: ScrollshotProgressBar?
        weak var weakRecordingBar: RecordingControlBar?
        weak var weakSetupPanel: RecordingSetupPanel?
        weak var weakRegionFrame: RecordingRegionFrame?
        weak var weakUpdateWindow: UpdateWindowController?

        // 在自动释放池内创建并丢弃，确保 AppKit 的 autorelease 对象
        // 也随池一起清空，weak 归零才具有确定性。
        autoreleasepool {
            let history = HistoryPanel(store: store)
            weakHistory = history
            history.discard()

            let ocr = OCRResultPanel()
            weakOCR = ocr
            ocr.discard()

            let scrollBar = ScrollshotProgressBar()
            weakScrollBar = scrollBar
            scrollBar.discard()

            let recordingBar = RecordingControlBar()
            weakRecordingBar = recordingBar
            recordingBar.discard()

            let setupPanel = RecordingSetupPanel()
            weakSetupPanel = setupPanel
            setupPanel.discard()

            let regionFrame = RecordingRegionFrame()
            weakRegionFrame = regionFrame
            regionFrame.discard()

            let updateWindow = UpdateWindowController(currentVersionDescription: "1.1.0 (27)")
            weakUpdateWindow = updateWindow
            updateWindow.discard()
        }

        await settle()

        #expect(weakHistory == nil, "HistoryPanel 丢弃引用后应立即释放窗口与列表")
        #expect(weakOCR == nil, "OCRResultPanel 丢弃引用后应释放窗口与两个 NSTextView")
        #expect(weakScrollBar == nil, "ScrollshotProgressBar 丢弃引用后应释放两个 NSPanel")
        #expect(weakRecordingBar == nil, "RecordingControlBar 丢弃引用后应释放控制条窗口")
        #expect(weakSetupPanel == nil, "RecordingSetupPanel 丢弃引用后应释放准备面板")
        #expect(weakRegionFrame == nil, "RecordingRegionFrame 丢弃引用后应释放边框窗口")
        #expect(weakUpdateWindow == nil, "UpdateWindowController 丢弃引用后应释放更新窗口")
    }

    // MARK: - OCR 面板关闭即释放

    @Test("关闭 OCR 浮窗后 OverlayController 不再持有它")
    func closingOCRPanelReleasesControllerStorage() async {
        _ = NSApplication.shared
        let controller = OverlayController()

        weak var weakPanel: OCRResultPanel?
        do {
            let panel = controller.ocrPanelForTesting
            weakPanel = panel
            #expect(controller.isOCRPanelCreatedForTesting)
            // 用户关闭面板：onClose 会取消请求并清空存储。
            panel.hide()
        }

        await settle()

        #expect(!controller.isOCRPanelCreatedForTesting, "用户关闭后控制器不得继续持有 OCR 浮窗")
        #expect(weakPanel == nil, "关闭后的 OCR 浮窗应能 deinit")
    }

    @Test("历史面板收起时触发 onClose，供装配层释放引用")
    func historyPanelHideInvokesOnClose() throws {
        _ = NSApplication.shared
        let root = try makeTemporaryHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let panel = HistoryPanel(store: HistoryStore(directory: root))
        defer { panel.discard() }

        var closeCount = 0
        panel.onClose = { closeCount += 1 }
        panel.hide()

        #expect(closeCount == 1, "ESC / ⌘W 收起也必须通知装配层，否则面板会永久驻留")
    }

    // MARK: - 空闲堆回收器

    @Test("空闲堆回收器：连续调度只执行一次，并真实调用压力回收")
    func idleMemoryReclaimerDebounces() async throws {
        // 使用 350ms 防抖窗口，避免共享虚拟化 CI 环境 50–100ms 调度抖动误触发窗口内断言。
        let reclaimer = IdleMemoryReclaimer(debounceDelay: 0.35)
        let baseline = reclaimer.reclaimCount
        #expect(!reclaimer.hasPendingReclaim)

        reclaimer.schedule()
        reclaimer.schedule()
        reclaimer.schedule()
        #expect(reclaimer.hasPendingReclaim)

        // 防抖窗口内不应执行：否则一次会话收尾会连续扫堆多次。
        try await Task.sleep(for: .milliseconds(50))
        #expect(reclaimer.reclaimCount == baseline)

        // 等待最后一次防抖到期（上限 2 秒防虚拟化环境时钟抖动）。
        let deadline = ContinuousClock.now + .seconds(2)
        while reclaimer.reclaimCount == baseline && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(reclaimer.reclaimCount == baseline + 1)
        #expect(!reclaimer.hasPendingReclaim)
        #expect(reclaimer.lastReclaimAt != nil)
        #expect(reclaimer.lastReclaimedBytes >= 0)
    }

    @Test("空闲堆回收器：取消后不再执行")
    func idleMemoryReclaimerCancellation() async throws {
        let reclaimer = IdleMemoryReclaimer(debounceDelay: 0.05)
        let baseline = reclaimer.reclaimCount

        reclaimer.schedule()
        #expect(reclaimer.hasPendingReclaim)
        reclaimer.cancelPending()
        #expect(!reclaimer.hasPendingReclaim)

        try await Task.sleep(for: .milliseconds(160))
        #expect(reclaimer.reclaimCount == baseline, "取消后的回收任务不得再触发")
    }

    @Test("空闲堆回收器：立即执行入口同步递增计数")
    func idleMemoryReclaimerImmediateRun() {
        let reclaimer = IdleMemoryReclaimer(debounceDelay: 60)
        let baseline = reclaimer.reclaimCount

        reclaimer.performReclaimNow()

        #expect(reclaimer.reclaimCount == baseline + 1)
        #expect(!reclaimer.hasPendingReclaim)
    }

    // MARK: - 测试辅助

    /// 让主线程事件循环多跑几轮：延迟销毁任务与 AppKit 的 autorelease 都在下一拍完成。
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<3 {
            await Task.yield()
        }
    }

    private func makeTemporaryHistoryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-idle-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
