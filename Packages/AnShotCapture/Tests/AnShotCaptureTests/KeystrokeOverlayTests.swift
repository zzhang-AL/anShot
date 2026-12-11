//
//  KeystrokeOverlayTests.swift
//  AnShotCaptureTests
//
//  按键字幕隐私、时间窗与渲染测试。
//

import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import Testing

@testable import AnShotCapture

// MARK: - 键帽格式化

@Suite("键帽格式化")
struct KeystrokeFormatterTests {

    @Test("修饰键组合按 Command → Control → Option → Shift 输出")
    func composesModifierSymbols() {
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.command, .shift],
                charactersIgnoringModifiers: "a"
            ) == "⌘ ⇧ A"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 49,
                modifiers: [.option],
                charactersIgnoringModifiers: " "
            ) == "⌥ Space"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 36,
                modifiers: [.control],
                charactersIgnoringModifiers: "\r"
            ) == "⌃ ↵"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.command, .control, .option, .shift],
                charactersIgnoringModifiers: "a"
            ) == "⌘ ⌃ ⌥ ⇧ A"
        )
        #expect(
            KeystrokeFormatter.displayText(
                keyCode: 0,
                modifiers: [.shift],
                charactersIgnoringModifiers: "a"
            ) == "⇧ A"
        )
    }

    @Test("特殊键与方向键使用 Apple 键帽符号")
    func formatsSpecialKeys() {
        let expectations: [(UInt16, String)] = [
            (53, "Esc"),
            (51, "⌫"),
            (48, "⇥"),
            (117, "⌦"),
            (123, "←"),
            (124, "→"),
            (125, "↓"),
            (126, "↑")
        ]
        for (keyCode, expected) in expectations {
            #expect(
                KeystrokeFormatter.displayText(
                    keyCode: keyCode,
                    modifiers: [],
                    charactersIgnoringModifiers: nil
                ) == expected
            )
        }
    }

    @Test("F1–F12 全部映射正确")
    func formatsFunctionKeys() {
        let keyCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, keyCode) in keyCodes.enumerated() {
            #expect(
                KeystrokeFormatter.displayText(
                    keyCode: keyCode,
                    modifiers: [],
                    charactersIgnoringModifiers: nil
                ) == "F\(index + 1)"
            )
        }
    }

    @Test("快捷键判定只认 Command / Control / Option")
    func detectsShortcutCombos() {
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.command]))
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.control]))
        #expect(KeystrokeFormatter.isShortcutCombo(modifiers: [.option, .shift]))
        #expect(!KeystrokeFormatter.isShortcutCombo(modifiers: [.shift]))
        #expect(!KeystrokeFormatter.isShortcutCombo(modifiers: []))
    }
}

// MARK: - 按键字幕监控

private func makeMonitor(
    skipsSensitiveApplications: Bool = true,
    secureInput: Bool = false,
    bundleIdentifier: String? = "com.apple.Safari",
    processName: String? = "Safari"
) -> KeystrokeOverlayMonitor {
    KeystrokeOverlayMonitor(
        skipsSensitiveApplications: skipsSensitiveApplications,
        frontmostBundleIdentifier: bundleIdentifier,
        frontmostProcessName: processName,
        isSecureEventInputEnabled: secureInput
    )
}

@Suite("按键字幕隐私守卫与时间窗")
struct KeystrokeOverlayMonitorTests {

