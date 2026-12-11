//
//  SourceLanguageDetector.swift
//  AnShotCore
//
//  高精度、微秒级离线源语言检测器。
//
//  ── 为什么不能裸调 NLLanguageRecognizer ────────────────────────
//
//  裸调用 `NLLanguageRecognizer` 存在三类高频翻车：
//  1. 驼峰/蛇形代码标识符（如 `InPlaceOCRCanvasView`、`SettingsWindowController`）
//     无词边界导致 N-gram 统计崩溃，常输出极低置信度（0.16–0.32）的丹麦语 `da`、
//     加泰罗尼亚语 `ca` 或波兰语 `pl`，下游本机翻译查语言对时直接拒绝；
//  2. 短英文 UI 词（如 `OK`、`Cancel`）缺少上下文被随机判成小语种；
//  3. 中英混排含较长英文标识符（如「你好，InPlaceOCRCanvasView 已经修复了」）
//     按原始字符数被英文淹没，导致整句中文也被误判为外语或小语种。
//
//  ── 多阶段识别架构 ────────────────────────────────────────────
//
//  阶段 1：剥离 URL / 路径 / 十六进制哈希等噪音，对驼峰/蛇形标识符无损拆词；
//  阶段 2：O(n) Unicode 脚本分布统计 + CJK 语义加权（单字权重 2.5）；
//  阶段 3：按明确脚本分流并约束 `NLLanguageRecognizer` 候选语言与置信度阈值，
//         纯 ASCII 代码词与低置信度拉丁短文稳妥收口为 `en`，避免小语种误伤。
//
//  ── 为什么它不从属于 TextTranslator ──────────────────────────
//
//  检测基于 `NaturalLanguage`（本机、离线、无系统版本门槛），云端翻译也依赖它
//  做同语种判定与提示，必须独立留在 `AnShotCore` 中。
//

import Foundation
import NaturalLanguage

/// 从文本判定源语言。
public enum SourceLanguageDetector {

    /// 本机翻译与日常截图最常见的主流拉丁语种约束集（排除易在短英文上误触发的小语种）。
    private static let supportedLatinLanguages: [NLLanguage] = [
        .english,
        .french,
        .german,
        .spanish,
        .portuguese,
        .italian,
        .dutch,
        .polish,
        .turkish,
        .indonesian,
        .vietnamese,
    ]

    /// 受约束的中文简繁集合。
    private static let chineseLanguages: [NLLanguage] = [
        .simplifiedChinese,
        .traditionalChinese,
    ]

    /// 受约束的西里尔语集合。
    private static let cyrillicLanguages: [NLLanguage] = [
        .russian,
        .ukrainian,
        .bulgarian,
    ]

    /// 受约束的阿拉伯脚本语种集合。
    private static let arabicScriptLanguages: [NLLanguage] = [
        .arabic,
        .persian,
        .urdu,
    ]

    /// 所有常见主流翻译语种（用于混合脚本或非拉丁场景的低置信度过滤）。
    private static let mainstreamLanguageCodes: Set<String> = [
        "zh-Hans", "zh-Hant", "en", "ja", "ko",
        "fr", "de", "es", "pt", "it", "ru", "nl",
        "pl", "tr", "uk", "ar", "th", "vi", "id", "hi",
    ]

    /// 从识别出的行里判定主要语言。
    ///
    /// 输入是 OCR **已经识别出来的文本**，不重新理解一次图像，
    /// 因此不会产生两套互相矛盾的判断。
    ///
    /// - Parameter lines: OCR 行。
    /// - Returns: BCP-47 标识（如 `zh-Hans`、`en`、`ja`）；判断不出或纯数字/符号时返回 `nil`。
    public static func detect(in lines: [OCRTextLine]) -> String? {
        let text = lines.map(\.text).joined(separator: "\n")
        return detect(in: text)
    }

