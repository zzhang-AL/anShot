//
//  AnShotDesignSystem.swift
//  AnShotUI
//
//  全站统一设计系统外观辅助与公共微原语（与 `AnShotTheme`、`AnShotMotion` 同源）。
//

import AppKit
import QuartzCore

/// 全站设计系统统一命名别名（便于新模块直观引用设计令牌与毛玻璃原语）。
typealias AnShotDesignSystem = AnShotTheme

extension NSView {
    /// 判断当前视图有效外观是否为深色模式（统一收口至 `AnShotTheme.isDark(for:)`）。
    var isDarkAppearance: Bool {
        AnShotTheme.isDark(for: effectiveAppearance)
    }

    /// 启用图层并按 Apple 连续曲率（Squircle）设置圆角。
    func configureContinuousLayer(cornerRadius: CGFloat, masksToBounds: Bool = false) {
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = masksToBounds
    }
}

extension AnShotTheme {
    /// 禁用 Core Animation 隐式过渡并执行同步图层属性更新。
    @MainActor
    static func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// 构造标准液态磨砂背景视图（统一默认材质、混合模式与激活策略）。
    @MainActor
    static func makeLiquidGlassEffectView(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        state: NSVisualEffectView.State = .active
    ) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }
}

/// 透明且完全鼠标穿透的前景矢量绘制叠加层。
///
/// 专用于解决 `CALayer` 滑块/背景子层压盖宿主视图 `draw(_:)` 的问题：
/// 将文字、图标或高光描边绘制在最高层级的透明子视图内，同时 `hitTest` 返回 `nil` 不拦截交互。
@MainActor
final class AnShotForegroundOverlayView: NSView {
    private let usesFlippedCoordinates: Bool
    var drawHandler: ((CGContext, NSRect) -> Void)?

    init(isFlipped: Bool = false, frame: NSRect = .zero) {
        self.usesFlippedCoordinates = isFlipped
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 nib 构造")
    }

    override var isFlipped: Bool { usesFlippedCoordinates }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawHandler?(ctx, bounds)
    }
}
