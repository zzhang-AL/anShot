//
//  OverlayPolishAndCrashUXTests.swift
//  AnShotUITests
//
//  用户体验第三批打磨（C 组）的回归测试。
//
//  ── 这一组锁住的三类缺陷 ──────────────────────────────────────
//
//  1. 识别信息只采集不展示：`detectionTitle` / `detectionLayerName`
//     早已写入视图，但绘制路径从未读取。用户看得到候选框、看不到
//     「吸附的是谁」，只能靠猜。格式化函数因此抽成纯函数单测，
//     超长窗口标题必须截断，否则胶囊会横穿整块屏幕。
//
//  2. 触控板惯性滚动被当成新手势：一次两指轻扫的余波会让识别层级
//     连跨控件 → 窗口 → 全屏，或把线宽/笔刷连推多档。`momentumPhase`
//     非空即惯性阶段，必须在入口忽略；而真实手势（相位为空）必须放行。
//
//  3. 崩溃反馈门槛过高：崩溃日志窗口只提供「复制详情」，用户要自己
//     在几百 KB 原文里挑一段贴进 Issue。`buildIssueSummary` 把版本、
//     系统版本、报告名与脱敏摘要拼成可直接粘贴的 Markdown，
//     并对超长日志做明确截断。
//
//  ── 测试策略 ──────────────────────────────────────────────────
//
//  纯格式化/判定函数直接调用（不起窗口、不需要屏幕录制权限）；
//  滚轮惯性用例用 `CGEvent` 合成为带 `momentumPhase` 的真实 `NSEvent`，
//  与 `CaptureDiagnostics+Pin` 的滚轮合成手法一致——`NSEvent` 没有
//  公开初始化器能直接写入惯性相位，只能经由 CGEvent 字段。
//

import AppKit
import CoreGraphics
import Testing

@testable import AnShotUI

// MARK: - 辅助

/// `kCGScrollWheelEventMomentumPhase` 字段的取值来自 `CGMomentumScrollPhase`：
/// 1 = begin、2 = continue、3 = end。`NSEvent` 包装后会映射成 `.began` /
/// `.changed` / `.ended`；测试只关心「相位非空」，因此固定取 begin。
private let cgMomentumPhaseBegin: Int64 = 1

/// 合成一个带惯性相位的滚轮事件。
///
/// `NSEvent` 没有公开初始化器能直接写入 `momentumPhase`，只能先构造
/// `CGEvent` 再包装：这与 `CaptureDiagnostics+Pin` 合成滚轮事件的手法一致。
private func makeInertiaScrollEvent(delta: Int32, precise: Bool) -> NSEvent? {
    guard let cgEvent = CGEvent(
        scrollWheelEvent2Source: nil,
        units: precise ? .pixel : .line,
        wheelCount: 1,
        wheel1: delta,
        wheel2: 0,
        wheel3: 0
    ) else {
        return nil
    }
    cgEvent.setIntegerValueField(
        .scrollWheelEventMomentumPhase,
        value: cgMomentumPhaseBegin
    )
    return NSEvent(cgEvent: cgEvent)
}

// MARK: - P1-1 识别语义胶囊

@Suite("识别语义胶囊 · 文案格式化与截断")
struct DetectionBadgeTextTests {

    @Test("有标题时组合为「标题 · 层级」，不与尺寸胶囊重复像素数字")
    func includesTitleAndLayerWithoutDuplicateSize() {
        let text = OverlayView.detectionBadgeText(
            title: "Safari",
            layerName: "窗口",
            rect: CGRect(x: 0, y: 0, width: 1280, height: 800)
        )
        #expect(text == "Safari · 窗口")
    }

    @Test("无标题或标题与层级相同时去重，不留下孤立分隔符")
    func fallsBackToLayerAndDeduplicatesSameTitle() {
        let noTitle = OverlayView.detectionBadgeText(
            title: nil,
            layerName: "窗口",
            rect: CGRect(x: 0, y: 0, width: 640, height: 480)
        )
        #expect(noTitle == "窗口")

        let duplicated = OverlayView.detectionBadgeText(
            title: "窗口",
            layerName: "窗口",
            rect: CGRect(x: 0, y: 0, width: 640, height: 480)
        )
        #expect(duplicated == "窗口")
    }

