//
//  KeystrokeOverlayMonitor.swift
//  AnShotCapture
//
//  录屏按键字幕：全局按键采集、隐私守卫与 CGContext 字幕渲染（P2）。
//
//  ── 隐私优先于功能 ────────────────────────────────────────────
//
//  按键字幕本质上是「把用户输入广播到视频里」，所以宁可漏记也不能误记：
//    1. `IsSecureEventInputEnabled()` 为真时**无条件丢弃**——这是 macOS 内核级的
//       安全输入态，密码框、解锁界面、钥匙串授权都会进入该状态；
//    2. 前台是密码管理器 / 系统设置等敏感应用时同样丢弃（默认开启，可显式关闭）；
//  两项检查都发生在 `record` 里而不是 UI 侧，确保任何调用路径（事件监听、
//  测试注入、上层桥接）都绕不过守卫。
//
//  ── 字幕的生命周期 ────────────────────────────────────────────
//
//  每条字幕驻留 `retention`（默认 1.4s），最后 `fadeDuration`（默认 0.35s）
//  用 smoothstep 缓动淡出；同时最多展示 3 条。窗口内重复按同一个键会合并为
//  「A ×3」，避免长按 / 连击把三条名额瞬间占满。
//
//  渲染只依赖 CoreGraphics / CoreText，不触碰 AppKit 视图树：
//  `drawOverlay` 可直接画进离屏位图或 `CVPixelBuffer`，供 `SCStreamRecorder`
//  在写帧前叠加，也可用于导出后的二次合成。
//

import AnShotCore
import AppKit
import Carbon
import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import os

private let keystrokeLogger = AnShotLog.recording

// MARK: - 公开模型

/// 一次按键记录。
public struct RecordedKeystroke: Equatable, Sendable {

    /// 已经格式化好的键帽文本，例如 `⌘ ⇧ A`、`⌥ Space`、`⌫`。
    public let displayText: String

    /// 事件发生的系统单调运行时间（`ProcessInfo.processInfo.systemUptime`）。
    public let uptime: TimeInterval

    /// 是否包含 Command / Control / Option 等快捷键修饰键（Shift 单独不算）。
    public let isShortcutCombo: Bool

    public init(displayText: String, uptime: TimeInterval, isShortcutCombo: Bool = false) {
        self.displayText = displayText
        self.uptime = uptime
        self.isShortcutCombo = isShortcutCombo
    }
}

/// 按键被隐私守卫拦下的原因。
public enum KeystrokeSuppressionReason: Equatable, Sendable {

    /// 系统处于安全密码输入态（`IsSecureEventInputEnabled()`）。
    case secureEventInput

    /// 前台应用在敏感应用名单内。
    case sensitiveApplication(bundleIdentifier: String?, processName: String?)
}

// MARK: - 键帽格式化

/// 把 AppKit 按键信息转换为 macOS 键帽序列。
///
/// 纯函数、无状态，便于测试与在主/后台线程任意调用。
public enum KeystrokeFormatter {

    /// 常见特殊键的显示名（Apple 键帽符号）。
    private static let specialKeyNames: [UInt16: String] = [
        36: "↵",    // Return
        48: "⇥",    // Tab
        49: "Space",
        51: "⌫",    // Delete (Backspace)
        53: "Esc",
        57: "⇪",    // Caps Lock
        63: "fn",
        71: "⌧",    // Clear
        76: "⌤",    // Keypad Enter
        114: "Help",
        115: "↖",   // Home
        116: "⇞",   // Page Up
        117: "⌦",   // Forward Delete
        119: "↘",   // End
        121: "⇟",   // Page Down
        122: "F1",
        120: "F2",
        99: "F3",
        118: "F4",
        96: "F5",
        97: "F6",
        98: "F7",
        100: "F8",
        101: "F9",
        109: "F10",
        103: "F11",
        111: "F12",
        105: "F13",
        107: "F14",
        113: "F15",
        106: "F16",
        64: "F17",
        79: "F18",
        80: "F19",
        90: "F20",
        123: "←",
        124: "→",
        125: "↓",
        126: "↑"
    ]

    /// 生成键帽文本。
    ///
    /// 修饰键顺序取 `⌘ ⌃ ⌥ ⇧`——与产品示例 `⌘ ⇧ A` 一致（Command 优先）；
    /// 字幕的读者是观众，先看到最关键的 Command 比照搬菜单栏顺序更易读。
    ///
    /// - Parameters:
    ///   - keyCode: AppKit 虚拟键码。
    ///   - modifiers: `NSEvent.modifierFlags`（内部会自行过滤设备相关标志位）。
    ///   - charactersIgnoringModifiers: `NSEvent.charactersIgnoringModifiers`；
    ///     无字符的键（方向键 / 功能键）可传 `nil`。
    public static func displayText(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> String {
        if let special = specialKeyNames[keyCode] {
            return compose(modifiers: modifiers, key: special)
        }

        let rawCharacters = charactersIgnoringModifiers ?? ""
        let trimmed = rawCharacters.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // 空格会在这里被 trim 掉，但它是合法按键，不能退化成 "Key49"。
            let key = rawCharacters.contains(" ") ? "Space" : "Key\(keyCode)"
            return compose(modifiers: modifiers, key: key)
        }
        return compose(modifiers: modifiers, key: trimmed.uppercased())
    }

