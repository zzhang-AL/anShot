//
//  AnnotationToolbarLayout.swift
//  AnShotUI
//
//  标注工具栏的布局：常量、条目身份与位置计算。
//
//  ── 为什么把布局从视图里拿出来 ────────────────────────────
//
//  绘制、命中判定与诊断三处必须读**同一份**结果：它们一旦各自计算，
//  就会出现「按钮画在这里、可点击区域在那边」。首版正是绘制时忘了加面板纵向
//  偏移，于是按钮画在主栏位置、热区在下方，整个面板看起来完全错乱——
//  而这类缺陷在自动化里只能靠「按坐标合成点击」才暴露得出来。
//
//  这里不持有视图与绘图上下文：输入是当前工具、样式、历史可用性与展开状态，
//  输出是每个条目的区域。因此它可以被独立断言，也不依赖窗口是否在屏上。
//

import AnShotCore
import AppKit

/// 工具栏的布局计算。
struct AnnotationToolbarLayout {

    // MARK: - 布局常量

    static let barHeight: CGFloat = 40
    static let panelHeight: CGFloat = 36
    static let panelGap: CGFloat = 9
    static let panelArrowHeight: CGFloat = 6
    static let panelArrowWidth: CGFloat = 13
    static let padding: CGFloat = 10
    /// 主栏最左侧 6 点微粒拖拽握把占位宽（清晰暗示用户可按住拖移工具栏，双击一键复位）。
    static let dragHandleWidth: CGFloat = 10
    /// 主栏首个按钮的起始横坐标（左留白 + 拖拽握把）。
    static var firstBarItemX: CGFloat { padding + dragHandleWidth }
    static let itemSpacing: CGFloat = 2
    static let groupSpacing: CGFloat = 12
    static let separatorWidth: CGFloat = 1
    static let iconButtonSize: CGFloat = 30
    static let swatchSize: CGFloat = 18
    static let swatchSpacing: CGFloat = 6
    static let textButtonMinWidth: CGFloat = 36

    /// 主栏一键直达的高频工具（90% 日常标注场景 1 次点击切换，无需先展开二级面板）。
    static let primaryTools: [AnnotationTool] = [
        .pointer, .rectangle, .ellipse, .arrow, .freehand,
        .highlight, .text, .mosaic, .numbering, .spotlight,
    ]

    /// 收纳在「更多工具」中的次高频工具（点击主栏 `.moreTools` 在精巧二级气泡内切换，激活时主栏直接展示对应图标）。
    static let secondaryTools: [AnnotationTool] = [
        .line, .curvedArrow, .measure, .magnifier,
    ]

    /// 判断工具是否归属「更多工具」收纳槽。
    static func isSecondaryTool(_ tool: AnnotationTool) -> Bool {
        secondaryTools.contains(tool)
    }

    /// 二级气泡面板相对主栏的展开方向。
    enum PanelPlacement: Equatable, Sendable {
        /// 面板位于主栏下方，顶部绘制向上尖角 `▲` 指向激活工具。
        case below
        /// 面板位于主栏上方，底部绘制向下尖角 `▼` 指向激活工具。
        case above
    }

    // MARK: - 滑块几何

    /// 滑块的占用宽度：标识图标 + 轨道 + 右侧读数。
    ///
    /// 106pt 比它取代的控件（三个 28pt 图标按钮 + 两个 2pt 间距 = 88pt）宽 18pt，
    /// 这是有意的：轨道太短时 1~24 的范围内每一像素只能分到不到 2pt，
    /// 拖动会显得「一格一格地跳」。面板总宽因此从 535pt 增至 553pt，
    /// 仍在常见屏幕宽度内。
    ///
    /// 后来加进去的标识图标（左端 16pt）**没有再占宽**：
    /// 从一个滑块扩成两个之后（箭头工具下同时出现线宽与箭头大小），
    /// 两者只靠「轨道 + 数字」完全同形，用户分不出哪个控制什么；
    /// 图标从原有的 106pt 里重新分配（轨道从 68pt 收到 48pt），
    /// 面板宽度保持不变。代价仅是拖动精度略降，而 48pt 覆盖 1~24px
    /// 仍是每像素 2pt，足够精确。
    static let sliderWidth: CGFloat = 114
    /// 滑块左端标识图标的尺寸。
    static let sliderIconSize: CGFloat = 16
    /// 标识图标与轨道之间的间距。
    static let sliderIconGap: CGFloat = 5
    /// 滑块右端留给数值读数的宽度。按最长读数「24.5」定：
    /// 11pt 字体下约 22pt，留 26pt 才不会顶到面板右边缘。
    static let sliderValueWidth: CGFloat = 26
    /// 轨道两端各留的余量（至少容下手柄半径），避免手柄贴到条目边界之外。
    static let sliderTrackInset: CGFloat = 6
    /// 轨道高度。
    static let sliderTrackHeight: CGFloat = 3.5

    /// 放大镜倍率展示文案（如 1.5x / 2x / 3x）。
    static func formatZoomLabel(_ zoom: Double) -> String {
        if abs(zoom - zoom.rounded()) < 0.001 {
            return "\(Int(zoom.rounded()))x"
        }
        return String(format: "%.1fx", zoom)
    }

    /// 滑块轨道在条目矩形内的位置。
    ///
    /// 绘制、命中、诊断三处必须读这一份几何。滑块是工具栏上唯一
    /// 「值由坐标决定」的控件，两边各算一次必然错位：轨道画在 A 处、
    /// 拖动却从 B 处取值，表现就是「指针还没到尽头，值已经到顶了」。
    static func sliderTrack(in rect: CGRect) -> CGRect {
        let left = rect.minX + sliderIconSize + sliderIconGap + sliderTrackInset
        let right = rect.maxX - sliderValueWidth - sliderTrackInset
        return CGRect(
            x: left,
            y: rect.midY - sliderTrackHeight / 2,
            width: max(1, right - left),
            height: sliderTrackHeight
        )
    }

    /// 把横坐标映射成滑块的 0...1 比例；越界钳制。
    static func sliderFraction(of x: CGFloat, in rect: CGRect) -> Double {
        let track = sliderTrack(in: rect)
        guard track.width > 0 else { return 0 }
        let clamped = min(max(x, track.minX), track.maxX)
        return Double((clamped - track.minX) / track.width)
    }

    // MARK: - 条目身份

