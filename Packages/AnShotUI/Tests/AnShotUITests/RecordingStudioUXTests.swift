//
//  RecordingStudioUXTests.swift
//  AnShotUITests
//
//  演播室准备面板、状态机编辑操作与空闲零窗口纪律回归测试。
//

import AnShotCore
import AppKit
import Foundation
import Testing

@testable import AnShotUI

@MainActor
@Suite("录屏演播室交互与状态机回归", .serialized)
struct RecordingStudioUXTests {

    @Test("准备面板在演播室与快速两种模式下均完整容纳底部按钮零裁切")
    func setupPanelFitsStartButtonInBothStudioAndQuickModes() {
        _ = NSApplication.shared
        let panel = RecordingSetupPanel()
        defer { panel.cancelForDiagnostics() }

        panel.show(
            near: nil,
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .window, title: "窗口"),
                RecordingSetupPanel.ScopeOption(kind: .application, title: "应用"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ]
        )

        // 1. 演播室模式
        panel.selectModeForDiagnostics(.studio)
        #expect(panel.selectedMode == .studio)
        #expect(panel.contentClearanceForDiagnostics >= 0, "演播室模式下内容不得溢出面板下缘")
        #expect(
            panel.contentBoundsForDiagnostics.contains(panel.startButtonRectForDiagnostics),
            "演播室模式下开始按钮必须完整落在窗口内可点击"
        )

        // 2. 快速模式 MP4
        panel.selectModeForDiagnostics(.quick)
        panel.selectOutputForDiagnostics(false)
        #expect(panel.contentClearanceForDiagnostics >= 0)
        #expect(panel.contentBoundsForDiagnostics.contains(panel.startButtonRectForDiagnostics))

        // 3. 快速模式 GIF（带两档位下拉行）
        panel.selectOutputForDiagnostics(true)
        #expect(panel.gifParameterRowVisibleForDiagnostics)
        #expect(panel.contentClearanceForDiagnostics >= 0)
        #expect(panel.contentBoundsForDiagnostics.contains(panel.startButtonRectForDiagnostics))
    }

    @Test("演播室 ViewModel 支持添加/定点缩放、粗剪删段与撤销重做闭环")
    func studioViewModelSupportsZoomManualFocusCutAndUndoRedo() {
        let telemetry = RecordingTelemetry(
            duration: 12.0,
            frameWidth: 1920,
            frameHeight: 1080,
            clicks: [RecordedClickEvent(time: 4.0, position: NormalizedPoint(x: 0.3, y: 0.4))]
        )
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/nonexistent-test.mp4",
            telemetry: telemetry
        )
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        // 1. 一键自动规划跟镜
        vm.regenerateAutoZooms()
        #expect(vm.project.zoomSegments.count == 1)
        #expect(vm.canUndo)

        // 2. 在预览画布点击锁定手动定点焦点
        vm.setCurrentSourceTime(4.0, notify: false)
        vm.setManualFocusPointOnCanvas(NormalizedPoint(x: 0.75, y: 0.25))
        #expect(vm.selectedZoomSegment?.focusMode == .fixedPoint(NormalizedPoint(x: 0.75, y: 0.25)))

        // 3. 撤销回自动跟随
        vm.undo()
        #expect(vm.selectedZoomSegment?.focusMode == .followCursor)
        #expect(vm.canRedo)

        // 4. 重做回到手动定点
        vm.redo()
        #expect(vm.selectedZoomSegment?.focusMode == .fixedPoint(NormalizedPoint(x: 0.75, y: 0.25)))

        // 5. 粗剪与重置
        vm.cutRange(start: 6.0, end: 8.0)
        #expect(abs(vm.timelineMap.outputDuration - 10.0) < 0.05)
        vm.resetTrimAndCuts()
        #expect(abs(vm.timelineMap.outputDuration - 12.0) < 0.05)
    }

    @Test("演播室窗口控制器严格遵守空闲期零窗口与销毁释放纪律")
    func studioWindowControllerRespectsZeroWindowIdleDiscipline() {
        _ = NSApplication.shared
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/nonexistent-idle-check.mp4",
            telemetry: RecordingTelemetry(duration: 3.0, frameWidth: 1280, frameHeight: 720)
        )
        let controller = RecordingStudioWindowController(project: project, sidecarURL: nil)
        // init 阶段不预先创建 NSWindow
        #expect(controller.window == nil)

        var closeCount = 0
        controller.onClose = { closeCount += 1 }
        controller.discard()
        // 重复 discard 幂等，onClose 只触发一次
        controller.discard()
        #expect(controller.window == nil)
        #expect(closeCount == 1)
    }

    @Test("录制失败非阻塞浮层展示后不阻塞且关闭时幂等释放")
    func recordingFailurePanelIsNonBlockingAndCleansUpIdempotently() {
        _ = NSApplication.shared
        var closeCount = 0
        let panel = RecordingFailurePanel(
            title: "录制失败",
            message: "模拟写入失败原因",
            kept: nil,
            showsSettingsButton: true,
            onClose: { closeCount += 1 }
        )
        panel.show()
        #expect(panel.isVisible)

        panel.dismiss()
        panel.dismiss()
        #expect(!panel.isVisible)
        #expect(closeCount == 1)
    }

    @Test("实时摄像头预览气泡严守空闲零窗口并实时同步演播室样式与排除采集标志")
    func cameraPreviewBubbleTracksStudioStyleAndIdleDiscipline() {
        _ = NSApplication.shared
        let bubble = CameraPreviewBubbleController()
        // init 时严禁预先建窗或启动硬件
        #expect(!bubble.isVisible)
        #expect(bubble.windowID == nil)
        #expect(bubble.shape == .circle)
        #expect(!bubble.excludedFromScreenCapture)

        bubble.toggleShape()
        bubble.cycleSize()
        bubble.excludedFromScreenCapture = true
        let style = bubble.currentStudioOverlayStyle
        #expect(style.shape == .roundedRect)
        #expect(style.sizeRatio == 0.28)
        #expect(style.isMirrored)
        #expect(bubble.excludedFromScreenCapture)

        bubble.dismissAndStopCamera()
        #expect(!bubble.isVisible)
    }

    @Test("三段式录制浮岛支持快捷键直达 GIF/视频/演播室并与摄像头气泡状态双向同步")
    func recordingSetupIslandSupportsQuickStartAndCameraBubbleSync() {
        _ = NSApplication.shared
        let panel = RecordingSetupPanel()
        defer { panel.cancelForDiagnostics() }

        var capturedOutcomes: [RecordingSetupPanel.Outcome] = []
        panel.onStart = { outcome in
            capturedOutcomes.append(outcome)
        }
        panel.show(
            near: CGRect(x: 100, y: 100, width: 1512, height: 851),
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ]
        )
        #expect(panel.usesGlassSurfaceForTesting)
        #expect(panel.contentClearanceForDiagnostics >= 0)

        // 更新预览尺寸并测试摄像头反向关闭同步
        panel.updatePreviewRect(CGRect(x: 0, y: 0, width: 1920, height: 1080))
        panel.syncCameraToggleFromBubble(enabled: false)
        #expect(!RecordingPreferencesStore.shared.capturesCamera)

        // 快捷键直达 GIF
        panel.activateQuickStart(mode: .quick, isGIF: true)
        #expect(capturedOutcomes.last?.launchOptions.mode == .quick)
        #expect(capturedOutcomes.last?.output.isGIF == true)

        // 再次展示并快捷键直达演播室模式
        panel.show(
            near: CGRect(x: 100, y: 100, width: 1512, height: 851),
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ]
        )
        panel.activateQuickStart(mode: .studio, isGIF: false)
        #expect(capturedOutcomes.last?.launchOptions.mode == .studio)
        #expect(capturedOutcomes.last?.output.isGIF == false)
    }

    @Test("准备面板默认严格关闭摄像头，绝不在弹出时擅自开启硬件或弹窗")
    func setupPanelNeverAutoEnablesCameraOnShow() {
        _ = NSApplication.shared
        RecordingPreferencesStore.shared.capturesCamera = true

        let panel = RecordingSetupPanel()
        defer { panel.cancelForDiagnostics() }

        var autoTriggeredCamera = false
        panel.onCameraPreviewChanged = { enabled in
            if enabled { autoTriggeredCamera = true }
        }
        var launched: RecordingSetupPanel.Outcome?
        panel.onStart = { launched = $0 }

        panel.show(
            near: nil,
            options: [RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")]
        )
        #expect(!autoTriggeredCamera, "弹出准备面板绝不可自动打开摄像头预览")
        #expect(!RecordingPreferencesStore.shared.capturesCamera)

        panel.activateQuickStart(mode: .studio, isGIF: false)
        #expect(launched?.launchOptions.capturesCamera == false)
    }

    @Test("演播室 ViewModel 支持自由拖拽调整粗剪区间边界与倍速切换")
    func studioViewModelSupportsCutRangeResizingAndPlaybackRateCycling() {
        let telemetry = RecordingTelemetry(duration: 12.0, frameWidth: 1920, frameHeight: 1080)
        let project = RecordingStudioProject(sourceVideoPath: "/tmp/cut-demo.mp4", telemetry: telemetry)
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        vm.cutRange(start: 3.0, end: 4.2)
        #expect(vm.project.cutRanges.count == 1)
        vm.updateCutRange(at: 0, start: 2.0, end: 6.0)
        #expect(abs(vm.project.cutRanges[0].start - 2.0) < 0.01)
        #expect(abs(vm.project.cutRanges[0].end - 6.0) < 0.01)
        #expect(abs(vm.timelineMap.outputDuration - 8.0) < 0.05)

        #expect(vm.playbackRate == 1.0)
        #expect(vm.cyclePlaybackRate() == 1.5)
        #expect(vm.cyclePlaybackRate() == 2.0)
        #expect(vm.cyclePlaybackRate() == 0.5)
        #expect(vm.cyclePlaybackRate() == 1.0)
    }

    @Test("StudioSegmentedControl 在浅色与深色模式下选中项文字与图标严格渲染于白色滑块之上")
    func studioSegmentedControlRendersVisibleSelectedLabelAboveThumb() {
        _ = NSApplication.shared

        func assertSelectedInkVisible(appearanceName: NSAppearance.Name, expectDarkInk: Bool) {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer {
                window.orderOut(nil)
                window.close()
            }
            window.appearance = NSAppearance(named: appearanceName)
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
            host.wantsLayer = true
            window.contentView = host

            let control = StudioSegmentedControl(
                items: [
                    .init("画布", symbol: "rectangle.on.rectangle"),
                    .init("运镜", symbol: "camera.metering.center.weighted"),
                    .init("声音", symbol: "speaker.wave.2")
                ],
                selectedIndex: 1,
                height: 30,
                fontSize: 12
            )
            host.addSubview(control)
            NSLayoutConstraint.activate([
                control.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 10),
                control.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -10),
                control.centerYAnchor.constraint(equalTo: host.centerYAnchor)
            ])
            host.layoutSubtreeIfNeeded()
            control.layoutSubtreeIfNeeded()
            // 先触发子视图树完整落盘，再按 Core Animation 真实图层合成顺序渲染，
            // 若 thumbLayer 错误压在前景之上会立刻复现纯白/纯灰块遮字缺陷。
            if let rep = control.bitmapImageRepForCachingDisplay(in: control.bounds) {
                control.cacheDisplay(in: control.bounds, to: rep)
            }

            let width = Int(control.bounds.width * 2)
            let height = Int(control.bounds.height * 2)
            #expect(width > 0 && height > 0)

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            guard let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                Issue.record("无法创建离屏位图上下文")
                return
            }
            ctx.scaleBy(x: 2, y: 2)
            control.layer?.displayIfNeeded()
            for sub in control.subviews {
                sub.layer?.displayIfNeeded()
            }
            control.layer?.render(in: ctx)

            // 采样中间选中格（第 1 项「运镜」）内部区域像素亮度，校验高对比文字墨水存在
            let segStartX = width / 3 + 12
            let segEndX = (width * 2) / 3 - 12
            let startY = 8
            let endY = height - 8
            var contrastInkPixels = 0
            for y in startY..<endY {
                for x in segStartX..<segEndX {
                    let offset = (y * width + x) * 4
                    let r = Double(pixels[offset]) / 255.0
                    let g = Double(pixels[offset + 1]) / 255.0
                    let b = Double(pixels[offset + 2]) / 255.0
                    let lum = 0.299 * r + 0.587 * g + 0.114 * b
                    if expectDarkInk {
                        if lum < 0.55 { contrastInkPixels += 1 }
                    } else {
                        if lum > 0.72 { contrastInkPixels += 1 }
                    }
                }
            }
            #expect(
                contrastInkPixels >= 40,
                "外观 \(appearanceName.rawValue) 下选中格高对比墨水像素过少（\(contrastInkPixels)），疑似滑块遮挡文字"
            )
        }

        assertSelectedInkVisible(appearanceName: .aqua, expectDarkInk: true)
        assertSelectedInkVisible(appearanceName: .darkAqua, expectDarkInk: false)
    }

    @Test("录制准备切换全屏后同步覆盖层范围状态，退出准备自动复位且准备岛销毁无残留")
    func overlayRecordSetupScopeSyncsAndResetsCleanly() {
        _ = NSApplication.shared
        let view = OverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), displayID: 1)
        #expect(view.recordSetupScopeKind == nil)

        view.isRecordSetupActive = true
        view.recordSetupScopeKind = .region
        #expect(view.recordSetupScopeKind == .region)

        view.recordSetupScopeKind = .display
        #expect(view.recordSetupScopeKind == .display)

        // 退出录制准备必须自动清空范围状态，确保截图选框与遮罩无损恢复
        view.isRecordSetupActive = false
        #expect(view.recordSetupScopeKind == nil)

        // 验证准备面板切换范围与销毁时不会异常或遗留窗口
        let panel = RecordingSetupPanel()
        var reportedKinds: [RecordingScopeKind] = []
        panel.onKindChanged = { reportedKinds.append($0) }
        panel.show(
            near: CGRect(x: 100, y: 100, width: 640, height: 400),
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ],
            preferredIndex: 0
        )
        #expect(panel.selectedKind == .region)
        panel.selectScopeForDiagnostics(index: 1)
        #expect(panel.selectedKind == .display)
        #expect(reportedKinds.last == .display)
        panel.discard()
        #expect(!panel.isVisible)
    }

    @Test("准备面板支持注入窗口/应用快捷列表并在窗口/应用模式清晰反馈锁定状态")
    func setupPanelSupportsAvailableTargetsAndWindowAppStatusFeedback() {
        _ = NSApplication.shared
        let panel = RecordingSetupPanel()
        defer { panel.discard() }

        panel.show(
            near: CGRect(x: 100, y: 100, width: 640, height: 400),
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .window, title: "窗口"),
                RecordingSetupPanel.ScopeOption(kind: .application, title: "应用"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ],
            preferredIndex: 0
        )

        panel.setAvailableTargets(
            windows: [
                .init(id: "win:101", kind: .window, title: "设计稿", subtitle: "Figma · 1440 × 900")
            ],
            applications: [
                .init(id: "app:202:1", kind: .application, title: "Safari", subtitle: "2 个窗口 · 仅录此应用（屏蔽其他）")
            ]
        )

        // 切至应用模式，未锁定前禁用开始录制；锁定后明确提示「仅录此应用全部窗口」并启用录制
        panel.selectScopeForDiagnostics(index: 2)
        #expect(panel.selectedKind == .application)
        #expect(!panel.startEnabledForDiagnostics)

        panel.setTarget(kind: .application, title: "Safari", targetID: "app:202:1")
        #expect(panel.startEnabledForDiagnostics)
        #expect(panel.statusTextForDiagnostics.contains("Safari"))
        #expect(panel.contentClearanceForDiagnostics >= 0)
    }

    @Test("演播室 ViewModel 调节画布/光标/摄像头/音量时不无谓重建镜头物理引擎")
    func studioViewModelPreservesCameraEngineAcrossVisualStyleEdits() {
        let telemetry = RecordingTelemetry(
            duration: 20.0,
            frameWidth: 1920,
            frameHeight: 1080,
            clicks: [RecordedClickEvent(time: 4.0, position: NormalizedPoint(x: 0.4, y: 0.5))]
        )
        let project = RecordingStudioProject(sourceVideoPath: "/tmp/perf-cache.mp4", telemetry: telemetry)
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        var audioMixCallbackCount = 0
        vm.onAudioMixChanged = { audioMixCallbackCount += 1 }

        // 首次构建镜头引擎
        _ = vm.cameraEngine
        #expect(vm.engineRebuildCountForTesting == 1)

        // 连续调节画布、光标、摄像头纯视觉属性（镜像）与音量：绝不可重建镜头引擎！
        vm.updateCanvas({ $0.cornerRadius = 24; $0.paddingRatio = 0.12 }, recordUndo: false)
        vm.updateCursor({ $0.sizeScale = 1.5 }, recordUndo: false)
        vm.updateCameraOverlay({ $0.isMirrored = false }, recordUndo: false)
        _ = vm.cameraEngine
        #expect(vm.engineRebuildCountForTesting == 1, "调整纯视觉样式不应触发 RecordingCameraEngine 重建")
        #expect(audioMixCallbackCount == 0, "调整画布样式不应触发播放器音频重混")

        vm.updateAudioMix({ $0.systemVolume = 0.6 }, recordUndo: false)
        _ = vm.cameraEngine
        #expect(vm.engineRebuildCountForTesting == 1)
        #expect(audioMixCallbackCount == 1)

        // 真正修改跟镜柔和度时才重建镜头引擎
        vm.setCameraFollowSmoothing(0.9, recordUndo: false)
        _ = vm.cameraEngine
        #expect(vm.engineRebuildCountForTesting == 2)
    }

    @Test("录制准备浮岛外圈阴影衰减留白充足，窗口四条外边缘零阴影硬切边框且鼠标穿透")
    func setupPanelShadowHasNoClippedWindowBorder() {
        _ = NSApplication.shared
        let panel = RecordingSetupPanel()
        defer { panel.discard() }

        panel.show(
            near: CGRect(x: 200, y: 200, width: 800, height: 600),
            options: [
                RecordingSetupPanel.ScopeOption(kind: .region, title: "区域"),
                RecordingSetupPanel.ScopeOption(kind: .display, title: "全屏")
            ]
        )
        guard let contentView = panel.contentViewForTesting else {
            Issue.record("准备面板缺少 contentView")
            return
        }
        contentView.layoutSubtreeIfNeeded()
        // 落在 28pt 透明阴影外沿的点击必须穿透返回 nil，避免阻挡周围界面
        #expect(contentView.hitTest(NSPoint(x: 4, y: 4)) == nil)
        #expect(contentView.hitTest(NSPoint(x: contentView.bounds.width - 4, y: contentView.bounds.height - 4)) == nil)

        // 渲染图层并校验窗口最外圈四条边界 alpha 衰减至近零（无硬切阴影边框）
        let w = Int(contentView.bounds.width.rounded())
        let h = Int(contentView.bounds.height.rounded())
        #expect(w > 380 && h > 200)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("无法构造位图上下文")
            return
        }
        contentView.layer?.render(in: ctx)

        var maxBorderAlpha: UInt8 = 0
        for x in 0..<w {
            maxBorderAlpha = max(maxBorderAlpha, pixels[x * 4 + 3])
            maxBorderAlpha = max(maxBorderAlpha, pixels[((h - 1) * w + x) * 4 + 3])
        }
        for y in 0..<h {
            maxBorderAlpha = max(maxBorderAlpha, pixels[(y * w) * 4 + 3])
            maxBorderAlpha = max(maxBorderAlpha, pixels[(y * w + (w - 1)) * 4 + 3])
        }
        #expect(maxBorderAlpha <= 4, "准备岛窗口外缘仍有可见阴影硬切边（alpha=\(maxBorderAlpha)）")
    }

    @Test("演播室撤销事务将画布连续拖拽与滑块拖动各合并为 1 步，且全部撤销后零残留 100% 还原初始状态")
    func studioUndoTransactionsRestoreInitialStateWithZeroResidue() {
        let initialZoom = ZoomSegment(startTime: 1.0, endTime: 5.0, scale: 1.85, focusMode: .followCursor, isAutoGenerated: true)
        let telemetry = RecordingTelemetry(duration: 12.0, frameWidth: 1920, frameHeight: 1080)
        let initialProject = RecordingStudioProject(
            sourceVideoPath: "/tmp/undo-demo.mp4",
            telemetry: telemetry,
            zoomSegments: [initialZoom],
            canvas: StudioCanvasStyle(background: .gradient(.liquidSilver), paddingRatio: 0.06, cornerRadius: 18)
        )
        let vm = RecordingStudioViewModel(project: initialProject, sidecarURL: nil)
        defer { vm.discard() }
        vm.setCurrentSourceTime(2.5, notify: false)

        // 操作 1：切换背景为「无」
        vm.updateCanvas { $0.background = .none }
        #expect(vm.project.canvas.background == .none)

        // 空点击事务（只按下没拖动）：绝不能产生幽灵撤销步
        vm.beginUndoTransaction()
        vm.endUndoTransaction()

        // 操作 2：模拟在预览画布上连续拖拽手动定点 50 个像素点（旧版会瞬间挤爆 24 步栈丢掉初始壁纸！）
        vm.beginUndoTransaction()
        for step in 1...50 {
            let frac = Double(step) / 60.0
            vm.setManualFocusPointOnCanvas(NormalizedPoint(x: 0.1 + frac * 0.7, y: 0.2 + frac * 0.5), recordUndo: false)
        }
        vm.endUndoTransaction()
        #expect(vm.project.zoomSegments[0].focusMode != .followCursor)

        // 操作 3：模拟拖动圆角滑块 20 次
        vm.beginUndoTransaction()
        for r in 19...38 {
            vm.updateCanvas({ $0.cornerRadius = Double(r) }, recordUndo: false)
        }
        vm.endUndoTransaction()
        #expect(vm.project.canvas.cornerRadius == 38)

        // 精确 3 次撤销即可 100% 还原至初始工程，绝无残留手动定点或残留壁纸变更！
        vm.undo() // 撤回圆角
        #expect(vm.project.canvas.cornerRadius == 18)
        #expect(vm.project.zoomSegments[0].focusMode != .followCursor)

        vm.undo() // 1 步撤回整个 50 次拖拽，完整恢复为自动跟随！
        #expect(vm.project.zoomSegments[0].focusMode == .followCursor)
        #expect(vm.project.canvas.background == .none)

        vm.undo() // 撤回壁纸变更，100% 回到最初云雾钛银状态
        #expect(vm.project == initialProject)
        #expect(!vm.canUndo)
        #expect(vm.canRedo)

        // 连续 3 次重做也可精确回到最新态
        vm.redo()
        vm.redo()
        vm.redo()
        #expect(vm.project.canvas.cornerRadius == 38)
        #expect(vm.project.canvas.background == .none)
        #expect(vm.project.zoomSegments[0].focusMode != .followCursor)
        #expect(!vm.canRedo)
    }

    @Test("演播室右侧检查器底部导出坞按钮撑满宽度，另存为按钮固定 36pt 贴右与上方控件严格齐平")
    func studioInspectorExportFooterButtonsFillWidthAndAlignTrailing() {
        _ = NSApplication.shared
        let telemetry = RecordingTelemetry(duration: 8.0, frameWidth: 1920, frameHeight: 1080)
        let project = RecordingStudioProject(sourceVideoPath: "/tmp/layout-demo.mp4", telemetry: telemetry)
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        let inspector = StudioInspectorView(viewModel: vm)
        inspector.frame = NSRect(x: 0, y: 0, width: 300, height: 680)
        let metrics = inspector.exportFooterLayoutMetricsForTesting

        #expect(metrics.formatWidth > 260, "格式切换器应铺满 300pt 侧栏减去左右 14pt 边距")
        #expect(abs(metrics.saveAsWidth - 36) <= 1.0, "另存为图标按钮应固定 36pt 宽")
        #expect(metrics.exportWidth > 215, "主导出按钮应自动撑满左侧全部剩余宽度，实测=\(metrics.exportWidth)")
        #expect(metrics.trailingDelta <= 1.0, "底部导出坞右侧应与上方格式栏严丝合缝右对齐，偏差=\(metrics.trailingDelta)")
    }

    @Test("进入录屏准备态后覆盖层光标复位为箭头，滚轮缩放与演播室主讲片段支持无损撤销")
    func recordSetupResetsArrowCursorAndCameraSpotlightSupportsUndo() {
        _ = NSApplication.shared

        // 1. 验证进入录屏准备态与退出窗口目标选取后，系统指针复位为箭头而非十字准星
        let overlayView = OverlayView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), displayID: CGMainDisplayID())
        NSCursor.crosshair.set()
        overlayView.isRecordSetupActive = true
        #expect(NSCursor.current == NSCursor.arrow)

        overlayView.beginRecordingTargetPick(.window)
        #expect(NSCursor.current == NSCursor.crosshair)
        overlayView.endRecordingTargetPick()
        #expect(NSCursor.current == NSCursor.arrow)

        // 2. 验证实时气泡滚轮无级缩放与主讲切换回调
        let bubble = CameraPreviewBubbleController()
        var spotlightLog: [Bool] = []
        bubble.onSpotlightChanged = { spotlightLog.append($0) }
        bubble.adjustSizeByScrollDelta(10)
        #expect(bubble.currentStudioOverlayStyle.sizeRatio > 0.22)
        bubble.toggleSpotlight()
        #expect(bubble.isSpotlightActive)
        bubble.toggleSpotlight()
        #expect(!bubble.isSpotlightActive)
        #expect(spotlightLog == [true, false])
        bubble.dismissAndStopCamera()

        // 3. 验证演播室 ViewModel 添加/清除主讲聚焦段可完整撤销与重做
        let telemetry = RecordingTelemetry(duration: 15.0, frameWidth: 1920, frameHeight: 1080)
        let project = RecordingStudioProject(sourceVideoPath: "/tmp/spot-vm.mp4", telemetry: telemetry)
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        vm.setCurrentSourceTime(4.0, notify: false)
        vm.addCameraSpotlightSegment()
        #expect(vm.project.cameraSpotlightRanges.count == 1)
        #expect(abs(vm.project.cameraSpotlightRanges[0].start - 4.0) < 0.01)

        vm.clearCameraSpotlightSegments()
        #expect(vm.project.cameraSpotlightRanges.isEmpty)

        vm.undo()
        #expect(vm.project.cameraSpotlightRanges.count == 1)
        vm.undo()
        #expect(vm.project.cameraSpotlightRanges.isEmpty)
        #expect(!vm.canUndo)
    }

    @Test("摄像头气泡偏好持久化记忆且局部变速段、主讲段编辑与导出复制状态全链路闭环")
    func cameraBubblePreferencesPersistAndSpeedSegmentsSupportUndo() {
        _ = NSApplication.shared

        // 1. 独立 UserDefaults suite 验证摄像头气泡形状、尺寸与滚轮高度跨实例记忆
        let suiteName = "com.anshot.test.camera-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RecordingPreferencesStore(defaults: defaults)

        let b1 = CameraPreviewBubbleController(preferences: store)
        b1.toggleShape()          // .roundedRect
        b1.cycleSize()            // tier 2
        b1.adjustSizeByScrollDelta(6) // 自定义高度
        let expectedRatio = b1.currentStudioOverlayStyle.sizeRatio
        b1.dismissAndStopCamera()

        let b2 = CameraPreviewBubbleController(preferences: store)
        #expect(b2.shape == .roundedRect)
        #expect(b2.sizeTierIndex == 2)
        #expect(abs(b2.currentStudioOverlayStyle.sizeRatio - expectedRatio) < 0.01)
        b2.dismissAndStopCamera()

        // 2. 验证演播室 ViewModel 局部变速段增/调/换倍速/删与无损撤销 + 导出产物记录
        let telemetry = RecordingTelemetry(duration: 12.0, frameWidth: 1920, frameHeight: 1080)
        let project = RecordingStudioProject(sourceVideoPath: "/tmp/speed-vm.mp4", telemetry: telemetry)
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        vm.setCurrentSourceTime(2.0, notify: false)
        let seg = vm.addSpeedSegment()
        #expect(seg != nil)
        #expect(vm.project.speedSegments.count == 1)
        #expect(vm.project.speedSegments[0].rate == 2.0)

        vm.cycleSpeedSegmentRate(id: seg!.id)
        #expect(vm.project.speedSegments[0].rate == 4.0)
        #expect(vm.timelineMap.outputDuration < 11.0)

        vm.removeSpeedSegment(id: seg!.id)
        #expect(vm.project.speedSegments.isEmpty)

        vm.undo() // 恢复 4× 段
        #expect(vm.project.speedSegments.count == 1 && vm.project.speedSegments[0].rate == 4.0)
        vm.undo() // 回到 2× 段
        #expect(vm.project.speedSegments[0].rate == 2.0)
        vm.undo() // 回到无变速初始态
        #expect(vm.project.speedSegments.isEmpty && !vm.canUndo)

        // 导出完成后记录最新成品路径供一键复制剪贴板
        let exported = URL(fileURLWithPath: "/tmp/fake-export.mp4")
        vm.markExportCompleted(url: exported)
        #expect(vm.lastExportedURL == exported)
    }

    @Test("演播室切换圆角矩形摄像头保持启用态并同步重建避让引擎，且声音面板换行提示不撑爆宽度")
    func inspectorCameraShapeSwitchAndWrappingHintsStayStable() {
        _ = NSApplication.shared
        let tempCam = FileManager.default.temporaryDirectory.appendingPathComponent("fake-cam-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: tempCam.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tempCam) }

        let telemetry = RecordingTelemetry(
            duration: 10.0,
            frameWidth: 1920,
            frameHeight: 1080,
            hasSystemAudio: true,
            hasMicrophone: true
        )
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/fake-main.mp4",
            cameraVideoPath: tempCam.path,
            telemetry: telemetry,
            cameraOverlay: StudioCameraOverlayStyle(isEnabled: true, corner: .bottomRight, shape: .circle, sizeRatio: 0.22)
        )
        let vm = RecordingStudioViewModel(project: project, sidecarURL: nil)
        defer { vm.discard() }

        let engineBefore = vm.cameraEngine
        vm.updateCameraOverlay { $0.shape = .roundedRect }
        #expect(vm.project.cameraOverlay.isEnabled == true)
        #expect(vm.project.cameraOverlay.shape == .roundedRect)
        // 切换 1:1 圆形 ↔ 4:3 圆角矩形必须重建运镜引擎以同步光标靠近避让热区宽度
        #expect(vm.cameraEngine !== engineBefore)

        // 切到镜头页与声音页分别检验四页 Tab 切换、换行提示不撑爆宽度、无背景禁用柔影与 GIF 隐藏帧率下拉
        vm.setActiveTab(.camera)
        let inspector = StudioInspectorView(viewModel: vm)
        inspector.frame = NSRect(x: 0, y: 0, width: 304, height: 760)
        inspector.layoutSubtreeIfNeeded()
        let cameraMetrics = inspector.exportFooterLayoutMetricsForTesting
        #expect(cameraMetrics.trailingDelta <= 2.0, "镜头页不应撑爆检查器宽度，实测尾差=\(cameraMetrics.trailingDelta)")
        #expect(inspector.uxStateMetricsForTesting.tabCount == 4)
        #expect(!inspector.uxStateMetricsForTesting.isCameraControlsHidden)

        vm.setActiveTab(.audio)
        inspector.syncFromModel()
        inspector.layoutSubtreeIfNeeded()
        let audioMetrics = inspector.exportFooterLayoutMetricsForTesting
        #expect(audioMetrics.trailingDelta <= 2.0, "声音页不应撑爆检查器宽度，实测尾差=\(audioMetrics.trailingDelta)")

        // 无背景时「悬浮柔影」必须联动禁用，避免无效死滑块误导用户
        vm.updateCanvas { $0.background = .none }
        inspector.syncFromModel()
        #expect(!inspector.uxStateMetricsForTesting.isShadowEnabled)

        // 选中 GIF 动图时隐藏无效的 60/30 fps 帧率下拉框
        vm.exportFormatIndex = 2
        inspector.syncFromModel()
        #expect(inspector.uxStateMetricsForTesting.isFpsDropdownHidden)

        // 关闭摄像头开关后，下方气泡子控件自动折叠隐藏
        vm.updateCameraOverlay { $0.isEnabled = false }
        inspector.syncFromModel()
        #expect(inspector.uxStateMetricsForTesting.isCameraControlsHidden)

        // 验证最小窗宽（980 - 304 = 676pt）+ 最长状态徽章 + 显示「还原」按钮时，时间轴工具栏左右零重叠
        let timeline = StudioTimelineView(frame: NSRect(x: 0, y: 0, width: 676, height: 182))
        vm.setTrimRange(start: 1.0, end: 9.0, recordUndo: false)
        timeline.update(
            project: vm.project,
            timeline: vm.timelineMap,
            currentSourceTime: 2.0,
            selectedZoomID: nil,
            isPlaying: true,
            playbackRate: 1.5,
            evaluatedZoomScale: 1.8,
            activeFocusIsFixed: false,
            activeSpotlight: true,
            activeSpeedRate: 2.0
        )
        #expect(timeline.toolbarHorizontalGapForTesting >= 6.0, "最小窗宽下时间轴左右工具栏不得重叠，实测间距=\(timeline.toolbarHorizontalGapForTesting)")

        // 验证整个演播室窗口内全屏有且仅有 1 个主导出按钮（彻底杜绝顶栏与检查器双导出按钮打架）
        let controller = RecordingStudioWindowController(project: project, sidecarURL: nil)
        controller.show()
        defer { controller.discard() }
        func collectPrimaryExportButtons(in view: NSView) -> [StudioPillButton] {
            var found: [StudioPillButton] = []
            if let btn = view as? StudioPillButton,
               btn.displayTitle.contains("导出") {
                found.append(btn)
            }
            for sub in view.subviews {
                found.append(contentsOf: collectPrimaryExportButtons(in: sub))
            }
            return found
        }
        let exportButtons = controller.window?.contentView.map(collectPrimaryExportButtons(in:)) ?? []
        #expect(exportButtons.count == 1, "演播室窗口全屏应仅存在 1 个导出主按钮，实测=\(exportButtons.count)")
    }
}
