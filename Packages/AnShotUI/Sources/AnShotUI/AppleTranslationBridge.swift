//
//  AppleTranslationBridge.swift
//  AnShotUI
//
//  macOS 15.0+ SwiftUI `.translationTask` 极薄桥接层。
//
//  ── 架构动机 ──────────────────────────────────────────────────
//
//  Apple 在 macOS 15.0 引入了离线 Translation 框架，但无视图构造器
//  `TranslationSession(installedSource:target:)` 要到 macOS 26.0 才公开；
//  在 macOS 15.0–25.x 上，唯一官方支持的会话入口是 SwiftUI 的 `.translationTask`
//  修饰符，且该修饰符具备系统级语言包下载弹窗能力。
//
//  本文件将极薄的 SwiftUI 宿主严格隔离在 `AnShotUI` 内，通过 `AnShotCapture` 的
//  `AppleTranslationBridgeRegistry` 反向注册执行器，既保持 `AnShotCore`/`AnShotCapture`
//  零 SwiftUI 依赖，又在 macOS 13/14 部署基线下 100% 兼容编译。
//
//  ── 为什么 macOS 26+ 仍走 `.translationTask` ─────────────────
//
//  新版 SDK 确实提供了 `TranslationSession(installedSource:target:)`，但它是
//  `@available(macOS 26.0, *)`，且语义是「直接用**已安装**的语言包建会话」：
//  语言包缺失时不会像 `.translationTask` 那样弹出系统级下载确认框，用户只会
//  收到一个失败。两条路径并存会造成「新系统反而不能下载语言包」的分裂行为，
//  因此这里统一保留 `.translationTask`。代码只在 `macOS 15.0+` 可用分支里
//  引用该 API，macOS 13–25 的编译分支保持纯 AppKit，不会触碰新符号。
//
//  ── 宿主内存纪律 ─────────────────────────────────────────────
//
//  `NSHostingView` 一旦创建，SwiftUI / AttributeGraph / Gestures 的运行时
//  就会常驻进程。翻译结束后仅 `orderOut` 是不够的：实测一次翻译就能让上述
//  框架永久留在内存里（约 4.7 MB 且不再回落）。因此队列清空后延迟 3 秒
//  彻底拆掉宿主（`contentView = nil` + `close()`），下次翻译按需重建。
//

import AnShotCapture
import AnShotCore
import AppKit
import Foundation

#if canImport(SwiftUI) && canImport(Translation)
import SwiftUI
import Translation
#endif

private let logger = AnShotLog.translation

/// 本机系统翻译桥接引导器。
public enum AppleTranslationBridgeBootstrap {

    /// 在支持 macOS 15.0+ `Translation` 框架的运行环境中注册桥接执行器。
    @MainActor
    public static func installIfSupported() {
        #if canImport(SwiftUI) && canImport(Translation)
        if #available(macOS 15.0, *) {
            AppleTranslationBridgeRegistry.register(AppleTranslationBridge.shared)
            logger.notice("AppleTranslationBridge 已注册（macOS 15.0+ 本机翻译桥接就绪）")
        }
        #endif
    }
}

#if canImport(SwiftUI) && canImport(Translation)
@available(macOS 15.0, *)
private struct TranslationRequestPayload: Sendable {
    let id: UUID
    let lines: [OCRTextLine]
    let sourceIdentifier: String?
    let targetIdentifier: String
}

@available(macOS 15.0, *)
private final class AppleTranslationBridge: AppleTranslationBridgeExecutor, @unchecked Sendable {

    static let shared = AppleTranslationBridge()

    private init() {}

    func translate(
        _ lines: [OCRTextLine],
        from source: String?,
        to target: String
    ) async -> TranslationExecutionResult {
        guard !lines.isEmpty else {
            return TranslationExecutionResult(
                result: TranslationAligner.align(
                    lines: lines,
                    translations: [],
                    sourceLanguage: source ?? "",
                    targetLanguage: target
                )
            )
        }

        let normalizedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines)

