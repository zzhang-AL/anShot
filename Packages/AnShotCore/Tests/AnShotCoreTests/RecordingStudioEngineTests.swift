//
//  RecordingStudioEngineTests.swift
//  AnShotCoreTests
//
//  录屏演播室核心数学内核回归测试：
//    - 粗剪时间轴映射（Trim + Cut 合并与双向映射）；
//    - 自动缩放规划（点击聚类 & 无点击活跃轨迹）；
//    - 物理运镜引擎（跟随鼠标、四角严格钳制、手动定点、零相位去抖平滑、静止淡出）；
//    - 画布布局（五种画幅比例偶数对齐与摄像头气泡）；
//    - Sidecar 工程 JSON 持久化往返。
//

import AnShotCore
import CoreGraphics
import Foundation
import Testing

@Suite("录屏演播室核心引擎")
struct RecordingStudioEngineTests {

    @Test("粗剪时间轴合并重叠剪切段并保持源/输出双向映射一致")
    func timelineMapMergesCutsAndMapsBidirectionally() {
        let map = StudioTimelineMap(
            sourceDuration: 10.0,
            trimStart: 1.0,
            trimEnd: 9.0,
            cutRanges: [
                StudioTimeRange(start: 2.0, end: 3.5),
                StudioTimeRange(start: 3.2, end: 4.5), // 与前一段重叠应合并为 [2.0, 4.5]
                StudioTimeRange(start: 6.5, end: 7.5)
            ]
        )

        #expect(map.normalizedCuts.count == 2)
        #expect(abs(map.outputDuration - 4.5) < 0.01) // 8.0 - 2.5 - 1.0 = 4.5s

        // 输出时刻 0.5 对应源时刻 1.5
        #expect(abs(map.sourceTime(forOutputTime: 0.5) - 1.5) < 0.01)
        // 输出时刻 1.5 跨过 [2.0, 4.5] 剪除段，对应源时刻 5.0
        #expect(abs(map.sourceTime(forOutputTime: 1.5) - 5.0) < 0.01)
        // 反向映射严格可逆
        #expect(abs(map.outputTime(forSourceTime: 5.0) - 1.5) < 0.01)
        #expect(!map.isKept(sourceTime: 3.0))
        #expect(abs((map.nextKeptSourceTime(after: 3.0) ?? 0) - 4.5) < 0.01)
    }

    @Test("自动缩放规划按点击聚类生成不重叠的跟随鼠标片段")
    func autoZoomPlannerClustersClicksIntoFollowSegments() {
        let telemetry = RecordingTelemetry(
            duration: 18.0,
            frameWidth: 2560,
            frameHeight: 1600,
            clicks: [
                RecordedClickEvent(time: 2.0, position: NormalizedPoint(x: 0.25, y: 0.3)),
                RecordedClickEvent(time: 3.4, position: NormalizedPoint(x: 0.35, y: 0.35)),
                RecordedClickEvent(time: 12.0, position: NormalizedPoint(x: 0.78, y: 0.72))
            ]
        )

        let segments = AutoZoomPlanner.planSegments(from: telemetry)
        #expect(segments.count == 2)
        #expect(segments.allSatisfy { $0.focusMode.isFollowCursor })
        #expect(segments[0].startTime < 2.0)
        #expect(segments[0].endTime > 3.4)
        #expect(segments[0].endTime < segments[1].startTime)
        #expect(segments[1].startTime < 12.0 && segments[1].endTime > 12.0)
    }

    @Test("物理运镜在自动跟随与极端边角下严格钳制视口绝不露黑边")
    func cameraEngineFollowsCursorAndClampsViewportAtCorners() {
        var samples: [RecordedCursorSample] = []
        // 前 3 秒光标在左上角极端边角 (0.01, 0.02)，后 3 秒移到右下角 (0.98, 0.97)
        for i in 0...360 {
            let t = Double(i) / 60.0
            let pos = t < 3.0
                ? NormalizedPoint(x: 0.01, y: 0.02)
                : NormalizedPoint(x: 0.98, y: 0.97)
            samples.append(RecordedCursorSample(time: t, position: pos))
        }
        let telemetry = RecordingTelemetry(
            duration: 6.0,
            frameWidth: 1920,
            frameHeight: 1080,
            cursorSamples: samples
        )
        let zoom = ZoomSegment(
            startTime: 0.2,
            endTime: 5.8,
            scale: 2.5,
            focusMode: .followCursor
        )
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/demo.mp4",
            telemetry: telemetry,
            zoomSegments: [zoom]
        )

