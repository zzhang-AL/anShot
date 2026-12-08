//
//  PermissionAndSettingsUXTests.swift
//  AnShotUITests
//
//  用户体验第二批优化（A 组）的回归测试：
//  - 麦克风权限四态在设置页的精确文案映射；
//  - 欢迎页核心就绪只由屏幕录制决定，「重新启动」不再因可选权限常驻；
//  - 「全部恢复默认」的二次确认门禁；
//  - 敏感令牌写入剪贴板时的保密 / 临时类型标记。
//

import AnShotCapture
import AppKit
import Testing

@testable import AnShotUI

@Suite("权限闭环与设置安全 UX")
@MainActor
struct PermissionAndSettingsUXTests {

    // MARK: - 麦克风四态文案

    @Test("麦克风四态徽章文案精确映射，已拒绝不再被描述为按需")
    func microphonePermissionTextMapping() {
        // 四态必须一一映射，尤其 `.denied` 不能笼统写成「按需」：
        // 被拒绝后系统不再弹窗，用户只能去系统设置手动开启。
        #expect(SettingsWindowController.microphonePermissionText(for: .granted) == "已授权")
        #expect(
            SettingsWindowController.microphonePermissionText(for: .notDetermined)
                == "未询问（录屏含麦克风时询问）"
        )
        #expect(
            SettingsWindowController.microphonePermissionText(for: .denied)
                == "已拒绝（需在系统设置开启）"
        )
        #expect(SettingsWindowController.microphonePermissionText(for: .restricted) == "受系统限制")
    }

    // MARK: - 欢迎页核心就绪

    @Test("欢迎页仅以屏幕录制判定核心就绪，可选权限未授权不再触发重新启动")
    func welcomeReadinessIgnoresOptionalPermissions() {
        // 屏幕录制已授权：麦克风被拒、辅助功能未授权都不影响核心就绪。
        #expect(WelcomeWindowController.isCoreReady(
            screen: .granted,
            microphone: .denied,
            accessibilityGranted: false
        ))
        #expect(WelcomeWindowController.isCoreReady(
            screen: .granted,
            microphone: .restricted,
            accessibilityGranted: false
        ))

        // 即使曾经请求过、也点过「去授权」，只要屏幕录制已生效，
        // 就不该再出现「重新启动」——这正是旧 allReady 判定的主要误报场景。
        #expect(!WelcomeWindowController.shouldOfferRelaunch(
            screen: .granted,
            microphone: .notDetermined,
            accessibilityGranted: false,
            hasRequestedScreenPermission: true,
            didAttemptAuthorization: true
        ))

        // 屏幕录制未授权：核心未就绪。
        #expect(!WelcomeWindowController.isCoreReady(
            screen: .notGranted,
            microphone: .granted,
            accessibilityGranted: true
        ))

        // 首启且从未尝试过授权：不呈现「重新启动」，正确动作是去授权。
        #expect(!WelcomeWindowController.shouldOfferRelaunch(
            screen: .notRequested,
            microphone: .granted,
            accessibilityGranted: true,
            hasRequestedScreenPermission: false,
            didAttemptAuthorization: false
        ))

        // 系统记录里此前请求过（授权可能损坏），或用户本次已点过「去授权」
        // 却仍未生效：此时才呈现重启这个排障出口。
        #expect(WelcomeWindowController.shouldOfferRelaunch(
            screen: .notGranted,
            microphone: .granted,
            accessibilityGranted: true,
            hasRequestedScreenPermission: true,
            didAttemptAuthorization: false
        ))
        #expect(WelcomeWindowController.shouldOfferRelaunch(
            screen: .notGranted,
            microphone: .granted,
            accessibilityGranted: true,
            hasRequestedScreenPermission: false,
            didAttemptAuthorization: true
        ))
    }

    // MARK: - 「全部恢复默认」确认门禁

    @Test("「全部恢复默认」取消时绝不覆盖自定义快捷键，确认后才恢复")
    func resetAllIntentShortcutsRequiresConfirmation() throws {
        _ = NSApplication.shared
        let suiteName = "com.anshot.test.reset-shortcuts.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(store: store)
        let host = PersistingShortcutHost(settings: settings)
        // 只构造窗口而不 `show()`/`close()`：关闭会触碰进程级的前台策略与更新观察者，
        // 与并行运行的其他设置窗口测试共享状态；本用例只验证快捷键门禁。
        let controller = SettingsWindowController(settings: settings, shortcutHost: host)

        // 先给默认有键与默认未绑定的动作都写入自定义组合，验证门禁与按版本恢复行为。
        let custom = Shortcut(keyCode: 0x28, modifiers: 0x1000)
        let customRec = Shortcut(keyCode: 0x26, modifiers: 0x1000)
        settings.setShortcut(custom, for: .ocr)
        settings.setShortcut(customRec, for: .recording)
        #expect(settings.optionalShortcut(for: .ocr) == custom)
        #expect(settings.optionalShortcut(for: .recording) == customRec)

        // 用户在确认框里点「取消」：任何自定义快捷键都不得被覆盖或清空。
        controller.confirmResetShortcutsOverride = { false }
        controller.resetAllIntentShortcutsForTesting()
        #expect(settings.optionalShortcut(for: .ocr) == custom)
        #expect(settings.optionalShortcut(for: .recording) == customRec)
        #expect(host.appliedActions.isEmpty, "取消确认后不应向宿主发起任何注册请求")
        #expect(host.clearedActions.isEmpty, "取消确认后不应向宿主发起任何解绑请求")

        // 用户确认：新装 v3 下核心直达项（长截图/OCR）恢复默认，其余默认未绑定项清空解绑。
        controller.confirmResetShortcutsOverride = { true }
        controller.resetAllIntentShortcutsForTesting()
        #expect(host.appliedActions == [.longScreenshot, .ocr, .toggleShelf])
        #expect(host.clearedActions == [.windowCapture, .recording, .ocrAutoTranslate, .selectionTranslate])
        let allIntentActions: [GlobalShortcutAction] = [
            .windowCapture, .longScreenshot, .ocr, .recording, .ocrAutoTranslate, .selectionTranslate, .toggleShelf,
        ]
        for action in allIntentActions {
            #expect(settings.optionalShortcut(for: action) == settings.defaultShortcut(for: action))
        }
    }

    // MARK: - 敏感令牌剪贴板

    @Test("敏感令牌写入剪贴板时标记保密与临时类型，避免历史工具持久化")
    func secretPasteboardMarksConcealedAndTransient() throws {
        _ = NSApplication.shared
        // 用私有命名剪贴板：测试绝不能覆盖用户真实的系统剪贴板。
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("anshot-secret-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let secret = "anshot_6f1c0d9a7b3e4f5281a6c4d3e2b19087"
        // `autoClearAfter: 0` 只验证类型标记，不调度延迟清理。
        SettingsWindowController.copySecretToPasteboard(secret, autoClearAfter: 0, in: pasteboard)

        let item = try #require(pasteboard.pasteboardItems?.first)
        #expect(item.string(forType: .string) == secret)
        #expect(
            item.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
            "缺少保密标记，第三方剪贴板历史工具会把访问令牌持久化"
        )
        #expect(
            item.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")),
            "缺少临时标记，访问令牌可能被剪贴板工具跨设备同步"
        )
    }
}

