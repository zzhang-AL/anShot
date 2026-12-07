//
//  InPlaceOCRPreferences.swift
//  AnShotUI
//
//  原位 OCR 交互偏好与「识别完成后落到哪个界面」的纯函数决策。
//
//  ── 为什么独立于 `AppSettings` ──────────────────────────────
//
//  这两项只决定「识别结果怎么呈现」，与截图目录、快捷键、导出格式
//  没有任何语义关联。独立 key 前缀（`inPlaceOCR.*`）让两套偏好的
//  字段增长互不牵连，一次写坏也不会把其它设置一起带走。
//
//  ── 静默复制为什么默认关闭 ─────────────────────────────────
//
//  它会改变「按下 OCR 后看到什么」这一根深蒂固的预期。默认关闭、
//  由用户显式开启，才符合「界面行为不经同意不改变」的纪律。
//
//  ── 为什么把呈现决策抽成纯函数 ─────────────────────────────
//
//  静默复制 / 原位浮窗 / 经典卡片三条路径的分支条件（二维码要交互、
//  自动翻译要展示译文、没有源图只能回到卡片）是本功能最容易被改坏的
//  地方。把它从控制器里剥离成无副作用的 `InPlaceOCRSurfacePolicy`，
//  单测就能逐条钉死「静默复制绝不建窗」「二维码绝不静默吞掉」等约束，
//  而不必启动真实 OCR。
//

import AnShotCore
import Foundation

/// 原位 OCR 的两项持久化偏好。
@MainActor
final class InPlaceOCRPreferences {

    /// 全局实例。生产代码统一通过 `shared` 读写。
    static let shared = InPlaceOCRPreferences()

    private enum Key {
        /// 静默复制：纯文本识别成功后直接写入剪贴板，不弹任何窗口。
        static let silentCopy = "inPlaceOCR.silentCopyEnabled"
        /// 识别/翻译带源图时优先使用原位覆盖浮窗。
        static let preferInPlaceOverlay = "inPlaceOCR.preferInPlaceOverlay"
    }

    private let defaults: UserDefaults

    /// - Parameter defaults: 注入以便测试使用独立 suite，避免污染真实偏好。
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 静默复制开关（默认关闭）。
    ///
    /// 开启后，**纯文本** OCR 完成后直接复制全文并轻提示，跳过结果窗口。
    /// 自动翻译意图与含二维码/条码的结果不走静默路径——前者需要展示译文，
    /// 后者需要「复制 / 打开」等交互，静默吞掉会让用户无从操作。
    var silentCopyEnabled: Bool {
        get { defaults.bool(forKey: Key.silentCopy) }
        set { defaults.set(newValue, forKey: Key.silentCopy) }
    }

    /// 是否优先以原位覆盖浮窗呈现识别/翻译结果（默认开启）。
    ///
    /// 关闭后恢复为经典 `OCRResultPanel` 卡片窗；两种窗口内部都提供
    /// 一键切换到对方的入口，偏好只决定「第一次出现的是谁」。
    var preferInPlaceOverlay: Bool {
        get {
            // 键不存在 = 用户从未选择 = 默认开启。不能用 bool(forKey:)，
            // 它无法区分「从未设置」与「用户关掉了」。
            guard defaults.object(forKey: Key.preferInPlaceOverlay) != nil else {
                return true
            }
            return defaults.bool(forKey: Key.preferInPlaceOverlay)
        }
        set { defaults.set(newValue, forKey: Key.preferInPlaceOverlay) }
    }
}

// MARK: - 呈现决策

/// 识别完成后结果落到哪个界面。
///
/// 纯函数、无副作用：只读取结果特征与两个偏好开关，便于单测穷举。
enum InPlaceOCRSurfacePolicy {

    enum Surface: Equatable {
        /// 静默复制：直接写剪贴板，不创建任何窗口。
        case silentCopy
        /// 原位覆盖浮窗。
        case inPlaceOverlay
        /// 经典 OCR 结果卡片窗。
        case resultCard
    }

    /// 判断一份 OCR 结果是否具备可用于原位覆盖的坐标框。
    ///
    /// 云端多模态模型（OpenAI 兼容 / Claude）不返回文本框坐标（`coordinateCapability == .unavailable`），
    /// 此时所有行的 `boundingBox` 恒为零矩形。若强行送入原位浮窗，画布上会一片空白、无法划词也无法覆写译文；
    /// 必须回落到经典文本卡片展示。
    static func supportsInPlaceOverlay(for result: OCRResult) -> Bool {
        guard result.coordinateCapability != .unavailable else { return false }
        if result.lines.isEmpty { return true }
        return result.lines.contains { $0.boundingBox.isNonEmpty }
    }

    /// 决定本次识别结果的呈现方式。
    ///
    /// 优先级与理由：
    /// 1. **静默复制**只在「纯文本 + 非自动翻译 + 开关开启」时成立；
    ///    空结果与二维码结果必须可见，否则用户既看不到反馈也无法操作。
    /// 2. **原位浮窗**需要源图且结果具备可定位坐标框；无源图或云端无坐标结果
    ///    只能回到经典卡片，避免弹出无框可划的空白画布。
    /// 3. 其余情况（含二维码、关闭原位偏好）一律走经典卡片。
    static func surface(
        result: OCRResult,
        silentCopyEnabled: Bool,
        preferInPlaceOverlay: Bool,
        autoTranslate: Bool,
        hasSourceImage: Bool
    ) -> Surface {
        let needsInteraction = !result.barcodes.isEmpty || result.lines.isEmpty
        if silentCopyEnabled, !autoTranslate, !needsInteraction {
            return .silentCopy
        }
        if preferInPlaceOverlay,
           hasSourceImage,
           result.barcodes.isEmpty,
           supportsInPlaceOverlay(for: result) {
            return .inPlaceOverlay
        }
        return .resultCard
    }
}
