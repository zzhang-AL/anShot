//
//  AppDelegate+Shortcuts.swift
//  AnShotUI
//
//  应用层编排：全局快捷键事务管理（ShortcutHosting）与直达动作热键。
//

import AppKit
import AnShotCapture
import AnShotCore
import AVFoundation
import ImageIO

private let logger = AnShotLog.lifecycle

// MARK: - ShortcutHosting

/// 快捷键变更的**事务性**执行者。
///
/// 这里每个方法的顺序都是有意的，不是可以随意重排的实现细节：
/// 全局热键的注册与注销都是系统级副作用，一旦顺序搞反，
/// 用户会以「快捷键突然没了」的形式受到伤害，而这正是最难归因的故障类型。
extension AppDelegate: ShortcutHosting {

    /// 检测候选组合键是否与本应用其余已绑定全局热键槽位发生内部互撞。
    func internalConflictMessage(
        for candidate: Shortcut,
        excluding currentAction: GlobalShortcutAction
    ) -> String? {
        for other in GlobalShortcutAction.allCases where other != currentAction {
            if settings.optionalShortcut(for: other) == candidate {
                return "与本应用「\(other.displayName)」快捷键冲突"
            }
        }
        return nil
    }

    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? {
        if let conflict = internalConflictMessage(for: shortcut, excluding: .capture) {
            return conflict
        }
        // 组合没变**且该注册确实处于活跃状态** → 无需重新注册。
        //（Carbon 对同一组合的二次注册返回 -9878）
        //
        // `globalHotKey != nil` 这个条件不能省：启动期注册失败时它是 nil，
        // 此时用户「改成」同一个值必须真的去注册，
        // 否则会得到一个成功假象（设置里一直是 ⌃1，而 ⌃1 根本没生效）。
        if shortcut == settings.optionalShortcut(for: .capture), globalHotKey != nil {
            return nil
        }

        // 先注册新的。（旧的可能仍在注册状态，也可能已被录制让出。）
        do {
            let hotKey = try makeHotKey(for: shortcut)
            globalHotKey = hotKey
            globalHotKeyError = nil
            settings.setCaptureShortcut(shortcut)

            // 提交成功就不再需要恢复了。不清掉的话，录制结束时
            // resume 会把热键改回旧值，把用户刚设的覆盖掉。
            suspendedShortcut = nil

            logger.notice("capture shortcut changed to \(shortcut.displayName, privacy: .public)")
            return nil
        } catch {
            let message = error.localizedDescription
            // 只在**确定没有活跃热键**时才记入菜单状态。
            // 录制期间旧注册已被让出、即将在 resume 时装回；
            // 非录制期间旧注册仍然活跃——两种情况下报
            //「快捷键不可用」都是假的。
            if globalHotKey == nil, suspendedShortcut == nil {
                globalHotKeyError = message
            }
            logger.error("shortcut change rejected: \(message, privacy: .public)")
            return message
        }
    }

    func suspendCaptureShortcut() -> Bool {
        // 已经让出过就不重复处理。
        guard suspendedShortcut == nil else { return true }

        guard let hotKey = globalHotKey else {
            // 启动时就没注册成功（组合被占用等）。此时没有热键可让出，
            // 但设置功能**必须**仍然可用——否则一次启动期冲突
            // 会把用户永久锁在旧快捷键上，连改都改不了。
            logger.notice("suspend requested but no hotkey is active; recording allowed")
            return true
        }

        // 先记下当前值再拆注册：`invalidate()` 之后对象不再持有可复原的信息。
        suspendedShortcut = settings.optionalShortcut(for: .capture)
        hotKey.invalidate()
        globalHotKey = nil
        logger.notice("capture shortcut suspended for recording")
        return true
    }

    func resumeCaptureShortcut() -> String? {
        guard let shortcut = suspendedShortcut else { return nil }
        suspendedShortcut = nil

        if let reason = applyCaptureShortcut(shortcut) {
            // 恢复失败意味着用户的热键消失了。不自吞：
            // 调用方（设置窗口）会把它显示出来。
            logger.error("failed to restore hotkey after recording: \(reason, privacy: .public)")
            return reason
        }
        logger.notice("capture shortcut restored after recording")
        return nil
    }

    /// 更换 Pin 切换热键。
    ///
    /// **不参与录制的让出/恢复**：录制期间按它隐藏/显示 Pin 是有用的行为
    /// （Pin 是浮窗，会被录进画面），而没有哪条录制交互在抢这个组合。
    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? {
        if let conflict = internalConflictMessage(for: shortcut, excluding: .pinToggle) {
            return conflict
        }
        // 组合未变且注册确实活跃 → 无需重新注册（Carbon 二次注册返回 -9878）。
        if shortcut == settings.optionalShortcut(for: .pinToggle), pinToggleHotKey != nil {
            return nil
        }
        do {
            pinToggleHotKey = try makePinToggleHotKey(for: shortcut)
            pinToggleHotKeyError = nil
            settings.setPinToggleShortcut(shortcut)
            // 提交成功就不再需要恢复了。不清掉的话，录制结束时
            // resume 会把热键改回旧值，把用户刚设的覆盖掉。
            suspendedPinToggleShortcut = nil
            logger.notice("pin toggle shortcut changed to \(shortcut.displayName, privacy: .public)")
            return nil
        } catch {
            let message = error.localizedDescription
            // 只在确定没有活跃热键时才记入菜单状态，否则会报出假故障。
            if pinToggleHotKey == nil, suspendedPinToggleShortcut == nil {
                pinToggleHotKeyError = message
            }
            logger.error("pin toggle shortcut change rejected: \(message, privacy: .public)")
            return message
        }
    }