    /// 从 `NSEvent` 直接生成键帽文本（主线程事件回调使用）。
    public static func displayText(for event: NSEvent) -> String {
        displayText(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        )
    }

    /// 是否为快捷键组合（Command / Control / Option 任一，Shift 单独不算）。
    public static func isShortcutCombo(modifiers: NSEvent.ModifierFlags) -> Bool {
        !modifiers.intersection([.command, .control, .option]).isEmpty
    }

    /// 功能/导航键码集合（搭配 Shift 时也构成高语义快捷键，如 ⇧⇥ / ⇧↵ / ⇧↑）。
    private static let navigationAndFunctionKeyCodes: Set<UInt16> = [
        36, 48, 49, 51, 53, 76, 115, 116, 117, 119, 121,
        123, 124, 125, 126,
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
        105, 107, 113, 106, 64, 79, 80, 90
    ]

    /// 独立功能键（即使无修饰键也值得在演示中提示：Esc 与 F1–F20）。
    private static let standaloneFunctionKeyCodes: Set<UInt16> = [
        53,
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
        105, 107, 113, 106, 64, 79, 80, 90
    ]

    /// 判断一次原生按键事件是否属于演示级「快捷键 / 功能键」（默认过滤规则）：
    /// - 包含 ⌘ / ⌃ / ⌥ 修饰键的任意组合（如 ⌘ C、⌥ Space、⌃ ⇥）；
    /// - 包含 ⇧ 修饰键且主键为导航/功能键（如 ⇧ ⇥、⇧ ↵、⇧ ↑），自动排除打字大写字母（如 ⇧ A）；
    /// - 独立按下的 Esc 与 F1–F20 功能键；
    /// - 日常单字母打字、中文拼音输入、数字、标点、普通空格与逐字退格一律返回 `false`。
    public static func isNotableShortcutOrFunctionKey(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        let clean = modifiers.intersection(.deviceIndependentFlagsMask)
        if isShortcutCombo(modifiers: clean) {
            return true
        }
        if clean.contains(.shift) && navigationAndFunctionKeyCodes.contains(keyCode) {
            return true
        }
        return standaloneFunctionKeyCodes.contains(keyCode)
    }

    /// 修饰键符号串（以单个空格分隔；无修饰键时为空串）。
    public static func modifierSymbols(for modifiers: NSEvent.ModifierFlags) -> String {
        var symbols: [String] = []
        if modifiers.contains(.command) { symbols.append("⌘") }
        if modifiers.contains(.control) { symbols.append("⌃") }
        if modifiers.contains(.option) { symbols.append("⌥") }
        if modifiers.contains(.shift) { symbols.append("⇧") }
        return symbols.joined(separator: " ")
    }

    private static func compose(modifiers: NSEvent.ModifierFlags, key: String) -> String {
        let symbols = modifierSymbols(for: modifiers)
        return symbols.isEmpty ? key : "\(symbols) \(key)"
    }
}

// MARK: - 采集器

/// 录屏按键字幕采集器。
///
/// 全局 / 本地 `NSEvent` 监听 + 受锁保护的短队列，平时无字幕时对视频帧零开销。
/// 与 `MouseClickMonitor` 同构：状态封装在 `OSAllocatedUnfairLock` 中，
/// AppKit 监听 token 放进 `@unchecked Sendable` 盒子，避免跨线程销毁的竞态。
public final class KeystrokeOverlayMonitor: Sendable {

    /// 默认驻留时长（秒）。
    public static let defaultRetention: TimeInterval = 1.4

    /// 默认淡出时长（秒）。
    public static let defaultFadeDuration: TimeInterval = 0.35

    /// 默认同时展示上限。
    public static let defaultMaximumEntries = 3

    /// 默认连击合并窗口（秒）。
    public static let defaultCoalescingWindow: TimeInterval = 0.3

    /// 敏感应用匹配关键字（对 Bundle ID 与进程名同时做小写包含匹配）。
    ///
    /// 用「包含」而不是精确等于：密码管理器的 Bundle ID 会随版本/渠道变化，
    /// 进程名也可能带空格与本地化后缀；宁可多屏蔽，不可漏屏蔽。
    public static let sensitiveApplicationKeywords: [String] = [
        "1password",
        "bitwarden",
        "keepass",
        "keychain",
        "password",
        "lastpass",
        "dashlane",
        "enpass",
        "nordpass",
        "strongbox",
        "systempreferences",
        "system settings",
        "securityagent"
    ]

    /// 是否启用敏感应用 / 安全输入态守卫（默认开启）。
    public let skipsSensitiveApplications: Bool

    /// 是否仅记录快捷键与高语义功能键（默认开启，自动过滤普通打字单字母与拼音敲击）。
    public let shortcutsOnly: Bool

