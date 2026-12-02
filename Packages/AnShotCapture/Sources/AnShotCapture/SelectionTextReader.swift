//
//  SelectionTextReader.swift
//  AnShotCapture
//
//  基于辅助功能 API（AXUIElement）读取当前前台应用选中文本。
//
//  ── 安全与隐私红线 ────────────────────────────────────────────
//
//  1. 仅使用辅助功能 API（AXUIElement）读取当前聚焦控件的选中文本，
//     **严禁**模拟 ⌘C 污染用户剪贴板；
//  2. 在焦点控件及父级回溯链上均显式识别并拦截密码输入框
//     （`AXSecureTextField` 或含 `Secure`/`Password` 角色/子角色），绝不读取或弹出翻译胶囊。
//
//  ── 为何从主线程下沉 ──────────────────────────────────────────
//
//  AX 查询是跨进程调用，需要等待目标应用的辅助功能服务响应：Electron / 浏览器
//  繁忙时，单次属性读取就可能耗到超时。旧实现把整段等待放在 `@MainActor` 上，
//  一次划词会让整个界面卡住数百毫秒甚至数秒。
//
//  AXUIElement API 本身是线程安全的，因此这里把整次读取放到独立的串行队列，
//  并给父链回溯设置**总墙钟预算**：每进入下一层父节点前都检查剩余时间，
//  避免「6 层 × 多个属性 × 0.2s」逐次累加成一秒以上的卡顿。
//

import AnShotCore
import AppKit
import ApplicationServices
import Foundation

private let selectionLogger = AnShotLog.translation

/// 基于辅助功能 API 读取当前前台应用选中文本的工具（纯静态方法，便于单元测试校验安全规则）。
///
/// 所有方法均**不要求主线程**：同步入口可安全地在任意队列调用，
/// 异步入口会把整段 AX 查询派发到专用串行队列，调用方（通常是主 actor）不会阻塞。
public enum SelectionTextReader {

    /// AX 单属性查询超时（秒），避免慢响应 Electron / 浏览器进程拖住读取队列。
    private static let axTimeoutSeconds: Float = 0.2
    /// 单次读取的默认总墙钟预算（秒）。
    public static let defaultTotalTimeout: TimeInterval = 0.25
    /// 沿 `kAXParentAttribute` 向上回溯的最大层级（兼容浏览器 DOM / 富文本容器）。
    private static let maxParentDepth = 6
    /// 单次划词读取的安全字符上限。
    private static let maxSelectionLength = 4000

    /// AX 查询专用串行队列。
    ///
    /// 用独立队列而不是 Swift 协作式线程池：AX 调用是**阻塞式**跨进程查询，
    /// 放在线程池上会占住协作线程；串行化还能保证多次快速探测不会并发争抢
    /// 同一个应用的辅助功能服务。
    private static let axQueryQueue = DispatchQueue(
        label: "com.anshot.selection.ax-read",
        qos: .userInitiated
    )

    /// 划词读取结果。
    public enum ReadResult: Equatable, Sendable {
        /// 成功读到非空选中文本。
        case text(String)
        /// 尚未授予辅助功能权限。
        case noPermission
        /// 当前焦点位于密码框或安全输入控件，已主动屏蔽。
        case sensitiveField
        /// 未选中任何非空文本（含总预算耗尽时的优雅中止）。
        case empty
    }

    /// 判定 AX 角色 / 子角色是否为密码或敏感安全输入控件。
    public static func isSensitiveRole(_ role: String?, subrole: String?) -> Bool {
        let candidates = [role, subrole].compactMap { $0?.lowercased() }
        for value in candidates {
            if value == "axsecuretextfield"
                || value.contains("secure")
                || value.contains("password") {
                return true
            }
        }
        return false
    }

    /// 读取当前前台应用聚焦控件中的选中文本。
    ///
    /// 保留同步签名供既有调用方与单测无缝使用；生产路径应优先调用
    /// ``readFocusedSelectedTextAsync(excludingOwnProcess:totalTimeout:)``。
    ///
    /// - Parameters:
    ///   - excludingOwnProcess: 前台应用是本进程时是否直接放弃（避免读取自己的界面）。
    ///   - totalTimeout: 整次读取（含父链逐层回溯）的总墙钟预算，默认 250ms。
    public static func readFocusedSelectedText(
        excludingOwnProcess: Bool = true,
        totalTimeout: TimeInterval = defaultTotalTimeout
    ) -> ReadResult {
        performRead(
            excludingOwnProcess: excludingOwnProcess,
            totalTimeout: totalTimeout,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
    }

    /// 异步读取选中文本：AX 查询整体派发到专用串行队列，**不阻塞主线程**。
    ///
    /// - Parameters:
    ///   - excludingOwnProcess: 前台应用是本进程时是否直接放弃。
    ///   - totalTimeout: 整次读取的总墙钟预算，默认 250ms。
    /// - Returns: 读取结果；预算耗尽时返回 `.empty` 而不是继续逐层累加等待。
    public static func readFocusedSelectedTextAsync(
        excludingOwnProcess: Bool = true,
        totalTimeout: TimeInterval = defaultTotalTimeout
    ) async -> ReadResult {
        // 调用方已取消时不再发起不必要的跨进程查询。
        guard !Task.isCancelled else { return .empty }
        // 前台应用 PID 在调用方读取一次（生产路径的调用方在主 actor），
        // 避免在后台队列里访问 NSWorkspace；AX 查询本身则完全下沉。
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return await withCheckedContinuation { continuation in
            axQueryQueue.async {
                let result = performRead(
                    excludingOwnProcess: excludingOwnProcess,
                    totalTimeout: totalTimeout,
                    frontmostPID: frontmostPID
                )
                continuation.resume(returning: result)
            }
        }
    }

    /// 清洗并裁剪选区文本，空白串返回 `nil`。
    public static func normalizeSelectedText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxSelectionLength {
            return String(trimmed.prefix(maxSelectionLength))
        }
        return trimmed
    }