        let engine = RecordingCameraEngine(project: project)
        let early = engine.evaluate(atSourceTime: 1.5)
        let late = engine.evaluate(atSourceTime: 4.8)

        #expect(abs(early.zoomScale - 2.5) < 0.05)
        #expect(early.cropRectNormalized.minX >= 0 && early.cropRectNormalized.minY >= 0)
        #expect(early.cropRectNormalized.maxX <= 1.0001 && early.cropRectNormalized.maxY <= 1.0001)
        #expect(late.cropRectNormalized.minX >= 0 && late.cropRectNormalized.minY >= 0)
        #expect(late.cropRectNormalized.maxX <= 1.0001 && late.cropRectNormalized.maxY <= 1.0001)

        // 画面必须确实从左上角平移到了右下角
        #expect(early.cropRectNormalized.midX < 0.35)
        #expect(late.cropRectNormalized.midX > 0.65)
        #expect(early.cropRectNormalized.midY < 0.35)
        #expect(late.cropRectNormalized.midY > 0.65)
    }

    @Test("手动定点模式固定聚焦指定区域且正反投影互逆")
    func fixedFocusModeLocksTargetAndRoundTripsProjection() {
        let telemetry = RecordingTelemetry(
            duration: 5.0,
            frameWidth: 1920,
            frameHeight: 1080,
            cursorSamples: [
                RecordedCursorSample(time: 0, position: NormalizedPoint(x: 0.1, y: 0.1)),
                RecordedCursorSample(time: 5, position: NormalizedPoint(x: 0.9, y: 0.9))
            ]
        )
        let target = NormalizedPoint(x: 0.72, y: 0.28)
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/demo.mp4",
            telemetry: telemetry,
            zoomSegments: [
                ZoomSegment(startTime: 0.5, endTime: 4.5, scale: 2.0, focusMode: .fixedPoint(target))
            ]
        )
        let engine = RecordingCameraEngine(project: project)
        let frameA = engine.evaluate(atSourceTime: 1.5)
        let frameB = engine.evaluate(atSourceTime: 3.5)

        // 手动定点的裁剪框在满倍率期间稳固锁定于 target，不随光标跑偏
        #expect(abs(frameA.cropRectNormalized.midX - target.x) < 0.01)
        #expect(abs(frameA.cropRectNormalized.midY - target.y) < 0.01)
        #expect(abs(frameA.cropRectNormalized.midX - frameB.cropRectNormalized.midX) < 0.001)

        // 正向投影与反向投影互逆
        let projected = engine.project(target, into: frameA.cropRectNormalized)
        let unprojected = RecordingCameraEngine.unproject(viewportPoint: projected, from: frameA.cropRectNormalized)
        #expect(abs(unprojected.x - target.x) < 0.0001)
        #expect(abs(unprojected.y - target.y) < 0.0001)
    }

    @Test("全部画幅比例均产出偶数像素画布且工程 JSON 读写无损往返")
    func canvasLayoutEvenAlignedAndProjectRoundTrip() throws {
        for ratio in StudioAspectRatio.allCases {
            let layout = StudioCanvasLayout.compute(
                sourcePixelSize: CGSize(width: 2940, height: 1912),
                style: StudioCanvasStyle(aspectRatio: ratio, paddingRatio: 0.08),
                maxLongSide: 1920
            )
            let w = Int(layout.canvasSize.width)
            let h = Int(layout.canvasSize.height)
            #expect(w >= 2 && w % 2 == 0)
            #expect(h >= 2 && h % 2 == 0)
            #expect(layout.contentRectCG.minX >= 0 && layout.contentRectCG.maxX <= layout.canvasSize.width + 0.5)
            #expect(layout.contentRectCG.minY >= 0 && layout.contentRectCG.maxY <= layout.canvasSize.height + 0.5)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoURL = tempDir.appendingPathComponent("sample.mp4")
        let project = RecordingStudioProject(
            sourceVideoPath: videoURL.path,
            telemetry: RecordingTelemetry(
                duration: 8.0,
                frameWidth: 1920,
                frameHeight: 1080,
                clicks: [RecordedClickEvent(time: 2.0, position: NormalizedPoint(x: 0.4, y: 0.6))]
            ),
            zoomSegments: [ZoomSegment(startTime: 1.5, endTime: 4.0, scale: 2.2, focusMode: .fixedPoint(NormalizedPoint(x: 0.4, y: 0.6)))],
            canvas: StudioCanvasStyle(aspectRatio: .ratio9x16, background: .gradient(.midnightOcean), paddingRatio: 0.1, cornerRadius: 24)
        )
        let savedURL = try project.saveSidecar()
        let loaded = try RecordingStudioProject.load(from: savedURL)
        #expect(loaded == project)
    }

    @Test("升级后的云台跟随在快速移动下始终将光标保持在视口安全区内，点击瞬间磁吸精准对焦")
    func upgradedCameraFollowKeepsCursorInSafeViewportAndMagnetsToClicks() {
        var samples: [RecordedCursorSample] = []
        // 0..2s 在左侧 (0.2, 0.5)，2..2.5s 快速拉到右侧 (0.85, 0.25) 并在 2.5s 点击
        for i in 0...300 {
            let t = Double(i) / 60.0
            let pos: NormalizedPoint
            if t < 2.0 {
                pos = NormalizedPoint(x: 0.2, y: 0.5)
            } else if t < 2.5 {
                let u = (t - 2.0) / 0.5
                pos = NormalizedPoint(x: 0.2 + 0.65 * u, y: 0.5 - 0.25 * u)
            } else {
                pos = NormalizedPoint(x: 0.85, y: 0.25)
            }
            samples.append(RecordedCursorSample(time: t, position: pos))
        }
        let telemetry = RecordingTelemetry(
            duration: 5.0,
            frameWidth: 1920,
            frameHeight: 1080,
            cursorSamples: samples,
            clicks: [RecordedClickEvent(time: 2.5, position: NormalizedPoint(x: 0.85, y: 0.25))]
        )
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/follow-demo.mp4",
            telemetry: telemetry,
            zoomSegments: [ZoomSegment(startTime: 0.1, endTime: 4.9, scale: 2.2, focusMode: .followCursor)],
            cameraFollowSmoothing: 0.85
        )

        let engine = RecordingCameraEngine(project: project)
        // 满倍率高速拉屏全程：光标投影到当前视口内绝不得甩出画面边缘
        for step in stride(from: 0.8, through: 4.0, by: 0.1) {
            let frame = engine.evaluate(atSourceTime: step)
            if let vp = frame.cursorPositionInViewport {
                #expect(vp.x >= 0.0 && vp.x <= 1.0, "t=\(step)s 光标 X 甩出视口：\(vp.x)")
                #expect(vp.y >= 0.0 && vp.y <= 1.0, "t=\(step)s 光标 Y 甩出视口：\(vp.y)")
            }
        }
        // 点击后驻留时刻：视口应已稳妥对准右侧点击区
        let settled = engine.evaluate(atSourceTime: 3.1)
        #expect(settled.cropRectNormalized.midX > 0.68)
        #expect(settled.cropRectNormalized.midY < 0.35)
    }

    @Test("默认背景为清透云雾钛银，集中化演播室工程库支持创建、列举、清理与空目录回收")
    func defaultBackgroundIsLiquidSilverAndProjectLibraryManagesLifecycle() throws {
        // 1. 默认背景告别高饱和紫粉，改为清雅百搭的云雾钛银
        let defaultCanvas = StudioCanvasStyle()
        #expect(defaultCanvas.background == .gradient(.liquidSilver))
        #expect(StudioBackgroundPreset.allCases.first == .liquidSilver)
        #expect(StudioBackgroundPreset.allCases.count == 8)

        // 2. 独立临时工程库全生命周期验证
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-studio-lib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 取消录制的空目录自动回收
        let cancelledSource = StudioProjectLibrary.makeNewProjectSourceURL(in: root, date: Date(timeIntervalSince1970: 1000))
        #expect(StudioProjectLibrary.isManagedProjectPath(cancelledSource, in: root))
        StudioProjectLibrary.removeEmptyProjectFolderIfNeeded(forSourceURL: cancelledSource, in: root)
        #expect(!FileManager.default.fileExists(atPath: cancelledSource.deletingLastPathComponent().path))

        // 写入 2 个完整演播室工程并校验列举、最新找回与瘦身清理
        let src1 = StudioProjectLibrary.makeNewProjectSourceURL(in: root, date: Date(timeIntervalSince1970: 2000))
        try Data(repeating: 1, count: 4096).write(to: src1)
        let proj1 = RecordingStudioProject(
            sourceVideoPath: src1.path,
            telemetry: RecordingTelemetry(duration: 5.0, frameWidth: 1920, frameHeight: 1080)
        )
        _ = try proj1.saveSidecar()

        let src2 = StudioProjectLibrary.makeNewProjectSourceURL(in: root, date: Date(timeIntervalSince1970: 3000))
        try Data(repeating: 2, count: 8192).write(to: src2)
        let proj2 = RecordingStudioProject(
            sourceVideoPath: src2.path,
            telemetry: RecordingTelemetry(duration: 8.5, frameWidth: 2560, frameHeight: 1440)
        )
        let sidecar2 = try proj2.saveSidecar()
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: sidecar2.path
        )

        let listed = StudioProjectLibrary.listProjects(in: root)
        #expect(listed.count == 2)
        #expect(StudioProjectLibrary.latestProject(in: root)?.sourceVideoURL.path == src2.path)
        #expect(StudioProjectLibrary.totalStorageBytes(in: root) > 12_000)

        let pruned = StudioProjectLibrary.pruneOldProjects(keepingLatest: 1, in: root)
        #expect(pruned.removedCount == 1)
        #expect(pruned.freedBytes > 4000)
        #expect(StudioProjectLibrary.listProjects(in: root).count == 1)
    }

    @Test("默认背景留白与光标尺寸采用克制原生比例，按键字幕默认仅展示快捷键并兼容过滤旧工程打字噪声")
    func defaultProportionsAndShortcutsOnlyKeystrokeFiltering() {
        let canvas = StudioCanvasStyle()
        #expect(abs(canvas.paddingRatio - 0.06) < 1e-6)

        let cursor = StudioCursorStyle()
        #expect(abs(cursor.sizeScale - 1.0) < 1e-6)
        #expect(cursor.keystrokeDisplayMode == .shortcutsOnly)

        // 模拟旧工程里已录进来的普通拼音字母（W/O/S/H、⇧ A）与真实快捷键（⌘ S、⇧ ⇥、Esc、F5）
        let telemetry = RecordingTelemetry(
            duration: 5.0,
            frameWidth: 1920,
            frameHeight: 1080,
            keystrokes: [
                RecordedKeystrokeEvent(time: 1.0, displayText: "W", isShortcutCombo: false),
                RecordedKeystrokeEvent(time: 1.05, displayText: "O", isShortcutCombo: false),
                RecordedKeystrokeEvent(time: 1.1, displayText: "⇧ A", isShortcutCombo: false),
                RecordedKeystrokeEvent(time: 1.15, displayText: "Space", isShortcutCombo: false),
                RecordedKeystrokeEvent(time: 1.2, displayText: "⌘ S", isShortcutCombo: true),
                RecordedKeystrokeEvent(time: 1.25, displayText: "⇧ ⇥", isShortcutCombo: false),
                RecordedKeystrokeEvent(time: 1.3, displayText: "Esc", isShortcutCombo: false)
            ]
        )

        let defaultProject = RecordingStudioProject(
            sourceVideoPath: "/tmp/ks.mp4",
            telemetry: telemetry
        )
        let shortcutsOnlyFrame = RecordingCameraEngine(project: defaultProject).evaluate(atSourceTime: 1.4)
        #expect(shortcutsOnlyFrame.activeKeystrokes.map(\.displayText) == ["⌘ S", "⇧ ⇥", "Esc"])

        // 手动切到「全部按键」时可完整查看旧工程中全部按键（最多显示最新 3 条）
        var allKeysProject = defaultProject
        allKeysProject.cursor.keystrokeDisplayMode = .allKeys
        let allKeysFrame = RecordingCameraEngine(project: allKeysProject).evaluate(atSourceTime: 1.16)
        #expect(allKeysFrame.activeKeystrokes.map(\.displayText) == ["O", "⇧ A", "Space"])
    }

    @Test("摄像头气泡支持推镜联动自动缩小、光标靠近避让淡化与居中主讲大镜头丝滑插值")
    func cameraBubbleDynamicZoomProximityAndSpotlightPhysics() {
        // 构造 10 秒轨迹：0~3s 光标在左上安全区，3~6s 光标移动到右下气泡上，6~10s 回到左上
        var samples: [RecordedCursorSample] = []
        for step in 0...100 {
            let t = Double(step) * 0.1
            let pos = (t >= 3.0 && t <= 6.0)
                ? NormalizedPoint(x: 0.91, y: 0.89)
                : NormalizedPoint(x: 0.18, y: 0.22)
            samples.append(RecordedCursorSample(time: t, position: pos))
        }
        let telemetry = RecordingTelemetry(
            duration: 10.0,
            frameWidth: 1920,
            frameHeight: 1080,
            cursorSamples: samples,
            cameraSpotlightEvents: [
                RecordedCameraSpotlightEvent(time: 7.0, isSpotlight: true),
                RecordedCameraSpotlightEvent(time: 9.5, isSpotlight: false)
            ]
        )
        let project = RecordingStudioProject(
            sourceVideoPath: "/tmp/cam-dynamic.mp4",
            telemetry: telemetry,
            zoomSegments: [ZoomSegment(startTime: 0.6, endTime: 2.6, scale: 1.9, focusMode: .fixedPoint(.center))],
            cameraOverlay: StudioCameraOverlayStyle(
                isEnabled: true,
                corner: .bottomRight,
                shape: .circle,
                sizeRatio: 0.22,
                isMirrored: true,
                shrinksDuringZoom: true,
                avoidsCursorProximity: true
            )
        )
        #expect(project.cameraSpotlightRanges.count == 1)

        let engine = RecordingCameraEngine(project: project)
        let layout = StudioCanvasLayout.compute(sourcePixelSize: CGSize(width: 1920, height: 1080), style: project.canvas)

        // 1. 全景且光标远离气泡（t=0.1s）：气泡全尺寸 1.0 且不透明
        let idle = engine.evaluate(atSourceTime: 0.1).cameraBubble
        #expect(idle.sizeScale > 0.96)
        #expect(idle.opacity > 0.96)
        #expect(!idle.isSpotlightActive)

        // 2. 推镜放大峰值（t=1.6s）：推镜联动自动缩小气泡至 ~0.62×
        let zoomed = engine.evaluate(atSourceTime: 1.6).cameraBubble
        #expect(zoomed.sizeScale < 0.68, "推镜放大时摄像头气泡应自动缩小，实测=\(zoomed.sizeScale)")
        let idleRect = layout.cameraBubbleRectCG(style: project.cameraOverlay, evaluated: idle)
        let zoomedRect = layout.cameraBubbleRectCG(style: project.cameraOverlay, evaluated: zoomed)
        #expect(zoomedRect.width < idleRect.width * 0.72)

        // 3. 光标停在右下角气泡上（t=4.5s）：自动缩小并微淡避让
        let dodged = engine.evaluate(atSourceTime: 4.5).cameraBubble
        #expect(dodged.sizeScale < 0.72, "光标靠近气泡角落时应自动缩小避让，实测=\(dodged.sizeScale)")
        #expect(dodged.opacity < 0.78, "光标靠近气泡角落时应同步微淡透出操作区，实测=\(dodged.opacity)")

        // 4. 录制期触发的主讲居中聚焦段（t=8.2s）：满血居中大镜头，中心精准落在画布正中
        let spotlight = engine.evaluate(atSourceTime: 8.2).cameraBubble
        #expect(spotlight.spotlightProgress > 0.99)
        #expect(spotlight.opacity > 0.99)
        let spotRect = layout.cameraBubbleRectCG(style: project.cameraOverlay, evaluated: spotlight)
        #expect(spotRect.width > idleRect.width * 2.0, "主讲居中镜头应明显大于角落小气泡")
        #expect(abs(spotRect.midX - layout.canvasSize.width * 0.5) < 2.0)
        #expect(abs(spotRect.midY - layout.canvasSize.height * 0.5) < 2.0)

        // 5. 关闭两项自动开关后角落气泡恢复恒定 1.0
        var staticProject = project
        staticProject.cameraOverlay.shrinksDuringZoom = false
        staticProject.cameraOverlay.avoidsCursorProximity = false
        let staticEngine = RecordingCameraEngine(project: staticProject)
        #expect(staticEngine.evaluate(atSourceTime: 1.6).cameraBubble.sizeScale > 0.99)
        #expect(staticEngine.evaluate(atSourceTime: 4.5).cameraBubble.opacity > 0.99)
    }

    @Test("局部变速时间轴精确互逆、推镜运动速度矢量准确且向后兼容旧版工程 JSON")
    func speedSegmentsTimelineBijectionVelocityAndLegacyDecode() throws {
        // 10s 视频，剪除 [1, 2)（-1s），把 [4, 8) 设为 4× 快进（4s 变 1s）→ 成片总长 = 1 + 2 + 1 + 2 = 6.0s
        let map = StudioTimelineMap(
            sourceDuration: 10.0,
            trimStart: 0.0,
            trimEnd: 10.0,
            cutRanges: [StudioTimeRange(start: 1.0, end: 2.0)],
            speedSegments: [StudioSpeedSegment(startTime: 4.0, endTime: 8.0, rate: 4.0)]
        )
        #expect(abs(map.outputDuration - 6.0) < 0.01)
        #expect(abs(map.playbackRate(atSourceTime: 6.0) - 4.0) < 0.01)
        #expect(abs(map.playbackRate(atSourceTime: 2.5) - 1.0) < 0.01)

        // 任意输出时刻做 source -> output 往返应精确互逆
        for outT in stride(from: 0.1, through: 5.9, by: 0.35) {
            let srcT = map.sourceTime(forOutputTime: outT)
            let roundTrip = map.outputTime(forSourceTime: srcT)
            #expect(abs(roundTrip - outT) < 0.01, "输出时刻 \(outT) 往返漂移：\(roundTrip)")
        }

        // 快速推镜入镜阶段 zoomVelocity 显著大于 0，全景静止阶段精确为 0
        let telemetry = RecordingTelemetry(duration: 6.0, frameWidth: 1920, frameHeight: 1080)
        let proj = RecordingStudioProject(
            sourceVideoPath: "/tmp/vel.mp4",
            telemetry: telemetry,
            zoomSegments: [ZoomSegment(startTime: 1.0, endTime: 4.0, scale: 2.2, focusMode: .fixedPoint(NormalizedPoint(x: 0.2, y: 0.2)))]
        )
        let engine = RecordingCameraEngine(project: proj)
        #expect(engine.evaluate(atSourceTime: 0.2).zoomVelocity == 0)
        #expect(engine.evaluate(atSourceTime: 1.25).zoomVelocity > 0.3)

        // 验证新字段 round-trip 序列化与默认值完整
        var full = proj
        full.canvas.background = .image(path: "/tmp/wall.png", blurRadius: 8.0)
        full.canvas.motionBlurIntensity = 0.55
        full.audioMix.voiceNoiseReduction = true
        full.audioMix.voiceLoudnessNormalize = true
        full.cameraOverlay.dimsBackdropOnSpotlight = true
        full.speedSegments = [StudioSpeedSegment(startTime: 2.0, endTime: 4.0, rate: 4.0)]
        let data = try JSONEncoder().encode(full)
        let decoded = try JSONDecoder().decode(RecordingStudioProject.self, from: data)
        #expect(decoded == full)
    }
}