    /// 从纯文本判定主要源语言。
    public static func detect(in rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let cleaned = stripNoise(from: trimmed)
        guard !cleaned.isEmpty else { return nil }

        let stats = ScriptStats(analyzing: cleaned)
        let totalWeight = stats.totalSemanticWeight
        guard totalWeight > 0 else { return nil }

        // 1. 日文假名（平假名 / 片假名）是日语的强专属特征。
        if stats.kanaCount > 0 {
            let kanaShare = stats.kanaWeight / totalWeight
            let cjkShare = (stats.kanaWeight + stats.hanWeight) / totalWeight
            if (stats.kanaCount >= 2 && kanaShare >= 0.12) || cjkShare >= 0.55 {
                return "ja"
            }
        }

        // 2. 韩文谚文（Hangul）是韩语的强专属特征。
        if stats.hangulCount > 0, (stats.hangulWeight / totalWeight) >= 0.25 {
            return "ko"
        }

        // 3. 泰文 / 天城文 / 阿拉伯文 / 西里尔文按明确脚本快速定型。
        if stats.thaiWeight / totalWeight >= 0.50 {
            return "th"
        }
        if stats.devanagariWeight / totalWeight >= 0.50 {
            return "hi"
        }
        if stats.arabicWeight / totalWeight >= 0.50 {
            return detectConstrained(cleaned, constraints: arabicScriptLanguages) ?? "ar"
        }
        if stats.cyrillicWeight / totalWeight >= 0.45 {
            return detectConstrained(cleaned, constraints: cyrillicLanguages) ?? "ru"
        }

        // 4. 汉字占主导（已排除日文假名场景）：仅抽汉字片段交简繁识别，
        //    彻底避免中英混排里的英文类名把中文句子拖偏成小语种。
        if stats.hanCount > 0, (stats.hanWeight / totalWeight) >= 0.40 {
            return detectChineseScript(from: cleaned)
        }

        // 5. 拉丁字母占主导：结合驼峰/蛇形拆词、变音符特征与主流语种约束综合裁决。
        if stats.latinCount > 0, (stats.latinWeight / totalWeight) >= 0.40 {
            return detectLatinLanguage(from: cleaned, stats: stats)
        }

        // 6. 极少数其他脚本混合文本：要求较高置信度才采信，避免乱猜堵死翻译。
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(cleaned)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        if let best = hypotheses.max(by: { $0.value < $1.value }),
           best.value >= 0.75,
           mainstreamLanguageCodes.contains(best.key.rawValue) {
            return best.key.rawValue
        }
        return nil
    }

    /// 判断文本是否以拉丁字母为主（供下游在自动检测遇阻时判断是否适合回落英语）。
    public static func isPredominantlyLatin(_ lines: [OCRTextLine]) -> Bool {
        let text = lines.map(\.text).joined(separator: "\n")
        let cleaned = stripNoise(from: text)
        guard !cleaned.isEmpty else { return false }
        let stats = ScriptStats(analyzing: cleaned)
        guard stats.totalSemanticWeight > 0 else { return false }
        return stats.latinCount > 0 && (stats.latinWeight / stats.totalSemanticWeight) >= 0.55
    }

    /// 将驼峰/蛇形/短横线代码标识符拆分为自然空格词元，供本机翻译在原样吐回或半残翻译时补翻。
    ///
    /// - 剥离包裹反引号/引号/括号/末尾标点，防止 `` `InPlaceOCRCanvasView` `` 干扰翻译模型；
    /// - 对全大写常量（如 `HTTP_STATUS_NOT_FOUND`、`MAX_RETRY_COUNT`）转为小写自然词；
    /// - URL、文件路径、邮箱及纯数字/哈希保持原样返回 `nil`，避免破坏链接或路径。
    public static func expandedCodeIdentifierText(for rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isURLOrEmail(trimmed) || isFilePath(trimmed) || isHexOrPureNumeric(trimmed) {
            return nil
        }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        guard !tokens.isEmpty else { return nil }

        let wrapperSet = CharacterSet(charactersIn: "`\"'()[]{}<>.,:;!?，。：；！？")
        var expandedTokens: [String] = []
        expandedTokens.reserveCapacity(tokens.count * 2)
        var changed = false

        for raw in tokens {
            let token = String(raw)
            let stripped = token.trimmingCharacters(in: wrapperSet)
            if stripped.isEmpty {
                expandedTokens.append(token)
                continue
            }
            if isURLOrEmail(stripped) || isFilePath(stripped) || isHexOrPureNumeric(stripped) {
                expandedTokens.append(token)
                continue
            }
            if looksLikeCodeIdentifier(stripped) || looksLikeKebabIdentifier(stripped) {
                var expanded = expandSingleIdentifier(stripped)
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                // 全大写常量（如 `HTTP_STATUS_NOT_FOUND`、`MAX_RETRY_COUNT`）在英文全大写下
                // 极易被本机翻译误当专有名词跳过，转为小写自然词即可准确译出。
                if isAllCapsSeparatedConstant(stripped) {
                    expanded = expanded.lowercased()
                }
                if !expanded.isEmpty && (expanded != token || expanded != stripped) {
                    expandedTokens.append(expanded)
                    changed = true
                    continue
                }
            }
            expandedTokens.append(token)
        }

        guard changed else { return nil }
        let candidate = expandedTokens.joined(separator: " ")
        return candidate == trimmed ? nil : candidate
    }

