//
//  SettingsAestheticsTests.swift
//  AnShotUITests
//
//  P1「全站美学二次收敛」验收：
//  - 无眩光中性色阶的明度方向与 WCAG 对比度；
//  - 极性反色焦点令牌在浅 / 深模式下的严格反转；
//  - `?` 渐进帮助按钮、双列呼吸感胶囊网格的自适应布局；
//  - 设置搜索对「折叠进 ? 的说明关键词」零丢失；
//  - 历史窗极性反色分段胶囊的标题映射与选择行为。
//
import AnShotCore
import AppKit
import Testing

@testable import AnShotUI

@Suite("设置美学 · 无眩光中性色阶与渐进帮助")
@MainActor
struct SettingsAestheticsTests {

    // MARK: - 颜色测量辅助

    private var light: NSAppearance { NSAppearance(named: .aqua)! }
    private var dark: NSAppearance { NSAppearance(named: .darkAqua)! }

    /// 在指定外观下解析动态色。
    private func resolved(_ color: NSColor, in appearance: NSAppearance) -> NSColor {
        var output = color
        appearance.performAsCurrentDrawingAppearance {
            output = color.usingColorSpace(.sRGB) ?? color
        }
        return output
    }

    private func components(_ color: NSColor) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        return (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
    }

    /// WCAG 相对亮度。
    private func relativeLuminance(_ color: NSColor) -> CGFloat {
        let (r, g, b) = components(color)
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// 感知明度（三通道均值），用于断言中性色阶的方向。
    private func brightness(_ color: NSColor) -> CGFloat {
        let (r, g, b) = components(color)
        return (r + g + b) / 3
    }

    /// WCAG 对比度。
    private func contrastRatio(_ lhs: NSColor, _ rhs: NSColor) -> CGFloat {
        let a = relativeLuminance(lhs)
        let b = relativeLuminance(rhs)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func saturation(_ color: NSColor) -> CGFloat {
        let (r, g, b) = components(color)
        let maximum = max(r, g, b)
        let minimum = min(r, g, b)
        guard maximum > 0 else { return 0 }
        return (maximum - minimum) / maximum
    }

    private func collectTextFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let field = view as? NSTextField { result.append(field) }
        for subview in view.subviews {
            result.append(contentsOf: collectTextFields(in: subview))
        }
        return result
    }

    // MARK: - 1. 无眩光中性色阶

    @Test("深色模式：侧栏 #1E1E1F 承托卡片 #1C1C1E，舞台 #141415 内凹，轮廓仅 7% 白")
    func darkNeutralScale() {
        let sidebar = resolved(AnShotTheme.sidebarBackground, in: dark)
        let card = resolved(AnShotTheme.cardBackground, in: dark)
        let stage = resolved(AnShotTheme.windowBackground, in: dark)
        let control = resolved(AnShotTheme.insetBackground, in: dark)
        let border = resolved(AnShotTheme.cardBorder, in: dark)

        // 指定色值：侧栏 0.118 / 卡片 0.110 / 舞台 0.078。
        #expect(abs(components(sidebar).r - 0.118) < 0.002)
        #expect(abs(components(card).r - 0.110) < 0.002)
        #expect(abs(components(stage).r - 0.078) < 0.002)
        // 控件面 / 轨道 #2C2C2E。
        #expect(abs(components(control).r - 0.173) < 0.002)

        // 「侧栏承托 + 舞台内凹」：侧栏 > 卡片 > 舞台，层次严格单调。
        #expect(brightness(sidebar) > brightness(card))
        #expect(brightness(card) > brightness(stage))

        // 极细轮廓仅 7% 白，绝不抢戏。
        #expect(abs(border.alphaComponent - 0.07) < 0.001)
    }

    @Test("浅色模式：侧栏 #F2F2F4、舞台 #FAFAFB、卡片纯白，控件面 #EAEAEA 避开眩光")
    func lightNeutralScale() {
        let sidebar = resolved(AnShotTheme.sidebarBackground, in: light)
        let card = resolved(AnShotTheme.cardBackground, in: light)
        let stage = resolved(AnShotTheme.windowBackground, in: light)
        let control = resolved(AnShotTheme.insetBackground, in: light)
        let border = resolved(AnShotTheme.cardBorder, in: light)

        #expect(abs(components(sidebar).r - 0.949) < 0.002)
        #expect(abs(components(stage).r - 0.980) < 0.002)
        #expect(components(card).r == 1.0)
        // 控件面必须是 #EAEAEA 柔灰，而不是刺眼纯白。
        #expect(abs(components(control).r - 0.918) < 0.002)
        #expect(components(control).r < 0.95)

        // 舞台比侧栏亮一档、卡片比舞台再亮一档。
        #expect(brightness(card) > brightness(stage))
        #expect(brightness(stage) > brightness(sidebar))

        #expect(abs(border.alphaComponent - 0.06) < 0.001)
    }

    @Test("极性反色焦点令牌在浅/深模式下严格反转，且 WCAG 对比度 ≥ 7:1")
    func polarSelectionTokens() {
        let lightBG = resolved(AnShotTheme.polarSelectedBackground, in: light)
        let lightFG = resolved(AnShotTheme.polarSelectedForeground, in: light)
        let darkBG = resolved(AnShotTheme.polarSelectedBackground, in: dark)
        let darkFG = resolved(AnShotTheme.polarSelectedForeground, in: dark)

        // 浅色模式：深炭底 + 纯白字。
        #expect(brightness(lightBG) < 0.15)
        #expect(brightness(lightFG) > 0.95)
        // 深色模式：柔白底 + 深炭字。
        #expect(brightness(darkBG) > 0.90)
        #expect(brightness(darkFG) < 0.15)

        #expect(contrastRatio(lightFG, lightBG) >= 7.0)
        #expect(contrastRatio(darkFG, darkBG) >= 7.0)

        // 未选中文字仍是克制中性辅助色，且在两套轨道上都达到 WCAG AA。
        let lightIdle = resolved(AnShotTheme.polarIdleForeground, in: light)
        let darkIdle = resolved(AnShotTheme.polarIdleForeground, in: dark)
        let lightTrack = resolved(AnShotTheme.polarTrackBackground, in: light)
        let darkTrack = resolved(AnShotTheme.polarTrackBackground, in: dark)
        #expect(contrastRatio(lightIdle, lightTrack) >= 4.5)
        #expect(contrastRatio(darkIdle, darkTrack) >= 4.5)
    }

    @Test("分组标题与常规辅助图标在两种外观下均达到 WCAG AA 4.5:1")
    func secondaryInkContrast() {
        let lightSection = resolved(AnShotTheme.sectionLabel, in: light)
        let darkSection = resolved(AnShotTheme.sectionLabel, in: dark)
        let lightCard = resolved(AnShotTheme.cardBackground, in: light)
        let darkCard = resolved(AnShotTheme.cardBackground, in: dark)
        #expect(contrastRatio(lightSection, lightCard) >= 4.5)
        #expect(contrastRatio(darkSection, darkCard) >= 4.5)

        let lightIcon = resolved(AnShotTheme.secondaryIcon, in: light)
        let darkIcon = resolved(AnShotTheme.secondaryIcon, in: dark)
        let lightSidebar = resolved(AnShotTheme.sidebarBackground, in: light)
        let darkSidebar = resolved(AnShotTheme.sidebarBackground, in: dark)
        #expect(contrastRatio(lightIcon, lightSidebar) >= 4.5)
        #expect(contrastRatio(darkIcon, darkSidebar) >= 4.5)
        // 辅助图标保持中性（几乎无饱和），避开死黑与刺眼纯白。
        #expect(saturation(lightIcon) < 0.05)
        #expect(saturation(darkIcon) < 0.05)
    }

    // MARK: - 2. 渐进帮助与双列胶囊

    @Test("SettingsHelpHintButton：15×15pt、toolTip 常驻、气泡正文与标题完整可读")
    func helpHintButton() {
        let detail = "长截图自动翻页依赖辅助功能权限；没有权限时会自动降级为手动滚动，不影响截图本身。"
        let button = SettingsHelpHintButton(detail: detail, title: "长截图说明")

        #expect(button.intrinsicContentSize == NSSize(width: 15, height: 15))
        // 折叠说明后，无障碍 toolTip 必须仍然携带完整正文。
        #expect(button.toolTip == detail)
        #expect(button.detailText == detail)

        let content = button.makeHelpContentView()
        let texts = collectTextFields(in: content).map(\.stringValue)
        #expect(texts.contains("长截图说明"))
        #expect(texts.contains(detail))
        #expect(button.helpContentSizeForTesting.width >= 280)
        #expect(button.helpContentSizeForTesting.height > 40)

        // 行组件也同样能挂载帮助按钮，并保持标题/副标题原有的可访问文本。
        let toggle = SettingsToggleRow(title: "示例开关", help: detail)
        #expect(toggle.helpButton?.detailText == detail)
        let control = SettingsControlRow(label: "示例选项", control: NSView(), help: detail)
        #expect(control.helpButton?.detailText == detail)
    }

    @Test("SettingsTwoColumnGrid：宽窗双列整齐对齐、窄窗安全降级单列")
    func twoColumnGrid() {
        #expect(SettingsTwoColumnGrid.columnCount(forWidth: 420) == 2)
        #expect(SettingsTwoColumnGrid.columnCount(forWidth: 419) == 1)
        #expect(SettingsTwoColumnGrid.columnCount(forWidth: 700) == 2)

        let rows = ["甲", "乙", "丙"].map { SettingsToggleRow(title: $0) }
        let grid = SettingsTwoColumnGrid(items: rows)
        #expect(grid.itemCountForTesting == 3)
        #expect(grid.currentColumnCountForTesting == 1)

        grid.updateLayoutWidthForTesting(520)
        #expect(grid.currentColumnCountForTesting == 2)

        grid.frame = NSRect(x: 0, y: 0, width: 520, height: 240)
        grid.layoutSubtreeIfNeeded()

        // 窄窗降级：不挤爆标题、不裁掉开关。
        grid.updateLayoutWidthForTesting(340)
        #expect(grid.currentColumnCountForTesting == 1)
        grid.frame = NSRect(x: 0, y: 0, width: 340, height: 320)
        grid.layoutSubtreeIfNeeded()
        #expect(grid.currentColumnCountForTesting == 1)
    }

    @Test("历史类型筛选分段胶囊：标题映射正确、选中下标与回调走同一条路径")
    func historyFilterCapsule() {
        let capsule = HistoryFilterSegmentedCapsule()
        #expect(capsule.titlesForTesting == ["全部", "已收藏"] + HistoryEntryKind.allCases.map(\.displayName))
        #expect(capsule.selectedIndex == 0)

        var changes: [Int] = []
        capsule.onChange = { changes.append($0) }
        capsule.selectSegmentForTesting(2)
        #expect(capsule.selectedIndex == 2)
        #expect(changes == [2])

        // 重复选择同一段不重复触发，避免列表无意义重建。
        capsule.selectSegmentForTesting(2)
        #expect(changes == [2])
    }

    @Test("历史分段胶囊保留原有过滤语义：全部 / 已收藏 / 类型筛选行为不变")
    func historyFilterStillFiltersRows() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-filter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let panel = HistoryPanel(store: HistoryStore(directory: root))
        defer { panel.hideForTesting() }

        func entry(_ name: String, kind: HistoryEntryKind, favorite: Bool = false) -> HistoryEntry {
            HistoryEntry(
                filePath: root.appendingPathComponent(name).path,
                pixelWidth: 40,
                pixelHeight: 30,
                kind: kind,
                isFavorite: favorite
            )
        }

        panel.showForTesting([
            entry("a.png", kind: .screenshot),
            entry("b.png", kind: .longScreenshot, favorite: true),
            entry("c.mov", kind: .recording),
        ])
        #expect(panel.debugRowCountForDiagnostics == 3)

        panel.selectFilterForTesting(index: 1) // 已收藏
        #expect(panel.debugRowCountForDiagnostics == 1)

        panel.selectFilterForTesting(index: 3) // 长截图
        #expect(panel.debugRowCountForDiagnostics == 1)

        panel.selectFilterForTesting(index: 4) // 录屏
        #expect(panel.debugRowCountForDiagnostics == 1)

        panel.selectFilterForTesting(index: 0) // 全部
        #expect(panel.debugRowCountForDiagnostics == 3)
    }