        // 极速直通通道（macOS 26.0+ & 语言包已安装）：
        // 绕过隐藏 NSPanel / NSHostingView / ExtensionKit 远程 UI 握手，
        // 实测单次翻译从 ~1000ms 降至 ~35–110ms，且 0 SwiftUI 内存驻留。
        // 若语言包未下载（.supported）或源语言未知（nil），则继续走下方 `.translationTask`
        // 以保留系统级语言包下载弹窗与自动检测能力。
        #if swift(>=6.2)
        if #available(macOS 26.0, *),
           let resolvedSource = normalizedSource,
           !resolvedSource.isEmpty {
            let status = await AppleTranslationAvailabilityCache.status(from: resolvedSource, to: target)
            if status == .installed {
                let direct = await TextTranslator.translateWithDiagnostics(
                    lines: lines,
                    source: resolvedSource,
                    target: target
                )
                if !direct.result.isEntirelyUntranslated {
                    return direct
                }
                // 若缓存期间本机语言包被外部卸载，清除缓存并无缝回落到 `.translationTask` 弹窗下载。
                AppleTranslationAvailabilityCache.invalidate(source: resolvedSource, target: target)
            }
        }
        #endif

        let execution = await AppleTranslationHost.shared.translate(
            lines: lines,
            source: normalizedSource?.isEmpty == true ? nil : normalizedSource,
            target: target
        )
        // 若桥接弹窗刚刚完成语言包下载并翻译成功，失效旧 `.supported` 缓存，下一次直接进无视图极速通道。
        if !execution.result.isEntirelyUntranslated,
           let resolvedSource = normalizedSource,
           !resolvedSource.isEmpty {
            AppleTranslationAvailabilityCache.invalidate(source: resolvedSource, target: target)
        }
        return execution
    }
}

@available(macOS 15.0, *)
@MainActor
private final class AppleTranslationHost {

    static let shared = AppleTranslationHost()

    private struct PendingRequest {
        let payload: TranslationRequestPayload
        let continuation: CheckedContinuation<TranslationExecutionResult, Never>
    }

    private let viewModel = BridgeViewModel()
    private var hostPanel: NSPanel?
    private var activeRequest: PendingRequest?
    private var queue: [PendingRequest] = []
    private var timeoutTask: Task<Void, Never>?

    /// 空闲宿主的延迟销毁任务。
    ///
    /// 翻译结束只 `orderOut` 宿主，窗口本身（以及它挂载的 SwiftUI +
    /// `AttributeGraph` + `Gestures` 框架运行时）继续留在内存里。实测一次
    /// 翻译就会把这套运行时永久焊死在进程上，因此空闲 3 秒后必须把
    /// `NSHostingView` 与窗口一起拆掉；下一批请求进来时再按需重建。
    private var hostReleaseTask: Task<Void, Never>?

    /// 宿主在「翻译队列清空」后保留多久。
    ///
    /// 15 秒足够覆盖「连续看几张图 / 切换目标语言重译」这类成串请求，
    /// 避免每次重新拉起 SwiftUI 宿主与远程扩展；空闲超过 15 秒后仍彻底拆解归还内存。
    private static let hostReleaseDelay: Duration = .seconds(15)

    private init() {
        viewModel.onExecutionFinished = { [weak self] requestID, execution in
            self?.finishActiveRequest(id: requestID, execution: execution)
        }
    }

    func translate(
        lines: [OCRTextLine],
        source: String?,
        target: String
    ) async -> TranslationExecutionResult {
        await withCheckedContinuation { continuation in
            let payload = TranslationRequestPayload(
                id: UUID(),
                lines: lines,
                sourceIdentifier: source,
                targetIdentifier: target
            )
            queue.append(PendingRequest(payload: payload, continuation: continuation))
            pumpNextIfIdle()
        }
    }