    func suspendPinToggleShortcut() -> Bool {
        guard suspendedPinToggleShortcut == nil else { return true }
        guard let hotKey = pinToggleHotKey else {
            // 启动时就没注册成功（组合被占用）。此时没有热键可让出，
            // 但设置功能**必须**仍然可用，否则用户永远改不了它。
            logger.notice("pin toggle suspend requested but no hotkey is active")
            return true
        }
        suspendedPinToggleShortcut = settings.optionalShortcut(for: .pinToggle)
        hotKey.invalidate()
        pinToggleHotKey = nil
        logger.notice("pin toggle shortcut suspended for recording")
        return true
    }

    func resumePinToggleShortcut() -> String? {
        guard let shortcut = suspendedPinToggleShortcut else { return nil }
        suspendedPinToggleShortcut = nil
        if let reason = applyPinToggleShortcut(shortcut) {
            logger.error("failed to restore pin toggle hotkey: \(reason, privacy: .public)")
            return reason
        }
        logger.notice("pin toggle shortcut restored after recording")
        return nil
    }

    // MARK: 直达动作热键

    /// 五个动作的统一入口。截图 / Pin 仍走既有方法，直达动作走新表。
    func applyGlobalShortcut(_ shortcut: Shortcut, for action: GlobalShortcutAction) -> String? {
        switch action {
        case .capture:
            return applyCaptureShortcut(shortcut)
        case .pinToggle:
            return applyPinToggleShortcut(shortcut)
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            if let conflict = internalConflictMessage(for: shortcut, excluding: action) {
                return conflict
            }
            // 组合未变且注册活跃：Carbon 二次注册返回 -9878，不能重试。
            if shortcut == settings.optionalShortcut(for: action), intentHotKeys[action] != nil {
                return nil
            }
            do {
                let hotKey = try makeIntentHotKey(
                    action: action,
                    role: role(for: action),
                    shortcut: shortcut
                )
                intentHotKeys[action] = hotKey
                intentHotKeyErrors[action] = nil
                settings.setShortcut(shortcut, for: action)
                suspendedIntentShortcuts[action] = nil
                logger.notice("""
                    intent shortcut changed; action=\(action.rawValue, privacy: .public) \
                    shortcut=\(shortcut.displayName, privacy: .public)
                    """)
                return nil
            } catch {
                let message = error.localizedDescription
                if intentHotKeys[action] == nil, suspendedIntentShortcuts[action] == nil {
                    intentHotKeyErrors[action] = message
                }
                logger.error("""
                    intent shortcut change rejected; action=\(action.rawValue, privacy: .public) \
                    error=\(message, privacy: .public)
                    """)
                return message
            }
        }
    }

    func suspendGlobalShortcut(for action: GlobalShortcutAction) -> Bool {
        switch action {
        case .capture:
            return suspendCaptureShortcut()
        case .pinToggle:
            return suspendPinToggleShortcut()
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            guard suspendedIntentShortcuts[action] == nil else { return true }
            guard let hotKey = intentHotKeys[action] else {
                logger.notice(
                    "intent suspend requested but no hotkey is active; action=\(action.rawValue, privacy: .public)"
                )
                return true
            }
            suspendedIntentShortcuts[action] = settings.optionalShortcut(for: action)
            hotKey.invalidate()
            intentHotKeys[action] = nil
            logger.notice("intent shortcut suspended; action=\(action.rawValue, privacy: .public)")
            return true
        }
    }

    func resumeGlobalShortcut(for action: GlobalShortcutAction) -> String? {
        switch action {
        case .capture:
            return resumeCaptureShortcut()
        case .pinToggle:
            return resumePinToggleShortcut()
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            guard let shortcut = suspendedIntentShortcuts[action] else { return nil }
            suspendedIntentShortcuts[action] = nil
            if let reason = applyGlobalShortcut(shortcut, for: action) {
                logger.error("""
                    failed to restore intent hotkey; action=\(action.rawValue, privacy: .public) \
                    error=\(reason, privacy: .public)
                    """)
                return reason
            }
            logger.notice("intent shortcut restored; action=\(action.rawValue, privacy: .public)")
            return nil
        }
    }

    func clearGlobalShortcut(for action: GlobalShortcutAction) {
        switch action {
        case .capture:
            globalHotKey?.invalidate()
            globalHotKey = nil
            globalHotKeyError = nil
            suspendedShortcut = nil
        case .pinToggle:
            pinToggleHotKey?.invalidate()
            pinToggleHotKey = nil
            pinToggleHotKeyError = nil
            suspendedPinToggleShortcut = nil
        case .windowCapture, .recording, .longScreenshot, .ocr, .ocrAutoTranslate, .selectionTranslate, .toggleShelf:
            intentHotKeys[action]?.invalidate()
            intentHotKeys[action] = nil
            intentHotKeyErrors[action] = nil
            suspendedIntentShortcuts[action] = nil
        }
        settings.clearShortcut(for: action)
    }

    func role(for action: GlobalShortcutAction) -> GlobalHotKey.Role {
        switch action {
        case .windowCapture: return .windowCapture
        case .recording: return .recording
        case .longScreenshot: return .longScreenshot
        case .ocr: return .ocr
        case .ocrAutoTranslate: return .ocrAutoTranslate
        case .selectionTranslate: return .selectionTranslate
        case .toggleShelf: return .toggleShelf
        case .capture: return .capture
        case .pinToggle: return .pinToggle
        }
    }
}
