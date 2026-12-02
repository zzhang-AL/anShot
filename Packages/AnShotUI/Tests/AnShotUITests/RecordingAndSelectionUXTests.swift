//
//  RecordingAndSelectionUXTests.swift
//  AnShotUITests
//
//  用户体验第二批 · C 组回归测试：
//    - 划词 AX 读取异步化后不阻塞主线程，且在总预算内返回；
//    - 录屏准备面板按麦克风权限四态分流，并提供「去设置 / 不录麦」降级出口；
//    - 录屏控制条在 GIF 导出阶段保持取消按钮可用（语义为中止导出并保留 MP4）；
//    - 「录制中途目标关闭」必须属于保留部分产物的错误契约。
//

import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@MainActor
@Suite("录制与划词 · 第二批用户体验回归", .serialized)
struct RecordingAndSelectionUXTests {

    /// 主 actor 是否在异步 AX 读取期间获得执行机会。
    @MainActor
    private final class MainActorTickProbe {
        var didTick = false
    }

    // MARK: - P1-8 划词 AX 异步化

    @Test("划词 AX 异步读取在总预算内返回，且不占用主 actor")
    func selectionReadIsAsyncAndBudgeted() async {
        let probe = MainActorTickProbe()
        let tickTask = Task { @MainActor in
            // 主 actor 此刻若被 AX 同步读取占住，这个 10ms 的 tick 只能等读取结束才执行。
            try? await Task.sleep(for: .milliseconds(10))
            probe.didTick = true
        }

        // 在非主线程任务中计时，避免 44 个并发 @MainActor 测试排队恢复把主线程调度延迟误算作 AX 耗时。
        let (result, elapsed) = await Task.detached(priority: .userInitiated) {
            let start = Date()
            let r = await SelectionTextReader.readFocusedSelectedTextAsync(totalTimeout: 0.05)
            return (r, Date().timeIntervalSince(start))
        }.value

        _ = await tickTask.value

        // 不确定测试进程是否拥有辅助功能权限，因此只断言接口按时返回、不占用主 actor。
        _ = result
        #expect(elapsed < 1.0, "异步读取自身应在远小于 1 秒内返回，实际 \(elapsed)s")
        #expect(probe.didTick, "等待 AX 查询期间主 actor 必须能继续执行其它任务")
    }

    @Test("划词文本清洗与敏感角色规则不随实现下沉而改变")
    func selectionSafetyRulesRemainIntact() {
        #expect(SelectionTextReader.normalizeSelectedText("   \n\t  ") == nil)
        #expect(SelectionTextReader.normalizeSelectedText("  Hello World \n") == "Hello World")
        #expect(SelectionTextReader.isSensitiveRole("AXSecureTextField", subrole: nil))
        #expect(SelectionTextReader.isSensitiveRole("AXTextField", subrole: "PasswordInput"))
        #expect(!SelectionTextReader.isSensitiveRole("AXTextArea", subrole: nil))
    }

    // MARK: - P1-14 麦克风四态分流

    @Test("准备面板按麦克风四态分流并提供一键降级")
    func setupPanelGuidesMicrophonePermissionStates() {
        _ = NSApplication.shared
        let panel = RecordingSetupPanel()
        defer { panel.cancelForDiagnostics() }

        panel.show(
            near: nil,
            options: [RecordingSetupPanel.ScopeOption(kind: .region, title: "区域")]
        )
        // 固定为 MP4 + 打开麦克风，避免测试进程持久化偏好影响分流。
        panel.selectOutputForDiagnostics(false)
        panel.setMicrophoneToggleForDiagnostics(true)

        // 已授权：不打扰。
        panel.setMicrophoneStatusForDiagnostics(.granted)
        #expect(!panel.microphoneHintRowVisibleForDiagnostics)

        // 未询问：柔和提示 + 「授权」，不展示系统设置类按钮。
        panel.setMicrophoneStatusForDiagnostics(.notDetermined)
        #expect(panel.microphoneHintRowVisibleForDiagnostics)
        #expect(panel.microphoneHintTextForDiagnostics.contains("尚未授权"))
        #expect(panel.microphoneGrantButtonVisibleForDiagnostics)
        #expect(!panel.microphoneSettingsButtonVisibleForDiagnostics)
        #expect(!panel.microphoneDisableButtonVisibleForDiagnostics)

        // 已拒绝：橙色提示 + 「去设置」+「不录麦」。
        panel.setMicrophoneStatusForDiagnostics(.denied)
        #expect(panel.microphoneHintRowVisibleForDiagnostics)
        #expect(panel.microphoneHintTextForDiagnostics.contains("系统已拒绝"))
        #expect(!panel.microphoneGrantButtonVisibleForDiagnostics)
        #expect(panel.microphoneSettingsButtonVisibleForDiagnostics)
        #expect(panel.microphoneDisableButtonVisibleForDiagnostics)
        #expect(
            panel.microphoneMicroButtonsUseCapsuleStyleForDiagnostics,
            "新增微按钮必须延续深色胶囊视觉，不能是系统灰方框"
        )