    @Test("超长标题截断到 24 个字符（23 字 + 省略号）")
    func truncatesLongTitles() throws {
        let longTitle = String(repeating: "长", count: 40)
        let text = try #require(OverlayView.detectionBadgeText(
            title: longTitle,
            layerName: "窗口",
            rect: CGRect(x: 0, y: 0, width: 800, height: 600)
        ))
        let firstToken = try #require(text.split(separator: " ").first)
        let titlePart = String(firstToken)
        #expect(titlePart.count == 24, "截断后标题应为 23 个字加一个省略号，实际 \(titlePart.count)")
        #expect(titlePart.hasSuffix("…"))
        #expect(!text.contains(longTitle), "完整超长标题不得出现在胶囊文案里")
    }

    @Test("控件层展示「标题 · 控件」；完全无信息时返回 nil")
    func controlLayerFormatsCleanlyAndBlankReturnsNil() {
        #expect(
            OverlayView.detectionBadgeText(
                title: "Safari",
                layerName: "控件",
                rect: CGRect(x: 0, y: 0, width: 24, height: 24)
            ) == "Safari · 控件"
        )
        #expect(
            OverlayView.detectionBadgeText(title: nil, layerName: nil, rect: .zero) == nil,
            "没有任何语义信息时不应绘制空胶囊"
        )
        #expect(
            OverlayView.detectionBadgeText(title: "   ", layerName: "", rect: .zero) == nil,
            "纯空白标题与空层级同样视为无信息"
        )
    }
}

// MARK: - P2-2 惯性滚动过滤

@MainActor
@Suite("滚轮手势 · 惯性阶段过滤与滑块防连跳")
struct ScrollMomentumFilterTests {

    @Test("惯性阶段一律忽略；空相位代表真实手势")
    func momentumPhasesAreIgnored() {
        #expect(OverlayView.shouldIgnoreScrollEvent(momentumPhase: .began))
        #expect(OverlayView.shouldIgnoreScrollEvent(momentumPhase: .changed))
        #expect(OverlayView.shouldIgnoreScrollEvent(momentumPhase: .ended))
        #expect(
            !OverlayView.shouldIgnoreScrollEvent(momentumPhase: []),
            "手指仍在触控板上的真实滚动必须放行"
        )
    }

    @Test("滑块收到惯性滚轮事件时不跳档")
    func inertiaWheelDoesNotStepSlider() throws {
        let view = AnnotationToolbarView()
        view.tool = .rectangle
        view.style = .default

        var receivedWidths: [Double] = []
        view.onSelectLineWidth = { receivedWidths.append($0) }

        let event = try #require(
            makeInertiaScrollEvent(delta: 24, precise: true),
            "无法合成带惯性相位的滚轮事件"
        )
        // 前提：事件确实携带惯性相位。若合成本身失败，本用例会退化成
        // 「滚轮没点到滑块」的空测，必须先把这一点钉住。
        #expect(!event.momentumPhase.isEmpty, "合成事件必须处于惯性阶段")

        view.scrollWheel(with: event)
        view.scrollWheel(with: event)
        #expect(receivedWidths.isEmpty, "惯性阶段滚轮不得改变线宽，实际收到 \(receivedWidths)")
    }
}

// MARK: - P2-9 崩溃反馈摘要

@Suite("崩溃日志反馈 · Issue 摘要拼装与截断")
struct CrashIssueSummaryTests {

    @Test("摘要包含 anShot 版本、系统版本、报告名与脱敏正文")
    func summaryIncludesMetadataAndExcerpt() {
        let summary = CrashLogWindowController.buildIssueSummary(
            reportTitle: "anShot-2026-05-01-120000.ips",
            redactedDetails: """
            Exception Type: EXC_BAD_ACCESS
            Path: ~/Applications/anShot.app/Contents/MacOS/anShot
            """,
            appVersion: "0.9.3 (120)",
            osVersion: "macOS 14.5"
        )
        #expect(summary.contains("0.9.3 (120)"), "必须带 anShot 版本")
        #expect(summary.contains("macOS 14.5"), "必须带 macOS 版本")
        #expect(summary.contains("anShot-2026-05-01-120000.ips"), "必须带崩溃报告名")
        #expect(summary.contains("EXC_BAD_ACCESS"), "必须带脱敏摘要正文")
        #expect(summary.contains("~/Applications/anShot.app"), "已脱敏的家目录路径应原样保留")
    }

    @Test("超过 60 行的长日志截断到前 60 行并显式标注")
    func longDetailsAreTruncated() {
        let lines = (1 ... 120).map { "line-\($0)" }
        let summary = CrashLogWindowController.buildIssueSummary(
            reportTitle: "anShot.ips",
            redactedDetails: lines.joined(separator: "\n"),
            appVersion: "1.0 (1)",
            osVersion: "macOS 15.0"
        )
        #expect(summary.contains("line-60"), "第 60 行必须保留")
        #expect(!summary.contains("line-61"), "第 61 行起必须截断")
        #expect(summary.contains("最多 60 行"), "标题应说明摘要行数上限")
        #expect(summary.contains("前 60 行"), "截断提示应明确告知只含前 60 行")
    }

    @Test("空报告正文给出可读占位而不是空代码块")
    func emptyDetailsFallBackToPlaceholder() {
        let summary = CrashLogWindowController.buildIssueSummary(
            reportTitle: "anShot.ips",
            redactedDetails: "",
            appVersion: "1.0 (1)",
            osVersion: "macOS 15.0"
        )
        #expect(summary.contains("（报告正文为空）"))
        #expect(!summary.contains("前 60 行"), "空正文不算截断，不应出现截断提示")
    }
}