    /// 可点击项的身份。
    ///
    /// 不是 `private`：诊断需要按语义拿到项的真实坐标来合成点击。
    /// 直接调编辑器方法证明不了「按钮画在哪里、点击落在哪里」，
    /// 而那正是 P4 出过问题的地方。
    enum Kind: Hashable {
        case family(AnnotationTool.Family)
        case tool(AnnotationTool)
        /// 主栏「更多工具」收纳槽（包含直线、曲线箭头、测量与放大镜；激活其中之一时动态显示该工具图标）。
        case moreTools
        case color(RGBAColor)
        /// 线宽滑块（连续值）。取代了旧的三档按钮：线宽是连续量，
        /// 档位制在细线/粗线两头都不够用。
        case lineWidthSlider
        /// 箭头头部大小滑块（连续倍率，仅箭头类工具）。
        case arrowHeadScaleSlider
        case fontSize(Double)
        case mosaicMode(MosaicToolMode)
        /// 马赛克打码效果（像素化 / 高斯模糊）。
        case mosaicEffectMode(MosaicMode)
        case mosaicBlockSize(Double)
        /// 涂抹笔刷大小滑块（连续值，仅涂抹模式）。
        case mosaicBrushDiameterSlider
        /// 形状工具的手绘风格开关。
        case sketchyToggle
        /// 矩形/椭圆的填充开关。
        case fillToggle
        /// 文字粗体开关。
        case textBoldToggle
        /// 文字斜体开关。
        case textItalicToggle
        /// 文字字体族循环切换按钮。
        case textFontFamily
        /// 聚光灯压暗透明度档位。
        case spotlightDimOpacity(Double)
        /// 聚光灯焦点轮廓形状（圆角矩形 / 椭圆）。
        case spotlightShape(SpotlightShape)
        /// 聚光灯背景柔焦景深开关。
        case spotlightBlurToggle
        /// 编号圆的半径（仅编号工具）。
        case numberingRadius(Double)
        /// 放大镜倍率（仅放大镜工具）。
        case magnifierZoom(Double)
        /// 曲线箭头的弯曲程度（仅曲线箭头工具）。
        case curvedArrowBend(Double)
        case colorButton
        case colorPicker
        case undo
        case redo
        case copy
        case save
        /// 一键取消并退出覆盖层（等价于 `Esc`）。
        case cancel
        /// 以当前选区直接开始录制（不做标注，直接进入录制流程）。
        case record
        /// 以当前选区开始滚动截图（长截图）。
        case longScreenshot
        /// 识别当前选区里的文字（OCR）。
        case recognizeText
        /// 把当前截图钉在屏幕上（固定截图）。
        case pin
        /// 删除当前选中的标注。只在指针工具 + 有选中时出现。
        case deleteSelected

        /// 对应可隐藏主栏槽位的持久化标识（用于设置页按槽位显隐工具栏项）。
        var customizableSlotID: String? {
            switch self {
            case .record: return "record"
            case .longScreenshot: return "longScreenshot"
            case .recognizeText: return "recognizeText"
            case .pin: return "pin"
            case .undo: return "undo"
            case .redo: return "redo"
            case .cancel: return "cancel"
            default: return nil
            }
        }
    }

    /// 一个已布局的条目。
    struct Item {
        let kind: Kind
        let rect: CGRect
        let isEnabled: Bool
    }

    // MARK: - 布局输入

    var tool: AnnotationTool = .pointer
    var style: AnnotationStyle = .default
    var canUndo = false
    var canRedo = false
    /// 面板是否展开。点当前分组会收起，再点展开。
    var isPanelExpanded = true
    /// 是否显示「录制 / 长截图」两个动态抓屏动作。
    ///
    /// 编辑磁盘图片、独立窗体截图或历史图片时，动态录制与长截图没有意义，但 OCR 识别文字
    /// 直接作用于当前画布位图，因此 OCR 独立保留并始终可用。
    var allowsCaptureActions = true
    /// 指针工具下是否有被选中的标注。
    ///
    /// 指针分组本身没有可调项，面板只在「有选中标注」时才有内容；
    /// 没有选中时面板仍是空的（不占高度，也不画背景）。
    var hasSelectedAnnotation = false
    /// 选中的标注是否与当前激活工具同类型（绘图工具跨类型选中异类标注时自动切为检查面板）。
    var selectedAnnotationMatchesTool = true
    /// 选中的标注是否是文字。
    ///
    /// 文字的样式槽是字号而不是线宽，面板据此换掉那一组控件。
    /// 只在 `hasSelectedAnnotation` 为真时有意义。
    var selectedAnnotationIsText = false
    /// 选中的标注是否是高亮荧光笔（面板改用半透明荧光色板）。
    var selectedAnnotationIsHighlight = false
    /// 选中的标注是否有可改的颜色槽（马赛克是像素处理，没有颜色）。
    var selectedAnnotationSupportsColor = true
    /// 选中的标注是否有可改的线宽（高亮与文字没有线宽；文字改用字号）。
    ///
    /// 不支持的条目连位置都不占：摆一个点了没反应的滑块
    /// 与工具栏里放一个无效按钮是同一种缺陷。
    var selectedAnnotationSupportsLineWidth = true
    /// 选中的标注是否支持手绘风格开关。
    var selectedAnnotationSupportsSketchy = false
    /// 选中的标注是否支持填充切换（矩形 / 椭圆）。
    var selectedAnnotationSupportsFill = false
    /// 选中的标注是否为聚光灯。
    var selectedAnnotationIsSpotlight = false
    /// 选中的标注是否支持马赛克打码效果切换（像素化 / 高斯模糊）。
    var selectedAnnotationSupportsMosaicEffect = false
    /// 二级面板相对主栏的展开方向（由外层根据选区剩余空间决定）。
    var panelPlacement: PanelPlacement = .below
    /// 用户隐藏的主工具栏槽位集合（隐藏按钮但保留快捷键）。
    var hiddenSlots: Set<String> = []

    /// 主栏工具区的深度自定义配置（槽位顺序 / 自由分割线 / 隐藏工具）。
    ///
    /// 默认值 = `primaryTools + secondaryTools` 的全量顺序，生成结果与改造前的
    /// 「10 个高频工具 + 更多工具槽」逐点一致；任何自定义都只是在同一套排布规则上改写槽位序列。
    var customizationProfile: ToolbarCustomizationProfile =
        .defaultProfile(for: AnnotationToolbarLayout.defaultToolSlotIdentifiers)