    // MARK: - 读取实现

    private static func performRead(
        excludingOwnProcess: Bool,
        totalTimeout: TimeInterval,
        frontmostPID: pid_t?
    ) -> ReadResult {
        guard AXIsProcessTrusted() else {
            return .noPermission
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        if excludingOwnProcess, let frontmostPID, frontmostPID == ownPID {
            return .empty
        }

        // 总预算从进入本方法就开始计时：焦点元素定位也属于这次读取的成本。
        let deadline = Date().addingTimeInterval(max(0.01, totalTimeout))

        guard let focusedElement = copyFocusedElement(
            frontmostPID: frontmostPID,
            deadline: deadline
        ) else {
            return .empty
        }

        // 沿父链最多向上回溯 6 层：先校验密码安全红线，再依次尝试直接选中文本与 Range 切片。
        var current: AXUIElement? = focusedElement
        var didExhaustBudget = false
        for _ in 0..<maxParentDepth {
            guard let element = current else { break }
            guard applyTimeout(to: element, deadline: deadline) else {
                didExhaustBudget = true
                break
            }

            let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element, deadline: deadline)
            let subrole = copyStringAttribute(kAXSubroleAttribute as CFString, from: element, deadline: deadline)
            // 敏感角色判定不依赖剩余预算：role 已读到时必须先完成安全拦截。
            if isSensitiveRole(role, subrole: subrole) {
                return .sensitiveField
            }

            // 每读一组属性都检查预算：慢应用可能仅一次 role 读取就吃满 250ms。
            guard remainingTimeout(deadline: deadline) != nil else {
                didExhaustBudget = true
                break
            }

            if let direct = copyStringAttribute(kAXSelectedTextAttribute as CFString, from: element, deadline: deadline),
               let normalized = normalizeSelectedText(direct) {
                return .text(normalized)
            }

            guard remainingTimeout(deadline: deadline) != nil else {
                didExhaustBudget = true
                break
            }

            if let ranged = copySelectedTextViaRange(from: element, deadline: deadline),
               let normalized = normalizeSelectedText(ranged) {
                return .text(normalized)
            }

            guard remainingTimeout(deadline: deadline) != nil else {
                didExhaustBudget = true
                break
            }
            current = copyParentElement(of: element, deadline: deadline)
        }

        if didExhaustBudget {
            selectionLogger.notice("""
                划词 AX 读取达到总预算 \(String(format: "%.2f", totalTimeout), privacy: .public)s，\
                已提前结束父链回溯
                """)
        }
        return .empty
    }

    // MARK: - AX 辅助

    /// 计算「单属性超时」与「剩余总预算」中的较小值；预算耗尽时返回 nil。
    private static func remainingTimeout(deadline: Date) -> Float? {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0.001 else { return nil }
        return Float(min(Double(axTimeoutSeconds), remaining))
    }

    /// 把当前元素的消息超时压到剩余预算以内。
    ///
    /// - Returns: false 表示预算已耗尽，调用方必须停止后续 AX 查询。
    @discardableResult
    private static func applyTimeout(to element: AXUIElement, deadline: Date) -> Bool {
        guard let timeout = remainingTimeout(deadline: deadline) else { return false }
        AXUIElementSetMessagingTimeout(element, timeout)
        return true
    }

    private static func copyFocusedElement(frontmostPID: pid_t?, deadline: Date) -> AXUIElement? {
        // 1. 优先查前台应用的聚焦元素（Chrome / Electron / IDE 下远比 SystemWide 稳定）。
        if let pid = frontmostPID {
            let appElement = AXUIElementCreateApplication(pid)
            guard applyTimeout(to: appElement, deadline: deadline) else { return nil }
            if let focused = copyElementAttribute(
                kAXFocusedUIElementAttribute as CFString,
                from: appElement,
                deadline: deadline
            ) {
                return focused
            }
        }
        // 2. 兜底查 SystemWide 聚焦元素；预算已耗尽时不再发起这次查询。
        let systemWide = AXUIElementCreateSystemWide()
        guard applyTimeout(to: systemWide, deadline: deadline) else { return nil }
        return copyElementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            from: systemWide,
            deadline: deadline
        )
    }

    private static func copyParentElement(of element: AXUIElement, deadline: Date) -> AXUIElement? {
        copyElementAttribute(kAXParentAttribute as CFString, from: element, deadline: deadline)
    }

    private static func copyElementAttribute(
        _ attribute: CFString,
        from element: AXUIElement,
        deadline: Date
    ) -> AXUIElement? {
        guard applyTimeout(to: element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func copyStringAttribute(
        _ attribute: CFString,
        from element: AXUIElement,
        deadline: Date
    ) -> String? {
        guard applyTimeout(to: element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let string = value as? String else {
            return nil
        }
        return string
    }

    private static func copySelectedTextViaRange(from element: AXUIElement, deadline: Date) -> String? {
        guard applyTimeout(to: element, deadline: deadline) else { return nil }
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeValue
        ) == .success, let rangeValue else {
            return nil
        }
        guard applyTimeout(to: element, deadline: deadline) else { return nil }
        var textValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &textValue
        ) == .success, let text = textValue as? String else {
            return nil
        }
        return text
    }
}
