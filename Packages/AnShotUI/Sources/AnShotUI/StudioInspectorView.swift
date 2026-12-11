//
//  StudioInspectorView.swift
//  AnShotUI
//
//  录屏演播室右侧精工属性检查器（300pt 宽，零突兀原生控件）：
//    - 顶部 3 段图标滑动胶囊 Tab：画布 / 运镜 / 声音
//    - 全量采用 StudioControls 自绘组件（滑动胶囊分段器、圆润拨动开关、细轨可复位滑块、
//      精致色环取色器、现代玻璃胶囊下拉与主操作按钮），浅/深双态丝滑自适应
//    - 底部常驻紧凑导出控制坞（格式胶囊 + 分辨率/帧率 + 细腻进度条 + 一键导出）
//

import AnShotCore
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
final class StudioInspectorView: NSView {

    var onExportTapped: (() -> Void)?
    /// 「另存为…」手动自选导出路径（支持按任意目录二次手动生成）。
    var onExportSaveAsTapped: (() -> Void)?
    /// 将最近导出的成片一键复制到系统剪贴板（微信/飞书/Slack 直接 ⌘V 粘贴）。
    var onCopyLastExportTapped: (() -> Void)?
    /// 在访达中定位最近导出的成片文件。
    var onRevealLastExportTapped: (() -> Void)?
    var onCancelExportTapped: (() -> Void)?
    var onRevealSourceTapped: (() -> Void)?

    /// 默认导出目标目录的本地化展示名（例如「文稿」「桌面」），用于在导出前直观告知保存去向。
    var exportDestinationDisplayName: String = "默认目录" {
        didSet { updateExportSummaryLabel() }
    }

    private let viewModel: RecordingStudioViewModel

    // 顶部四段单主题滑动切换器：画布 / 运镜 / 镜头 / 声音（语义 100% 明确，零寻找成本）
    private let tabControl = StudioSegmentedControl(
        items: [
            .init("画布", symbol: "rectangle.inset.filled"),
            .init("运镜", symbol: "scope"),
            .init("镜头", symbol: "person.crop.circle"),
            .init("声音", symbol: "waveform")
        ],
        selectedIndex: 0,
        height: 30,
        fontSize: 11
    )
    private let scrollView = NSScrollView()
    private let pageContainer = NSView()

    // ── 画布与背景控件
    private let aspectControl = StudioSegmentedControl(
        items: StudioAspectRatio.allCases.map { .init($0.shortLabel) },
        selectedIndex: 0,
        height: 26,
        fontSize: 11
    )
    private let noBackgroundButton = StudioSwatchButton(title: "无", colorA: nil, colorB: nil)
    private var presetButtons: [(preset: StudioBackgroundPreset, button: StudioSwatchButton)] = []
    private let solidColorButton = StudioColorRingButton()
    private let desktopWallpaperButton = StudioPillButton(title: "桌面壁纸", symbol: "macwindow", style: .secondary, height: 26, horizontalPad: 8)
    private let importWallpaperButton = StudioPillButton(title: "导入图片…", symbol: "photo.on.rectangle", style: .secondary, height: 26, horizontalPad: 8)
    private let wallpaperBlurRow = StudioSliderRow(title: "壁纸虚化", minValue: 0, maxValue: 24, value: 4, defaultValue: 4)
    private let paddingRow = StudioSliderRow(title: "四周留白", minValue: 0, maxValue: 24, value: 6, defaultValue: 6)
    private let cornerRow = StudioSliderRow(title: "连续圆角", minValue: 0, maxValue: 48, value: 18, defaultValue: 18)
    private let shadowRow = StudioSliderRow(title: "悬浮柔影", minValue: 0, maxValue: 100, value: 65, defaultValue: 65)
    private let motionBlurRow = StudioSliderRow(title: "运镜动态模糊", minValue: 0, maxValue: 100, value: 35, defaultValue: 35)

    // ── 运镜与光标控件
    private let zoomCardTitle = NSTextField(labelWithString: "缩放运镜")
    private let zoomTimeBadge = NSTextField(labelWithString: "")
    private let autoZoomHeaderButton = StudioPillButton(title: "重算跟镜", symbol: "sparkles", style: .ghost, height: 22, horizontalPad: 7)
    private let zoomEmptyHint = NSTextField(wrappingLabelWithString: "在下方时间轴点击缩放块编辑，或点「+ 缩放」/ 双击运镜轨空白处新建。")
    private let zoomFocusControl = StudioSegmentedControl(
        items: [.init("跟随鼠标", symbol: "cursorarrow.motionlines"), .init("手动定点", symbol: "scope")],
        selectedIndex: 0,
        height: 28,
        fontSize: 11
    )
    private let zoomFocusHint = NSTextField(wrappingLabelWithString: "")
    private let zoomScaleRow = StudioSliderRow(title: "放大倍率", minValue: 1.15, maxValue: 3.5, value: 1.85, defaultValue: 1.85)
    private let deleteZoomButton = StudioPillButton(title: "删除当前缩放段", symbol: "trash", style: .destructive, height: 28)
    private let zoomDetailStack = NSStackView()
    private let cursorDetailStack = NSStackView()

    private let cameraSmoothRow = StudioSliderRow(title: "镜头柔和度", minValue: 0, maxValue: 100, value: 68, defaultValue: 68)
    private let cameraSmoothHint = NSTextField(wrappingLabelWithString: "数值越高越沉稳防晕车；点击瞬间会自动居中对焦。")

    private let showCursorToggle = StudioToggleRow(title: "显示高清矢量光标", isOn: true)
    private let cursorStyleControl = StudioSegmentedControl(
        items: CursorVisualStyle.allCases.map { .init($0.displayName) },
        selectedIndex: 0,
        height: 26,
        fontSize: 11
    )
    private let cursorSizeRow = StudioSliderRow(title: "光标尺寸", minValue: 0.6, maxValue: 2.2, value: 1.0, defaultValue: 1.0)
    private let cursorSmoothRow = StudioSliderRow(title: "轨迹去抖", minValue: 0, maxValue: 100, value: 55, defaultValue: 55)
    private let autoHideCursorToggle = StudioToggleRow(title: "静止时自动淡出光标", isOn: false)
    private let clickHighlightToggle = StudioToggleRow(title: "点击高亮脉冲波纹", isOn: true)
    private let keystrokesToggle = StudioToggleRow(title: "显示键盘快捷键字幕", isOn: true)
    private let keystrokeModeControl = StudioSegmentedControl(
        items: KeystrokeDisplayMode.allCases.map { .init($0.displayName) },
        selectedIndex: 0,
        height: 24,
        fontSize: 10.5
    )

    // ── 音频与摄像头控件
    private let sysVolumeRow = StudioSliderRow(title: "系统音量", minValue: 0, maxValue: 200, value: 100, defaultValue: 100)
    private let sysMuteToggle = StudioToggleRow(title: "静音系统声音", isOn: false)
    private let sysStatusHint = NSTextField(wrappingLabelWithString: "")

    private let micVolumeRow = StudioSliderRow(title: "人声音量", minValue: 0, maxValue: 200, value: 100, defaultValue: 100)
    private let micMuteToggle = StudioToggleRow(title: "静音麦克风", isOn: false)
    private let voiceNoiseReductionToggle = StudioToggleRow(title: "人声一键降噪", subtitle: "智能频谱降噪，平稳消除房间嗡鸣与风扇底噪", isOn: false)
    private let voiceLoudnessNormalizeToggle = StudioToggleRow(title: "广播响度均衡", subtitle: "稳态人声响度抬升，零抽吸不抬底噪且防爆音", isOn: false)
    private let micStatusHint = NSTextField(wrappingLabelWithString: "")