    /// 当翻译器将某行原样吐回、或对代码标识符半残翻译（残留 `_` 或长驼峰片段）时，返回拆词后的补翻输入。
    public static func retryTextForUnchangedTranslation(
        source: String,
        translated: String?
    ) -> String? {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSource.isEmpty else { return nil }
        guard let expanded = expandedCodeIdentifierText(for: normalizedSource) else {
            return nil
        }
        guard let translated else {
            return expanded
        }
        let normalizedTarget = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedTarget.isEmpty {
            return expanded
        }
        // 1. 完全原样吐回（如 `InPlaceOCRCanvasView` / `HTTP_STATUS_NOT_FOUND`）。
        if normalizedTarget.caseInsensitiveCompare(normalizedSource) == .orderedSame {
            return expanded
        }
        // 2. 针对短代码标识符行（1–2 个 token）：检测半吊子翻译（如 `最大_重试_计数` 残留下划线，
        //    或 `` `InPlaceOCRCanvas视图` `` 残留长段未拆开的驼峰代码）。
        let sourceTokens = normalizedSource.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        if sourceTokens.count <= 2 {
            if normalizedSource.contains("_") && normalizedTarget.contains("_") {
                return expanded
            }
            if containsResidualLongCamelCase(in: normalizedTarget) {
                return expanded
            }
        }
        return nil
    }

    /// 判断是否为全大写下划线/短横线常量（如 `MAX_RETRY_COUNT`、`HTTP-STATUS`）。
    private static func isAllCapsSeparatedConstant(_ token: String) -> Bool {
        guard token.contains("_") || token.contains("-") else { return false }
        var hasUppercase = false
        for scalar in token.unicodeScalars {
            if scalar.value >= 0x61 && scalar.value <= 0x7A {
                return false
            }
            if scalar.value >= 0x41 && scalar.value <= 0x5A {
                hasUppercase = true
            }
        }
        return hasUppercase
    }

    /// 检测译文中是否仍残留长达 10+ 字母且含多次大小写跳变的未拆驼峰代码片段（如 `InPlaceOCRCanvas视图`）。
    private static func containsResidualLongCamelCase(in text: String) -> Bool {
        var run: [Character] = []
        func checkRun(_ chars: [Character]) -> Bool {
            guard chars.count >= 10 else { return false }
            var transitions = 0
            for i in 1..<chars.count {
                if chars[i - 1].isLowercase && chars[i].isUppercase {
                    transitions += 1
                }
            }
            return transitions >= 2
        }
        for ch in text {
            if ch.isASCII && ch.isLetter {
                run.append(ch)
            } else {
                if checkRun(run) { return true }
                run.removeAll(keepingCapacity: true)
            }
        }
        return checkRun(run)
    }

    // MARK: - 脚本专项判定

