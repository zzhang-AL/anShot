//
//  InPlaceOCRLayoutTests.swift
//  AnShotCoreTests
//
//  原位 OCR 排版几何、背景采样、命中测试与跨块划词的验证。
//

import CoreGraphics
import Foundation
import Testing

@testable import AnShotCore

@Suite("原位 OCR 排版引擎")
struct InPlaceOCRLayoutTests {

    // MARK: - 造数据

    private func line(
        _ text: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        confidence: Double = 0.99
    ) -> OCRTextLine {
        OCRTextLine(
            text: text,
            candidates: [text],
            confidence: confidence,
            boundingBox: rect(x, y, width, height)
        )
    }

    private func block(
        text: String,
        id: UUID = UUID(),
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        orientation: InPlaceTextOrientation = .horizontal
    ) -> InPlaceTextOverlayBlock {
        InPlaceTextOverlayBlock(
            id: id,
            sourceText: text,
            translatedText: nil,
            pixelRect: rect(x, y, width, height),
            orientation: orientation,
            fontSize: 16,
            needsReflow: false,
            backgroundColor: white,
            foregroundColor: InPlaceOCRLayoutEngine.darkCharcoal
        )
    }

    // MARK: - 构建与背景采样

    @Test("浅色背景：环带采样得到原背景色，文字色选深炭灰")
    func samplesLightBackground() throws {
        // 浅蓝底 + 文字框内部铺一块深色“文字”，验证采样只吃框外环带。
        let paleBlue = RGBAColor(r: 0.84, g: 0.91, b: 1.0, a: 1)
        let image = regionedImage(
            width: 240,
            height: 120,
            background: paleBlue,
            regions: [(x: 42, y: 32, width: 156, height: 20, color: InPlaceOCRLayoutEngine.darkCharcoal)]
        )

        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("Hello world", x: 40, y: 30, width: 160, height: 24)],
            image: image,
            imagePixelSize: PixelSize(width: 240, height: 120)
        )

        #expect(blocks.count == 1)
        let overlay = try #require(blocks.first)
        #expect(overlay.sourceText == "Hello world")
        #expect(overlay.orientation == .horizontal)
        #expect(overlay.backgroundColor.a == 1)
        #expect(abs(overlay.backgroundColor.r - paleBlue.r) < 0.02, "背景红通道应接近浅蓝底")
        #expect(abs(overlay.backgroundColor.g - paleBlue.g) < 0.02, "背景绿通道应接近浅蓝底")
        #expect(abs(overlay.backgroundColor.b - paleBlue.b) < 0.02, "背景蓝通道应接近浅蓝底")
        #expect(overlay.foregroundColor == InPlaceOCRLayoutEngine.darkCharcoal)
        #expect(overlay.fontSize > 16.0 && overlay.fontSize < 18.0)
    }

    @Test("深色背景：文字色自动切换为柔白，且对比度高于 4.5")
    func samplesDarkBackground() throws {
        let dark = RGBAColor(r: 0.09, g: 0.10, b: 0.12, a: 1)
        let image = solidImage(width: 200, height: 100, color: dark)

        let overlay = try #require(
            InPlaceOCRLayoutEngine.buildBlocks(
                from: [line("深色背景文字", x: 20, y: 20, width: 160, height: 30)],
                image: image,
                imagePixelSize: PixelSize(width: 200, height: 100)
            ).first
        )

        #expect(overlay.foregroundColor == InPlaceOCRLayoutEngine.softWhite)
        #expect(abs(overlay.backgroundColor.r - dark.r) < 0.02)
        let ratio = InPlaceOCRLayoutEngine.contrastRatio(
            between: overlay.foregroundColor,
            and: overlay.backgroundColor
        )
        #expect(ratio >= 4.5, "自动选择的文字色应满足 WCAG AA 正文对比度，实测 \(ratio)")
    }

    @Test("文字框贴满图像边缘时退回框内边框环采样")
    func samplesInnerRingWhenTouchingEdges() throws {
        // 文本框覆盖整图，框外没有像素可采，必须走框内边框环兜底。
        let background = RGBAColor(r: 0.2, g: 0.6, b: 0.4, a: 1)
        let image = solidImage(width: 100, height: 100, color: background)
        let overlay = try #require(
            InPlaceOCRLayoutEngine.buildBlocks(
                from: [line("Edge", x: 0, y: 0, width: 100, height: 100)],
                image: image,
                imagePixelSize: PixelSize(width: 100, height: 100)
            ).first
        )
        #expect(abs(overlay.backgroundColor.r - background.r) < 0.02)
        #expect(abs(overlay.backgroundColor.g - background.g) < 0.02)
        #expect(abs(overlay.backgroundColor.b - background.b) < 0.02)
    }

    @Test("无源图时使用兜底近白底色")
    func fallbackWithoutImage() throws {
        let overlay = try #require(
            InPlaceOCRLayoutEngine.buildBlocks(
                from: [line("Fallback", x: 0, y: 0, width: 100, height: 20)],
                image: nil,
                imagePixelSize: PixelSize(width: 100, height: 20)
            ).first
        )
        #expect(overlay.backgroundColor == InPlaceOCRLayoutEngine.fallbackBackground)
        #expect(overlay.foregroundColor == InPlaceOCRLayoutEngine.darkCharcoal)
    }

    @Test("图像尺寸缺失时回退到源图实际尺寸")
    func fallsBackToImageSize() {
        let image = solidImage(width: 80, height: 40, color: white)
        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("Hi", x: 0, y: 0, width: 80, height: 40)],
            image: image,
            imagePixelSize: .zero
        )
        #expect(blocks.count == 1)
        #expect(blocks[0].pixelRect.size.width == 80)
        #expect(blocks[0].pixelRect.size.height == 40)
    }

    // MARK: - 排版方向与字号

    @Test("高瘦多字符框判为竖排，宽扁框判为横排，单字符永远横排")
    func orientationDetection() {
        let tall = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("垂直文本", x: 10, y: 10, width: 20, height: 120)],
            image: nil,
            imagePixelSize: PixelSize(width: 200, height: 200)
        )
        #expect(tall.first?.orientation == .vertical)
        // 竖排字号按列宽 86%：20 × 0.86 = 17.2。
        #expect(abs((tall.first?.fontSize ?? 0) - 17.2) < 0.001)

        let wide = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("horizontal text", x: 10, y: 10, width: 160, height: 20)],
            image: nil,
            imagePixelSize: PixelSize(width: 200, height: 200)
        )
        #expect(wide.first?.orientation == .horizontal)

        let singleTall = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("字", x: 10, y: 10, width: 20, height: 60)],
            image: nil,
            imagePixelSize: PixelSize(width: 200, height: 200)
        )
        #expect(singleTall.first?.orientation == .horizontal)
    }

    @Test("推荐字号被夹在 8...256 之间")
    func fontSizeClamping() {
        let tiny = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("tiny", x: 0, y: 0, width: 40, height: 4)],
            image: nil,
            imagePixelSize: PixelSize(width: 100, height: 100)
        )
        #expect(tiny.first?.fontSize == InPlaceOCRLayoutEngine.minimumFontSize)

        let huge = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("huge", x: 0, y: 0, width: 4000, height: 4000)],
            image: nil,
            imagePixelSize: PixelSize(width: 5000, height: 5000)
        )
        #expect(huge.first?.fontSize == InPlaceOCRLayoutEngine.maximumFontSize)
    }

    // MARK: - 译文与重排

    @Test("译文按下标对齐，缺失/空串按无译文处理")
    func translationMapping() throws {
        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: [
                line("one", x: 0, y: 0, width: 100, height: 20),
                line("two", x: 0, y: 30, width: 100, height: 20),
                line("three", x: 0, y: 60, width: 100, height: 20),
            ],
            translations: ["一", "   ", "三"],
            image: nil,
            imagePixelSize: PixelSize(width: 200, height: 200)
        )
        #expect(blocks.count == 3)
        #expect(blocks[0].translatedText == "一")
        #expect(blocks[1].translatedText == nil)
        #expect(blocks[2].translatedText == "三")

        // 译文数组比行数组短时，越界行按无译文处理。
        let short = InPlaceOCRLayoutEngine.buildBlocks(
            from: [
                line("a", x: 0, y: 0, width: 100, height: 20),
                line("b", x: 0, y: 30, width: 100, height: 20),
            ],
            translations: ["甲"],
            image: nil,
            imagePixelSize: PixelSize(width: 200, height: 200)
        )
        #expect(short[0].translatedText == "甲")
        #expect(short[1].translatedText == nil)
    }

    @Test("译文过长或含显式换行时标记需要重排")
    func reflowDetection() throws {
        let longTranslation = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("Short", x: 0, y: 0, width: 100, height: 20)],
            translations: ["这是一个非常长的中文译文需要换行"],
            image: nil,
            imagePixelSize: PixelSize(width: 300, height: 100)
        )
        #expect(longTranslation.first?.needsReflow == true)

        let shortTranslation = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("Hello", x: 0, y: 0, width: 200, height: 20)],
            translations: ["Hi"],
            image: nil,
            imagePixelSize: PixelSize(width: 300, height: 100)
        )
        #expect(shortTranslation.first?.needsReflow == false)

        let explicitBreak = InPlaceOCRLayoutEngine.buildBlocks(
            from: [line("A", x: 0, y: 0, width: 200, height: 20)],
            translations: ["line1\nline2"],
            image: nil,
            imagePixelSize: PixelSize(width: 300, height: 100)
        )
        #expect(explicitBreak.first?.needsReflow == true)
    }

    // MARK: - 边界

    @Test("越界矩形被夹进图像，完全在外的行被跳过")
    func clipping() {
        let blocks = InPlaceOCRLayoutEngine.buildBlocks(
            from: [
                line("clipped", x: -10, y: -10, width: 50, height: 40),
                line("outside", x: 200, y: 200, width: 30, height: 10),
                line("", x: 0, y: 0, width: 50, height: 20),
            ],
            image: nil,
            imagePixelSize: PixelSize(width: 100, height: 100)
        )
        #expect(blocks.count == 1)
        #expect(blocks[0].pixelRect.origin.x == 0)
        #expect(blocks[0].pixelRect.origin.y == 0)
        #expect(blocks[0].pixelRect.size.width == 40)
        #expect(blocks[0].pixelRect.size.height == 30)
    }

    @Test("空行数组返回空块数组；无参照尺寸也返回空")
    func emptyInputs() {
        #expect(
            InPlaceOCRLayoutEngine.buildBlocks(
                from: [],
                image: nil,
                imagePixelSize: PixelSize(width: 100, height: 100)
            ).isEmpty
        )
        #expect(
            InPlaceOCRLayoutEngine.buildBlocks(
                from: [line("x", x: 0, y: 0, width: 10, height: 10)],
                image: nil,
                imagePixelSize: .zero
            ).isEmpty
        )
    }

    // MARK: - 命中测试

    @Test("命中测试返回包含点的块下标，空白处返回 nil")
    func hitTest() {
        let blocks = [
            block(text: "A", x: 10, y: 10, width: 50, height: 20),
            block(text: "B", x: 10, y: 40, width: 50, height: 20),
        ]
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 20, y: 15), in: blocks) == 0)
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 20, y: 45), in: blocks) == 1)
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 90, y: 90), in: blocks) == nil)
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 10, y: 10), in: blocks) == 0)
    }

    // MARK: - 划词

    @Test("同块内按水平位置做字符级选取，反向拖拽结果一致")
    func selectionWithinBlock() {
        let blocks = [block(text: "HelloWorld", x: 0, y: 0, width: 100, height: 20)]

        let suffix = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 50, y: 10),
            to: PixelPoint(x: 100, y: 10),
            in: blocks,
            preferTranslation: false
        )
        #expect(suffix == "World")

        let reversed = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 100, y: 10),
            to: PixelPoint(x: 50, y: 10),
            in: blocks,
            preferTranslation: false
        )
        #expect(reversed == "World")

        let full = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 0, y: 10),
            to: PixelPoint(x: 100, y: 10),
            in: blocks,
            preferTranslation: false
        )
        #expect(full == "HelloWorld")
    }

    @Test("同块内优先取译文并按译文长度计算偏移")
    func selectionPrefersTranslation() {
        let overlay = InPlaceTextOverlayBlock(
            sourceText: "HelloWorld",
            translatedText: "你好世界",
            pixelRect: rect(0, 0, 100, 20),
            orientation: .horizontal,
            fontSize: 16,
            needsReflow: false,
            backgroundColor: white,
            foregroundColor: InPlaceOCRLayoutEngine.darkCharcoal
        )
        let selected = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 50, y: 10),
            to: PixelPoint(x: 100, y: 10),
            in: [overlay],
            preferTranslation: true
        )
        #expect(selected == "世界")

        let source = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 50, y: 10),
            to: PixelPoint(x: 100, y: 10),
            in: [overlay],
            preferTranslation: false
        )
        #expect(source == "World")
    }

    @Test("跨块按阅读顺序提取，与数组顺序无关")
    func selectionAcrossBlocksInReadingOrder() {
        // 故意把数组顺序打乱为 C、A、B。
        let a = block(text: "First", x: 0, y: 0, width: 100, height: 20)
        let b = block(text: "Second", x: 0, y: 30, width: 100, height: 20)
        let c = block(text: "Third", x: 0, y: 60, width: 100, height: 20)
        let scrambled = [c, a, b]

        let full = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 0, y: 10),
            to: PixelPoint(x: 100, y: 70),
            in: scrambled,
            preferTranslation: false
        )
        #expect(full == "First\nSecond\nThird")

        // 起点落在 A 的中部（x=50 → 5 个字符的 2.5 向上取整为 3，后缀 "st"）。
        let partial = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 50, y: 10),
            to: PixelPoint(x: 100, y: 70),
            in: scrambled,
            preferTranslation: false
        )
        #expect(partial == "st\nSecond\nThird")
    }

    @Test("同一行的多个块先左后右，不按数组顺序")
    func selectionSameRowLeftToRight() {
        let left = block(text: "LEFT", x: 0, y: 0, width: 80, height: 20)
        let right = block(text: "RIGHT", x: 120, y: 0, width: 80, height: 20)
        let selected = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 0, y: 10),
            to: PixelPoint(x: 200, y: 10),
            in: [right, left],
            preferTranslation: false
        )
        #expect(selected == "LEFT\nRIGHT")
    }

    @Test("端点在空白处时吸附到最近文本块")
    func selectionSnapsToNearestBlock() {
        let blocks = [
            block(text: "AAAA", x: 0, y: 0, width: 100, height: 20),
            block(text: "BBBB", x: 0, y: 100, width: 100, height: 20),
        ]
        let selected = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 50, y: 25),
            to: PixelPoint(x: 50, y: 95),
            in: blocks,
            preferTranslation: false
        )
        // 起点吸附第一块 x=50% → 偏移 2 → "AA"；终点吸附第二块 → "BB"。
        #expect(selected == "AA\nBB")
    }

    @Test("竖直排版按 y 位置计算字符偏移")
    func selectionVerticalOrientation() {
        let vertical = block(
            text: "上下左右",
            x: 0,
            y: 0,
            width: 20,
            height: 100,
            orientation: .vertical
        )
        let selected = InPlaceOCRLayoutEngine.selectedText(
            from: PixelPoint(x: 10, y: 50),
            to: PixelPoint(x: 10, y: 100),
            in: [vertical],
            preferTranslation: false
        )
        #expect(selected == "左右")
    }

    @Test("空块数组返回空字符串")
    func selectionEmptyBlocks() {
        #expect(
            InPlaceOCRLayoutEngine.selectedText(
                from: .zero,
                to: .zero,
                in: [],
                preferTranslation: true
            ).isEmpty
        )
    }

    @Test("选区高亮片段与复制文字严格按字符边界对齐，支持容差命中与全选锚点")
    func highlightSegmentsAndFullSelectionAnchors() throws {
        let a = block(text: "Hello", x: 0, y: 0, width: 100, height: 24)
        let b = block(text: "World", x: 0, y: 40, width: 100, height: 24)
        let blocks = [a, b]

        // 同块内部分选中：x=40 → 偏移 2 → "llo"（比例 0.4...1.0）
        let segments = InPlaceOCRLayoutEngine.selectionHighlightSegments(
            from: PixelPoint(x: 40, y: 12),
            to: PixelPoint(x: 100, y: 12),
            in: blocks,
            preferTranslation: false
        )
        #expect(segments.count == 1)
        #expect(segments[0].blockIndex == 0)
        #expect(abs(segments[0].startFraction - 0.4) < 0.001)
        #expect(abs(segments[0].endFraction - 1.0) < 0.001)

        // 容差命中：框外 4px 仍命中第一块，超过 6px 返回 nil
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 50, y: 28), in: blocks, tolerance: 6) == 0)
        #expect(InPlaceOCRLayoutEngine.hitTest(pixelPoint: PixelPoint(x: 50, y: 32), in: blocks, tolerance: 4) == nil)

        // 双击单块与全选锚点
        let single = try #require(InPlaceOCRLayoutEngine.fullSelectionAnchors(forBlockAt: 1, in: blocks))
        #expect(
            InPlaceOCRLayoutEngine.selectedText(
                from: single.start,
                to: single.end,
                in: blocks,
                preferTranslation: false
            ) == "World"
        )
        let all = try #require(InPlaceOCRLayoutEngine.fullSelectionAnchors(in: blocks))
        #expect(
            InPlaceOCRLayoutEngine.selectedText(
                from: all.start,
                to: all.end,
                in: blocks,
                preferTranslation: false
            ) == "Hello\nWorld"
        )
    }

    // MARK: - 颜色与持久化

    @Test("WCAG 相对亮度与对比度符合标准极值")
    func wcagBasics() {
        #expect(abs(InPlaceOCRLayoutEngine.relativeLuminance(of: black)) < 1e-9)
        #expect(abs(InPlaceOCRLayoutEngine.relativeLuminance(of: white) - 1) < 1e-9)
        let ratio = InPlaceOCRLayoutEngine.contrastRatio(between: black, and: white)
        #expect(abs(ratio - 21) < 0.01)
    }

    @Test("覆盖块 Codable 往返后完全相等")
    func blockCodableRoundTrip() throws {
        let original = InPlaceTextOverlayBlock(
            sourceText: "source",
            translatedText: "译文",
            pixelRect: rect(12, 24, 100, 20),
            orientation: .horizontal,
            fontSize: 17.5,
            needsReflow: true,
            backgroundColor: RGBAColor(r: 0.8, g: 0.9, b: 1, a: 1),
            foregroundColor: InPlaceOCRLayoutEngine.darkCharcoal
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(InPlaceTextOverlayBlock.self, from: data)
        #expect(decoded == original)
    }
}