    private let cameraEnabledToggle = StudioToggleRow(title: "显示摄像头画中画", isOn: true)
    private let cameraShapeControl = StudioSegmentedControl(
        items: [.init("圆形", symbol: "circle"), .init("圆角矩形", symbol: "rectangle")],
        selectedIndex: 0,
        height: 26,
        fontSize: 11
    )
    private let cameraCornerControl = StudioSegmentedControl(
        items: CameraBubbleCorner.allCases.map { .init($0.displayName) },
        selectedIndex: 3,
        height: 26,
        fontSize: 11
    )
    private let cameraSizeRow = StudioSliderRow(title: "气泡尺寸", minValue: 12, maxValue: 34, value: 22, defaultValue: 22)
    private let cameraMirrorToggle = StudioToggleRow(title: "水平镜像自拍画面", isOn: true)
    private let cameraShrinkOnZoomToggle = StudioToggleRow(title: "推镜放大时自动缩小", isOn: true)
    private let cameraAvoidCursorToggle = StudioToggleRow(title: "光标靠近时自动避让", isOn: true)
    private let cameraDimSpotlightBackdropToggle = StudioToggleRow(title: "主讲时虚化压暗背景", isOn: true)
    private let addCameraSpotlightButton = StudioPillButton(title: "添加主讲放大", symbol: "viewfinder", style: .secondary, height: 26, horizontalPad: 8)
    private let clearCameraSpotlightButton = StudioPillButton(title: "清除主讲", symbol: "xmark.circle", style: .ghost, height: 26, horizontalPad: 7)
    private let cameraControlsStack = NSStackView()
    private let cameraStatusHint = NSTextField(wrappingLabelWithString: "")

    // ── 底部固定唯一导出控制坞
    private let formatControl = StudioSegmentedControl(
        items: [.init("H.264 兼容"), .init("HEVC 省空间"), .init("GIF 动图")],
        selectedIndex: 0,
        height: 26,
        fontSize: 10.5
    )
    private let resolutionDropdown = StudioDropdownPill(items: StudioExportResolution.allCases.map(\.title), selectedIndex: 0, height: 28)
    private let fpsDropdown = StudioDropdownPill(items: ["60 fps", "30 fps"], selectedIndex: 0, height: 28)
    private let exportSummaryLabel = NSTextField(labelWithString: "")
    private let progressRow = NSStackView()
    private let progressTrackView = StudioSlimProgressBar()
    private let progressLabel = NSTextField(labelWithString: "正在合成导出…")
    private let cancelExportButton = StudioPillButton(title: "取消", style: .ghost, height: 22, horizontalPad: 8)
    private let exportedSuccessBar = NSStackView()
    private let exportedSuccessLabel = NSTextField(labelWithString: "✓ 已导出")
    private let copyExportButton = StudioPillButton(title: "复制", symbol: "doc.on.doc", style: .ghost, height: 24, horizontalPad: 8)
    private let revealExportButton = StudioPillButton(title: "访达", symbol: "folder", style: .ghost, height: 24, horizontalPad: 8)
    private let exportButton = StudioPillButton(title: "导出 MP4", symbol: "square.and.arrow.up", style: .primary, height: 36)
    private let saveAsButton = StudioPillButton(title: "", symbol: "folder.badge.plus", style: .secondary, height: 36, horizontalPad: 10)

    private var isSyncing = false
    /// 按 Tab 惰性构建并复用页面视图，避免每次切换 Tab 反复创建卡片/按钮并向持久控件叠加重复 AutoLayout 约束。
    private var cachedTabPages: [StudioInspectorTab: NSView] = [:]
    private var mountedTab: StudioInspectorTab?
    /// 缓存摄像头文件存在性检查，避免拖拽滑块 60Hz 调用 syncFromModel 时反复 stat 磁盘。
    private var cachedCameraFileCheck: (url: URL?, exists: Bool) = (nil, false)

    // MARK: - 初始化

    init(viewModel: RecordingStudioViewModel) {
        self.viewModel = viewModel
        super.init(frame: .zero)
        wantsLayer = true
        setupLayout()
        syncFromModel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.sidebarBackground.cgColor
    }

    // MARK: - 从 ViewModel 同步 UI

    func syncFromModel() {
        isSyncing = true
        defer { isSyncing = false }

        let project = viewModel.project

        let tabIndex = StudioInspectorTab.allCases.firstIndex(of: viewModel.activeTab) ?? 0
        if tabControl.selectedIndex != tabIndex {
            tabControl.setSelectedIndex(tabIndex, animated: false)
        }
        if mountedTab != viewModel.activeTab {
            rebuildActiveTabPage()
        }

        // 画布页
        let ratioIdx = StudioAspectRatio.allCases.firstIndex(of: project.canvas.aspectRatio) ?? 0
        aspectControl.setSelectedIndex(ratioIdx, animated: false)

        let isNoBg = (project.canvas.background == .none)
        noBackgroundButton.isSelectedSwatch = isNoBg
        for item in presetButtons {
            if case .gradient(let preset) = project.canvas.background, preset == item.preset {
                item.button.isSelectedSwatch = true
            } else {
                item.button.isSelectedSwatch = false
            }
        }
        if case .solid(let rgba) = project.canvas.background {
            solidColorButton.color = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a)
            solidColorButton.isSelectedSwatch = true
        } else {
            solidColorButton.isSelectedSwatch = false
        }

        if case .image(let imgPath, let blur) = project.canvas.background {
            wallpaperBlurRow.isHidden = false
            wallpaperBlurRow.slider.doubleValue = blur
            wallpaperBlurRow.valueLabel.stringValue = "\(Int(blur.rounded())) px"
            let isDesktopSnap = Self.isManagedDesktopWallpaperPath(imgPath)
            desktopWallpaperButton.isSelectedAccent = isDesktopSnap
            importWallpaperButton.isSelectedAccent = !isDesktopSnap
            if !isDesktopSnap {
                let name = URL(fileURLWithPath: imgPath).deletingPathExtension().lastPathComponent
                let shortName = name.count > 8 ? String(name.prefix(7)) + "…" : name
                importWallpaperButton.displayTitle = shortName.isEmpty ? "已选图片" : shortName
                importWallpaperButton.toolTip = "当前壁纸：\(URL(fileURLWithPath: imgPath).lastPathComponent)（点击更换本地图片）"
            } else {
                importWallpaperButton.displayTitle = "导入图片…"
                importWallpaperButton.toolTip = "从本地导入任意 PNG / JPG / HEIC 壁纸图片"
            }
        } else {
            wallpaperBlurRow.isHidden = true
            desktopWallpaperButton.isSelectedAccent = false
            importWallpaperButton.isSelectedAccent = false
            importWallpaperButton.displayTitle = "导入图片…"
            importWallpaperButton.toolTip = "从本地导入任意 PNG / JPG / HEIC 壁纸图片"
        }

        let paddingPct = (project.canvas.paddingRatio * 100.0).rounded()
        paddingRow.slider.doubleValue = paddingPct
        paddingRow.valueLabel.stringValue = isNoBg ? "无背景" : "\(Int(paddingPct))%"
        paddingRow.isEnabled = !isNoBg

        cornerRow.slider.doubleValue = project.canvas.cornerRadius
        cornerRow.valueLabel.stringValue = "\(Int(project.canvas.cornerRadius.rounded())) px"