    private func pumpNextIfIdle() {
        guard activeRequest == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        activeRequest = request

        // 新请求在宿主释放窗口期内到达：取消销毁并复用同一个面板，
        // 避免「刚拆完又重建」以及宿主重建期间配置丢失。
        hostReleaseTask?.cancel()
        hostReleaseTask = nil

        ensureHostPanelVisible()

        let normalizedSource = request.payload.sourceIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLanguage: Locale.Language? = (normalizedSource?.isEmpty == false)
            ? Locale.Language(identifier: normalizedSource!)
            : nil
        let targetLanguage = Locale.Language(identifier: request.payload.targetIdentifier)

        let nextConfig = TranslationSession.Configuration(source: sourceLanguage, target: targetLanguage)
        let requestID = request.payload.id
        viewModel.activePayload = request.payload
        if viewModel.configuration == nil {
            // 首次挂载直接赋值，减少一次额外异步 RunLoop 延迟。
            viewModel.configuration = nextConfig
        } else if viewModel.configuration?.source == sourceLanguage,
                  viewModel.configuration?.target == targetLanguage {
            // 同语言对原地失效触发重跑，无需拆建会话。
            viewModel.configuration?.invalidate()
        } else {
            viewModel.configuration = nextConfig
        }

        // 兜底超时：防止系统弹窗异常或非窗口化测试环境导致 continuation 永久挂起。
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, self.activeRequest?.payload.id == requestID else { return }
            logger.error("AppleTranslationBridge 超时，已降级返回原文")
            self.finishActiveRequest(
                id: requestID,
                execution: Self.fallbackExecution(
                    payload: request.payload,
                    message: "本机系统翻译超时，请确认语言包已下载或稍后重试。"
                )
            )
        }
    }

    private func finishActiveRequest(id: UUID, execution: TranslationExecutionResult) {
        guard let request = activeRequest, request.payload.id == id else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        activeRequest = nil
        viewModel.activePayload = nil
        request.continuation.resume(returning: execution)

        if queue.isEmpty {
            // 先移出屏幕、再安排延迟拆解：这一步之后宿主不再可见，
            // 但 SwiftUI 视图树与 AttributeGraph 仍占着内存，空闲 15 秒后彻底拆掉。
            hostPanel?.orderOut(nil)
            scheduleHostRelease()
        } else {
            pumpNextIfIdle()
        }
    }

    /// 安排空闲宿主的延迟销毁。
    private func scheduleHostRelease() {
        hostReleaseTask?.cancel()
        hostReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hostReleaseDelay)
            guard !Task.isCancelled, let self else { return }
            // 到期仍需二次确认空闲：超时降级或用户取消可能刚好又把队列填满。
            guard self.activeRequest == nil, self.queue.isEmpty else { return }
            self.releaseHostPanel()
        }
    }

    /// 彻底拆解翻译宿主。
    ///
    /// 顺序有意为之：先置空存储，再断开 contentView（释放 `NSHostingView`
    /// 以及它持有的 SwiftUI 运行时），最后关闭窗口。任何一步失败都不会
    /// 让一个半拆解的窗口留在屏幕上。
    private func releaseHostPanel() {
        hostReleaseTask?.cancel()
        hostReleaseTask = nil
        guard let panel = hostPanel else { return }
        hostPanel = nil
        viewModel.configuration = nil
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        logger.notice("AppleTranslationBridge 宿主面板已释放（空闲 15 秒）")
        IdleMemoryReclaimer.shared.schedule()
    }

    /// 构造并展示 2×2 透明无边框宿主面板。
    ///
    /// 放在主屏居中位置：若系统需要为本机翻译弹出「下载语言包」弹窗，
    /// 弹窗会锚定在此宿主窗口处，从而自然居中展示给用户。
    private func ensureHostPanelVisible() {
        let panel: NSPanel
        if let existing = hostPanel {
            panel = existing
        } else {
            let created = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: 2, height: 2),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = .clear
            created.alphaValue = 0.01
            created.hasShadow = false
            created.ignoresMouseEvents = true
            created.level = .floating
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            created.contentView = NSHostingView(rootView: TranslationBridgeView(viewModel: viewModel))
            hostPanel = created
            panel = created
        }

        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrameOrigin(CGPoint(x: visible.midX, y: visible.midY))
        panel.orderFrontRegardless()
    }

    nonisolated static func fallbackExecution(
        payload: TranslationRequestPayload,
        message: String
    ) -> TranslationExecutionResult {
        let aligned = TranslationAligner.align(
            lines: payload.lines,
            translations: Array(repeating: nil, count: payload.lines.count),
            sourceLanguage: payload.sourceIdentifier ?? "",
            targetLanguage: payload.targetIdentifier
        )
        return TranslationExecutionResult(result: aligned, errorMessage: message)
    }

    nonisolated static func userFriendlyErrorMessage(for error: Error) -> String {
        let description = error.localizedDescription
        if description.isEmpty {
            return "本机系统翻译失败，请确认对应语言包已下载，或在设置中改用云端翻译。"
        }
        if description.localizedCaseInsensitiveContains("Unable to Translate") {
            return "本机系统翻译不可用：可能缺少目标语言包或已取消下载，请在系统设置中下载语言包或改用云端翻译。"
        }
        return "本机系统翻译不可用：\(description)"
    }
}