    /// 主栏工具区默认槽位标识（高频直达在前，更多工具收纳在后的既有顺序）。
    static let defaultToolSlotIdentifiers: [String] = (primaryTools + secondaryTools).map(\.rawValue)

    /// 旧版 `AppSettings.toolbarHiddenSlots` 可表达的抓屏/历史/输出动作槽位。
    ///
    /// 这些标识不属于 `AnnotationTool`，但可与工具标识一起存放于 `hiddenTools`，
    /// 从而让旧隐藏集合与新的工具栏自定义配置共用一套隐藏语义。
    static let actionSlotIdentifiers: Set<String> = [
        "record", "longScreenshot", "recognizeText", "pin",
        "undo", "redo", "cancel",
    ]

    /// 供用户定制显隐的主工具栏可选槽位元数据列表。
    static let customizableSlotCatalog: [(id: String, title: String)] = [
        ("record", "录制选区"),
        ("longScreenshot", "滚动长截图"),
        ("recognizeText", "识别文字 (OCR)"),
        ("pin", "钉在屏幕上 (⌘P)"),
        ("undo", "撤销 / 重做"),
        ("cancel", "取消按钮 (✕)"),
    ]

    /// 工具标识 → 工具枚举。
    static func tool(forIdentifier identifier: String) -> AnnotationTool? {
        AnnotationTool(rawValue: identifier)
    }

    /// 当前生效的自定义配置。
    ///
    /// - 槽位先按默认工具清单规范化（去重、剔除未知项、补齐新增工具），
    ///   与 `ToolbarCustomizationProfile.normalized` 的自愈契约一致；
    /// - 隐藏集合读取**原始值**：动作槽位（record / undo 等）不在工具清单里，
    ///   规范化会将其剔除，但它们正是旧隐藏集合的桥接目标。
    private var effectiveCustomizationProfile: ToolbarCustomizationProfile {
        let known = Self.defaultToolSlotIdentifiers
        let normalizedSlots = customizationProfile.normalized(against: known).slots
        let slots = normalizedSlots.isEmpty
            ? ToolbarCustomizationProfile.defaultProfile(for: known).slots
            : normalizedSlots
        return ToolbarCustomizationProfile(
            slots: slots,
            hiddenTools: customizationProfile.hiddenTools,
            toolDefaults: customizationProfile.toolDefaults
        )
    }

    /// 工具区应显示的次高频工具（按自定义槽位顺序，跳过隐藏项）。
    private var visibleSecondaryTools: [AnnotationTool] {
        var result: [AnnotationTool] = []
        var seen = Set<AnnotationTool>()
        for slot in effectiveCustomizationProfile.slots {
            guard let identifier = slot.toolIdentifier,
                  !customizationProfile.hiddenTools.contains(identifier),
                  let tool = Self.tool(forIdentifier: identifier),
                  Self.isSecondaryTool(tool),
                  seen.insert(tool).inserted else {
                continue
            }
            result.append(tool)
        }
        return result.isEmpty ? Self.secondaryTools : result
    }

    // MARK: - 查询与尺寸

    /// 某个可点击项的中心点（本视图坐标）；不存在或不可用时为 nil。
    func itemCenter(_ kind: Kind) -> CGPoint? {
        if let item = layoutBar().items.first(where: { $0.kind == kind }) {
            return CGPoint(x: item.rect.midX, y: item.rect.midY)
        }
        if let item = layoutPanel().items.first(where: { $0.kind == kind }) {
            return CGPoint(x: item.rect.midX, y: item.rect.midY)
        }
        return nil
    }

    /// 当前所有可见项及其中心，便于诊断整体检查。
    func visibleItemCenters() -> [Kind: CGPoint] {
        var result: [Kind: CGPoint] = [:]
        for item in layoutBar().items {
            result[item.kind] = CGPoint(x: item.rect.midX, y: item.rect.midY)
        }
        for item in layoutPanel().items {
            result[item.kind] = CGPoint(x: item.rect.midX, y: item.rect.midY)
        }
        return result
    }

    /// 主栏尺寸。
    var barSize: CGSize {
        layoutBar().size
    }

    /// 当前分组的面板尺寸；该组没有设置项时为 `.zero`。
    var panelSize: CGSize {
        guard isPanelExpanded else { return .zero }
        return rawPanelContent().size
    }

    /// 计算二级面板尖角相对工具栏局部坐标系的锚点横坐标（精准对准主栏当前激活工具图标中心）。
    func panelAnchorX() -> CGFloat {
        let bar = layoutBar()
        let barWidth = bar.size.width
        guard barWidth > 0 else { return 0 }
        let targetKind: Kind = Self.isSecondaryTool(tool) ? .moreTools : .tool(tool)
        let centerX = bar.items.first(where: { $0.kind == targetKind })?.rect.midX
            ?? bar.items.first?.rect.midX
            ?? (Self.firstBarItemX + Self.iconButtonSize / 2)
        let minAnchor = min(barWidth / 2, 16)
        let maxAnchor = max(minAnchor, barWidth - 16)
        return min(max(centerX, minAnchor), maxAnchor)
    }

    /// 二级属性气泡的水平原点：以当前激活工具按钮为中心优雅居中，并钳制在工具栏总宽内。
    var panelOriginX: CGFloat {
        let panelW = panelSize.width
        guard panelW > 0 else { return 0 }
        let totalW = max(barSize.width, panelW)
        let ideal = panelAnchorX() - panelW / 2
        return min(max(0, ideal), max(0, totalW - panelW)).rounded()
    }

    /// 主栏实际可见胶囊区域（工具栏局部坐标系）。
    var barFrame: CGRect {
        CGRect(origin: CGPoint(x: 0, y: barOriginY), size: barSize)
    }

    /// 二级属性气泡实际可见区域（工具栏局部坐标系；收起或无内容时为 `.zero`）。
    var panelFrame: CGRect {
        let size = panelSize
        guard size.height > 0 else { return .zero }
        return CGRect(x: panelOriginX, y: panelOriginY, width: size.width, height: size.height)
    }