    /// 在已确认汉字主导的前提下区分简体中文与繁体中文。
    private static func detectChineseScript(from text: String) -> String {
        // 仅保留汉字与常见中文标点，避免夹杂的英文标识符干扰简繁判断。
        var hanOnlyScalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isHan(scalar) || isChinesePunctuation(scalar) || scalar.properties.isWhitespace {
                hanOnlyScalars.append(scalar)
            }
        }
        let sample = String(hanOnlyScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sample.isEmpty else { return "zh-Hans" }

        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = chineseLanguages
        recognizer.processString(sample)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        let hansScore = hypotheses[.simplifiedChinese] ?? 0
        let hantScore = hypotheses[.traditionalChinese] ?? 0

        if hantScore >= 0.65 && hantScore > hansScore + 0.15 {
            return "zh-Hant"
        }
        return "zh-Hans"
    }

    /// 针对拉丁字母文本的防误判识别管线。
    private static func detectLatinLanguage(from cleaned: String, stats: ScriptStats) -> String? {
        let splitResult = splitCodeIdentifiersDetailed(in: cleaned)
        let normalized = splitResult.text
        let words = extractLatinWords(from: normalized)
        guard !words.isEmpty else { return nil }

        // 带欧洲变音符（如 äöüß éèê ñ ç æøå ơư）的文本：保留欧语高敏识别能力。
        if stats.extendedLatinCount > 0 {
            let constrained = hypotheses(for: normalized, constraints: supportedLatinLanguages)
            if let best = constrained.max(by: { $0.value < $1.value }), best.value >= 0.55 {
                return best.key.rawValue
            }
            // 若不在主流集合内，仅当无约束置信度极高（>= 0.82，如完整丹麦/瑞典句子）才返回原始语种。
            let raw = hypotheses(for: normalized, constraints: nil)
            if let best = raw.max(by: { $0.value < $1.value }), best.value >= 0.82 {
                return best.key.rawValue
            }
            return nil
        }

        // 以下为纯 ASCII 拉丁文本（无任何欧语变音符）。
        let constrained = hypotheses(for: normalized, constraints: supportedLatinLanguages)
        let best = constrained.max(by: { $0.value < $1.value })
        let englishScore = constrained[.english] ?? 0

        // 原始文本本身是单个/少量代码标识符（如 `InPlaceOCRCanvasView`、`SettingsWindowController`、`max_retry_count`）
        // 且全为纯 ASCII：拆词后几乎必然是英文技术术语，直接收口 `en`。
        if splitResult.containsCodeIdentifier && stats.latinCount <= 48 && words.count <= 8 {
            if let best,
               best.key != .english,
               !splitResult.isPurelyCodeIdentifiers,
               best.value >= 0.90,
               englishScore < 0.10 {
                return best.key.rawValue
            }
            return "en"
        }

        // 纯 ASCII 单词或极短词组（如 `OK`、`Cancel`、`Settings`、`Hello world`）：
        // 除非是 2 个词以上且以压倒性置信度命中主流非英语（如 `Bonjour le monde`），
        // 否则一律收口为 `en`，根治短英文被误判为 `da`/`ca`/`pl`/`ro` 的问题。
        if words.count <= 3 || stats.latinCount <= 24 {
            if words.count >= 2,
               let best,
               best.key != .english,
               best.value >= 0.88,
               englishScore < 0.15 {
                return best.key.rawValue
            }
            return "en"
        }

        // 中长纯 ASCII 文本：英语或明显高置信度的无重音欧语（法/德/西/意/葡等）。
        if let best {
            if best.key == .english {
                return "en"
            }
            if best.value >= 0.72 && (best.value - englishScore) >= 0.25 {
                return best.key.rawValue
            }
        }
        return "en"
    }

    private static func detectConstrained(_ text: String, constraints: [NLLanguage]) -> String? {
        let hyps = hypotheses(for: text, constraints: constraints)
        guard let best = hyps.max(by: { $0.value < $1.value }), best.value >= 0.45 else {
            return nil
        }
        return best.key.rawValue
    }

