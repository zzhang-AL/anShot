//
//  ColorPickerPanel.swift
//  AnShotUI
//
//  承载自绘取色器的非激活面板。
//
//  ── 为什么不复用系统 NSColorPanel ─────────────────────────
//
//  它是全局共享窗口，默认 `hidesOnDeactivate = true`；
//  本应用是无 Dock 图标的菜单栏辅助程序、始终不是活跃应用，
//  于是它一显示就自我隐藏（`isVisible` 仍为 true，窗口却已被 order out）。
//  改用自有面板后，这些共享状态与外观问题都不存在了。
//
//  ── 关键点：不激活应用 ≠ 收不到键盘 ──────────────────────
//
//  `.nonactivatingPanel` 保证点它不会让 anShot 变成活跃应用
//  （覆盖层要维持「不抢焦点」的承诺），
//  而 `canBecomeKey = true` 让它仍能拿到键盘焦点——
//  Hex 输入框因此可以正常打字，包括中文输入法。
//

import AppKit

/// 取色器面板（01 精修版：复用 `AnShotGlassSurfaceView` 原生 `.popover` 真毛玻璃，跟随系统浅/深外观）。
final class ColorPickerPanel: NSPanel {

    let pickerView: ColorPickerView

    /// 按下 ESC 请求关闭面板时的回调。
    var onCancel: (() -> Void)?

    /// 内容四周留给背板圆角的留白。
    static let padding: CGFloat = 10

    init() {
        let contentSize = ColorPickerView.preferredSize
        pickerView = ColorPickerView(
            frame: CGRect(origin: .zero, size: contentSize)
        )

        let outerSize = CGSize(
            width: contentSize.width + Self.padding * 2,
            height: contentSize.height + Self.padding * 2
        )

        super.init(
            contentRect: CGRect(origin: .zero, size: outerSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        // 菜单栏常驻应用默认失焦，必须关闭自动隐藏否则弹出后焦点切换会导致面板瞬间消失。
        hidesOnDeactivate = false
        // 需要键盘输入十六进制，所以不能是「仅必要时才成为 key」。
        becomesKeyOnlyIfNeeded = false
        // 与覆盖层同一层级之上，保证不被遮住。
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        // 面板不参与「关闭窗口即退出」之类的默认行为。
        isMovableByWindowBackground = false

        let background = AnShotGlassSurfaceView(
            frame: CGRect(origin: .zero, size: outerSize),
            cornerRadius: AnShotTheme.popoverRadius,
            isSecondaryPanel: true,
            blendingMode: .behindWindow,
            showsDragHandle: false,
            drawsTopHighlight: true
        )
        pickerView.frame = CGRect(
            x: Self.padding,
            y: Self.padding,
            width: contentSize.width,
            height: contentSize.height
        )
        background.addSubview(pickerView)
        contentView = background
    }

    #if DEBUG
    /// 供测试确认取色器真实挂载了激活态原生毛玻璃背板。
    var usesGlassSurfaceForTesting: Bool {
        (contentView as? AnShotGlassSurfaceView)?.hasRealBackdropBlurForTesting == true
    }
    #endif

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}