    /// 精准命中判定：仅对实际可见的主栏或二级气泡（含尖角区）返回 `true`，其余透明空气区 100% 穿透回画布。
    func containsInteractivePoint(_ point: CGPoint) -> Bool {
        if barFrame.contains(point) {
            return true
        }
        let panel = panelFrame
        guard panel.height > 0 else { return false }
        if panel.contains(point) {
            return true
        }
        // 尖角小三角区域也纳入命中，防止鼠标沿尖角从主栏滑向二级气泡时中途触发 mouseExited。
        let anchorX = panelAnchorX()
        let halfW = Self.panelArrowWidth / 2 + 4
        let arrowRect: CGRect
        switch panelPlacement {
        case .below:
            arrowRect = CGRect(
                x: anchorX - halfW,
                y: barFrame.maxY,
                width: halfW * 2,
                height: max(0, panel.minY - barFrame.maxY)
            )
        case .above:
            arrowRect = CGRect(
                x: anchorX - halfW,
                y: panel.maxY,
                width: halfW * 2,
                height: max(0, barFrame.minY - panel.maxY)
            )
        }
        return arrowRect.contains(point)
    }

    /// 整个工具栏（主栏 + 面板）的尺寸。
    var toolbarSize: CGSize {
        let bar = barSize
        let panel = panelSize
        guard panel.height > 0 else { return bar }
        return CGSize(
            width: max(bar.width, panel.width),
            height: bar.height + Self.panelGap + panel.height
        )
    }

    /// 主栏在工具栏局部坐标系中的纵向原点（`.below` 为 0，`.above` 时让出上方二级气泡高度）。
    var barOriginY: CGFloat {
        let panel = panelSize
        guard panel.height > 0, panelPlacement == .above else { return 0 }
        return panel.height + Self.panelGap
    }

    /// 二级气泡面板在工具栏局部坐标系中的纵向原点。
    var panelOriginY: CGFloat {
        guard panelSize.height > 0 else { return 0 }
        return panelPlacement == .above ? 0 : (Self.barHeight + Self.panelGap)
    }

    /// 根据选区在视口中的位置决定二级面板是向下展开还是向上翻转展开。
    static func preferredPanelPlacement(
        selection: CGRect,
        toolbarSize: CGSize,
        labelReserve: CGFloat,
        aboveLabelReserve: CGFloat? = nil,
        viewBounds: CGRect,
        gap: CGFloat,
        safeInsets: NSEdgeInsets = NSEdgeInsetsZero
    ) -> PanelPlacement {
        let topMargin = max(gap, safeInsets.top + gap)
        let bottomMargin = max(gap, safeInsets.bottom + gap)
        let minYBound = viewBounds.minY + topMargin
        let maxYBound = viewBounds.maxY - bottomMargin

        let below = selection.maxY + labelReserve + gap
        if below + toolbarSize.height <= maxYBound && below >= minYBound {
            return .below
        }
        let topReserve = aboveLabelReserve ?? labelReserve
        let above = selection.minY - topReserve - gap - toolbarSize.height
        if above >= minYBound && above + toolbarSize.height <= maxYBound {
            return .above
        }
        return .below
    }

    /// 工具栏相对选区的落点（本视图坐标）。
    ///
    /// 三级避让：优先贴在选区下方（若下方有尺寸胶囊则避让）；放不下翻到选区上方（避让上方尺寸胶囊）；
    /// 两边都不够就落在视图内，宁可紧贴也不越界。
    static func toolbarOrigin(
        selection: CGRect,
        toolbarSize: CGSize,
        labelReserve: CGFloat,
        aboveLabelReserve: CGFloat? = nil,
        viewBounds: CGRect,
        gap: CGFloat,
        safeInsets: NSEdgeInsets = NSEdgeInsetsZero
    ) -> CGPoint {
        let topMargin = max(gap, safeInsets.top + gap)
        let bottomMargin = max(gap, safeInsets.bottom + gap)
        let leftMargin = max(gap, safeInsets.left + gap)
        let rightMargin = max(gap, safeInsets.right + gap)

        let minXBound = viewBounds.minX + leftMargin
        let maxXBound = max(minXBound, viewBounds.maxX - rightMargin - toolbarSize.width)
        let minYBound = viewBounds.minY + topMargin
        let maxYBound = viewBounds.maxY - bottomMargin

        let topReserve = aboveLabelReserve ?? labelReserve
        let below = selection.maxY + labelReserve + gap
        let above = selection.minY - topReserve - gap - toolbarSize.height

        let y: CGFloat
        if below + toolbarSize.height <= maxYBound && below >= minYBound {
            y = below
        } else if above >= minYBound && above + toolbarSize.height <= maxYBound {
            y = above
        } else {
            // 选区几乎占满整个可见视口（整屏截图、图片/长截图滚动编辑）：上下都放不下。
            // 放当前可视区顶部安全区下方而不是底部——尺寸标签在下方，且滚动长图时始终随视口可见。
            y = minYBound
        }

        // 水平方向与选区左对齐，并钳制在可见视口安全区内。
        let x = min(max(minXBound, selection.minX), maxXBound)
        return CGPoint(x: x, y: y)
    }

    // MARK: - 布局