    /// 单条字幕驻留时长（秒）。
    public let retention: TimeInterval

    /// 淡出时长（秒）。
    public let fadeDuration: TimeInterval

    /// 同时展示的最大字幕条数。
    public let maximumEntries: Int

    /// 是否把短时间窗口内的同键连击合并为 `A ×N`。
    public let coalescesRepeatedKeys: Bool

    /// 连击合并窗口（秒）。
    public let coalescingWindow: TimeInterval

    /// 队列内部的存储形态：保留基础文本与重复次数，展示文本按需拼装。
    private struct StoredKeystroke: Sendable {
        var text: String
        var uptime: TimeInterval
        var isShortcutCombo: Bool
        var repeatCount: Int

        var displayText: String {
            repeatCount > 1 ? "\(text) ×\(repeatCount)" : text
        }

        var recorded: RecordedKeystroke {
            RecordedKeystroke(
                displayText: displayText,
                uptime: uptime,
                isShortcutCombo: isShortcutCombo
            )
        }
    }

    /// AppKit 监听 token 非 `Sendable`，集中放在受控盒子里。
    private final class MonitorTokens: @unchecked Sendable {
        var globalToken: Any?
        var localToken: Any?
    }

    private let entriesLock = OSAllocatedUnfairLock<[StoredKeystroke]>(initialState: [])
    private let lifecycleLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let tokens = MonitorTokens()

    private let frontmostBundleIdentifierProvider: @Sendable () -> String?
    private let frontmostProcessNameProvider: @Sendable () -> String?
    private let secureInputProvider: @Sendable () -> Bool

    // MARK: 生命周期

    /// 指定全部依赖的私有初始化器。
    private init(
        skipsSensitiveApplications: Bool,
        shortcutsOnly: Bool,
        retention: TimeInterval,
        fadeDuration: TimeInterval,
        maximumEntries: Int,
        coalescesRepeatedKeys: Bool,
        coalescingWindow: TimeInterval,
        frontmostBundleIdentifierProvider: @escaping @Sendable () -> String?,
        frontmostProcessNameProvider: @escaping @Sendable () -> String?,
        secureInputProvider: @escaping @Sendable () -> Bool
    ) {
        self.skipsSensitiveApplications = skipsSensitiveApplications
        self.shortcutsOnly = shortcutsOnly
        self.retention = max(0.2, retention)
        self.fadeDuration = min(max(0.05, fadeDuration), self.retention)
        self.maximumEntries = max(1, maximumEntries)
        self.coalescesRepeatedKeys = coalescesRepeatedKeys
        self.coalescingWindow = max(0.05, coalescingWindow)
        self.frontmostBundleIdentifierProvider = frontmostBundleIdentifierProvider
        self.frontmostProcessNameProvider = frontmostProcessNameProvider
        self.secureInputProvider = secureInputProvider
    }

    /// 创建采集器（隐私守卫与「仅快捷键」默认开启）。
    public convenience init(
        skipsSensitiveApplications: Bool = true,
        shortcutsOnly: Bool = true,
        retention: TimeInterval = KeystrokeOverlayMonitor.defaultRetention,
        fadeDuration: TimeInterval = KeystrokeOverlayMonitor.defaultFadeDuration,
        maximumEntries: Int = KeystrokeOverlayMonitor.defaultMaximumEntries,
        coalescesRepeatedKeys: Bool = true,
        coalescingWindow: TimeInterval = KeystrokeOverlayMonitor.defaultCoalescingWindow
    ) {
        self.init(
            skipsSensitiveApplications: skipsSensitiveApplications,
            shortcutsOnly: shortcutsOnly,
            retention: retention,
            fadeDuration: fadeDuration,
            maximumEntries: maximumEntries,
            coalescesRepeatedKeys: coalescesRepeatedKeys,
            coalescingWindow: coalescingWindow,
            frontmostBundleIdentifierProvider: {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            },
            frontmostProcessNameProvider: {
                let application = NSWorkspace.shared.frontmostApplication
                return application?.executableURL?.lastPathComponent ?? application?.localizedName
            },
            secureInputProvider: { IsSecureEventInputEnabled() }
        )
    }

    /// 测试注入入口：用常量替换前台应用与安全输入态。
    convenience init(
        skipsSensitiveApplications: Bool,
        shortcutsOnly: Bool = true,
        retention: TimeInterval = KeystrokeOverlayMonitor.defaultRetention,
        fadeDuration: TimeInterval = KeystrokeOverlayMonitor.defaultFadeDuration,
        maximumEntries: Int = KeystrokeOverlayMonitor.defaultMaximumEntries,
        coalescesRepeatedKeys: Bool = true,
        coalescingWindow: TimeInterval = KeystrokeOverlayMonitor.defaultCoalescingWindow,
        frontmostBundleIdentifier: String?,
        frontmostProcessName: String?,
        isSecureEventInputEnabled: Bool
    ) {
        self.init(
            skipsSensitiveApplications: skipsSensitiveApplications,
            shortcutsOnly: shortcutsOnly,
            retention: retention,
            fadeDuration: fadeDuration,
            maximumEntries: maximumEntries,
            coalescesRepeatedKeys: coalescesRepeatedKeys,
            coalescingWindow: coalescingWindow,
            frontmostBundleIdentifierProvider: { frontmostBundleIdentifier },
            frontmostProcessNameProvider: { frontmostProcessName },
            secureInputProvider: { isSecureEventInputEnabled }
        )
    }

