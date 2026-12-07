//
//  TranslationTextTests.swift
//  AnShotCoreTests
//
//  翻译结果模型（M3-3）的对齐与降级契约。
//
//  这些测试盯的是契约里最容易在实现中走形的两条：
//  「逐行一一对应」与「单行失败保留原文、不影响其余行」。
//

import Foundation
import Testing

@testable import AnShotCore

@Suite("TranslationText")
struct TranslationTextTests {

    private func line(_ text: String, y: Double = 0) -> OCRTextLine {
        OCRTextLine(
            text: text,
            candidates: [text],
            confidence: 0.9,
            boundingBox: PixelRect(origin: PixelPoint(x: 0, y: y), size: PixelSize(width: 100, height: 20))
        )
    }

    // MARK: - 一一对应

    @Test("译文数量与顺序与 OCR 行严格一致")
    func alignsOneToOne() {
        let lines = [line("你好", y: 0), line("世界", y: 30), line("再见", y: 60)]

        let result = TranslationAligner.align(
            lines: lines,
            translations: ["Hello", "World", "Goodbye"],
            sourceLanguage: "zh-Hans",
            targetLanguage: "en-US"
        )

        #expect(result.segments.count == lines.count)
        #expect(result.segments.map(\.sourceText) == ["你好", "世界", "再见"])
        #expect(result.segments.map(\.translatedText) == ["Hello", "World", "Goodbye"])
        #expect(result.sourceLanguage == "zh-Hans")
        #expect(result.targetLanguage == "en-US")
    }

    @Test("译文少于行数时，缺失的行按未翻译处理而不是丢弃行")
    func missingTranslationsDoNotDropLines() {
        let lines = [line("一"), line("二"), line("三")]

        let result = TranslationAligner.align(
            lines: lines,
            translations: ["One"],
            sourceLanguage: nil,
            targetLanguage: "en-US"
        )

        #expect(result.segments.count == 3, "对齐绝不能改变行数")
        #expect(result.segments[0].isTranslated)
        #expect(result.segments[1].isTranslated == false)
        #expect(result.segments[2].isTranslated == false)
        #expect(result.segments[1].displayText == "二", "未翻译的行显示原文")
    }

    // MARK: - 单行失败降级

    @Test("单行失败保留原文，其余行照常翻译")
    func partialFailureKeepsOriginalText() {
        let lines = [line("甲"), line("乙"), line("丙")]

        let result = TranslationAligner.align(
            lines: lines,
            translations: ["Alpha", nil, "Gamma"],
            sourceLanguage: "zh-Hans",
            targetLanguage: "en-US"
        )

        #expect(result.segments[1].isTranslated == false)
        #expect(result.segments[1].displayText == "乙")
        #expect(result.translatedCount == 2)
        #expect(result.isPartiallyTranslated)
        #expect(result.isEntirelyUntranslated == false)
    }

    @Test("空白译文算未翻译（否则界面上会出现整行空白）")
    func blankTranslationIsTreatedAsFailure() {
        let lines = [line("甲"), line("乙")]

        let result = TranslationAligner.align(
            lines: lines,
            translations: ["   ", "\n"],
            sourceLanguage: nil,
            targetLanguage: "en-US"
        )

        #expect(result.segments.allSatisfy { !$0.isTranslated })
        #expect(result.segments.map(\.displayText) == ["甲", "乙"])
        #expect(result.isEntirelyUntranslated)
    }

    @Test("全部失败时整体标记为未翻译，调用方可据此提示不可用")
    func allFailedIsFlagged() {
        let result = TranslationAligner.align(
            lines: [line("甲"), line("乙")],
            translations: [nil, nil],
            sourceLanguage: nil,
            targetLanguage: "en-US"
        )

        #expect(result.translatedCount == 0)
        #expect(result.isEntirelyUntranslated)
        #expect(result.isPartiallyTranslated == false)
    }

    @Test("没有行时不算「全部未翻译」（避免空选区被报成失败）")
    func emptyInputIsNotAFailure() {
        let result = TranslationAligner.align(
            lines: [],
            translations: [],
            sourceLanguage: nil,
            targetLanguage: "en-US"
        )

        #expect(result.segments.isEmpty)
        #expect(result.isEntirelyUntranslated == false)
    }

    // MARK: - 可用性

    @Test("低版本系统报告为需要更新的系统，而不是可用")
    func availabilityGatesOnSystemVersion() {
        let state = TranslationAvailability.requiresNewerSystem(required: "macOS 15.0")

        #expect(state.isAvailable == false)
        #expect(state.explanation.contains("15.0"))
        // 文案必须同时给出**出路**：只说「不可用」，云端用户会不知道还有别的选择。
        //
        // （这条断言原本写的是 `contains("不可用")`。文案在 M3-3 的 provider 改造时
        //   已改成「本机翻译需要 …；可在设置中改用云端翻译服务」，断言没跟上，
        //   于是一直是红的——一个永远红的断言等于没有断言，会盖住真正的回归。）
        #expect(state.explanation.contains("本机翻译需要"))
        #expect(state.explanation.contains("云端"))
    }

    @Test("可用性说明区分「系统不支持」与「语言对不支持」")
    func availabilityExplainsReason() {
        let unsupported = TranslationAvailability.unsupportedLanguagePair(source: "ja-JP", target: "zh-Hans")

        #expect(unsupported.isAvailable == false)
        #expect(unsupported.explanation.contains("ja-JP"))
        #expect(unsupported.explanation.contains("zh-Hans"))
        #expect(unsupported.explanation.contains("日文"))
        #expect(unsupported.explanation.contains("简体中文"))
        #expect(TranslationAvailability.available.isAvailable)
    }