    func layoutBar() -> (items: [Item], size: CGSize) {
        let baseY = barOriginY
        let centerY = baseY + (Self.barHeight - Self.iconButtonSize) / 2
        let iconSize = CGSize(width: Self.iconButtonSize, height: Self.iconButtonSize)
        var cursor = ItemRowCursor(x: Self.firstBarItemX)

        func isVisible(_ kind: Kind) -> Bool {
            guard let slot = kind.customizableSlotID else { return true }
            // 隐藏来源有两处：旧版 `hiddenSlots`（AppSettings 持久化）与新的
            // `customizationProfile.hiddenTools`（工具栏自定义存储），取并集。
            let hiddenByProfile = customizationProfile.hiddenTools.contains(slot)
            if slot == "redo" {
                return !hiddenByProfile
                    && !hiddenSlots.contains("undo")
                    && !hiddenSlots.contains("redo")
            }
            return !hiddenByProfile && !hiddenSlots.contains(slot)
        }

        func place(_ kind: Kind, leading: CGFloat, isEnabled: Bool = true) {
            cursor.append(kind, leading: leading, size: iconSize, y: centerY, isEnabled: isEnabled)
        }

        // 主栏工具区：严格按自定义槽位顺序排布。
        //
        // 规则（与改造前的默认布局逐点等价）：
        // - 普通工具按槽位顺序各占一个按钮，首个按钮贴 `firstBarItemX`；
        // - 次高频工具（直线/曲线箭头/测量/放大镜）收纳为唯一的 `.moreTools` 槽，
        //   出现在槽位序列中**第一个**次高频工具的位置；
        // - `.separator` 不占宽度，只把**下一个**条目之前的间距提升为 `groupSpacing`
        //   （渲染器据此自动绘制组间细分隔线）；首部分割线与连续分割线自动忽略。
        var hasPlacedToolSlot = false
        var pendingSeparator = false
        var didPlaceMoreTools = false

        func placeToolSlot(_ kind: Kind) {
            let leading: CGFloat = hasPlacedToolSlot
                ? (pendingSeparator ? Self.groupSpacing : Self.itemSpacing)
                : 0
            place(kind, leading: leading)
            hasPlacedToolSlot = true
            pendingSeparator = false
        }

        for slot in effectiveCustomizationProfile.slots {
            switch slot {
            case .separator:
                // 首部分割线没有可分隔的目标，直接忽略。
                if hasPlacedToolSlot {
                    pendingSeparator = true
                }
            case let .tool(identifier):
                guard !customizationProfile.hiddenTools.contains(identifier),
                      let annotationTool = Self.tool(forIdentifier: identifier) else {
                    continue
                }
                if Self.isSecondaryTool(annotationTool) {
                    guard !didPlaceMoreTools else { continue }
                    placeToolSlot(.moreTools)
                    didPlaceMoreTools = true
                } else {
                    placeToolSlot(.tool(annotationTool))
                }
            }
        }

        // 历史组。
        let showUndo = isVisible(.undo)
        let showRedo = isVisible(.redo)
        if showUndo {
            place(.undo, leading: Self.groupSpacing, isEnabled: canUndo)
        }
        if showRedo {
            place(.redo, leading: showUndo ? Self.itemSpacing : Self.groupSpacing, isEnabled: canRedo)
        }

        // 抓屏与扩展动作组（录屏 / 长截图 / OCR / 钉住贴图）与最终输出组（复制 / 保存 / 取消）分两组排布，
        // 组间以 `groupSpacing` 隔开并渲染竖向细分隔线，让主栏视觉层次一目了然。
        var captureAndUtilityKinds: [Kind] = []
        if allowsCaptureActions {
            if isVisible(.record) { captureAndUtilityKinds.append(.record) }
            if isVisible(.longScreenshot) { captureAndUtilityKinds.append(.longScreenshot) }
        }
        if isVisible(.recognizeText) { captureAndUtilityKinds.append(.recognizeText) }
        if isVisible(.pin) { captureAndUtilityKinds.append(.pin) }

        for (index, kind) in captureAndUtilityKinds.enumerated() {
            place(kind, leading: index == 0 ? Self.groupSpacing : Self.itemSpacing)
        }

        var finishKinds: [Kind] = [.copy, .save]
        if isVisible(.cancel) { finishKinds.append(.cancel) }
        for (index, kind) in finishKinds.enumerated() {
            place(kind, leading: index == 0 ? Self.groupSpacing : Self.itemSpacing)
        }

        // 右侧留白
        cursor.advance(Self.padding)

        return (cursor.items, CGSize(width: cursor.x, height: Self.barHeight))
    }

    /// 顺序排布条目的游标。
    ///
    /// 抽出来的理由：`layoutBar` 与 `layoutShapePanel` 原先共有 20 余处
    /// 「append 一个条目 + 把 x 前进一格」的重复样板，每处的差异只有
    /// 条目身份、尺寸、纵坐标、可用性、以及**它前面要留多少空隙**。
    /// 逐处展开不仅冗长，还会让「每个条目都落在自己的位置上、互不重叠」
    /// 这一不变量埋没在重复里——而它一旦被写错一处，表现是某个图标偏几像素，
    /// 肉眼要对照才发现（`AnnotationToolbarLayoutTests` 现在能拦住）。
    ///
    /// `leading` 表达「这个条目**之前**的空隙」而不是上一个之后的：
    /// 这样每个条目的间距要求都写在它自己那一行，读代码时不必回看上一行。
    private struct ItemRowCursor {
        private(set) var items: [Item] = []
        private(set) var x: CGFloat

        init(x: CGFloat) {
            self.x = x
        }

        /// 追加一个条目，并在它之前留出 `leading` 的空隙。
        mutating func append(
            _ kind: Kind,
            leading: CGFloat,
            size: CGSize,
            y: CGFloat,
            isEnabled: Bool = true
        ) {
            x += leading
            items.append(Item(
                kind: kind,
                rect: CGRect(x: x, y: y, width: size.width, height: size.height),
                isEnabled: isEnabled
            ))
            x += size.width
        }

        /// 在当前光标处再前进一段距离（用于末尾留白）。
        mutating func advance(_ distance: CGFloat) {
            x += distance
        }
    }

    private func rawPanelContent() -> (items: [Item], size: CGSize) {
        guard isPanelExpanded else {
            return ([], .zero)
        }
        if tool == .pointer {
            guard hasSelectedAnnotation else {
                return ([], .zero)
            }
            return layoutPointerSelectionPanel()
        }
        // 绘图工具下跨类型选中已有标注（如矩形工具下点中文字/马赛克/高亮/聚光灯）：
        // 自动切换为匹配选中标注能力的属性检查面板，避免控件与当前对象不匹配。
        if hasSelectedAnnotation, !selectedAnnotationMatchesTool {
            return layoutPointerSelectionPanel()
        }
        if Self.isSecondaryTool(tool) {
            return layoutSecondaryToolsPanel()
        }
        switch tool {
        case .text:
            return layoutTextPanel()
        case .mosaic:
            return layoutMosaicPanel()
        default:
            return layoutShapePanel()
        }
    }

    func layoutPanel() -> (items: [Item], size: CGSize) {
        let content = rawPanelContent()
        guard content.size.height > 0 else {
            return ([], .zero)
        }

        // 面板项一律返回**含横向居中与纵向偏移的绝对坐标**，随激活工具水平居中并随 `panelPlacement` 上下翻转。
        let offsetX = panelOriginX
        let offsetY = panelOriginY
        let shifted = content.items.map { item in
            Item(
                kind: item.kind,
                rect: item.rect.offsetBy(dx: offsetX, dy: offsetY),
                isEnabled: item.isEnabled
            )
        }
        return (shifted, content.size)
    }