        let shadowPct = (project.canvas.shadowIntensity * 100.0).rounded()
        shadowRow.slider.doubleValue = shadowPct
        shadowRow.valueLabel.stringValue = isNoBg ? "无背景" : "\(Int(shadowPct))%"
        shadowRow.isEnabled = !isNoBg

        let blurPct = (project.canvas.motionBlurIntensity * 100.0).rounded()
        motionBlurRow.slider.doubleValue = blurPct
        motionBlurRow.valueLabel.stringValue = blurPct < 1 ? "关" : "\(Int(blurPct))%"

        // 运镜与光标页
        if let selected = viewModel.selectedZoomSegment {
            zoomCardTitle.stringValue = "当前缩放段"
            zoomTimeBadge.stringValue = String(format: "%.1fs – %.1fs", selected.startTime, selected.endTime)
            zoomTimeBadge.isHidden = false
            autoZoomHeaderButton.isHidden = true
            zoomEmptyHint.isHidden = true
            zoomDetailStack.isHidden = false

            zoomFocusControl.setSelectedIndex(selected.focusMode.isFollowCursor ? 0 : 1, animated: false)
            if case .fixedPoint(let pt) = selected.focusMode {
                zoomFocusHint.stringValue = String(
                    format: "已锁定画面坐标 (%.0f%%, %.0f%%)，可直接点击或拖拽左侧画面重新对焦。",
                    pt.x * 100, pt.y * 100
                )
            } else {
                zoomFocusHint.stringValue = "镜头平滑跟随鼠标与点击位置；直接点击左侧画面可一键切为手动定点。"
            }
            zoomScaleRow.slider.doubleValue = selected.scale
            zoomScaleRow.valueLabel.stringValue = String(format: "%.2f×", selected.scale)
        } else {
            zoomCardTitle.stringValue = "缩放运镜"
            zoomTimeBadge.isHidden = true
            autoZoomHeaderButton.isHidden = false
            zoomEmptyHint.isHidden = false
            zoomDetailStack.isHidden = true
        }

        let camSmoothPct = (project.cameraFollowSmoothing * 100.0).rounded()
        cameraSmoothRow.slider.doubleValue = camSmoothPct
        cameraSmoothRow.valueLabel.stringValue = "\(Int(camSmoothPct))%"

        showCursorToggle.isOn = project.cursor.showsCursor
        cursorDetailStack.isHidden = !project.cursor.showsCursor
        let styleIdx = CursorVisualStyle.allCases.firstIndex(of: project.cursor.visualStyle) ?? 0
        cursorStyleControl.setSelectedIndex(styleIdx, animated: false)
        cursorSizeRow.slider.doubleValue = project.cursor.sizeScale
        cursorSizeRow.valueLabel.stringValue = String(format: "%.2f×", project.cursor.sizeScale)
        let curSmoothPct = (project.cursor.smoothing * 100.0).rounded()
        cursorSmoothRow.slider.doubleValue = curSmoothPct
        cursorSmoothRow.valueLabel.stringValue = "\(Int(curSmoothPct))%"
        autoHideCursorToggle.isOn = project.cursor.autoHideWhenIdle
        clickHighlightToggle.isOn = project.cursor.highlightsClicks
        keystrokesToggle.isOn = project.cursor.showsKeystrokes
        keystrokeModeControl.isHidden = !project.cursor.showsKeystrokes
        let ksModeIdx = KeystrokeDisplayMode.allCases.firstIndex(of: project.cursor.keystrokeDisplayMode) ?? 0
        keystrokeModeControl.setSelectedIndex(ksModeIdx, animated: false)

        // 声音页（无对应音轨时自动折叠无效控件，避免满屏灰显）
        let hasSys = project.telemetry.hasSystemAudio
        let sysPct = (project.audioMix.systemVolume * 100.0).rounded()
        sysVolumeRow.isHidden = !hasSys
        sysMuteToggle.isHidden = !hasSys
        sysVolumeRow.slider.doubleValue = sysPct
        sysVolumeRow.valueLabel.stringValue = project.audioMix.systemMuted ? "已静音" : "\(Int(sysPct))%"
        sysVolumeRow.isEnabled = hasSys && !project.audioMix.systemMuted
        sysMuteToggle.isOn = project.audioMix.systemMuted
        sysStatusHint.stringValue = "本次录制未开启系统内录，如需录制电脑声音可在下次录制准备时开启。"
        sysStatusHint.isHidden = hasSys

        let hasMic = project.telemetry.hasMicrophone
        let hasAnyAudio = hasSys || hasMic
        let canEnhanceVoice = hasMic ? !project.audioMix.microphoneMuted : (hasSys && !project.audioMix.systemMuted)
        let micPct = (project.audioMix.microphoneVolume * 100.0).rounded()
        micVolumeRow.isHidden = !hasMic
        micMuteToggle.isHidden = !hasMic
        micVolumeRow.slider.doubleValue = micPct
        micVolumeRow.valueLabel.stringValue = project.audioMix.microphoneMuted ? "已静音" : "\(Int(micPct))%"
        micVolumeRow.isEnabled = hasMic && !project.audioMix.microphoneMuted
        micMuteToggle.isOn = project.audioMix.microphoneMuted
        voiceNoiseReductionToggle.isHidden = !hasAnyAudio
        voiceLoudnessNormalizeToggle.isHidden = !hasAnyAudio
        voiceNoiseReductionToggle.isOn = project.audioMix.voiceNoiseReduction
        voiceNoiseReductionToggle.isEnabled = canEnhanceVoice
        voiceLoudnessNormalizeToggle.isOn = project.audioMix.voiceLoudnessNormalize
        voiceLoudnessNormalizeToggle.isEnabled = canEnhanceVoice
        if !hasAnyAudio {
            micStatusHint.stringValue = "本次录制为纯无声视频，未采集麦克风与系统声音。"
        } else if hasMic && project.audioMix.microphoneMuted {
            micStatusHint.stringValue = "麦克风已静音，取消静音后可试听与导出人声增强效果。"
        } else if hasMic {
            micStatusHint.stringValue = "预览试听与导出同步生效；双轨录屏仅净化麦克风人声，不损伤系统音乐。"
        } else {
            micStatusHint.stringValue = "未单独录制麦克风轨；开启人声增强将作用于当前主音轨。"
        }
        micStatusHint.isHidden = false

        // 镜头页（未录摄像头或关闭画中画时折叠子控件，清爽无干扰；缓存 fileExists 避免 60Hz 拖拽滑块重复 stat）
        let cameraURL = project.cameraVideoURL
        let hasCamera: Bool
        if cameraURL == cachedCameraFileCheck.url {
            hasCamera = cachedCameraFileCheck.exists
        } else {
            let exists = cameraURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            cachedCameraFileCheck = (cameraURL, exists)
            hasCamera = exists
        }
        let camOn = hasCamera && project.cameraOverlay.isEnabled
        cameraEnabledToggle.isHidden = !hasCamera
        cameraEnabledToggle.isOn = camOn
        cameraControlsStack.isHidden = !camOn
        cameraShapeControl.setSelectedIndex(project.cameraOverlay.shape == .circle ? 0 : 1, animated: false)
        let cornerIdx = CameraBubbleCorner.allCases.firstIndex(of: project.cameraOverlay.corner) ?? 3
        cameraCornerControl.setSelectedIndex(cornerIdx, animated: false)
        let camSizePct = (project.cameraOverlay.sizeRatio * 100.0).rounded()
        cameraSizeRow.slider.doubleValue = camSizePct
        cameraSizeRow.valueLabel.stringValue = "\(Int(camSizePct))%"
        cameraMirrorToggle.isOn = project.cameraOverlay.isMirrored
        cameraShrinkOnZoomToggle.isOn = project.cameraOverlay.shrinksDuringZoom
        cameraAvoidCursorToggle.isOn = project.cameraOverlay.avoidsCursorProximity
        cameraDimSpotlightBackdropToggle.isOn = project.cameraOverlay.dimsBackdropOnSpotlight
        clearCameraSpotlightButton.isHidden = project.cameraSpotlightRanges.isEmpty
        if hasCamera {
            let spotCount = project.cameraSpotlightRanges.count
            cameraStatusHint.stringValue = spotCount > 0
                ? "已含 \(spotCount) 段居中主讲大镜头；也可直接在左侧画面拖拽气泡切换四角。"
                : "可直接拖拽左侧画面中的气泡换角；推镜或光标靠近时会自动缩小避让。"
        } else {
            cameraStatusHint.stringValue = "本次未开启摄像头录制。下次在录制准备浮岛点亮摄像头图标，即可在此无损调节画中画形状、位置与主讲大镜头。"
        }