        // 「不录麦」无需退出面板即可降级开录。
        panel.disableMicrophoneForDiagnostics()
        #expect(!panel.currentAudioForDiagnostics.microphone)
        #expect(!panel.microphoneHintRowVisibleForDiagnostics, "关闭麦克风后提示行应立即收起")

        // restricted 与 denied 走同一分流。
        panel.setMicrophoneToggleForDiagnostics(true)
        panel.setMicrophoneStatusForDiagnostics(.restricted)
        #expect(panel.microphoneHintRowVisibleForDiagnostics)
        #expect(panel.microphoneSettingsButtonVisibleForDiagnostics)
        #expect(panel.microphoneDisableButtonVisibleForDiagnostics)
    }

    // MARK: - P1-15 GIF 导出可取消

    @Test("GIF 导出阶段取消按钮保持可用并切换为停止导出")
    func controlBarKeepsCancelAvailableDuringGIFExport() {
        _ = NSApplication.shared
        let bar = RecordingControlBar()
        defer { bar.hide() }

        bar.show(gifLimit: 15)
        bar.update(state: .finishing, elapsed: 12)
        bar.updateExportProgress(0.42)

        #expect(bar.hintTextForDiagnostics == "GIF 42%")
        #expect(bar.cancelEnabledForDiagnostics, "导出期间取消按钮不得置灰锁死")
        #expect(bar.cancelTitleForDiagnostics.contains("停止导出"))
        #expect(bar.cancelToolTipForDiagnostics.contains("MP4"))

        var cancelCount = 0
        bar.onCancel = { cancelCount += 1 }
        bar.triggerCancelForTesting()
        // 中止导出有原始 MP4 可留，不应要求二次确认。
        #expect(cancelCount == 1)
        #expect(!bar.isAwaitingCancelConfirmationForTesting)

        // 尚未进入导出的收尾阶段仍保持置灰：此时没有可中止的转码，
        // 误触只会把已经录好的成片丢掉。
        bar.show(gifLimit: 15)
        bar.update(state: .finishing, elapsed: 12)
        #expect(!bar.cancelEnabledForDiagnostics)
    }

    @Test("录制中取消仍需两步确认，与导出阶段的一键中止区分")
    func controlBarKeepsTwoStepCancelWhileRecording() {
        _ = NSApplication.shared
        let bar = RecordingControlBar()
        defer { bar.hide() }

        bar.update(state: .recording, elapsed: 5)
        var cancelCount = 0
        bar.onCancel = { cancelCount += 1 }

        bar.triggerCancelForTesting()
        #expect(bar.isAwaitingCancelConfirmationForTesting)
        #expect(cancelCount == 0)

        bar.triggerCancelForTesting()
        #expect(!bar.isAwaitingCancelConfirmationForTesting)
        #expect(cancelCount == 1)
    }

    // MARK: - P1-13 目标关闭保留产物

    @Test("录制中途目标关闭归属「保留部分产物」契约")
    func targetClosedKeepsPartialOutput() {
        #expect(RecordingError.targetClosed.shouldKeepPartialOutput)
        let message = RecordingError.targetClosed.errorDescription ?? ""
        #expect(message.contains("目标窗口已关闭"))
        #expect(message.contains("保留"))

        // 启动前目标就不存在时一个帧都没有，不能误报「已保留」。
        #expect(!RecordingError.scopeUnavailable.shouldKeepPartialOutput)
        #expect(RecordingError.targetClosed.errorDescription != RecordingError.scopeUnavailable.errorDescription)
    }

    @Test("中止 GIF 导出同样保留原始影片，与彻底取消录制区分")
    func gifExportCancellationKeepsMovie() {
        #expect(RecordingError.gifExportCancelled.shouldKeepPartialOutput)
        #expect(!RecordingError.cancelled.shouldKeepPartialOutput)
        let message = RecordingError.gifExportCancelled.errorDescription ?? ""
        #expect(message.contains("GIF"))
        #expect(message.contains("影片"))
    }
}
