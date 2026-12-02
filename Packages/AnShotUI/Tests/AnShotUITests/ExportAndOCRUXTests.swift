//
//  ExportAndOCRUXTests.swift
//  AnShotUITests
//
//  用户体验第二批优化的回归测试：
//    - 云端 OCR 失败信息必须是「一句可读摘要」，而不是 600 字节原始 JSON；
//    - OCR 面板切换语言后旧译文立即失效，可用时防抖自动重译、不可用时给出可行动提示；
//    - OCR 加载态提供「取消」，失败态提供「重试 / 改用本机识别 / 打开 OCR 设置」；
//    - 导出 PNG 的后台编码路径与同步路径结果一致。
//

import AnShotCapture
import AnShotCore
import AppKit
import ImageIO
import Testing

@testable import AnShotUI

@Suite("导出与 OCR 用户体验", .serialized)
@MainActor
struct ExportAndOCRUXTests {

    // MARK: - 云端 OCR 错误摘要

    @Test("401 认证失败给出简洁可读摘要，不把原始 JSON 糊在界面上")
    func cloudAuthFailureSummaryIsReadable() throws {
        let failure = OCRProviderFailure.http(
            code: 401,
            body: #"{"error":{"message":"Invalid API key provided","type":"invalid_request_error"}}"#
        )
        let description = try #require(failure.errorDescription)

        #expect(description.contains("HTTP 401"))
        #expect(description.contains("认证失败"))
        #expect(description.contains("Invalid API key provided"))
        // 只保留 error.message，不再带 JSON 结构噪音。
        #expect(!description.contains("{"))
        #expect(!description.contains("invalid_request_error"))
    }

    @Test("429 限流给出「稍后重试」的明确结论")
    func cloudRateLimitSummaryIsActionable() throws {
        let failure = OCRProviderFailure.http(
            code: 429,
            body: #"{"error":{"message":"Rate limit reached for requests"}}"#
        )
        let description = try #require(failure.errorDescription)

        #expect(description.contains("HTTP 429"))
        #expect(description.contains("请求过于频繁"))
        #expect(description.contains("稍后重试"))
        #expect(!description.contains("{"))
    }

    @Test("5xx 与超长 JSON body 都只产出短摘要")
    func cloudServerErrorTruncatesLongBody() throws {
        let longMessage = String(repeating: "z", count: 600)
        let body = #"{"error":{"message":"\#(longMessage)","type":"server_error"}}"#
        let failure = OCRProviderFailure.http(code: 502, body: body)
        let description = try #require(failure.errorDescription)

        #expect(description.contains("HTTP 502"))
        #expect(description.contains("暂时不可用"))
        #expect(description.contains("…"), "超长消息应被截断并带省略号")
        #expect(description.count < 200, "错误摘要应保持一句话长度，实际 \(description.count) 字符")
        #expect(!description.contains("{"))
        #expect(!description.contains("server_error"))
    }