        // 底部唯一导出控制坞
        formatControl.setSelectedIndex(viewModel.exportFormatIndex, animated: false)
        resolutionDropdown.selectedIndex = StudioExportResolution.allCases.firstIndex(of: viewModel.exportResolution) ?? 0
        fpsDropdown.selectedIndex = viewModel.exportFrameRate >= 60 ? 0 : 1
        updateExportProgress()
    }

    func updateExportProgress() {
        let isExporting = viewModel.isExporting
        let isGIF = (viewModel.exportFormatIndex == 2)
        progressRow.isHidden = !isExporting
        progressTrackView.progress = viewModel.exportProgress
        progressLabel.stringValue = String(format: "正在合成导出 %.0f%%", viewModel.exportProgress * 100.0)

        fpsDropdown.isHidden = isGIF
        exportButton.isEnabled = !isExporting
        saveAsButton.isEnabled = !isExporting
        let hasExported = (viewModel.lastExportedURL != nil)
        exportedSuccessBar.isHidden = !hasExported || isExporting
        if let url = viewModel.lastExportedURL {
            exportedSuccessLabel.stringValue = "✓ 已导出 \(url.lastPathComponent)"
        }
        exportButton.displayTitle = isExporting
            ? "正在导出…"
            : (isGIF ? "导出 GIF" : "导出 MP4")
        formatControl.isEnabled = !isExporting
        resolutionDropdown.isEnabled = !isExporting
        fpsDropdown.isEnabled = !isExporting && !isGIF
        updateExportSummaryLabel()
    }

    private func updateExportSummaryLabel() {
        let isGIF = (viewModel.exportFormatIndex == 2)
        let dest = exportDestinationDisplayName
        if isGIF {
            let gifMax = min(1600, viewModel.exportResolution.maxLongSide ?? 1200)
            exportSummaryLabel.stringValue = "GIF 动图 · 最高 \(gifMax)px · 12fps · 保存至「\(dest)」"
        } else {
            let codecLabel = (viewModel.exportFormatIndex == 1) ? "HEVC 小体积" : "H.264 兼容"
            exportSummaryLabel.stringValue = "\(codecLabel) · \(viewModel.exportResolution.title) · \(viewModel.exportFrameRate)fps · 保存至「\(dest)」"
        }
    }

    #if DEBUG
    /// 供回归测试校验无背景禁用柔影、GIF 隐藏帧率下拉与四页 Tab 状态。
    var uxStateMetricsForTesting: (isShadowEnabled: Bool, isFpsDropdownHidden: Bool, isCameraControlsHidden: Bool, tabCount: Int) {
        (
            isShadowEnabled: shadowRow.isEnabled,
            isFpsDropdownHidden: fpsDropdown.isHidden,
            isCameraControlsHidden: cameraControlsStack.isHidden,
            tabCount: StudioInspectorTab.allCases.count
        )
    }

    /// 供布局回归测试校验底部导出坞与上方分段控制器的宽度与右对齐几何关系。
    var exportFooterLayoutMetricsForTesting: (formatWidth: CGFloat, exportWidth: CGFloat, saveAsWidth: CGFloat, trailingDelta: CGFloat) {
        layoutSubtreeIfNeeded()
        let formatInSelf = formatControl.convert(formatControl.bounds, to: self)
        let exportInSelf = exportButton.convert(exportButton.bounds, to: self)
        let saveAsInSelf = saveAsButton.convert(saveAsButton.bounds, to: self)
        return (
            formatWidth: formatInSelf.width,
            exportWidth: exportInSelf.width,
            saveAsWidth: saveAsInSelf.width,
            trailingDelta: abs(formatInSelf.maxX - saveAsInSelf.maxX)
        )
    }
    #endif

    // MARK: - 布局构建

    private func setupLayout() {
        let leftDivider = NSView()
        leftDivider.wantsLayer = true
        leftDivider.layer?.backgroundColor = AnShotTheme.sidebarDivider.cgColor
        leftDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leftDivider)

        tabControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, StudioInspectorTab.allCases.indices.contains(idx) else { return }
            let target = StudioInspectorTab.allCases[idx]
            guard target != self.viewModel.activeTab else { return }
            self.viewModel.setActiveTab(target)
            self.syncFromModel()
        }
        addSubview(tabControl)

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        let flippedDoc = FlippedDocumentView()
        flippedDoc.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = flippedDoc

        pageContainer.translatesAutoresizingMaskIntoConstraints = false
        flippedDoc.addSubview(pageContainer)

        let footer = makeExportFooter()
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footer)

        NSLayoutConstraint.activate([
            leftDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftDivider.topAnchor.constraint(equalTo: topAnchor),
            leftDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftDivider.widthAnchor.constraint(equalToConstant: 0.5),

            tabControl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            tabControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            tabControl.topAnchor.constraint(equalTo: topAnchor, constant: 12),

            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 10),
            scrollView.bottomAnchor.constraint(equalTo: footer.topAnchor),

            flippedDoc.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            flippedDoc.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            flippedDoc.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            flippedDoc.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            pageContainer.leadingAnchor.constraint(equalTo: flippedDoc.leadingAnchor, constant: 14),
            pageContainer.trailingAnchor.constraint(equalTo: flippedDoc.trailingAnchor, constant: -14),
            pageContainer.topAnchor.constraint(equalTo: flippedDoc.topAnchor, constant: 2),
            pageContainer.bottomAnchor.constraint(equalTo: flippedDoc.bottomAnchor, constant: -14),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        bindAllControlHandlers()
        rebuildActiveTabPage()
    }

    private func bindAllControlHandlers() {
        // 1. 画布与背景
        aspectControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, StudioAspectRatio.allCases.indices.contains(idx) else { return }
            self.viewModel.updateCanvas { $0.aspectRatio = StudioAspectRatio.allCases[idx] }
        }

        noBackgroundButton.target = self
        noBackgroundButton.action = #selector(noBackgroundTapped)

        presetButtons = StudioBackgroundPreset.allCases.enumerated().map { idx, preset in
            let p = preset.palette
            let btn = StudioSwatchButton(
                title: nil,
                colorA: NSColor(srgbRed: p.start.r, green: p.start.g, blue: p.start.b, alpha: 1),
                colorMid: NSColor(srgbRed: p.middle.r, green: p.middle.g, blue: p.middle.b, alpha: 1),
                colorB: NSColor(srgbRed: p.end.r, green: p.end.g, blue: p.end.b, alpha: 1)
            )
            btn.toolTip = preset.displayName
            btn.tag = idx
            btn.target = self
            btn.action = #selector(presetTapped(_:))
            return (preset, btn)
        }

        solidColorButton.onBeginPick = { [weak self] in
            self?.viewModel.beginUndoTransaction()
        }
        solidColorButton.onColorChanged = { [weak self] color in
            guard let self, !self.isSyncing, let rgb = color.usingColorSpace(.sRGB) else { return }
            let rgba = RGBAColor(
                r: Double(rgb.redComponent),
                g: Double(rgb.greenComponent),
                b: Double(rgb.blueComponent),
                a: 1.0
            )
            self.viewModel.updateCanvas({ style in
                style.background = .solid(rgba)
                if style.paddingRatio < 0.01 {
                    style.paddingRatio = 0.06
                }
            }, recordUndo: false)
        }

        desktopWallpaperButton.toolTip = "一键应用当前 macOS 桌面壁纸作为演播室背景"
        desktopWallpaperButton.onClick = { [weak self] in
            self?.applyCurrentDesktopWallpaper()
        }
        importWallpaperButton.toolTip = "从本地导入图片（PNG / JPG / HEIC）作为背景壁纸"
        importWallpaperButton.onClick = { [weak self] in
            self?.presentImportWallpaperPanel()
        }
        wallpaperBlurRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        wallpaperBlurRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        wallpaperBlurRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            if case .image(let path, _) = self.viewModel.project.canvas.background {
                self.viewModel.updateCanvas({ $0.background = .image(path: path, blurRadius: val) }, recordUndo: false)
            }
        }

        paddingRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        paddingRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        paddingRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCanvas({ $0.paddingRatio = val / 100.0 }, recordUndo: false)
        }
        cornerRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        cornerRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        cornerRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCanvas({ $0.cornerRadius = val }, recordUndo: false)
        }
        shadowRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        shadowRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        shadowRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCanvas({ $0.shadowIntensity = val / 100.0 }, recordUndo: false)
        }
        motionBlurRow.slider.toolTip = "快速缩放或移镜瞬间自动加入柔和动态模糊，静止文字保持 100% 锐利"
        motionBlurRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        motionBlurRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        motionBlurRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCanvas({ $0.motionBlurIntensity = val / 100.0 }, recordUndo: false)
        }

        // 2. 运镜与光标
        zoomTimeBadge.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        zoomTimeBadge.textColor = AnShotTheme.accent

        zoomEmptyHint.font = .systemFont(ofSize: 11.5)
        zoomEmptyHint.textColor = .secondaryLabelColor
        zoomFocusHint.font = .systemFont(ofSize: 11)
        zoomFocusHint.textColor = .secondaryLabelColor
        cameraSmoothHint.font = .systemFont(ofSize: 11)
        cameraSmoothHint.textColor = .secondaryLabelColor

        zoomFocusControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing else { return }
            if idx == 0 {
                self.viewModel.updateSelectedZoom(focusMode: .followCursor)
            } else {
                if let seg = self.viewModel.selectedZoomSegment, case .fixedPoint = seg.focusMode {
                    return
                }
                let eval = self.viewModel.cameraEngine.evaluate(atSourceTime: self.viewModel.currentSourceTime)
                let fallback = eval.cursorPositionInSource ?? .center
                self.viewModel.updateSelectedZoom(focusMode: .fixedPoint(fallback))
            }
        }
        zoomScaleRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        zoomScaleRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        zoomScaleRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateSelectedZoom(scale: val, recordUndo: false)
        }
        deleteZoomButton.onClick = { [weak self] in self?.viewModel.deleteZoom() }
        autoZoomHeaderButton.toolTip = "根据鼠标点击与移动轨迹重新生成自动跟镜缩放"
        autoZoomHeaderButton.onClick = { [weak self] in self?.viewModel.regenerateAutoZooms() }

        cameraSmoothRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        cameraSmoothRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        cameraSmoothRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.setCameraFollowSmoothing(val / 100.0, recordUndo: false)
        }

        showCursorToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor { $0.showsCursor = on }
        }
        cursorStyleControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, CursorVisualStyle.allCases.indices.contains(idx) else { return }
            self.viewModel.updateCursor { $0.visualStyle = CursorVisualStyle.allCases[idx] }
        }
        cursorSizeRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        cursorSizeRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        cursorSizeRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor({ $0.sizeScale = val }, recordUndo: false)
        }
        cursorSmoothRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        cursorSmoothRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        cursorSmoothRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor({ $0.smoothing = val / 100.0 }, recordUndo: false)
        }
        autoHideCursorToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor { $0.autoHideWhenIdle = on }
        }
        clickHighlightToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor { $0.highlightsClicks = on }
        }
        keystrokesToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCursor { $0.showsKeystrokes = on }
        }
        keystrokeModeControl.toolTip = "仅快捷键（默认）：自动过滤普通打字单字母，仅保留 ⌘/⌃/⌥ 组合键与 Esc/功能键"
        keystrokeModeControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, KeystrokeDisplayMode.allCases.indices.contains(idx) else { return }
            self.viewModel.updateCursor { $0.keystrokeDisplayMode = KeystrokeDisplayMode.allCases[idx] }
        }

        // 3. 声音与摄像头
        for hint in [sysStatusHint, micStatusHint, cameraStatusHint] {
            hint.font = .systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor
            hint.maximumNumberOfLines = 3
        }

        sysVolumeRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        sysVolumeRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        sysVolumeRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix({ $0.systemVolume = val / 100.0 }, recordUndo: false)
        }
        sysMuteToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix { $0.systemMuted = on }
        }

        micVolumeRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        micVolumeRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        micVolumeRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix({ $0.microphoneVolume = val / 100.0 }, recordUndo: false)
        }
        micMuteToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix { $0.microphoneMuted = on }
        }
        voiceNoiseReductionToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix { $0.voiceNoiseReduction = on }
        }
        voiceLoudnessNormalizeToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateAudioMix { $0.voiceLoudnessNormalize = on }
        }

        cameraEnabledToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.isEnabled = on }
        }
        cameraShapeControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.shape = (idx == 0) ? .circle : .roundedRect }
        }
        cameraCornerControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, CameraBubbleCorner.allCases.indices.contains(idx) else { return }
            self.viewModel.updateCameraOverlay { $0.corner = CameraBubbleCorner.allCases[idx] }
        }
        cameraSizeRow.slider.onBeginDrag = { [weak self] in self?.viewModel.beginUndoTransaction() }
        cameraSizeRow.slider.onEndDrag = { [weak self] in self?.viewModel.endUndoTransaction() }
        cameraSizeRow.slider.onValueChanged = { [weak self] val in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay({ $0.sizeRatio = val / 100.0 }, recordUndo: false)
        }
        cameraMirrorToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.isMirrored = on }
        }
        cameraShrinkOnZoomToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.shrinksDuringZoom = on }
        }
        cameraAvoidCursorToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.avoidsCursorProximity = on }
        }
        cameraDimSpotlightBackdropToggle.onToggle = { [weak self] on in
            guard let self, !self.isSyncing else { return }
            self.viewModel.updateCameraOverlay { $0.dimsBackdropOnSpotlight = on }
        }
        addCameraSpotlightButton.toolTip = "在当前播放头插入一段 3 秒的居中主讲大镜头动画"
        addCameraSpotlightButton.onClick = { [weak self] in
            self?.viewModel.addCameraSpotlightSegment()
        }
        clearCameraSpotlightButton.toolTip = "清除所有居中主讲大镜头片段"
        clearCameraSpotlightButton.onClick = { [weak self] in
            self?.viewModel.clearCameraSpotlightSegments()
        }
    }

    private func rebuildActiveTabPage() {
        let tab = viewModel.activeTab
        guard mountedTab != tab || pageContainer.subviews.isEmpty else { return }
        pageContainer.subviews.forEach { $0.removeFromSuperview() }
        let content: NSView
        if let cached = cachedTabPages[tab] {
            content = cached
        } else {
            switch tab {
            case .canvas:          content = makeCanvasPage()
            case .motionAndCursor: content = makeMotionAndCursorPage()
            case .camera:          content = makeCameraPage()
            case .audio:           content = makeAudioPage()
            }
            content.translatesAutoresizingMaskIntoConstraints = false
            cachedTabPages[tab] = content
        }
        mountedTab = tab
        pageContainer.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: pageContainer.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: pageContainer.trailingAnchor),
            content.topAnchor.constraint(equalTo: pageContainer.topAnchor),
            content.bottomAnchor.constraint(equalTo: pageContainer.bottomAnchor)
        ])
    }

    private func makeCanvasPage() -> NSView {
        let row1Views: [NSView] = [noBackgroundButton] + presetButtons.prefix(4).map(\.button)
        let row2Views: [NSView] = Array(presetButtons.dropFirst(4).map(\.button)) + [solidColorButton]
        let swatchRow1 = NSStackView(views: row1Views)
        swatchRow1.orientation = .horizontal
        swatchRow1.distribution = .fillEqually
        swatchRow1.spacing = 7
        let swatchRow2 = NSStackView(views: row2Views)
        swatchRow2.orientation = .horizontal
        swatchRow2.distribution = .fillEqually
        swatchRow2.spacing = 7

        let wallpaperActionRow = NSStackView(views: [desktopWallpaperButton, importWallpaperButton])
        wallpaperActionRow.orientation = .horizontal
        wallpaperActionRow.distribution = .fillEqually
        wallpaperActionRow.spacing = 7

        let resetBtn = StudioPillButton(title: "重置", style: .ghost, height: 22, horizontalPad: 7)
        resetBtn.onClick = { [weak self] in self?.viewModel.resetCanvasStyle() }

        let ratioCard = makeCard(title: "画幅比例", views: [aspectControl])
        let bgCard = makeCard(title: "壁纸与背景", views: [swatchRow1, swatchRow2, wallpaperActionRow, wallpaperBlurRow])
        let geomCard = makeCard(title: "边距与质感", trailingView: resetBtn, views: [
            paddingRow,
            cornerRow,
            shadowRow,
            motionBlurRow
        ])

        let stack = NSStackView(views: [ratioCard, bgCard, geomCard])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for card in [ratioCard, bgCard, geomCard] {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        aspectControl.widthAnchor.constraint(equalTo: ratioCard.widthAnchor, constant: -24).isActive = true
        swatchRow1.widthAnchor.constraint(equalTo: bgCard.widthAnchor, constant: -24).isActive = true
        swatchRow2.widthAnchor.constraint(equalTo: bgCard.widthAnchor, constant: -24).isActive = true
        wallpaperActionRow.widthAnchor.constraint(equalTo: bgCard.widthAnchor, constant: -24).isActive = true
        return stack
    }

    private func makeMotionAndCursorPage() -> NSView {
        zoomDetailStack.views.forEach { zoomDetailStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        zoomDetailStack.orientation = .vertical
        zoomDetailStack.alignment = .leading
        zoomDetailStack.spacing = 9
        for v in [zoomFocusControl, zoomFocusHint, zoomScaleRow, deleteZoomButton] {
            zoomDetailStack.addArrangedSubview(v)
        }
        zoomFocusControl.widthAnchor.constraint(equalTo: zoomDetailStack.widthAnchor).isActive = true
        zoomFocusHint.widthAnchor.constraint(equalTo: zoomDetailStack.widthAnchor).isActive = true
        zoomScaleRow.widthAnchor.constraint(equalTo: zoomDetailStack.widthAnchor).isActive = true
        deleteZoomButton.widthAnchor.constraint(equalTo: zoomDetailStack.widthAnchor).isActive = true

        let zoomHeaderTrailing = NSStackView(views: [zoomTimeBadge, autoZoomHeaderButton])
        zoomHeaderTrailing.orientation = .horizontal
        zoomHeaderTrailing.alignment = .centerY
        zoomHeaderTrailing.spacing = 4

        let zoomCard = makeCard(
            titleField: zoomCardTitle,
            trailingView: zoomHeaderTrailing,
            views: [zoomEmptyHint, zoomDetailStack]
        )
        zoomDetailStack.widthAnchor.constraint(equalTo: zoomCard.widthAnchor, constant: -24).isActive = true
        zoomEmptyHint.widthAnchor.constraint(equalTo: zoomCard.widthAnchor, constant: -24).isActive = true

        let cameraCard = makeCard(title: "镜头跟随手感", views: [
            cameraSmoothRow,
            cameraSmoothHint
        ])
        cameraSmoothHint.widthAnchor.constraint(equalTo: cameraCard.widthAnchor, constant: -24).isActive = true

        cursorDetailStack.views.forEach { cursorDetailStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        cursorDetailStack.orientation = .vertical
        cursorDetailStack.alignment = .leading
        cursorDetailStack.spacing = 8
        for v in [cursorStyleControl, cursorSizeRow, cursorSmoothRow, autoHideCursorToggle] {
            cursorDetailStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: cursorDetailStack.widthAnchor).isActive = true
        }

        let cursorCard = makeCard(title: "光标与演示特效", views: [
            showCursorToggle,
            cursorDetailStack,
            clickHighlightToggle,
            keystrokesToggle,
            keystrokeModeControl
        ])
        cursorDetailStack.widthAnchor.constraint(equalTo: cursorCard.widthAnchor, constant: -24).isActive = true
        keystrokeModeControl.widthAnchor.constraint(equalTo: cursorCard.widthAnchor, constant: -24).isActive = true

        let stack = NSStackView(views: [zoomCard, cameraCard, cursorCard])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for card in [zoomCard, cameraCard, cursorCard] {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func makeCameraPage() -> NSView {
        addCameraSpotlightButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        clearCameraSpotlightButton.setContentHuggingPriority(.required, for: .horizontal)
        let spotlightRow = NSStackView(views: [addCameraSpotlightButton, clearCameraSpotlightButton])
        spotlightRow.orientation = .horizontal
        spotlightRow.alignment = .centerY
        spotlightRow.distribution = .fill
        spotlightRow.spacing = 6

        cameraControlsStack.views.forEach { cameraControlsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        cameraControlsStack.orientation = .vertical
        cameraControlsStack.alignment = .leading
        cameraControlsStack.spacing = 8
        for v in [
            cameraShapeControl,
            cameraCornerControl,
            cameraSizeRow,
            cameraMirrorToggle,
            cameraShrinkOnZoomToggle,
            cameraAvoidCursorToggle,
            cameraDimSpotlightBackdropToggle,
            spotlightRow
        ] {
            cameraControlsStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: cameraControlsStack.widthAnchor).isActive = true
        }

        let camCard = makeCard(title: "摄像头画中画", views: [
            cameraEnabledToggle,
            cameraControlsStack,
            cameraStatusHint
        ])
        cameraControlsStack.widthAnchor.constraint(equalTo: camCard.widthAnchor, constant: -24).isActive = true
        cameraStatusHint.widthAnchor.constraint(equalTo: camCard.widthAnchor, constant: -24).isActive = true

        let stack = NSStackView(views: [camCard])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        camCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func makeAudioPage() -> NSView {
        let sysCard = makeCard(title: "系统声音", views: [
            sysVolumeRow,
            sysMuteToggle,
            sysStatusHint
        ])
        sysStatusHint.widthAnchor.constraint(equalTo: sysCard.widthAnchor, constant: -24).isActive = true
        let micCard = makeCard(title: "麦克风与人声增强", views: [
            micVolumeRow,
            micMuteToggle,
            voiceNoiseReductionToggle,
            voiceLoudnessNormalizeToggle,
            micStatusHint
        ])
        micStatusHint.widthAnchor.constraint(equalTo: micCard.widthAnchor, constant: -24).isActive = true

        let stack = NSStackView(views: [sysCard, micCard])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for card in [sysCard, micCard] {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func makeExportFooter() -> NSView {
        let container = NSView()
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = AnShotTheme.sidebarDivider.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(divider)

        formatControl.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing else { return }
            self.viewModel.exportFormatIndex = idx
            self.updateExportProgress()
        }

        resolutionDropdown.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing, StudioExportResolution.allCases.indices.contains(idx) else { return }
            self.viewModel.exportResolution = StudioExportResolution.allCases[idx]
            self.updateExportSummaryLabel()
        }
        fpsDropdown.onSelectionChanged = { [weak self] idx in
            guard let self, !self.isSyncing else { return }
            self.viewModel.exportFrameRate = (idx == 0) ? 60 : 30
            self.updateExportSummaryLabel()
        }

        let paramRow = NSStackView(views: [resolutionDropdown, fpsDropdown])
        paramRow.orientation = .horizontal
        paramRow.distribution = .fillEqually
        paramRow.spacing = 8

        exportSummaryLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        exportSummaryLabel.textColor = .secondaryLabelColor
        exportSummaryLabel.lineBreakMode = .byTruncatingMiddle

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        progressLabel.textColor = .secondaryLabelColor
        cancelExportButton.onClick = { [weak self] in self?.onCancelExportTapped?() }

        let progressTop = NSStackView(views: [progressLabel, cancelExportButton])
        progressTop.orientation = .horizontal
        progressTop.distribution = .equalSpacing
        progressTop.alignment = .centerY

        progressRow.orientation = .vertical
        progressRow.alignment = .leading
        progressRow.spacing = 5
        progressRow.addArrangedSubview(progressTop)
        progressRow.addArrangedSubview(progressTrackView)
        progressRow.isHidden = true
        progressTop.widthAnchor.constraint(equalTo: progressRow.widthAnchor).isActive = true
        progressTrackView.widthAnchor.constraint(equalTo: progressRow.widthAnchor).isActive = true

        exportedSuccessLabel.font = .systemFont(ofSize: 11, weight: .medium)
        exportedSuccessLabel.textColor = .systemGreen
        exportedSuccessLabel.lineBreakMode = .byTruncatingMiddle
        exportedSuccessLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        exportedSuccessLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyExportButton.toolTip = "复制刚导出的成片到剪贴板（直接 ⌘V 粘贴发送）"
        copyExportButton.onClick = { [weak self] in self?.onCopyLastExportTapped?() }
        copyExportButton.setContentHuggingPriority(.required, for: .horizontal)

        revealExportButton.toolTip = "在访达中定位刚导出的成片文件"
        revealExportButton.onClick = { [weak self] in self?.onRevealLastExportTapped?() }
        revealExportButton.setContentHuggingPriority(.required, for: .horizontal)

        exportedSuccessBar.orientation = .horizontal
        exportedSuccessBar.alignment = .centerY
        exportedSuccessBar.spacing = 4
        exportedSuccessBar.addArrangedSubview(exportedSuccessLabel)
        exportedSuccessBar.addArrangedSubview(copyExportButton)
        exportedSuccessBar.addArrangedSubview(revealExportButton)
        exportedSuccessBar.isHidden = true

        exportButton.toolTip = "直接导出到默认保存目录（⌘E），导出后可继续微调并多次生成"
        exportButton.onClick = { [weak self] in self?.onExportTapped?() }
        exportButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        exportButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        saveAsButton.toolTip = "另存为… 手动选择导出目录与文件名（⇧⌘E）"
        saveAsButton.onClick = { [weak self] in self?.onExportSaveAsTapped?() }
        saveAsButton.setContentHuggingPriority(.required, for: .horizontal)
        saveAsButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let exportActionRow = NSStackView(views: [exportButton, saveAsButton])
        exportActionRow.orientation = .horizontal
        exportActionRow.alignment = .centerY
        exportActionRow.distribution = .fill
        exportActionRow.spacing = 7

        let stack = NSStackView(views: [formatControl, paramRow, exportSummaryLabel, progressRow, exportedSuccessBar, exportActionRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            divider.topAnchor.constraint(equalTo: container.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),

            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),

            formatControl.widthAnchor.constraint(equalTo: stack.widthAnchor),
            paramRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            exportSummaryLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progressRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            exportedSuccessBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            exportActionRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            saveAsButton.widthAnchor.constraint(equalToConstant: 36)
        ])
        return container
    }

    // MARK: - 卡片构造

    private func makeCard(title: String, trailingView: NSView? = nil, views: [NSView]) -> NSView {
        let label = NSTextField(labelWithString: title)
        return makeCard(titleField: label, trailingView: trailingView, views: views)
    }

    private func makeCard(titleField: NSTextField, trailingView: NSView? = nil, views: [NSView]) -> NSView {
        let card = StudioCardContainerView()
        titleField.font = .systemFont(ofSize: 12, weight: .semibold)
        titleField.textColor = .labelColor

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .equalSpacing
        headerRow.addArrangedSubview(titleField)
        if let trailingView {
            headerRow.addArrangedSubview(trailingView)
        }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(headerRow)
        stack.setCustomSpacing(9, after: headerRow)

        for v in views {
            stack.addArrangedSubview(v)
            if v is StudioSliderRow || v is StudioToggleRow {
                v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return card
    }

    // MARK: - 背景按钮响应

    @objc private func noBackgroundTapped() {
        guard !isSyncing else { return }
        viewModel.updateCanvas { $0.background = .none }
    }

    @objc private func presetTapped(_ sender: NSButton) {
        guard !isSyncing, presetButtons.indices.contains(sender.tag) else { return }
        let preset = presetButtons[sender.tag].preset
        viewModel.updateCanvas { style in
            style.background = .gradient(preset)
            // 若用户此前将四周留白拉为 0%，选择壁纸时自动恢复 6% 黄金留白，确保背景立即可见且导出不丢失
            if style.paddingRatio < 0.01 {
                style.paddingRatio = 0.06
            }
        }
    }

    private func applyCurrentDesktopWallpaper() {
        let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            ToastPresenter.show("未能定位当前屏幕，可改用「导入图片…」选择本地壁纸", tone: .warning, category: .recordingAndStudio)
            return
        }
        if let directURL = Self.resolveStaticDesktopWallpaperURL(for: screen) {
            applyWallpaperURL(directURL, blurRadius: 4.0)
            return
        }
        // macOS 动态航拍视频壁纸（Aerial .mov / 受保护系统壁纸）：通过 ScreenCaptureKit 截取纯净桌面壁纸层
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
            ?? CGMainDisplayID()
        let backingScale = max(1.0, screen.backingScaleFactor)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let snapURL = await Self.captureDesktopLayerSnapshot(displayID: displayID, backingScale: backingScale) {
                self.applyWallpaperURL(snapURL, blurRadius: 4.0)
            } else {
                ToastPresenter.show("未能读取当前系统桌面壁纸，可改用「导入图片…」选择本地壁纸", tone: .warning, category: .recordingAndStudio)
            }
        }
    }

    private func applyWallpaperURL(_ url: URL, blurRadius: Double) {
        viewModel.updateCanvas { style in
            style.background = .image(path: url.path, blurRadius: blurRadius)
            if style.paddingRatio < 0.01 {
                style.paddingRatio = 0.06
            }
        }
    }

    private static var managedDesktopWallpaperURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("anShot", isDirectory: true)
            .appendingPathComponent("Wallpapers", isDirectory: true)
            .appendingPathComponent("desktop-wallpaper.jpg")
    }

    private static func isManagedDesktopWallpaperPath(_ path: String) -> Bool {
        if path == managedDesktopWallpaperURL.path { return true }
        if let screen = NSScreen.main ?? NSScreen.screens.first,
           let sysURL = NSWorkspace.shared.desktopImageURL(for: screen),
           sysURL.path == path {
            return true
        }
        return false
    }

    /// 优先零延迟读取 `NSWorkspace.desktopImageURL`（兼容静态图片与壁纸文件夹）。
    private static func resolveStaticDesktopWallpaperURL(for screen: NSScreen) -> URL? {
        guard let rawURL = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rawURL.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue, canDecodeImage(at: rawURL) {
            return rawURL
        }
        if isDir.boolValue, let firstInDir = firstDecodableImage(in: rawURL) {
            return firstInDir
        }
        return nil
    }

    private static func canDecodeImage(at url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }
        return w > 16 && h > 16
    }

    private static func firstDecodableImage(in directory: URL) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let exts: Set<String> = ["heic", "jpg", "jpeg", "png", "webp", "tiff"]
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if exts.contains(item.pathExtension.lowercased()), canDecodeImage(at: item) {
                return item
            }
        }
        return nil
    }

    /// 通过 ScreenCaptureKit 精准截取纯净桌面壁纸层（无任何应用窗口或桌面图标），完美兼容 macOS Sonoma/Sequoia 动态航拍壁纸。
    private static func captureDesktopLayerSnapshot(
        displayID: CGDirectDisplayID,
        backingScale: CGFloat
    ) async -> URL? {
        guard #available(macOS 14.0, *) else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                return nil
            }
            let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))
            let desktopIconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
            let displayRect = CGDisplayBounds(display.displayID)
            let wallpaperWindows = content.windows.filter { win in
                win.windowLayer >= desktopLevel
                    && win.windowLayer < desktopIconLevel
                    && win.frame.intersects(displayRect)
            }
            guard !wallpaperWindows.isEmpty else { return nil }

            let filter = SCContentFilter(display: display, including: wallpaperWindows)
            let config = SCStreamConfiguration()
            let scale = min(2.0, max(1.0, backingScale))
            config.width = max(640, Int((CGFloat(display.width) * scale).rounded()))
            config.height = max(360, Int((CGFloat(display.height) * scale).rounded()))
            config.showsCursor = false
            config.capturesAudio = false

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            let destURL = managedDesktopWallpaperURL
            let dir = destURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return destURL
        } catch {
            return nil
        }
    }

    private func presentImportWallpaperPanel() {
        let openPanel = NSOpenPanel()
        openPanel.title = "选择背景壁纸图片"
        openPanel.prompt = "设为壁纸"
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        openPanel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .webP, .image]
        let applySelected: (URL) -> Void = { [weak self] url in
            self?.viewModel.updateCanvas { style in
                style.background = .image(path: url.path, blurRadius: 3.0)
                if style.paddingRatio < 0.01 {
                    style.paddingRatio = 0.06
                }
            }
        }
        if let win = window {
            openPanel.beginSheetModal(for: win) { response in
                guard response == .OK, let url = openPanel.url else { return }
                MainActor.assumeIsolated { applySelected(url) }
            }
        } else if openPanel.runModal() == .OK, let url = openPanel.url {
            applySelected(url)
        }
    }
}