// MARK: - 测试宿主

/// 把注册结果真实写回 `AppSettings` 的快捷键宿主。
///
/// 产品里的宿主是 `AppDelegate`：它「注册成功才写设置」。
/// 这里模拟同一纪律，从而能验证「取消确认时设置一点没变」，
/// 而不是只验证「没调用宿主」。
@MainActor
private final class PersistingShortcutHost: ShortcutHosting {

    private let settings: AppSettings
    private(set) var appliedActions: [GlobalShortcutAction] = []
    private(set) var clearedActions: [GlobalShortcutAction] = []

    init(settings: AppSettings) {
        self.settings = settings
    }

    func applyCaptureShortcut(_ shortcut: Shortcut) -> String? {
        settings.setCaptureShortcut(shortcut)
        return nil
    }

    func suspendCaptureShortcut() -> Bool { true }

    func resumeCaptureShortcut() -> String? { nil }

    func applyPinToggleShortcut(_ shortcut: Shortcut) -> String? {
        settings.setPinToggleShortcut(shortcut)
        return nil
    }

    func suspendPinToggleShortcut() -> Bool { true }

    func resumePinToggleShortcut() -> String? { nil }

    func applyGlobalShortcut(_ shortcut: Shortcut, for action: GlobalShortcutAction) -> String? {
        settings.setShortcut(shortcut, for: action)
        appliedActions.append(action)
        return nil
    }

    @discardableResult
    func suspendGlobalShortcut(for action: GlobalShortcutAction) -> Bool { true }

    func resumeGlobalShortcut(for action: GlobalShortcutAction) -> String? { nil }

    func clearGlobalShortcut(for action: GlobalShortcutAction) {
        settings.clearShortcut(for: action)
        clearedActions.append(action)
    }
}