    /// 指针 + 选中：颜色、线宽（文字为字号）与删除。
    ///
    /// 控件与绘制工具的面板**同源**：色卡、滑块、字号档位都复用
    /// `AnnotationStyle` 的同一份取值，因此样式面板不会出现两套外观。
    /// 差别只在语义——这里的每次改动都作用于**选中的那一条**标注
    ///（见 `OverlayView` 的工具栏回调），而不是「下一笔用什么样式」。
    private func layoutPointerSelectionPanel() -> (items: [Item], size: CGSize) {
        var items: [Item] = []
        var x = Self.padding
        let swatchY = (Self.panelHeight - Self.swatchSize) / 2
        let iconY = (Self.panelHeight - Self.iconButtonSize) / 2
        let buttonY: CGFloat = 3
        let buttonHeight = Self.panelHeight - buttonY * 2

        // 颜色（马赛克没有颜色槽，不摆色卡；高亮使用半透明荧光色板）
        if selectedAnnotationSupportsColor {
            let swatches = selectedAnnotationIsHighlight
                ? AnnotationStyle.highlightColors
                : AnnotationStyle.palette
            for (index, color) in swatches.enumerated() {
                if index > 0 {
                    x += Self.swatchSpacing
                }
                items.append(Item(
                    kind: .color(color),
                    rect: CGRect(x: x, y: swatchY, width: Self.swatchSize, height: Self.swatchSize),
                    isEnabled: true
                ))
                x += Self.swatchSize
            }

            // 完整取色器入口（与形状/文字面板一致）。
            x += Self.swatchSpacing
            items.append(Item(
                kind: .colorPicker,
                rect: CGRect(x: x, y: swatchY, width: Self.swatchSize, height: Self.swatchSize),
                isEnabled: true
            ))
            x += Self.swatchSize
        }

        // 文字的样式槽是字号 + 粗斜体/字体，其余标注是线宽（高亮/马赛克/聚光灯没有线宽）。
        if selectedAnnotationIsText {
            if selectedAnnotationSupportsColor {
                x += Self.groupSpacing
            }
            for (index, size) in AnnotationStyle.fontSizes.enumerated() {
                if index > 0 {
                    x += Self.itemSpacing
                }
                items.append(Item(
                    kind: .fontSize(size),
                    rect: CGRect(
                        x: x,
                        y: iconY,
                        width: Self.iconButtonSize,
                        height: Self.iconButtonSize
                    ),
                    isEnabled: true
                ))
                x += Self.iconButtonSize
            }
            x += Self.groupSpacing
            items.append(Item(
                kind: .textBoldToggle,
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize + Self.itemSpacing
            items.append(Item(
                kind: .textItalicToggle,
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize + Self.itemSpacing
            let familyLabel = Self.fontFamilyLabel(style.textFontFamily)
            let familyWidth = textButtonWidth(for: familyLabel)
            items.append(Item(
                kind: .textFontFamily,
                rect: CGRect(x: x, y: buttonY, width: familyWidth, height: buttonHeight),
                isEnabled: true
            ))
            x += familyWidth
        } else if selectedAnnotationIsSpotlight {
            for (index, shape) in SpotlightShape.allCases.enumerated() {
                if index > 0 {
                    x += Self.itemSpacing
                }
                items.append(Item(
                    kind: .spotlightShape(shape),
                    rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                    isEnabled: true
                ))
                x += Self.iconButtonSize
            }
            x += Self.groupSpacing
            for (index, opacity) in AnnotationStyle.spotlightDimOpacities.enumerated() {
                if index > 0 {
                    x += Self.itemSpacing
                }
                let width = textButtonWidth(for: Self.spotlightOpacityLabel(opacity))
                items.append(Item(
                    kind: .spotlightDimOpacity(opacity),
                    rect: CGRect(x: x, y: buttonY, width: width, height: buttonHeight),
                    isEnabled: true
                ))
                x += width
            }
            x += Self.groupSpacing
            let blurWidth = textButtonWidth(for: Self.spotlightBlurLabel)
            items.append(Item(
                kind: .spotlightBlurToggle,
                rect: CGRect(x: x, y: buttonY, width: blurWidth, height: buttonHeight),
                isEnabled: true
            ))
            x += blurWidth
        } else if selectedAnnotationSupportsLineWidth {
            if selectedAnnotationSupportsColor {
                x += Self.groupSpacing
            }
            items.append(Item(
                kind: .lineWidthSlider,
                rect: CGRect(x: x, y: buttonY, width: Self.sliderWidth, height: buttonHeight),
                isEnabled: true
            ))
            x += Self.sliderWidth
        }

        if selectedAnnotationSupportsFill {
            x += Self.groupSpacing
            items.append(Item(
                kind: .fillToggle,
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize
        }

        if selectedAnnotationSupportsSketchy {
            x += Self.groupSpacing
            items.append(Item(
                kind: .sketchyToggle,
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize
        }

        if selectedAnnotationSupportsMosaicEffect {
            let effectModes: [MosaicMode] = [.pixelate, .blur]
            for (index, mode) in effectModes.enumerated() {
                if index > 0 {
                    x += Self.itemSpacing
                } else if !items.isEmpty {
                    x += Self.groupSpacing
                }
                let width = textButtonWidth(for: Self.mosaicEffectLabel(mode))
                items.append(Item(
                    kind: .mosaicEffectMode(mode),
                    rect: CGRect(x: x, y: buttonY, width: width, height: buttonHeight),
                    isEnabled: true
                ))
                x += width
            }

            // 选中马赛克后允许直接切换细 / 中 / 粗（或模糊程度）三档强度。
            x += Self.groupSpacing
            for (index, size) in AnnotationStyle.mosaicBlockSizes.enumerated() {
                if index > 0 {
                    x += Self.itemSpacing
                }
                items.append(Item(
                    kind: .mosaicBlockSize(size),
                    rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                    isEnabled: true
                ))
                x += Self.iconButtonSize
            }
        }

        // 删除放在最后：它是面板里唯一「破坏性」的动作，与样式控件隔开。
        if !items.isEmpty {
            x += Self.groupSpacing
        }
        items.append(Item(
            kind: .deleteSelected,
            rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
            isEnabled: true
        ))
        x += Self.iconButtonSize

        x += Self.padding
        return (items, CGSize(width: x, height: Self.panelHeight))
    }

    /// 「更多工具」二级气泡：左侧展示 4 个次高频工具（直线 / 曲线箭头 / 测量 / 放大镜），右侧紧跟当前激活项专属属性。
    private func layoutSecondaryToolsPanel() -> (items: [Item], size: CGSize) {
        let iconY = (Self.panelHeight - Self.iconButtonSize) / 2
        let buttonY: CGFloat = 3
        let buttonHeight = Self.panelHeight - buttonY * 2
        let iconSize = CGSize(width: Self.iconButtonSize, height: Self.iconButtonSize)

        var cursor = ItemRowCursor(x: Self.padding)

        // 跟随自定义槽位顺序与隐藏集合：用户在设置里重排/隐藏次高频工具时，
        // 「更多工具」气泡内容与主栏 `.moreTools` 的归属保持一致。
        for (index, secondaryTool) in visibleSecondaryTools.enumerated() {
            cursor.append(
                .tool(secondaryTool),
                leading: index == 0 ? 0 : Self.itemSpacing,
                size: iconSize,
                y: iconY
            )
        }

        if tool == .magnifier {
            // 放大镜仅展示倍率档位，彻底隔离颜色与线宽。
            for (index, zoom) in AnnotationStyle.magnifierZooms.enumerated() {
                let width = textButtonWidth(for: Self.formatZoomLabel(zoom))
                cursor.append(
                    .magnifierZoom(zoom),
                    leading: index == 0 ? Self.groupSpacing : Self.itemSpacing,
                    size: CGSize(width: width, height: buttonHeight),
                    y: buttonY
                )
            }
        } else {
            appendShapeAttributes(to: &cursor, hasLeadingGroup: true)
        }

        cursor.advance(Self.padding)
        return (cursor.items, CGSize(width: cursor.x, height: Self.panelHeight))
    }

    /// 高频形状/标注工具的精巧属性气泡（仅放当前工具颜色、线宽与专属开关，气泡宽度瘦身一半）。
    private func layoutShapePanel() -> (items: [Item], size: CGSize) {
        var cursor = ItemRowCursor(x: Self.padding)
        appendShapeAttributes(to: &cursor, hasLeadingGroup: false)
        cursor.advance(Self.padding)
        return (cursor.items, CGSize(width: cursor.x, height: Self.panelHeight))
    }

    private func appendShapeAttributes(to cursor: inout ItemRowCursor, hasLeadingGroup: Bool) {
        let iconY = (Self.panelHeight - Self.iconButtonSize) / 2
        let swatchY = (Self.panelHeight - Self.swatchSize) / 2
        let buttonY: CGFloat = 3
        let buttonHeight = Self.panelHeight - buttonY * 2

        let iconSize = CGSize(width: Self.iconButtonSize, height: Self.iconButtonSize)
        let swatchSize = CGSize(width: Self.swatchSize, height: Self.swatchSize)
        let sliderSize = CGSize(width: Self.sliderWidth, height: buttonHeight)

        var hasPreceding = hasLeadingGroup

        // 颜色（聚光灯不取前景色；荧光笔展示半透明荧光色板）
        if tool != .spotlight {
            let swatches = tool == .highlight
                ? AnnotationStyle.highlightColors
                : AnnotationStyle.palette
            for (index, color) in swatches.enumerated() {
                let leading: CGFloat = (index == 0) ? (hasPreceding ? Self.groupSpacing : 0) : Self.swatchSpacing
                cursor.append(
                    .color(color),
                    leading: leading,
                    size: swatchSize,
                    y: swatchY
                )
            }
            cursor.append(
                .colorPicker,
                leading: Self.swatchSpacing,
                size: swatchSize,
                y: swatchY
            )
            hasPreceding = true
        }

        // 聚光灯：焦点形状（矩形/椭圆）+ 压暗透明度三档 + 背景柔焦开关
        if tool == .spotlight {
            for (index, shape) in SpotlightShape.allCases.enumerated() {
                let leading: CGFloat = (index == 0) ? (hasPreceding ? Self.groupSpacing : 0) : Self.itemSpacing
                cursor.append(
                    .spotlightShape(shape),
                    leading: leading,
                    size: iconSize,
                    y: iconY
                )
            }
            hasPreceding = true

            for (index, opacity) in AnnotationStyle.spotlightDimOpacities.enumerated() {
                let width = textButtonWidth(for: Self.spotlightOpacityLabel(opacity))
                let leading: CGFloat = (index == 0) ? Self.groupSpacing : Self.itemSpacing
                cursor.append(
                    .spotlightDimOpacity(opacity),
                    leading: leading,
                    size: CGSize(width: width, height: buttonHeight),
                    y: buttonY
                )
            }

            let blurWidth = textButtonWidth(for: Self.spotlightBlurLabel)
            cursor.append(
                .spotlightBlurToggle,
                leading: Self.groupSpacing,
                size: CGSize(width: blurWidth, height: buttonHeight),
                y: buttonY
            )
            hasPreceding = true
        }

        // 编号半径
        if tool == .numbering {
            for (index, radius) in AnnotationStyle.numberingRadii.enumerated() {
                let leading: CGFloat = (index == 0) ? (hasPreceding ? Self.groupSpacing : 0) : Self.itemSpacing
                cursor.append(
                    .numberingRadius(radius),
                    leading: leading,
                    size: iconSize,
                    y: iconY
                )
            }
            hasPreceding = true
        }

        // 弯曲程度：仅曲线箭头
        if tool == .curvedArrow {
            for (index, bend) in AnnotationStyle.curvedArrowBends.enumerated() {
                let leading: CGFloat = (index == 0) ? (hasPreceding ? Self.groupSpacing : 0) : Self.itemSpacing
                cursor.append(
                    .curvedArrowBend(bend),
                    leading: leading,
                    size: iconSize,
                    y: iconY
                )
            }
            hasPreceding = true
        }

        // 箭头大小：仅箭头与曲线箭头
        if tool == .arrow || tool == .curvedArrow {
            cursor.append(
                .arrowHeadScaleSlider,
                leading: hasPreceding ? Self.groupSpacing : 0,
                size: sliderSize,
                y: buttonY
            )
            hasPreceding = true
        }

        // 线宽：仅对真正拥有描边线宽的工具展示
        if tool.supportsLineWidth {
            cursor.append(
                .lineWidthSlider,
                leading: hasPreceding ? Self.groupSpacing : 0,
                size: sliderSize,
                y: buttonY
            )
            hasPreceding = true
        }

        // 填充开关：矩形与椭圆
        if tool.supportsFill {
            cursor.append(
                .fillToggle,
                leading: hasPreceding ? Self.groupSpacing : 0,
                size: iconSize,
                y: iconY
            )
            hasPreceding = true
        }

        // 手绘风格开关
        if tool.supportsSketchy {
            cursor.append(
                .sketchyToggle,
                leading: tool.supportsFill ? Self.itemSpacing : (hasPreceding ? Self.groupSpacing : 0),
                size: iconSize,
                y: iconY
            )
        }
    }

    private func layoutTextPanel() -> (items: [Item], size: CGSize) {
        var items: [Item] = []
        var x = Self.padding
        let swatchY = (Self.panelHeight - Self.swatchSize) / 2
        let iconY = (Self.panelHeight - Self.iconButtonSize) / 2
        let buttonY: CGFloat = 3
        let buttonHeight = Self.panelHeight - buttonY * 2

        // 字号：档位画的是逐档变大的字母，用图标按钮尺寸。
        for (index, size) in AnnotationStyle.fontSizes.enumerated() {
            if index > 0 {
                x += Self.itemSpacing
            }
            items.append(Item(
                kind: .fontSize(size),
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize
        }

        // 粗体 / 斜体 / 字体族
        x += Self.groupSpacing
        items.append(Item(
            kind: .textBoldToggle,
            rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
            isEnabled: true
        ))
        x += Self.iconButtonSize + Self.itemSpacing
        items.append(Item(
            kind: .textItalicToggle,
            rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
            isEnabled: true
        ))
        x += Self.iconButtonSize + Self.itemSpacing
        let familyLabel = Self.fontFamilyLabel(style.textFontFamily)
        let familyWidth = textButtonWidth(for: familyLabel)
        items.append(Item(
            kind: .textFontFamily,
            rect: CGRect(x: x, y: buttonY, width: familyWidth, height: buttonHeight),
            isEnabled: true
        ))
        x += familyWidth

        x += Self.groupSpacing

        // 颜色
        for (index, color) in AnnotationStyle.palette.enumerated() {
            if index > 0 {
                x += Self.swatchSpacing
            }
            items.append(Item(
                kind: .color(color),
                rect: CGRect(x: x, y: swatchY, width: Self.swatchSize, height: Self.swatchSize),
                isEnabled: true
            ))
            x += Self.swatchSize
        }

        // 完整取色器入口（同形状面板）。
        x += Self.swatchSpacing
        items.append(Item(
            kind: .colorPicker,
            rect: CGRect(x: x, y: swatchY, width: Self.swatchSize, height: Self.swatchSize),
            isEnabled: true
        ))
        x += Self.swatchSize

        x += Self.padding
        return (items, CGSize(width: x, height: Self.panelHeight))
    }

    /// 马赛克专属精巧属性气泡（放大镜已归入「更多工具」，马赛克面板纯粹只放打码方式/效果/强度）。
    private func layoutMosaicPanel() -> (items: [Item], size: CGSize) {
        var items: [Item] = []
        var x = Self.padding
        let buttonY: CGFloat = 3
        let buttonHeight = Self.panelHeight - buttonY * 2
        let iconY = (Self.panelHeight - Self.iconButtonSize) / 2

        // 框选 / 涂抹
        for (index, mode) in MosaicToolMode.allCases.enumerated() {
            if index > 0 {
                x += Self.itemSpacing
            }
            let width = textButtonWidth(for: mode.displayName)
            items.append(Item(
                kind: .mosaicMode(mode),
                rect: CGRect(x: x, y: buttonY, width: width, height: buttonHeight),
                isEnabled: true
            ))
            x += width
        }

        // 打码效果（像素化 / 高斯模糊）
        x += Self.groupSpacing
        let effectModes: [MosaicMode] = [.pixelate, .blur]
        for (index, effectMode) in effectModes.enumerated() {
            if index > 0 {
                x += Self.itemSpacing
            }
            let width = textButtonWidth(for: Self.mosaicEffectLabel(effectMode))
            items.append(Item(
                kind: .mosaicEffectMode(effectMode),
                rect: CGRect(x: x, y: buttonY, width: width, height: buttonHeight),
                isEnabled: true
            ))
            x += width
        }

        // 块大小 / 模糊强度档位
        x += Self.groupSpacing
        for (index, size) in AnnotationStyle.mosaicBlockSizes.enumerated() {
            if index > 0 {
                x += Self.itemSpacing
            }
            items.append(Item(
                kind: .mosaicBlockSize(size),
                rect: CGRect(x: x, y: iconY, width: Self.iconButtonSize, height: Self.iconButtonSize),
                isEnabled: true
            ))
            x += Self.iconButtonSize
        }

        // 笔刷大小只在马赛克涂抹模式下出现。
        if style.mosaicMode == .brush {
            x += Self.groupSpacing
            items.append(Item(
                kind: .mosaicBrushDiameterSlider,
                rect: CGRect(x: x, y: buttonY, width: Self.sliderWidth, height: buttonHeight),
                isEnabled: true
            ))
            x += Self.sliderWidth
        }

        x += Self.padding
        return (items, CGSize(width: x, height: Self.panelHeight))
    }

    /// 马赛克打码效果的展示文案。
    static func mosaicEffectLabel(_ mode: MosaicMode) -> String {
        switch mode {
        case .pixelate: return "像素化"
        case .blur: return "高斯模糊"
        case .solid: return "纯色"
        }
    }

    /// 聚光灯压暗透明度的展示文案（例如 `55%`）。
    static func spotlightOpacityLabel(_ opacity: Double) -> String {
        "\(Int((opacity * 100).rounded()))%"
    }

    /// 聚光灯背景景深柔焦按钮文案。
    static let spotlightBlurLabel = "柔焦"

    /// 字体族按钮的短中文标签。
    static func fontFamilyLabel(_ family: String) -> String {
        AnnotationStyle.textFontFamilies.first(where: { $0.id == family })?.label ?? "系统"
    }

    private func textButtonWidth(for text: String) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium)
        ]
        let width = NSAttributedString(string: text, attributes: attributes).size().width
        return max(Self.textButtonMinWidth, ceil(width) + 16)
    }
}