    @Test("敏感应用与安全输入态无条件丢弃按键")
    func privacyGuardsDropKeystrokes() {
        let passwordManager = makeMonitor(
            bundleIdentifier: "com.1password.1password",
            processName: "1Password"
        )
        #expect(
            passwordManager.suppressionReason()
                == .sensitiveApplication(
                    bundleIdentifier: "com.1password.1password",
                    processName: "1Password"
                )
        )
        #expect(
            passwordManager.recordKeyEvent(
                keyCode: 0,
                modifiers: [],
                charactersIgnoringModifiers: "a",
                uptime: 10
            ) == nil
        )
        #expect(passwordManager.activeEntries(at: 10).isEmpty)

        // 内核安全输入态优先级最高：即使前台是普通应用也必须丢弃。
        let secureInput = makeMonitor(secureInput: true, bundleIdentifier: "com.apple.Safari")
        #expect(secureInput.suppressionReason() == .secureEventInput)
        #expect(!secureInput.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(secureInput.activeEntries(at: 10).isEmpty)

        let normal = makeMonitor()
        #expect(normal.suppressionReason() == nil)
        #expect(normal.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(normal.activeEntries(at: 10).count == 1)
    }

    @Test("显式关闭守卫后才允许在敏感上下文记录")
    func disablingGuardAllowsSensitiveContexts() {
        let monitor = makeMonitor(
            skipsSensitiveApplications: false,
            secureInput: true,
            bundleIdentifier: "com.1password.1password",
            processName: "1Password"
        )
        #expect(monitor.suppressionReason() == nil)
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10)))
    }

    @Test("敏感应用名单覆盖密码管理器与系统设置")
    func detectsSensitiveApplications() {
        let sensitive: [(String?, String?)] = [
            ("com.1password.1password", "1Password"),
            ("com.bitwarden.desktop", "Bitwarden"),
            ("org.keepassxc.keepassxc", "KeePassXC"),
            ("com.apple.keychainaccess", "Keychain Access"),
            ("com.apple.systempreferences", "System Settings"),
            ("com.apple.Passwords", "Passwords")
        ]
        for (bundle, name) in sensitive {
            #expect(KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: bundle, processName: name))
        }
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: "com.apple.Safari", processName: "Safari"))
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: nil, processName: nil))
        #expect(!KeystrokeOverlayMonitor.isSensitiveApplication(bundleIdentifier: "  ", processName: ""))
    }

    @Test("驻留 1.4s，最后 0.35s smoothstep 淡出")
    func fadesOutSmoothly() {
        let monitor = makeMonitor()
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 100)))

        let opaque = monitor.activeEntries(at: 100)
        #expect(opaque.count == 1)
        #expect(opaque[0].alpha == 1)

        let halfFade = monitor.activeEntries(at: 100 + 1.4 - 0.175)
        #expect(halfFade.count == 1)
        #expect(abs(halfFade[0].alpha - 0.5) < 0.02)

        let lateFade = monitor.activeEntries(at: 101.3)
        #expect(lateFade.count == 1)
        #expect(lateFade[0].alpha > 0)
        #expect(lateFade[0].alpha < 0.35)

        #expect(monitor.activeEntries(at: 101.4).isEmpty)
        #expect(monitor.activeEntries(at: 102).isEmpty)
        // 未来时间（早于事件）不应误显示。
        #expect(monitor.activeEntries(at: 99).isEmpty)
    }

    @Test("同时最多展示 3 条，超出时淘汰最旧的一条")
    func limitsVisibleEntries() {
        let monitor = makeMonitor()
        for index in 0..<5 {
            #expect(
                monitor.record(
                    RecordedKeystroke(
                        displayText: "Key\(index)",
                        uptime: 10 + Double(index) * 0.1
                    )
                )
            )
        }
        let active = monitor.activeEntries(at: 10.4)
        #expect(active.count == 3)
        #expect(active.map(\.keystroke.displayText) == ["Key2", "Key3", "Key4"])
    }

    @Test("窗口内同键连击合并为 ×N，超窗后独立展示")
    func coalescesRepeatedKeys() {
        let monitor = makeMonitor()
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10)))
        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10.2)))

        let merged = monitor.activeEntries(at: 10.2)
        #expect(merged.count == 1)
        #expect(merged[0].keystroke.displayText == "A ×2")

        #expect(monitor.record(RecordedKeystroke(displayText: "A", uptime: 10.9)))
        let separated = monitor.activeEntries(at: 10.9)
        #expect(separated.count == 2)
        #expect(separated.map(\.keystroke.displayText) == ["A ×2", "A"])
    }

    @Test("快捷键组合从不合并")
    func shortcutsNeverCoalesce() {
        let monitor = makeMonitor()
        #expect(
            monitor.record(
                RecordedKeystroke(displayText: "⌘ A", uptime: 10, isShortcutCombo: true)
            )
        )
        #expect(
            monitor.record(
                RecordedKeystroke(displayText: "⌘ A", uptime: 10.1, isShortcutCombo: true)
            )
        )
        #expect(monitor.activeEntries(at: 10.1).count == 2)
    }

    @Test("recordKeyEvent 自动格式化并生成键帽字幕")
    func recordsFormattedKeyEvent() {
        let monitor = makeMonitor()
        let recorded = monitor.recordKeyEvent(
            keyCode: 49,
            modifiers: [.option],
            charactersIgnoringModifiers: " ",
            uptime: 20
        )
        #expect(recorded?.displayText == "⌥ Space")
        #expect(recorded?.isShortcutCombo == true)
        #expect(monitor.activeEntries(at: 20).first?.keystroke.displayText == "⌥ Space")
    }

    @Test("默认仅快捷键模式过滤普通字母、拼音与大写 Shift+字母，放行组合快捷键与 Esc/F 键")
    func shortcutsOnlyFiltersPlainTypingWhileKeepingShortcuts() {
        let monitor = makeMonitor()
        #expect(monitor.shortcutsOnly)

        // 普通打字字母、Shift 大写字母、单独空格/退格一律过滤
        #expect(monitor.recordKeyEvent(keyCode: 0, modifiers: [], charactersIgnoringModifiers: "a", uptime: 10) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 0, modifiers: [.shift], charactersIgnoringModifiers: "A", uptime: 10.1) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 49, modifiers: [], charactersIgnoringModifiers: " ", uptime: 10.2) == nil)
        #expect(monitor.recordKeyEvent(keyCode: 51, modifiers: [], charactersIgnoringModifiers: nil, uptime: 10.3) == nil)
        #expect(monitor.activeEntries(at: 10.4).isEmpty)

        // 组合快捷键、Shift+导航功能键、Esc 与 F 键精准保留
        #expect(monitor.recordKeyEvent(keyCode: 8, modifiers: [.command], charactersIgnoringModifiers: "c", uptime: 11.0)?.displayText == "⌘ C")
        #expect(monitor.recordKeyEvent(keyCode: 48, modifiers: [.shift], charactersIgnoringModifiers: nil, uptime: 11.1)?.displayText == "⇧ ⇥")
        #expect(monitor.recordKeyEvent(keyCode: 53, modifiers: [], charactersIgnoringModifiers: nil, uptime: 11.2)?.displayText == "Esc")
        #expect(monitor.activeEntries(at: 11.3).map(\.keystroke.displayText) == ["⌘ C", "⇧ ⇥", "Esc"])
    }
}