    // MARK: - 3. 搜索索引零丢失

    @Test("设置搜索仍命中全部原有分类关键词，以及折叠进 ? 的说明关键词")
    func searchRetainsHiddenHelpKeywords() {
        // 原有跨分类关键词：一个都不能丢。
        for page in SettingsPage.allCases {
            for keyword in page.searchKeywords {
                #expect(page.matches(query: keyword), "\(page.rawValue) 应命中原有关键词「\(keyword)」")
            }
        }

        // 这些词只存在于 `?` 气泡的说明正文里，必须仍能命中对应分类。
        #expect(SettingsPage.general.matches(query: "Bitwarden"))
        #expect(SettingsPage.general.matches(query: "ANSHOT_MCP_TOKEN"))
        #expect(SettingsPage.capture.matches(query: "1.8 秒"))
        #expect(SettingsPage.save.matches(query: "144 DPI"))
        #expect(SettingsPage.translation.matches(query: "不触碰剪贴板"))

        // 每条帮助说明的完整正文都能作为查询命中所属分类。
        for entry in SettingsHelpCatalog.entries {
            #expect(entry.page.matches(query: entry.detail), "\(entry.id) 的说明必须留在搜索索引中")
        }
    }

    @Test("侧栏/页头分类强调收敛为低饱和中性点缀，不再使用高饱和色块")
    func subduedBadgeTint() {
        let accent = NSColor(srgbRed: 0.24, green: 0.52, blue: 0.96, alpha: 1)
        var rawSaturation: CGFloat = 0
        var subduedSaturation: CGFloat = 0
        light.performAsCurrentDrawingAppearance {
            rawSaturation = saturation(accent.usingColorSpace(.sRGB) ?? accent)
            subduedSaturation = saturation(AnShotTheme.subduedAccent(accent, amount: 0.42))
        }
        #expect(rawSaturation > 0.7)
        #expect(subduedSaturation < rawSaturation)
        #expect(subduedSaturation <= 0.65)
    }
}