    deinit {
        stop()
    }

    /// 开始监听全局与本地按键（在主线程注册 AppKit 监听器）。
    public func start() {
        let shouldStart = lifecycleLock.withLock { running -> Bool in
            guard !running else { return false }
            running = true
            return true
        }
        guard shouldStart else { return }

        let register: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard self.lifecycleLock.withLock({ $0 }) else { return }

            let mask: NSEvent.EventTypeMask = [.keyDown]
            self.tokens.globalToken = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event)
            }
            if self.tokens.globalToken == nil {
                // 全局按键监听需要「辅助功能」授权；拿不到 token 时本地监听仍然生效，
                // 这里只留痕，不打断录制。
                keystrokeLogger.notice("全局按键监听不可用（可能缺少辅助功能授权）")
            }
            self.tokens.localToken = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        if Thread.isMainThread {
            register()
        } else {
            DispatchQueue.main.async(execute: register)
        }
    }

    /// 停止监听并清空缓存字幕。
    public func stop() {
        let wasRunning = lifecycleLock.withLock { running -> Bool in
            guard running else { return false }
            running = false
            return true
        }
        guard wasRunning else { return }

        let unregister: @Sendable () -> Void = { [tokens = self.tokens] in
            if let token = tokens.globalToken {
                NSEvent.removeMonitor(token)
                tokens.globalToken = nil
            }
            if let token = tokens.localToken {
                NSEvent.removeMonitor(token)
                tokens.localToken = nil
            }
        }

        if Thread.isMainThread {
            unregister()
        } else {
            DispatchQueue.main.async(execute: unregister)
        }

        entriesLock.withLock { $0.removeAll() }
    }

    // MARK: 记录

    /// 记录一次已格式化的按键。
    ///
    /// - Returns: 是否真正入队；被隐私守卫拦下或文本为空时返回 `false`。
    @discardableResult
    public func record(_ keystroke: RecordedKeystroke) -> Bool {
        guard !keystroke.displayText.isEmpty else { return false }
        if let reason = suppressionReason() {
            keystrokeLogger.debug("按键字幕已按隐私策略丢弃：\(String(describing: reason), privacy: .public)")
            return false
        }

        let timestamp = keystroke.uptime.isFinite
            ? keystroke.uptime
            : ProcessInfo.processInfo.systemUptime
        let displayText = keystroke.displayText

        entriesLock.withLock { entries in
            if coalescesRepeatedKeys,
               !keystroke.isShortcutCombo,
               var last = entries.last,
               !last.isShortcutCombo,
               last.text == displayText,
               timestamp >= last.uptime,
               timestamp - last.uptime <= coalescingWindow {
                last.repeatCount += 1
                last.uptime = timestamp
                entries[entries.count - 1] = last
            } else {
                entries.append(
                    StoredKeystroke(
                        text: displayText,
                        uptime: timestamp,
                        isShortcutCombo: keystroke.isShortcutCombo,
                        repeatCount: 1
                    )
                )
            }

            entries.removeAll { timestamp - $0.uptime > retention }
            if entries.count > maximumEntries {
                entries.removeFirst(entries.count - maximumEntries)
            }
        }
        return true
    }

    /// 格式化并记录一次原始按键事件（事件监听与上层桥接共用）。
    @discardableResult
    public func recordKeyEvent(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        charactersIgnoringModifiers: String? = nil,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> RecordedKeystroke? {
        let cleanMods = modifiers.intersection(.deviceIndependentFlagsMask)
        if shortcutsOnly && !KeystrokeFormatter.isNotableShortcutOrFunctionKey(keyCode: keyCode, modifiers: cleanMods) {
            return nil
        }
        let recorded = RecordedKeystroke(
            displayText: KeystrokeFormatter.displayText(
                keyCode: keyCode,
                modifiers: cleanMods,
                charactersIgnoringModifiers: charactersIgnoringModifiers
            ),
            uptime: uptime,
            isShortcutCombo: KeystrokeFormatter.isShortcutCombo(modifiers: cleanMods)
        )
        return record(recorded) ? recorded : nil
    }

    /// 当前时刻仍应展示的字幕及淡出透明度（按时间升序，最新在末尾）。
    ///
    /// 返回 `alpha` 已包含 smoothstep 缓动，渲染层直接使用即可。
    public func activeEntries(
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [(keystroke: RecordedKeystroke, alpha: Double)] {
        let retention = self.retention
        let fade = self.fadeDuration
        let maximum = self.maximumEntries

        return entriesLock.withLock { entries in
            entries.removeAll { uptime - $0.uptime > retention }
            if entries.count > maximum {
                entries.removeFirst(entries.count - maximum)
            }
            return entries.compactMap { stored -> (keystroke: RecordedKeystroke, alpha: Double)? in
                let elapsed = uptime - stored.uptime
                guard elapsed >= 0, elapsed <= retention else { return nil }
                let alpha = Self.fadeAlpha(
                    elapsed: elapsed,
                    retention: retention,
                    fadeDuration: fade
                )
                guard alpha > 0.0001 else { return nil }
                return (stored.recorded, alpha)
            }
        }
    }

    /// 当前上下文是否触发隐私守卫；`nil` 表示可以记录。
    public func suppressionReason() -> KeystrokeSuppressionReason? {
        guard skipsSensitiveApplications else { return nil }
        if secureInputProvider() { return .secureEventInput }

        let bundleIdentifier = frontmostBundleIdentifierProvider()
        let processName = frontmostProcessNameProvider()
        if Self.isSensitiveApplication(bundleIdentifier: bundleIdentifier, processName: processName) {
            return .sensitiveApplication(
                bundleIdentifier: bundleIdentifier,
                processName: processName
            )
        }
        return nil
    }

    /// 敏感应用判定：Bundle ID / 进程名任一命中关键字即视为敏感。
    public static func isSensitiveApplication(
        bundleIdentifier: String?,
        processName: String?
    ) -> Bool {
        let candidates = [bundleIdentifier, processName]
            .compactMap { value -> String? in
                guard let value else { return nil }
                let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return normalized.isEmpty ? nil : normalized
            }
        guard !candidates.isEmpty else { return false }
        return candidates.contains { candidate in
            sensitiveApplicationKeywords.contains { candidate.contains($0) }
        }
    }

    /// smoothstep 淡出：`elapsed` 越小越不透明，超过保留期返回 0。
    static func fadeAlpha(
        elapsed: TimeInterval,
        retention: TimeInterval,
        fadeDuration: TimeInterval
    ) -> Double {
        guard elapsed >= 0 else { return 0 }
        let fadeStart = max(0, retention - fadeDuration)
        guard elapsed > fadeStart else { return 1 }
        let progress = min(1, max(0, (elapsed - fadeStart) / max(0.001, fadeDuration)))
        let eased = progress * progress * (3 - 2 * progress)
        return max(0, 1 - eased)
    }

    /// 把一次 AppKit 按键事件格式化后入队。自动重复（长按）不重复记字幕。
    private func handle(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        recordKeyEvent(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }
}

// MARK: - 字幕渲染

extension KeystrokeOverlayMonitor {

    /// 在 CoreGraphics 上下文中绘制现代 macOS 原生多键帽液态玻璃字幕。
    ///
    /// 视觉特性：
    /// - 智能拆分组合键为独立等高实体感键帽（如 `⌘ ⇧ A` → `[⌘] [⇧] [A]`），
    ///   同键连击后缀（如 `×3`）自动渲染为精致圆角强调微徽章；
    /// - 使用 SF Pro Rounded Semibold 替代陈旧等宽字体，字符与 Apple 键帽符号精准光学居中；
    /// - 三层质感：连续曲率暗色液态玻璃托盘 + 顶部高光脊线 + 独立微凸键帽（带顶部渐变高光、
    ///   1.5pt 立体键帽底厚线与组合主键清澈冰蓝微光），在任意浅/深背景下皆清晰高级；
    /// - 严格居中对称（投影 `dx = 0`）且随画布尺寸自保护防越界。
    ///
    /// - Parameters:
    ///   - entries: `activeEntries(at:)` 的返回值（时间升序）。
    ///   - context: 目标位图上下文（左下原点，与 `CGContext` 默认一致）。
    ///   - canvasSize: 画布像素尺寸。
    ///   - backingScale: 物理缩放系数（2x Retina 传 `2.0`）。
    public static func drawOverlay(
        entries: [(keystroke: RecordedKeystroke, alpha: Double)],
        in context: CGContext,
        canvasSize: CGSize,
        backingScale: CGFloat
    ) {
        let visible = entries.filter { $0.alpha > 0.01 && !$0.keystroke.displayText.isEmpty }
        guard !visible.isEmpty else { return }

        let canvasWidth = canvasSize.width
        let canvasHeight = canvasSize.height
        guard canvasWidth > 0, canvasHeight > 0 else { return }

        let baseScale = max(0.5, backingScale.isFinite ? backingScale : 1)
        // 小画布自适应缩放保护：确保堆叠多条时顶部依然保有优雅净空，绝不越界
        let estimatedTotalHeight = (20 + CGFloat(visible.count) * 35 + CGFloat(max(0, visible.count - 1)) * 7) * baseScale
        let maxAllowedHeight = max(24, canvasHeight - 24)
        let fitFactor = estimatedTotalHeight > maxAllowedHeight ? (maxAllowedHeight / estimatedTotalHeight) : 1.0
        let scale = max(0.45, baseScale * fitFactor)

        let trayPadX = 7.5 * scale
        let trayPadY = 5.5 * scale
        let keycapHeight = 23.0 * scale
        let keycapGap = 4.5 * scale
        let keycapRadius = 6.2 * scale
        let trayHeight = keycapHeight + trayPadY * 2
        let trayRadius = 11.0 * scale
        let rowSpacing = 7.0 * scale
        let bottomMargin = 20.0 * scale
        let sideMargin = 16.0 * scale
        let maximumTrayWidth = max(1, canvasWidth - sideMargin * 2)

        let regularFont = makeRoundedKeycapFont(size: 12.5 * scale, weight: .semibold)
        let symbolFont = makeRoundedKeycapFont(size: 13.5 * scale, weight: .semibold)
        let badgeFont = makeRoundedKeycapFont(size: 10.5 * scale, weight: .bold)

        struct KeycapToken {
            let line: CTLine
            let textWidth: CGFloat
            let ascent: CGFloat
            let descent: CGFloat
            let boxWidth: CGFloat
            let isModifier: Bool
            let isPrimaryAccent: Bool
        }

        struct TrayLayout {
            let keycaps: [KeycapToken]
            let repeatLine: CTLine?
            let repeatTextWidth: CGFloat
            let repeatAscent: CGFloat
            let repeatDescent: CGFloat
            let repeatBoxWidth: CGFloat
            let totalWidth: CGFloat
            let alpha: CGFloat
            let isShortcutCombo: Bool
        }

        var trays: [TrayLayout] = []
        trays.reserveCapacity(visible.count)

        for entry in visible {
            let alpha = CGFloat(min(1, max(0, entry.alpha)))
            let parsed = parseKeycapTokens(from: entry.keystroke.displayText)
            guard !parsed.keys.isEmpty else { continue }

            let keyCount = parsed.keys.count
            var keycaps: [KeycapToken] = []
            keycaps.reserveCapacity(keyCount)

            var contentWidth: CGFloat = 0
            for (idx, tokenText) in parsed.keys.enumerated() {
                let isMod = isModifierToken(tokenText)
                let isPrimaryAccent = entry.keystroke.isShortcutCombo && !isMod && idx == keyCount - 1
                let isPureSymbol = isSymbolGlyphToken(tokenText)
                let chosenFont = isPureSymbol ? symbolFont : regularFont

                let textColor: CGColor
                if isPrimaryAccent {
                    textColor = CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.99 * alpha)
                } else if isMod {
                    textColor = CGColor(red: 0.88, green: 0.91, blue: 0.96, alpha: 0.92 * alpha)
                } else {
                    textColor = CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 0.97 * alpha)
                }

                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(rawValue: kCTFontAttributeName as String): chosenFont,
                    NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): textColor
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: tokenText, attributes: attrs))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

                let horizPad = (tokenText.count <= 1 ? 6.5 : 8.5) * scale
                let minCapW = keycapHeight * 1.04 // 单字符保持经典微方圆角键帽比例
                let boxW = max(minCapW, ceil(textW) + horizPad * 2)

                keycaps.append(
                    KeycapToken(
                        line: line,
                        textWidth: textW,
                        ascent: ascent,
                        descent: descent,
                        boxWidth: boxW,
                        isModifier: isMod,
                        isPrimaryAccent: isPrimaryAccent
                    )
                )
                contentWidth += boxW
                if idx > 0 { contentWidth += keycapGap }
            }

            var repeatLine: CTLine?
            var repeatW: CGFloat = 0
            var repeatAscent: CGFloat = 0
            var repeatDescent: CGFloat = 0
            var repeatBoxW: CGFloat = 0
            if let badge = parsed.repeatBadge {
                let badgeColor = CGColor(red: 0.72, green: 0.88, blue: 1.0, alpha: 0.98 * alpha)
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(rawValue: kCTFontAttributeName as String): badgeFont,
                    NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): badgeColor
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: badge, attributes: attrs))
                var leading: CGFloat = 0
                repeatW = CGFloat(CTLineGetTypographicBounds(line, &repeatAscent, &repeatDescent, &leading))
                repeatBoxW = ceil(repeatW) + 10.0 * scale
                repeatLine = line
                contentWidth += keycapGap + repeatBoxW
            }

            let trayW = contentWidth + trayPadX * 2
            trays.append(
                TrayLayout(
                    keycaps: keycaps,
                    repeatLine: repeatLine,
                    repeatTextWidth: repeatW,
                    repeatAscent: repeatAscent,
                    repeatDescent: repeatDescent,
                    repeatBoxWidth: repeatBoxW,
                    totalWidth: trayW,
                    alpha: alpha,
                    isShortcutCombo: entry.keystroke.isShortcutCombo
                )
            )
        }

        guard !trays.isEmpty else { return }

        let colorSpace = context.colorSpace ?? CGColorSpaceCreateDeviceRGB()

        // 最新的一条贴底，较早的向上优雅堆叠
        var cursorY = bottomMargin
        for tray in trays.reversed() {
            let drawScaleX = tray.totalWidth > maximumTrayWidth ? (maximumTrayWidth / tray.totalWidth) : 1.0
            let finalWidth = min(tray.totalWidth, maximumTrayWidth)
            // 淡出尾段伴随轻微上飘呼吸感（alpha == 1 时偏移精确为 0）
            let floatLift = (1.0 - tray.alpha) * 4.0 * scale
            let rect = CGRect(
                x: ((canvasWidth - finalWidth) * 0.5).rounded(),
                y: cursorY + floatLift,
                width: finalWidth,
                height: trayHeight
            )
            let clampedRadius = min(trayRadius, min(rect.width, rect.height) * 0.48)
            let trayPath = CGPath(
                roundedRect: rect,
                cornerWidth: clampedRadius,
                cornerHeight: clampedRadius,
                transform: nil
            )

            // 1. 暗色液态玻璃托盘底座 + 严格水平居中柔和投影（dx = 0）
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -2.0 * scale),
                blur: 9.5 * scale,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36 * tray.alpha)
            )
            context.addPath(trayPath)
            context.setFillColor(
                CGColor(red: 0.065, green: 0.075, blue: 0.095, alpha: 0.86 * tray.alpha)
            )
            context.fillPath()
            context.restoreGState()

            // 2. 托盘内部纵向深邃玻璃光泽渐变 + 顶部柔和反光高光脊线
            context.saveGState()
            context.addPath(trayPath)
            context.clip()
            let trayGradColors = [
                CGColor(red: 0.145, green: 0.165, blue: 0.210, alpha: 0.82 * tray.alpha),
                CGColor(red: 0.065, green: 0.072, blue: 0.092, alpha: 0.90 * tray.alpha)
            ] as CFArray
            if let trayGrad = CGGradient(colorsSpace: colorSpace, colors: trayGradColors, locations: [0, 1]) {
                context.drawLinearGradient(
                    trayGrad,
                    start: CGPoint(x: rect.midX, y: rect.maxY),
                    end: CGPoint(x: rect.midX, y: rect.minY),
                    options: []
                )
            }
            // 顶部极细高光带
            let rimRect = CGRect(x: rect.minX, y: rect.maxY - max(1.0, 1.0 * scale), width: rect.width, height: max(1.0, 1.0 * scale))
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.20 * tray.alpha))
            context.fill(rimRect)
            context.restoreGState()

            // 3. 托盘外圈精致 0.75pt 玻璃边框
            context.saveGState()
            context.addPath(trayPath)
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16 * tray.alpha))
            context.setLineWidth(max(0.75, 0.85 * scale))
            context.strokePath()
            context.restoreGState()

            // 4. 绘制内部独立实体感键帽与连击徽章
            context.saveGState()
            context.addPath(trayPath)
            context.clip()
            if drawScaleX < 0.999 {
                context.translateBy(x: rect.minX, y: rect.minY)
                context.scaleBy(x: drawScaleX, y: 1.0)
                context.translateBy(x: -rect.minX, y: -rect.minY)
            }

            var xCursor = rect.minX + trayPadX
            let capY = rect.minY + trayPadY

            for cap in tray.keycaps {
                let capRect = CGRect(x: xCursor, y: capY, width: cap.boxWidth, height: keycapHeight)
                let capRadius = min(keycapRadius, min(capRect.width, capRect.height) * 0.45)
                let capPath = CGPath(roundedRect: capRect, cornerWidth: capRadius, cornerHeight: capRadius, transform: nil)

                // 键帽微立体底厚阴影（模拟物理键帽微微浮起的高度感）
                let bottomBevelRect = CGRect(
                    x: capRect.minX + 0.5 * scale,
                    y: capRect.minY - 1.2 * scale,
                    width: max(1, capRect.width - 1.0 * scale),
                    height: capRect.height
                )
                let bottomBevelPath = CGPath(
                    roundedRect: bottomBevelRect,
                    cornerWidth: capRadius,
                    cornerHeight: capRadius,
                    transform: nil
                )
                context.saveGState()
                context.addPath(bottomBevelPath)
                context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.36 * tray.alpha))
                context.fillPath()
                context.restoreGState()

                // 键帽渐变面（组合主键带精致清澈冰蓝微光，其余为通透白玻璃）
                context.saveGState()
                context.addPath(capPath)
                context.clip()
                let capColors: CFArray
                if cap.isPrimaryAccent {
                    capColors = [
                        CGColor(red: 0.25, green: 0.58, blue: 1.00, alpha: 0.34 * tray.alpha),
                        CGColor(red: 0.16, green: 0.44, blue: 0.92, alpha: 0.20 * tray.alpha)
                    ] as CFArray
                } else {
                    capColors = [
                        CGColor(red: 1, green: 1, blue: 1, alpha: 0.16 * tray.alpha),
                        CGColor(red: 1, green: 1, blue: 1, alpha: 0.07 * tray.alpha)
                    ] as CFArray
                }
                if let capGrad = CGGradient(colorsSpace: colorSpace, colors: capColors, locations: [0, 1]) {
                    context.drawLinearGradient(
                        capGrad,
                        start: CGPoint(x: capRect.midX, y: capRect.maxY),
                        end: CGPoint(x: capRect.midX, y: capRect.minY),
                        options: []
                    )
                }
                context.restoreGState()

                // 键帽细描边
                context.saveGState()
                context.addPath(capPath)
                let strokeColor = cap.isPrimaryAccent
                    ? CGColor(red: 0.48, green: 0.76, blue: 1.0, alpha: 0.42 * tray.alpha)
                    : CGColor(red: 1, green: 1, blue: 1, alpha: 0.20 * tray.alpha)
                context.setStrokeColor(strokeColor)
                context.setLineWidth(max(0.65, 0.75 * scale))
                context.strokePath()
                context.restoreGState()

                // 键帽文字精准光学居中
                let baselineY = capRect.midY - (cap.ascent - cap.descent) * 0.5
                context.saveGState()
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: capRect.midX - cap.textWidth * 0.5, y: baselineY)
                CTLineDraw(cap.line, context)
                context.restoreGState()

                xCursor += cap.boxWidth + keycapGap
            }

            if let repeatLine = tray.repeatLine {
                let badgeH = keycapHeight * 0.76
                let badgeRect = CGRect(
                    x: xCursor,
                    y: rect.midY - badgeH * 0.5,
                    width: tray.repeatBoxWidth,
                    height: badgeH
                )
                let badgeR = badgeH * 0.5
                let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: badgeR, cornerHeight: badgeR, transform: nil)
                context.saveGState()
                context.addPath(badgePath)
                context.setFillColor(CGColor(red: 0.20, green: 0.56, blue: 1.0, alpha: 0.26 * tray.alpha))
                context.fillPath()
                context.addPath(badgePath)
                context.setStrokeColor(CGColor(red: 0.46, green: 0.76, blue: 1.0, alpha: 0.42 * tray.alpha))
                context.setLineWidth(max(0.6, 0.7 * scale))
                context.strokePath()

                let baselineY = badgeRect.midY - (tray.repeatAscent - tray.repeatDescent) * 0.5
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: badgeRect.midX - tray.repeatTextWidth * 0.5, y: baselineY)
                CTLineDraw(repeatLine, context)
                context.restoreGState()
            }

            context.restoreGState()
            cursorY += trayHeight + rowSpacing
        }
    }

    /// 构造现代圆润系统字体（SF Pro Rounded Semibold，优雅回退至标准 SF Pro）。
    private static func makeRoundedKeycapFont(size: CGFloat, weight: NSFont.Weight) -> CTFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        if let roundedDesc = base.fontDescriptor.withDesign(.rounded),
           let roundedFont = NSFont(descriptor: roundedDesc, size: size) {
            return roundedFont as CTFont
        }
        return base as CTFont
    }

    /// 将格式化键帽串（如 `"⌘ ⇧ A"`、`"A ×3"`、`"⌥ Space"`）拆分为独立键帽数组与可选连击微徽章。
    static func parseKeycapTokens(from displayText: String) -> (keys: [String], repeatBadge: String?) {
        let parts = displayText.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return ([], nil) }
        if parts.count >= 2, let last = parts.last, last.hasPrefix("×"), last.count >= 2 {
            return (Array(parts.dropLast()), last)
        }
        return (parts, nil)
    }

    private static func isModifierToken(_ token: String) -> Bool {
        token == "⌘" || token == "⌃" || token == "⌥" || token == "⇧" || token == "fn"
    }

    private static func isSymbolGlyphToken(_ token: String) -> Bool {
        switch token {
        case "⌘", "⌃", "⌥", "⇧", "↵", "⇥", "⌫", "⌦", "⇪", "⌤", "←", "→", "↑", "↓", "↖", "↘", "⇞", "⇟":
            return true
        default:
            return false
        }
    }

    /// 直接把字幕叠加进一帧 BGRA 像素缓冲（写前叠加，供 `SCStreamRecorder` 使用）。
    ///
    /// 只接受 `kCVPixelFormatType_32BGRA`；其他格式返回 `false` 且不改动缓冲，
    /// 由调用方决定是否先转换格式。
    ///
    /// - Returns: 是否真的绘制了内容。
    @discardableResult
    public static func overlayKeystrokes(
        into pixelBuffer: CVPixelBuffer,
        entries: [(keystroke: RecordedKeystroke, alpha: Double)],
        backingScale: CGFloat = 1.0
    ) -> Bool {
        let visible = entries.filter { $0.alpha > 0.01 && !$0.keystroke.displayText.isEmpty }
        guard !visible.isEmpty else { return false }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return false
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return false }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        // 沿用帧自身的色彩空间（Display P3 录制很常见），避免字幕被当成 sRGB 解释而偏色。
        let colorSpace = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue()
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        // CVPixelBuffer 的 32BGRA 在内存中是 B,G,R,A；CG 上下文用 little-endian + first 描述。
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        drawOverlay(
            entries: visible,
            in: context,
            canvasSize: CGSize(width: width, height: height),
            backingScale: backingScale
        )
        return true
    }
}