// MARK: - 字幕渲染

@Suite("键帽字幕渲染")
struct KeystrokeOverlayRenderingTests {

    @Test("drawOverlay 在底部居中绘制可见胶囊，画布顶部保持透明")
    func drawsVisibleCapsulesAtBottomCenter() throws {
        let width = 240
        // 2x 缩放下两条胶囊 + 底边距约需 190px，画布必须够高才能验证「顶部不被触碰」。
        let height = 240
        let bytesPerRow = width * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * height)
        buffer.initialize(repeating: 0, count: bytesPerRow * height)
        defer { buffer.deallocate() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let entries: [(keystroke: RecordedKeystroke, alpha: Double)] = [
            (RecordedKeystroke(displayText: "⌘ ⇧ A", uptime: 10, isShortcutCombo: true), 1.0),
            (RecordedKeystroke(displayText: "A ×2", uptime: 10.1), 0.6)
        ]
        KeystrokeOverlayMonitor.drawOverlay(
            entries: entries,
            in: context,
            canvasSize: CGSize(width: width, height: height),
            backingScale: 2
        )

        var totalVisible = 0
        var visibleInBottomArea = 0
        var minX = width
        var maxX = 0
        for y in 0..<height {
            for x in 0..<width {
                let alpha = buffer[y * bytesPerRow + x * 4 + 3]
                guard alpha > 8 else { continue }
                totalVisible += 1
                if y > height / 2 { visibleInBottomArea += 1 }
                minX = min(minX, x)
                maxX = max(maxX, x)
            }
        }
        #expect(totalVisible > 0)
        #expect(visibleInBottomArea > 0)

        // 画布顶部（对应 CG 坐标的高 y）完全不应被触碰。
        var topRowsVisible = 0
        for y in 0..<16 {
            for x in 0..<width where buffer[y * bytesPerRow + x * 4 + 3] > 0 {
                topRowsVisible += 1
            }
        }
        #expect(topRowsVisible == 0)

        // 胶囊整体水平居中（允许 2px 的排版取整误差）。
        let centerX = (minX + maxX) / 2
        #expect(abs(centerX - width / 2) <= 2)
    }