    @Test("空 body 与无可读字段的 JSON 都不产生悬空冒号或原始 JSON")
    func cloudErrorWithEmptyBodyStaysClean() throws {
        let empty = OCRProviderFailure.http(code: 500, body: "")
        let emptyDescription = try #require(empty.errorDescription)
        #expect(emptyDescription == "云端 OCR 服务暂时不可用（HTTP 500）")

        // 合法 JSON 但没有 error/message 字段：只有状态码结论，绝不回显原始结构。
        let opaque = OCRProviderFailure.http(code: 502, body: #"{"foo":"bar","trace":"abc"}"#)
        let opaqueDescription = try #require(opaque.errorDescription)
        #expect(opaqueDescription == "云端 OCR 服务暂时不可用（HTTP 502）")
        #expect(!opaqueDescription.contains("{"))
    }

    // MARK: - OCR 面板：语言切换

    @Test("切换目标语言立即清空旧译文与「已译 N 行」，双语复制同步禁用")
    func switchingTargetLanguageInvalidatesOldTranslation() throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        let lines = ["hello", "world"].map {
            OCRTextLine(text: $0, candidates: [], confidence: 1, boundingBox: .zero)
        }
        panel.show(result: OCRResult(lines: lines, imagePixelSize: .zero), near: .zero)
        panel.showTranslation(TranslationAligner.align(
            lines: lines,
            translations: ["你好", "世界"],
            sourceLanguage: "en",
            targetLanguage: "zh-Hans"
        ))
        #expect(panel.debugHasTranslationForDiagnostics)
        #expect(panel.debugCopyBilingualVisibleForDiagnostics)
        #expect(panel.debugStatusTextForDiagnostics.contains("已译"))
        #expect(panel.text == "你好\n世界")

        var notified: (source: String?, target: String)?
        panel.onTargetLanguageChanged = { source, target in
            notified = (source, target)
        }
        panel.selectTargetLanguage(identifier: "ja", notify: true)

        #expect(notified?.target == "ja", "切换语言必须通知上层刷新可用性")
        #expect(!panel.debugHasTranslationForDiagnostics, "旧译文必须立即失效")
        #expect(panel.text == "hello\nworld", "失效后应回落到原文，绝不能残留旧语言译文")
        #expect(!panel.debugCopyBilingualVisibleForDiagnostics, "「复制双语」必须同步禁用")
        #expect(!panel.debugStatusTextForDiagnostics.contains("已译"), "「已译 N 行」不得残留")
        #expect(!panel.debugTranslationTextForDiagnostics.contains("你好"), "译文区不得残留旧语言内容")
        #expect(
            button(title: "复制译文", in: panel.windowForDiagnostics.contentView) == nil,
            "失效后主按钮应回到「复制原文」"
        )
    }

    @Test("新语言对可用时，可用性确认后自动防抖重译")
    func autoRetranslatesAfterLanguageSwitchWhenAvailable() async throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        let line = OCRTextLine(text: "hello", candidates: [], confidence: 1, boundingBox: .zero)
        panel.show(result: OCRResult(lines: [line], imagePixelSize: .zero), near: .zero)
        panel.showTranslation(TranslationAligner.align(
            lines: [line],
            translations: ["你好"],
            sourceLanguage: "en",
            targetLanguage: "zh-Hans"
        ))

        var translations: [(source: String?, target: String)] = []
        panel.onTranslate = { source, target in
            translations.append((source, target))
        }
        panel.onTargetLanguageChanged = { _, _ in }

        panel.selectTargetLanguage(identifier: "zh-Hans", notify: false)
        panel.selectTargetLanguage(identifier: "ja", notify: true)
        panel.applyTranslationAvailability(.available)

        let deadline = ContinuousClock.now + .seconds(3)
        while translations.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(translations.count == 1, "可用性确认后应恰好自动重译一次")
        #expect(translations.first?.target == "ja")
    }

    @Test("新语言对不可用时给出可行动提示，且不自动发起翻译")
    func unavailableLanguagePairShowsHintWithoutRetranslation() async throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        let line = OCRTextLine(text: "hello", candidates: [], confidence: 1, boundingBox: .zero)
        panel.show(result: OCRResult(lines: [line], imagePixelSize: .zero), near: .zero)
        panel.showTranslation(TranslationAligner.align(
            lines: [line],
            translations: ["你好"],
            sourceLanguage: "en",
            targetLanguage: "zh-Hans"
        ))

        var translateCalls = 0
        panel.onTranslate = { _, _ in translateCalls += 1 }
        panel.onTargetLanguageChanged = { _, _ in }

        panel.selectTargetLanguage(identifier: "ja", notify: true)
        panel.applyTranslationAvailability(
            .languagePackNotInstalled(source: "en", target: "ja")
        )

        try await Task.sleep(for: .milliseconds(400))
        #expect(translateCalls == 0, "不可用时不得自动发起翻译")
        #expect(panel.debugTranslationTextForDiagnostics.contains("目标语言已切换"))
        #expect(!panel.debugTranslationTextForDiagnostics.contains("你好"))
    }

    // MARK: - OCR 面板：加载态与失败态

    @Test("加载态展示可点击「取消」并触发 onCancelOCR")
    func loadingStateOffersCancelAction() throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        var cancelled = false
        panel.onCancelOCR = { cancelled = true }
        panel.showLoading(near: .zero)

        let cancelButton = try #require(
            button(title: "取消", in: panel.windowForDiagnostics.contentView),
            "加载态必须提供「取消」"
        )
        #expect(!cancelButton.isHidden)
        try click(cancelButton)
        #expect(cancelled)
    }

    @Test("失败态展示重试 / 改用本机识别 / 打开 OCR 设置并分别触发回调")
    func failureStateOffersRecoveryActions() throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        var retried = false
        var fellBackToSystem = false
        var openedSettings = false
        panel.onRetryOCR = { retried = true }
        panel.onFallbackToSystemOCR = { fellBackToSystem = true }
        panel.onOpenOCRSettings = { openedSettings = true }

        panel.showFailure(
            title: "云端识别失败",
            detail: "云端 OCR 认证失败（HTTP 401），请检查 API Key 或服务配置",
            allowsSystemFallback: true,
            near: .zero
        )

        let retryButton = try #require(button(title: "重试", in: panel.windowForDiagnostics.contentView))
        let fallbackButton = try #require(button(title: "改用本机识别", in: panel.windowForDiagnostics.contentView))
        let settingsButton = try #require(button(title: "打开 OCR 设置", in: panel.windowForDiagnostics.contentView))

        #expect(!retryButton.isHidden)
        #expect(!fallbackButton.isHidden)
        #expect(!settingsButton.isHidden)
        #expect(abs(retryButton.frame.height - fallbackButton.frame.height) <= 0.5, "失败卡三颗按钮必须等高")
        #expect(abs(retryButton.frame.height - settingsButton.frame.height) <= 0.5, "失败卡三颗按钮必须等高")
        #expect(panel.debugOverlayTextForDiagnostics.contains("HTTP 401"))

        try click(retryButton)
        try click(fallbackButton)
        try click(settingsButton)
        #expect(retried)
        #expect(fellBackToSystem)
        #expect(openedSettings)
    }

    @Test("本机识别失败或原图已释放时，不展示「改用本机识别」")
    func failureStateHidesFallbackWhenNotApplicable() throws {
        _ = NSApplication.shared
        let panel = OCRResultPanel()
        defer { panel.hide() }

        panel.onRetryOCR = {}
        panel.onFallbackToSystemOCR = {}
        panel.showFailure(
            title: "文字识别失败",
            detail: "本机 Apple Vision 未能识别",
            allowsSystemFallback: false,
            near: .zero
        )

        let fallbackButton = try #require(button(title: "改用本机识别", in: panel.windowForDiagnostics.contentView))
        #expect(fallbackButton.isHidden)
    }

    // MARK: - 后台导出编码

    @Test("后台 PNG 编码产出有效图像，且与同步路径字节一致")
    func backgroundPNGEncodingMatchesSyncPath() async throws {
        let image = makeImage(width: 64, height: 40)
        let syncData = try #require(Exporter.pngData(from: image, backingScale: 2))
        let asyncData = try #require(await SessionExporter.encodePNGDataAsync(from: image, backingScale: 2))

        #expect(asyncData == syncData, "后台编码必须与同步路径产出同一份字节")

        let source = try #require(CGImageSourceCreateWithData(asyncData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 64 && decoded.height == 40)
    }

    @Test("后台编码后回主线程写剪贴板，PNG 字节可原样读回")
    func asyncPasteboardCopyWritesValidPNG() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("anshot-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let image = makeImage(width: 37, height: 21)

        let result = try #require(await SessionExporter.copyToPasteboardWithPNGAsync(
            image,
            backingScale: 2,
            includeLazyTIFF: false,
            to: pasteboard
        ))
        #expect(result.didCopy)
        #expect(pasteboard.data(forType: .png) == result.pngData)
    }

    // MARK: - 辅助

    private func makeImage(width: Int, height: Int) -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            fatalError("测试图像构造失败：\(width)x\(height)")
        }
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            fatalError("测试图像生成失败：\(width)x\(height)")
        }
        return image
    }

    private func button(title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { button(title: title, in: $0) }.first
    }

    private func click(_ button: NSButton) throws {
        let action = try #require(button.action, "按钮缺少 action：\(button.title)")
        NSApplication.shared.sendAction(action, to: button.target, from: button)
    }
}