// MARK: - 辅助容器与自绘细进度条

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class StudioCardContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = AnShotTheme.cardBackground.cgColor
        layer?.borderColor = AnShotTheme.cardBorder.cgColor
    }
}

/// 精致极细圆角进度条（替代原生厚蓝系统进度条）。
private final class StudioSlimProgressBar: NSView {
    var progress: Double = 0 {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 5))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 5).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg = isDark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.10)
        AnShotTheme.fillRoundedRect(bounds, radius: bounds.height * 0.5, color: bg, in: ctx)

        let p = CGFloat(min(1, max(0, progress)))
        if p > 0.005 {
            let fill = CGRect(x: 0, y: 0, width: max(bounds.height, bounds.width * p), height: bounds.height)
            AnShotTheme.fillRoundedRect(fill, radius: bounds.height * 0.5, color: AnShotTheme.accent, in: ctx)
        }
    }
}

/// 演播室壁纸渐变色块按钮（Apple G2 圆角 + 悬停微浮 + 强调蓝光环）。
private final class StudioSwatchButton: NSButton {
    private let swatchTitle: String?
    private let colorA: NSColor?
    private let colorMid: NSColor?
    private let colorB: NSColor?
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    var isSelectedSwatch = false {
        didSet { if oldValue != isSelectedSwatch { needsDisplay = true } }
    }