    // MARK: - 源语言检测（防误判专项回归）

    @Test("驼峰/蛇形代码标识符与短英文 UI 词稳定判为英文，不再误判为丹麦语等小语种")
    func detectsCodeIdentifiersAndShortEnglishAsEnglish() {
        let englishCases = [
            "InPlaceOCRCanvasView",
            "SettingsWindowController",
            "max_retry_count",
            "OCRResultPanel",
            "OK",
            "Cancel",
            "Settings",
            "Hello world",
            "Fix InPlaceOCRCanvasView bug",
            "URLSession.shared.dataTask",
        ]
        for sample in englishCases {
            let detected = SourceLanguageDetector.detect(in: [line(sample)])
            #expect(detected == "en", "期望 \(sample) 识别为 en，实际得到 \(detected ?? "nil")")
        }
    }

    @Test("中英混排含长英文类名时优先判定为简体中文，不被代码词带偏")
    func detectsChineseWithEmbeddedCodeIdentifier() {
        let mixed = [line("你好，InPlaceOCRCanvasView 已经修复了")]
        #expect(SourceLanguageDetector.detect(in: mixed) == "zh-Hans")

        let shortChinese = ["登录", "确认取消", "设置", "文字识别与翻译"]
        for sample in shortChinese {
            #expect(SourceLanguageDetector.detect(in: [line(sample)]) == "zh-Hans")
        }
    }

    @Test("繁体中文、日文、韩文、俄文及主流欧洲语言准确区分")
    func detectsMajorScriptsAndEuropeanLanguages() {
        #expect(SourceLanguageDetector.detect(in: [line("這是一個繁體中文的介面設定與翻譯測試")]) == "zh-Hant")
        #expect(SourceLanguageDetector.detect(in: [line("これはテストです")]) == "ja")
        #expect(SourceLanguageDetector.detect(in: [line("こんにちは世界")]) == "ja")
        #expect(SourceLanguageDetector.detect(in: [line("안녕하세요 세계")]) == "ko")
        #expect(SourceLanguageDetector.detect(in: [line("Привет, мир! Это тест.")]) == "ru")
        #expect(SourceLanguageDetector.detect(in: [line("Bonjour le monde")]) == "fr")
        #expect(SourceLanguageDetector.detect(in: [line("Über die Brücke gehen")]) == "de")
    }

    @Test("纯数字、符号、URL 与空白安全返回 nil，不产出错误源语言")
    func ignoresNoiseAndNonLinguisticInput() {
        let noiseCases = [
            "",
            "   \n\t ",
            "1234567890",
            "2026-12-07 13:25:52",
            "https://example.de/docs/index.html",
            "/Users/anlin/mycode/anShot",
            "0xdeadbeef",
            "--- === +++",
        ]
        for sample in noiseCases {
            #expect(SourceLanguageDetector.detect(in: [line(sample)]) == nil, "噪音样本 \(sample) 应返回 nil")
        }

        // URL 与英文正文并存时剔除 URL 后仍能准确识别正文语言
        let urlPlusEnglish = [line("https://example.de/foo"), line("InPlaceOCRCanvasView")]
        #expect(SourceLanguageDetector.detect(in: urlPlusEnglish) == "en")
        #expect(SourceLanguageDetector.isPredominantlyLatin(urlPlusEnglish))
        #expect(!SourceLanguageDetector.isPredominantlyLatin([line("你好，InPlaceOCRCanvasView 已经修复了")]))
    }

    @Test("原样吐回的代码标识符准确拆词补翻，已译出或 URL/路径不误触发")
    func expandsUnchangedCodeIdentifiersForRetry() {
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "InPlaceOCRCanvasView",
                translated: "InPlaceOCRCanvasView"
            ) == "In Place OCR Canvas View"
        )
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "max_retry_count",
                translated: "max_retry_count"
            ) == "max retry count"
        )
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "in-place-overlay",
                translated: "in-place-overlay"
            ) == "in place overlay"
        )
        // 全大写蛇形常量原样吐回或残留下划线半残译文均应触发转小写拆词补翻
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "HTTP_STATUS_NOT_FOUND",
                translated: "HTTP_STATUS_NOT_FOUND"
            ) == "http status not found"
        )
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "MAX_RETRY_COUNT",
                translated: "最大_重试_计数"
            ) == "max retry count"
        )
        // 反引号包裹的代码词出现半中半英残余驼峰时应剥离符号拆词补翻
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "`InPlaceOCRCanvasView`",
                translated: "`InPlaceOCRCanvas视图`"
            ) == "In Place OCR Canvas View"
        )
        // 已成功译出的行不再触发补翻
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "SettingsWindowController",
                translated: "设置窗口控制器"
            ) == nil
        )
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "base64EncodeString",
                translated: "Base64编码字符串"
            ) == nil
        )
        // URL 与文件路径绝不拆分翻译
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "https://github.com/zzusec/anShot",
                translated: "https://github.com/zzusec/anShot"
            ) == nil
        )
        #expect(
            SourceLanguageDetector.retryTextForUnchangedTranslation(
                source: "/Users/anlin/mycode/anShot",
                translated: "/Users/anlin/mycode/anShot"
            ) == nil
        )
    }
}