    private static func hypotheses(
        for text: String,
        constraints: [NLLanguage]?
    ) -> [NLLanguage: Double] {
        let recognizer = NLLanguageRecognizer()
        if let constraints {
            recognizer.languageConstraints = constraints
        }
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 5)
    }

    // MARK: - 文本预处理与代码标识符拆词

    /// 剥离 URL、文件路径、邮箱与长十六进制串等会扭曲语言统计的噪音片段。
    static func stripNoise(from text: String) -> String {
        let tokens = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        var kept: [String] = []
        kept.reserveCapacity(tokens.count)

        for rawToken in tokens {
            let token = String(rawToken)
            let trimmedPunct = token.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}<>\"'`,;"))
            if trimmedPunct.isEmpty { continue }
            if isURLOrEmail(trimmedPunct) || isFilePath(trimmedPunct) || isHexOrPureNumeric(trimmedPunct) {
                continue
            }
            kept.append(token)
        }
        return kept.joined(separator: " ")
    }

    private static func isURLOrEmail(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("file://") || lower.hasPrefix("ftp://")
            || lower.hasPrefix("www.") {
            return true
        }
        if let atIndex = token.firstIndex(of: "@"),
           atIndex > token.startIndex,
           token[token.index(after: atIndex)...].contains(".") {
            return true
        }
        return false
    }

    private static func isFilePath(_ token: String) -> Bool {
        if token.hasPrefix("/") || token.hasPrefix("~/") || token.hasPrefix("./") || token.hasPrefix("../") {
            return token.filter({ $0 == "/" }).count >= 2 || token.count > 6
        }
        return false
    }

    private static func isHexOrPureNumeric(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("0x") && lower.count >= 4 {
            let hexPart = lower.dropFirst(2)
            if hexPart.allSatisfy({ $0.isHexDigit }) { return true }
        }
        // 长十六进制哈希（如 Git commit / SHA-256 / UUID）
        let compact = lower.replacingOccurrences(of: "-", with: "")
        if compact.count >= 16, compact.allSatisfy({ $0.isHexDigit }), compact.contains(where: { $0.isNumber }) {
            return true
        }
        // 纯数字或版本号（如 `2026-12-07`、`1.1.6`、`100%`）
        if token.allSatisfy({ $0.isNumber || ".-_:/+%$,#".contains($0) }) {
            return true
        }
        return false
    }

    private struct IdentifierSplitResult {
        let text: String
        let containsCodeIdentifier: Bool
        let isPurelyCodeIdentifiers: Bool
    }

    /// 无损拆开驼峰（`InPlaceOCRCanvasView` → `In Place OCR Canvas View`）与蛇形/短横线标识符。
    static func splitCodeIdentifiers(in text: String) -> (text: String, containsCodeIdentifier: Bool) {
        let res = splitCodeIdentifiersDetailed(in: text)
        return (res.text, res.containsCodeIdentifier)
    }

    private static func splitCodeIdentifiersDetailed(in text: String) -> IdentifierSplitResult {
        let tokens = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        var outputTokens: [String] = []
        outputTokens.reserveCapacity(tokens.count * 2)
        var codeTokenCount = 0
        var totalWordTokens = 0

        for raw in tokens {
            let token = String(raw)
            let hasLatin = token.unicodeScalars.contains(where: { isASCIILatin($0) || isExtendedLatin($0) })
            if hasLatin {
                totalWordTokens += 1
            }

            let isCodeLike = looksLikeCodeIdentifier(token)
            if isCodeLike {
                codeTokenCount += 1
                let expanded = expandSingleIdentifier(token)
                outputTokens.append(expanded)
            } else {
                outputTokens.append(token)
            }
        }

        let isPurelyCode = totalWordTokens > 0 && codeTokenCount == totalWordTokens
        return IdentifierSplitResult(
            text: outputTokens.joined(separator: " "),
            containsCodeIdentifier: codeTokenCount > 0,
            isPurelyCodeIdentifiers: isPurelyCode
        )
    }

    /// 判断单个 token 是否为驼峰命名、蛇形命名或点分代码属性。
    private static func looksLikeCodeIdentifier(_ token: String) -> Bool {
        // 含下划线连接字母（如 `max_retry_count`、`k_value`）
        if token.contains("_"),
           token.unicodeScalars.contains(where: { isASCIILatin($0) }) {
            return true
        }
        // 点分标识符（如 `window.frame.size`、`AnShotCore.OCRText`）
        if token.contains(".") {
            let parts = token.split(separator: ".")
            if parts.count >= 2,
               parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy({ isASCIILatin($0) || ($0.value >= 0x30 && $0.value <= 0x39) || $0 == "_" }) }) {
                return true
            }
        }
        // 内部存在大小写切换（camelCase / PascalCase，如 `InPlaceOCRCanvasView`、`getValue`）
        let chars = Array(token)
        guard chars.count >= 3 else { return false }
        for i in 1..<chars.count {
            let prev = chars[i - 1]
            let curr = chars[i]
            if prev.isASCII && curr.isASCII {
                // `aB` 驼峰跳变
                if prev.isLowercase && curr.isUppercase {
                    return true
                }
                // `ABc` 缩写转词跳变（如 `OCRCanvas`）
                if i >= 2, chars[i - 2].isASCII && chars[i - 2].isUppercase && prev.isUppercase && curr.isLowercase {
                    return true
                }
            }
        }
        return false
    }

    /// 判断单个 token 是否为短横线拼接代码标识（如 `in-place-ocr`）。
    private static func looksLikeKebabIdentifier(_ token: String) -> Bool {
        guard token.contains("-") else { return false }
        let parts = token.split(separator: "-")
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy {
                isASCIILatin($0) || ($0.value >= 0x30 && $0.value <= 0x39)
            }
        }
    }

    /// 将单个代码标识符按驼峰/缩写/分隔符拆成空格分隔词元。
    private static func expandSingleIdentifier(_ token: String) -> String {
        let replaced = token
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "::", with: " ")

        let chars = Array(replaced)
        var result = String()
        result.reserveCapacity(chars.count + 8)

        for i in chars.indices {
            let curr = chars[i]
            if i > 0 {
                let prev = chars[i - 1]
                let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
                if prev.isASCII && curr.isASCII {
                    // 小写/数字 → 大写：`inPlace` → `in Place`
                    if (prev.isLowercase || prev.isNumber) && curr.isUppercase {
                        result.append(" ")
                    } else if prev.isUppercase && curr.isUppercase, let next, next.isASCII && next.isLowercase {
                        // 连续大写后的词首：`OCRCanvas` → `OCR Canvas`
                        result.append(" ")
                    }
                }
            }
            result.append(curr)
        }
        return result
    }

    /// 提取包含拉丁字母的有效词元列表。
    private static func extractLatinWords(from text: String) -> [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isASCIILatin(scalar) || isExtendedLatin(scalar) {
                current.append(scalar)
            } else if !current.isEmpty {
                words.append(String(current))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(String(current))
        }
        return words
    }

    // MARK: - Unicode 脚本统计

    private struct ScriptStats {
        var hanCount = 0
        var kanaCount = 0
        var hangulCount = 0
        var asciiLatinCount = 0
        var extendedLatinCount = 0
        var cyrillicCount = 0
        var arabicCount = 0
        var thaiCount = 0
        var devanagariCount = 0

        var latinCount: Int { asciiLatinCount + extendedLatinCount }

        /// CJK 单字语义密度远高于单个字母，按 2.5 倍加权避免中英混排时被英文字符数淹没。
        private static let cjkCharWeight: Double = 2.5

        var hanWeight: Double { Double(hanCount) * Self.cjkCharWeight }
        var kanaWeight: Double { Double(kanaCount) * Self.cjkCharWeight }
        var hangulWeight: Double { Double(hangulCount) * Self.cjkCharWeight }
        var latinWeight: Double { Double(latinCount) }
        var cyrillicWeight: Double { Double(cyrillicCount) }
        var arabicWeight: Double { Double(arabicCount) }
        var thaiWeight: Double { Double(thaiCount) }
        var devanagariWeight: Double { Double(devanagariCount) }

        var totalSemanticWeight: Double {
            hanWeight + kanaWeight + hangulWeight
                + latinWeight + cyrillicWeight + arabicWeight
                + thaiWeight + devanagariWeight
        }

        init(analyzing text: String) {
            for scalar in text.unicodeScalars {
                if SourceLanguageDetector.isHan(scalar) {
                    hanCount += 1
                } else if SourceLanguageDetector.isKana(scalar) {
                    kanaCount += 1
                } else if SourceLanguageDetector.isHangul(scalar) {
                    hangulCount += 1
                } else if SourceLanguageDetector.isASCIILatin(scalar) {
                    asciiLatinCount += 1
                } else if SourceLanguageDetector.isExtendedLatin(scalar) {
                    extendedLatinCount += 1
                } else if SourceLanguageDetector.isCyrillic(scalar) {
                    cyrillicCount += 1
                } else if SourceLanguageDetector.isArabic(scalar) {
                    arabicCount += 1
                } else if SourceLanguageDetector.isThai(scalar) {
                    thaiCount += 1
                } else if SourceLanguageDetector.isDevanagari(scalar) {
                    devanagariCount += 1
                }
            }
        }
    }

    private static func isHan(_ s: Unicode.Scalar) -> Bool {
        UnicodeScriptClassifier.isHan(s)
    }

    private static func isChinesePunctuation(_ s: Unicode.Scalar) -> Bool {
        UnicodeScriptClassifier.isCJKPunctuationOrFullwidth(s)
    }

    private static func isKana(_ s: Unicode.Scalar) -> Bool {
        UnicodeScriptClassifier.isKana(s)
    }

    private static func isHangul(_ s: Unicode.Scalar) -> Bool {
        UnicodeScriptClassifier.isHangul(s)
    }

    private static func isASCIILatin(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
    }

    private static func isExtendedLatin(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        // 排除 Latin-1 区的乘号 × (0xD7) 和除号 ÷ (0xF7)
        if v == 0xD7 || v == 0xF7 { return false }
        return (0x00C0...0x024F).contains(v)
            || (0x1E00...0x1EFF).contains(v)
    }

    private static func isCyrillic(_ s: Unicode.Scalar) -> Bool {
        (0x0400...0x04FF).contains(s.value)
    }

    private static func isArabic(_ s: Unicode.Scalar) -> Bool {
        (0x0600...0x06FF).contains(s.value) || (0x0750...0x077F).contains(s.value)
    }

    private static func isThai(_ s: Unicode.Scalar) -> Bool {
        (0x0E00...0x0E7F).contains(s.value)
    }

    private static func isDevanagari(_ s: Unicode.Scalar) -> Bool {
        (0x0900...0x097F).contains(s.value)
    }
}