    @Test("空条目与低透明度条目不产生任何像素")
    func emptyEntriesDrawNothing() throws {
        let width = 120
        let height = 80
        let bytesPerRow = width * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * height)
        buffer.initialize(repeating: 0, count: bytesPerRow * height)
        defer { buffer.deallocate() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: buffer,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        KeystrokeOverlayMonitor.drawOverlay(
            entries: [
                (RecordedKeystroke(displayText: "A", uptime: 0), 0.001)
            ],
            in: context,
            canvasSize: CGSize(width: width, height: height),
            backingScale: 1
        )
        var hasVisiblePixel = false
        for index in 0..<(bytesPerRow * height) where buffer[index] != 0 {
            hasVisiblePixel = true
            break
        }
        #expect(!hasVisiblePixel)
    }

    @Test("overlayKeystrokes 就地写入 32BGRA 像素缓冲")
    func overlaysIntoPixelBuffer() throws {
        let width = 240
        let height = 160
        var createdBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &createdBuffer
        )
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(createdBuffer)

        // 统一填入不透明中灰，方便识别「哪些像素被字幕改动了」。
        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        let writableBase = try #require(CVPixelBufferGetBaseAddress(pixelBuffer))
        memset(writableBase, 0x80, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        // 空条目：直接拒绝且不落笔。
        #expect(
            !KeystrokeOverlayMonitor.overlayKeystrokes(
                into: pixelBuffer,
                entries: [],
                backingScale: 1
            )
        )

        let drew = KeystrokeOverlayMonitor.overlayKeystrokes(
            into: pixelBuffer,
            entries: [
                (RecordedKeystroke(displayText: "⌘ ⇧ A", uptime: 10, isShortcutCombo: true), 1.0),
                (RecordedKeystroke(displayText: "A ×2", uptime: 10.1), 0.8)
            ],
            backingScale: 1
        )
        #expect(drew)

        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        func pixelDiffers(atX x: Int, y: Int) -> Bool {
            let offset = y * bytesPerRow + x * 4
            let blue = base.load(fromByteOffset: offset, as: UInt8.self)
            let green = base.load(fromByteOffset: offset + 1, as: UInt8.self)
            let red = base.load(fromByteOffset: offset + 2, as: UInt8.self)
            return !(blue == 0x80 && green == 0x80 && red == 0x80)
        }

        var changedInBottomArea = 0
        var changedInTopRows = 0
        for y in 0..<height {
            for x in 0..<width where pixelDiffers(atX: x, y: y) {
                if y > height / 2 {
                    changedInBottomArea += 1
                }
                if y < 16 {
                    changedInTopRows += 1
                }
            }
        }
        #expect(changedInBottomArea > 0)
        #expect(changedInTopRows == 0)
    }

    @Test("多键帽解析拆分组合成独立键帽与连击徽章，五层流体光学点击波纹支持三键绘制并在尾帧无残影")
    func keycapTokenParserAndOpticalClickRippleRenderCleanly() throws {
        let combo = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌘ ⇧ A")
        #expect(combo.keys == ["⌘", "⇧", "A"])
        #expect(combo.repeatBadge == nil)

        let repeated = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌫ ×3")
        #expect(repeated.keys == ["⌫"])
        #expect(repeated.repeatBadge == "×3")

        let spaceCombo = KeystrokeOverlayMonitor.parseKeycapTokens(from: "⌥ Space")
        #expect(spaceCombo.keys == ["⌥", "Space"])
        #expect(spaceCombo.repeatBadge == nil)

        // 验证左/右/中键流体光学涟漪在核心段、错峰双环段均可稳定绘制且末帧无残留
        let dim = 128
        let bpr = dim * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func renderedNonZeroPixels(progress: Double, button: Int) throws -> Int {
            var buf = [UInt8](repeating: 0, count: bpr * dim)
            try buf.withUnsafeMutableBytes { raw in
                let ctx = try #require(CGContext(
                    data: raw.baseAddress,
                    width: dim,
                    height: dim,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                MouseClickHighlightRenderer.drawOpticalRipple(
                    at: CGPoint(x: 64, y: 64),
                    progress: progress,
                    buttonNumber: button,
                    visualScale: 1.5,
                    in: ctx
                )
            }
            var count = 0
            for i in stride(from: 3, to: buf.count, by: 4) where buf[i] > 4 {
                count += 1
            }
            return count
        }

        #expect(try renderedNonZeroPixels(progress: 0.12, button: 0) > 80)
        #expect(try renderedNonZeroPixels(progress: 0.42, button: 1) > 120)
        #expect(try renderedNonZeroPixels(progress: 0.55, button: 2) > 80)
        #expect(try renderedNonZeroPixels(progress: 0.999, button: 0) == 0)
    }
}