    init(title: String?, colorA: NSColor?, colorMid: NSColor? = nil, colorB: NSColor?) {
        self.swatchTitle = title
        self.colorA = colorA
        self.colorMid = colorMid
        self.colorB = colorB
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 32).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持从 nib 构造") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 2, dy: 2)
        let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 7.5)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        if let colorA, let colorB {
            let colors: [CGColor]
            let locs: [CGFloat]
            if let colorMid {
                colors = [colorA.cgColor, colorMid.cgColor, colorB.cgColor]
                locs = [0, 0.5, 1]
            } else {
                colors = [colorA.cgColor, colorB.cgColor]
                locs = [0, 1]
            }
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: locs
            ) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.minX, y: rect.maxY),
                    end: CGPoint(x: rect.maxX, y: rect.minY),
                    options: []
                )
            }
        } else {
            // 「无背景」斜线透明棋盘感表达
            AnShotTheme.insetBackground.setFill()
            ctx.fill(rect)
            ctx.setStrokeColor(NSColor.tertiaryLabelColor.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(1.2)
            ctx.move(to: CGPoint(x: rect.minX + 6, y: rect.minY + 6))
            ctx.addLine(to: CGPoint(x: rect.maxX - 6, y: rect.maxY - 6))
            ctx.strokePath()
        }
        ctx.restoreGState()

        let strokePath = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 7.5)
        ctx.addPath(strokePath)
        if isSelectedSwatch {
            ctx.setStrokeColor(AnShotTheme.accent.cgColor)
            ctx.setLineWidth(2.2)
        } else {
            ctx.setStrokeColor((isHovered ? NSColor.labelColor.withAlphaComponent(0.35) : AnShotTheme.cardBorder).cgColor)
            ctx.setLineWidth(0.9)
        }
        ctx.strokePath()

        if let swatchTitle, colorA == nil {
            let attr = NSAttributedString(string: swatchTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor
            ])
            let s = attr.size()
            attr.draw(at: CGPoint(x: rect.midX - s.width * 0.5, y: rect.midY - s.height * 0.5))
        }
    }
}