/// 全仓统一的 Unicode 文字体系分类器（CJK 汉字、假名、韩文与全角标点单源定义）。
public enum UnicodeScriptClassifier {

    /// CJK 统一表意文字（含扩展 A / 兼容区 / 扩展 B–G）。
    public static func isHan(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2FA1F).contains(v)
    }

    /// 日文平假名 / 片假名（含扩展与半角片假名）。
    public static func isKana(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x3040...0x309F).contains(v)
            || (0x30A0...0x30FF).contains(v)
            || (0x31F0...0x31FF).contains(v)
            || (0xFF66...0xFF9F).contains(v)
    }

    /// 韩文字母与音节。
    public static func isHangul(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0xAC00...0xD7AF).contains(v)
            || (0x1100...0x11FF).contains(v)
            || (0x3130...0x318F).contains(v)
    }

    /// CJK 标点与全角符号区。
    public static func isCJKPunctuationOrFullwidth(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v)
    }

    /// 是否属于 CJK 文字体系（汉字 / 假名 / 韩文，不含独立标点）。
    public static func isCJKScript(_ s: Unicode.Scalar) -> Bool {
        isHan(s) || isKana(s) || isHangul(s)
    }

    /// 是否属于 CJK 文字或全角标点（用于无空格拼接与宽字符字宽估算）。
    public static func isCJKOrFullwidth(_ s: Unicode.Scalar) -> Bool {
        isCJKScript(s) || isCJKPunctuationOrFullwidth(s)
    }
}