@available(macOS 15.0, *)
@MainActor
private final class BridgeViewModel: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    var activePayload: TranslationRequestPayload?
    var onExecutionFinished: ((UUID, TranslationExecutionResult) -> Void)?
}

@available(macOS 15.0, *)
private struct UncheckedTranslationSessionBox: @unchecked Sendable {
    let session: TranslationSession
}

@available(macOS 15.0, *)
private struct TranslationBridgeView: View {
    @ObservedObject var viewModel: BridgeViewModel

    var body: some View {
        Color.clear
            .frame(width: 2, height: 2)
            .translationTask(viewModel.configuration) { session in
                guard let payload = viewModel.activePayload else { return }
                // `AppleTranslationHost` 串行队列保证每个 session 仅由单次任务独占使用，无并发访问竞争。
                let box = UncheckedTranslationSessionBox(session: session)
                let execution = await Self.runTranslation(sessionBox: box, payload: payload)
                viewModel.onExecutionFinished?(payload.id, execution)
            }
    }

    /// 在非主线程隔离上下文内独占消费 `TranslationSession`。
    private nonisolated static func runTranslation(
        sessionBox: UncheckedTranslationSessionBox,
        payload: TranslationRequestPayload
    ) async -> TranslationExecutionResult {
        let session = sessionBox.session
        let requests = payload.lines.enumerated().map { index, line in
            TranslationSession.Request(sourceText: line.text, clientIdentifier: String(index))
        }

        do {
            // 若对应语言包尚未下载，macOS 15 会自动弹出系统级语言包下载确认框。
            try await session.prepareTranslation()
            let responses = try await session.translations(from: requests)

            var translations: [String?] = Array(repeating: nil, count: payload.lines.count)
            var resolvedSource = payload.sourceIdentifier ?? ""
            for response in responses {
                if resolvedSource.isEmpty {
                    resolvedSource = response.sourceLanguage.minimalIdentifier
                }
                if let identifier = response.clientIdentifier,
                   let index = Int(identifier),
                   index >= 0,
                   index < translations.count {
                    translations[index] = response.targetText
                }
            }

            // 针对原样吐回的代码标识符行（如 `InPlaceOCRCanvasView`），复用同一会话拆词补翻一次。
            let retryRequests: [TranslationSession.Request] = payload.lines.enumerated().compactMap { index, line in
                guard let retrySource = SourceLanguageDetector.retryTextForUnchangedTranslation(
                    source: line.text,
                    translated: translations[index]
                ) else {
                    return nil
                }
                return TranslationSession.Request(
                    sourceText: retrySource,
                    clientIdentifier: String(index)
                )
            }
            if !retryRequests.isEmpty,
               let retryResponses = try? await session.translations(from: retryRequests) {
                for response in retryResponses {
                    if let identifier = response.clientIdentifier,
                       let index = Int(identifier),
                       index >= 0,
                       index < translations.count {
                        let cleaned = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            translations[index] = cleaned
                        }
                    }
                }
            }

            let aligned = TranslationAligner.align(
                lines: payload.lines,
                translations: translations,
                sourceLanguage: resolvedSource,
                targetLanguage: payload.targetIdentifier
            )
            let message: String? = aligned.isEntirelyUntranslated
                ? "本机系统翻译未返回译文，请确认已下载对应语言包。"
                : nil
            return TranslationExecutionResult(result: aligned, errorMessage: message)
        } catch {
            logger.error("AppleTranslationBridge 翻译失败：\(error.localizedDescription, privacy: .public)")
            let reason = AppleTranslationHost.userFriendlyErrorMessage(for: error)
            return AppleTranslationHost.fallbackExecution(payload: payload, message: reason)
        }
    }
}
#endif
