//
//  ImageCollageComposerTests.swift
//  AnShotCoreTests
//
//  多图拼图的布局尺寸、像素落位、圆角透明与安全上限验证。
//

import CoreGraphics
import Foundation
import Testing

@testable import AnShotCore

@Suite("多图拼图合成器")
struct ImageCollageComposerTests {

    // MARK: - 边界

    @Test("空图片数组返回 nil")
    func emptyImages() {
        #expect(ImageCollageComposer.compose(images: []) == nil)
        #expect(ImageCollageComposer.compose(images: [], layout: .vertical) == nil)
    }

    @Test("非法网格列数与过窄目标宽度返回 nil")
    func invalidLayouts() {
        let image = solidImage(width: 20, height: 20, color: red)
        #expect(ImageCollageComposer.compose(
            images: [image],
            options: .init(layout: .grid(columns: 0))
        ) == nil)
        #expect(ImageCollageComposer.compose(
            images: [image],
            options: .init(layout: .grid(columns: 3), outerPadding: 10, targetWidth: 20)
        ) == nil)
    }

    @Test("非有限或超大边距/间距不会触发数值陷阱")
    func nonFinitePaddingIsSanitized() throws {
        let image = solidImage(width: 20, height: 10, color: red)
        let result = try #require(ImageCollageComposer.compose(
            images: [image],
            options: .init(
                layout: .vertical,
                outerPadding: .infinity,
                spacing: .nan
            )
        ))
        // 非有限值归零：输出应等于原图尺寸。
        #expect(result.width == 20)
        #expect(result.height == 10)
    }

    @Test("超出单边/总像素安全上限时返回 nil，不分配内存")
    func safetyLimits() {
        let tiny = solidImage(width: 1, height: 1, color: red)

        // 目标宽度超过单边上限。
        #expect(ImageCollageComposer.compose(
            images: [tiny],
            options: .init(layout: .vertical, targetWidth: 100_000)
        ) == nil)

        // 单边合法但总像素数爆炸（65000 × 65000）。
        #expect(ImageCollageComposer.compose(
            images: [tiny],
            options: .init(layout: .vertical, targetWidth: 65_000)
        ) == nil)
    }

    // MARK: - 纵拼

    @Test("纵拼：宽度取最大图宽，高度含内外边距与间距")
    func verticalLayout() throws {
        let top = solidImage(width: 100, height: 50, color: red)
        let bottom = solidImage(width: 100, height: 50, color: blueColor)

        let result = try #require(ImageCollageComposer.compose(
            images: [top, bottom],
            options: .init(
                layout: .vertical,
                outerPadding: 10,
                spacing: 6,
                backgroundColor: white
            )
        ))

        // 宽度 = 100 + 10×2；高度 = 10 + 50 + 6 + 50 + 10。
        #expect(result.width == 120)
        #expect(result.height == 126)

        let pixels = PixelBuffer(result)
        expectColor(pixels.rgb(x: 60, y: 35), (255, 0, 0), "第一张应在上方")
        expectColor(pixels.rgb(x: 60, y: 91), (0, 0, 255), "第二张应在下方")
        expectColor(pixels.rgb(x: 2, y: 2), (255, 255, 255), "外边距应为背景色")
    }

    @Test("纵拼 targetWidth：图片按内容宽度等比缩放")
    func verticalTargetWidth() throws {
        let top = solidImage(width: 100, height: 50, color: red)
        let bottom = solidImage(width: 200, height: 50, color: green)

        let result = try #require(ImageCollageComposer.compose(
            images: [top, bottom],
            options: .init(
                layout: .vertical,
                outerPadding: 10,
                spacing: 6,
                targetWidth: 220
            )
        ))

        // 内容宽 200：第一张 100×50 → 200×100；第二张 200×50 → 200×50。
        #expect(result.width == 220)
        #expect(result.height == 10 + 100 + 6 + 50 + 10)
    }

    // MARK: - 横拼

    @Test("横拼：统一内容高度，宽度按各自宽高比缩放")
    func horizontalLayout() throws {
        let first = solidImage(width: 100, height: 50, color: red)
        let second = solidImage(width: 40, height: 80, color: green)

        let result = try #require(ImageCollageComposer.compose(
            images: [first, second],
            options: .init(layout: .horizontal, outerPadding: 10, spacing: 5)
        ))

        // 统一高度 80：第一张宽 160，第二张宽 40。
        #expect(result.width == 10 + 160 + 5 + 40 + 10)
        #expect(result.height == 10 + 80 + 10)

        let pixels = PixelBuffer(result)
        expectColor(pixels.rgb(x: 90, y: 50), (255, 0, 0), "第一张应在左侧")
        expectColor(pixels.rgb(x: 195, y: 50), (0, 255, 0), "第二张应在右侧")
    }

    @Test("横拼 targetWidth：整体等比缩放")
    func horizontalTargetWidth() throws {
        let first = solidImage(width: 100, height: 50, color: red)
        let second = solidImage(width: 40, height: 80, color: green)

        let result = try #require(ImageCollageComposer.compose(
            images: [first, second],
            options: .init(
                layout: .horizontal,
                outerPadding: 10,
                spacing: 5,
                targetWidth: 450
            )
        ))

        #expect(result.width == 450)
        #expect(result.height == 188)
    }

    // MARK: - 网格

    @Test("网格 2 列：两张一行、第三张第二行左侧，空槽透明")
    func gridLayout() throws {
        let redImage = solidImage(width: 80, height: 40, color: red)
        let greenImage = solidImage(width: 80, height: 40, color: green)
        let blueImage = solidImage(width: 80, height: 40, color: blueColor)

        let result = try #require(ImageCollageComposer.compose(
            images: [redImage, greenImage, blueImage],
            options: .init(
                layout: .grid(columns: 2),
                outerPadding: 5,
                spacing: 10
            )
        ))

        // 自然宽度 = 80×2 + 10 + 5×2 = 180；高度 = 5 + 40 + 10 + 40 + 5 = 100。
        #expect(result.width == 180)
        #expect(result.height == 100)

        let pixels = PixelBuffer(result)
        expectColor(pixels.rgb(x: 45, y: 25), (255, 0, 0), "左上")
        expectColor(pixels.rgb(x: 135, y: 25), (0, 255, 0), "右上")
        expectColor(pixels.rgb(x: 45, y: 75), (0, 0, 255), "左下")
        #expect(pixels.rgba(x: 135, y: 75).a == 0, "右下空槽应透明")
    }

    @Test("网格背景色填充空槽")
    func gridBackgroundColor() throws {
        let image = solidImage(width: 80, height: 40, color: red)
        let result = try #require(ImageCollageComposer.compose(
            images: [image],
            options: .init(
                layout: .grid(columns: 2),
                outerPadding: 5,
                spacing: 10,
                backgroundColor: white
            )
        ))
        let pixels = PixelBuffer(result)
        #expect(pixels.rgba(x: 135, y: 25).a == 255)
        expectColor(pixels.rgb(x: 135, y: 25), (255, 255, 255), "空槽应填背景色")
    }

    @Test("aspectFit 留白与 aspectFill 裁切填充行为不同")
    func gridFillModes() throws {
        // 宽图让单元格高度被另一张高图撑大，从而产生真正的 fit/fill 差异：
        // 宽图在 100×200 单元格里按 fit 只有 100×50（上下留白），
        // 按 fill 则放大到 400×200 并横向裁切，角落被填满。
        let wide = solidImage(width: 40, height: 20, color: red)
        let tall = solidImage(width: 20, height: 40, color: green)
        let images = [wide, tall]

        let fit = try #require(ImageCollageComposer.compose(
            images: images,
            options: .init(
                layout: .grid(columns: 1),
                outerPadding: 5,
                spacing: 1,
                targetWidth: 110,
                fillMode: .aspectFit
            )
        ))
        let fill = try #require(ImageCollageComposer.compose(
            images: images,
            options: .init(
                layout: .grid(columns: 1),
                outerPadding: 5,
                spacing: 1,
                targetWidth: 110,
                fillMode: .aspectFill
            )
        ))

        // 单元格 100×200；总高 = 5 + 200 + 1 + 200 + 5。
        #expect(fit.width == 110)
        #expect(fit.height == 411)
        #expect(fill.width == 110)
        #expect(fill.height == 411)

        let fitPixels = PixelBuffer(fit)
        let fillPixels = PixelBuffer(fill)
        // 第一格左上角：fit 上下留白（透明）；fill 被图片撑满（不透明）。
        #expect(fitPixels.rgba(x: 10, y: 10).a == 0, "aspectFit 角落应留白")
        #expect(fillPixels.rgba(x: 10, y: 10).a == 255, "aspectFill 角落应被图片填满")
        expectColor(fitPixels.rgb(x: 55, y: 105), (255, 0, 0), "aspectFit 第一格中心应为红色")
        expectColor(fillPixels.rgb(x: 55, y: 105), (255, 0, 0), "aspectFill 第一格中心应为红色")
    }

    @Test("网格布局幂等：重复合成尺寸与像素一致")
    func gridIsDeterministic() throws {
        let images = [
            solidImage(width: 30, height: 20, color: red),
            solidImage(width: 20, height: 30, color: green),
            solidImage(width: 50, height: 10, color: blueColor),
        ]
        let options = ImageCollageComposer.Options(
            layout: .grid(columns: 2),
            outerPadding: 4,
            spacing: 3,
            targetWidth: 200,
            fillMode: .aspectFit
        )
        let first = try #require(ImageCollageComposer.compose(images: images, options: options))
        let second = try #require(ImageCollageComposer.compose(images: images, options: options))

        #expect(first.width == second.width)
        #expect(first.height == second.height)

        let firstPixels = PixelBuffer(first)
        let secondPixels = PixelBuffer(second)
        #expect(firstPixels.bytes == secondPixels.bytes)
    }

    // MARK: - 圆角

    @Test("拼图项圆角：四角透明、中心不透明")
    func itemCornerRadius() throws {
        let image = solidImage(width: 100, height: 100, color: red)
        let result = try #require(ImageCollageComposer.compose(
            images: [image],
            options: .init(itemCornerRadius: 24)
        ))

        #expect(result.width == 100)
        #expect(result.height == 100)

        let pixels = PixelBuffer(result)
        #expect(pixels.rgba(x: 0, y: 0).a == 0)
        #expect(pixels.rgba(x: 99, y: 0).a == 0)
        #expect(pixels.rgba(x: 0, y: 99).a == 0)
        #expect(pixels.rgba(x: 99, y: 99).a == 0)
        #expect(pixels.rgba(x: 50, y: 50).a == 255)
    }
}
