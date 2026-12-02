//
//  ImageStudioTests.swift
//  AnShotUITests
//
//  轻量图片工作室（P1 · Wave 2）的核心行为与生命周期测试。
//
//  ── 覆盖范围 ─────────────────────────────────────────────────
//
//  1. 素材增删 / 调序 / 清空与悬空索引的边界安全；
//  2. 参数更新触发防抖异步预览，且产出合法 `CGImage`；
//  3. 长截图预览受尺寸上限约束，全分辨率合成保持原始布局；
//  4. PDF 合并导出产出有效 `%PDF-` 文件，页数与素材数一致；
//  5. 空态下复制 / 导出 / 全分辨率合成全部安全拒绝，不落半截文件；
//  6. 窗口控制器延迟建窗、关闭回调只触发一次、释放后 weak 归零。
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import AnShotCapture
@testable import AnShotCore
@testable import AnShotUI

@Suite("图片工作室", .serialized)
@MainActor
struct ImageStudioTests {

    // MARK: - 素材管理

    @Test("素材：添加、调序、删除与清空")
    func itemManagement() throws {
        let model = ImageStudioViewModel(previewDebounceMilliseconds: 0)
        let first = try makeImage(width: 120, height: 80, tint: (0.9, 0.3, 0.2))
        let second = try makeImage(width: 120, height: 60, tint: (0.2, 0.5, 0.9))

        #expect(model.addImages([first, second]) == 2)
        #expect(model.items.count == 2)
        #expect(model.items[0].displayName == "图片 1")
        #expect(model.items[1].displayName == "图片 2")
        #expect(model.items[0].pixelWidth == 120)
        #expect(model.items[0].pixelHeight == 80)
        #expect(model.items[0].thumbnail.width <= ImageStudioViewModel.thumbnailMaxPixelSize)
        #expect(model.items[0].thumbnail.height <= ImageStudioViewModel.thumbnailMaxPixelSize)

        let firstID = model.items[0].id
        let secondID = model.items[1].id
        #expect(model.moveItem(id: firstID, by: 1))
        #expect(model.items.map(\.id) == [secondID, firstID])
        #expect(model.index(ofItem: firstID) == 1)

        // 往前移动越界时被收敛到 0，而不是崩溃或静默错位。
        #expect(model.moveItem(from: 1, to: -5))
        #expect(model.items.first?.id == firstID)

        model.removeItem(id: firstID)
        #expect(model.items.count == 1)
        #expect(model.items.first?.id == secondID)

        // 越界删除安全忽略。
        model.removeItem(at: 9)
        #expect(model.items.count == 1)

        model.clearItems()
        #expect(model.items.isEmpty)
        #expect(model.index(ofItem: secondID) == nil)
    }

    @Test("素材：从磁盘导入 PNG，坏路径安全跳过")
    func importImageFromDisk() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let image = try makeImage(width: 360, height: 240, tint: (0.3, 0.7, 0.4))
        let fileURL = directory.appendingPathComponent("sample-360x240.png")
        try Exporter.writePNG(image, to: fileURL)

        let model = ImageStudioViewModel(previewDebounceMilliseconds: 0)
        #expect(model.addImageURLs([fileURL]) == 1)

        let item = try #require(model.items.first)
        #expect(item.displayName == "sample-360x240.png")
        #expect(item.pixelWidth == 360)
        #expect(item.pixelHeight == 240)
        #expect(item.thumbnail.width <= ImageStudioViewModel.thumbnailMaxPixelSize)

        // 不存在的文件不产生空素材。
        let missing = directory.appendingPathComponent("missing.png")
        #expect(model.addImageURLs([missing]) == 0)
        #expect(model.items.count == 1)
    }

    // MARK: - 异步预览

    @Test("拼图参数更新触发异步预览并产出合法位图")
    func previewComposition() async throws {
        let model = ImageStudioViewModel(previewDebounceMilliseconds: 5)
        let images = [
            try makeImage(width: 320, height: 200, tint: (0.8, 0.2, 0.2)),
            try makeImage(width: 320, height: 240, tint: (0.2, 0.2, 0.8)),
        ]
        #expect(model.addImages(images) == 2)

        await model.waitForPendingPreview()
        #expect(!model.isComposingPreview)
        let vertical = try #require(model.previewImage)
        #expect(vertical.width > 0)
        #expect(vertical.height > 0)
        #expect(vertical.height > vertical.width, "纵向拼接应产生竖长画布")
        #expect(vertical.colorSpace != nil)

        model.updateLayoutPreset(.horizontal)
        await model.waitForPendingPreview()
        let horizontal = try #require(model.previewImage)
        #expect(horizontal.width > horizontal.height, "横向拼接应产生横长画布")

        model.updateLayoutPreset(.twoColumns)
        model.updateSpacing(0)
        await model.waitForPendingPreview()
        let grid = try #require(model.previewImage)
        // 2 列 × 320px 单元格 + 24px 外边距两侧：688 宽；
        // 单元格高取两张图按 320px 宽缩放后的最大值 240，加外边距共 288。
        #expect(grid.width == 688)
        #expect(grid.height == 288)

        model.updateBackground(.charcoal)
        await model.waitForPendingPreview()
        #expect(model.previewImage != nil)
    }

    @Test("连续参数变化只落最后一个预览（防抖 + 取消旧任务）")
    func previewUsesLatestParameters() async throws {
        let model = ImageStudioViewModel(previewDebounceMilliseconds: 25)
        let images = [
            try makeImage(width: 400, height: 300),
            try makeImage(width: 400, height: 300),
        ]
        #expect(model.addImages(images) == 2)

        // 三次连续变化都应被防抖合并，最终布局必须是「2 列、间距 0」。
        model.updateLayoutPreset(.horizontal)
        model.updateLayoutPreset(.vertical)
        model.updateLayoutPreset(.twoColumns)
        model.updateSpacing(0)

        await model.waitForPendingPreview()
        let preview = try #require(model.previewImage)
        #expect(preview.width == 848)
        #expect(preview.height == 348)
        #expect(model.layoutPreset == .twoColumns)
        #expect(model.spacing == 0)
    }

    @Test("长截图纵拼的预览尺寸受上限约束")
    func tallPreviewIsBounded() async throws {
        let model = ImageStudioViewModel(previewDebounceMilliseconds: 0)
        let tall = try makeImage(width: 400, height: 6000, tint: (0.4, 0.6, 0.2))
        #expect(model.addImages([tall, tall]) == 2)

        await model.waitForPendingPreview()
        let preview = try #require(model.previewImage)
        #expect(preview.width <= ImageStudioViewModel.previewMaxWidth)
        // 允许 1px 取整误差；核心约束是「不按原始 12000+ 像素高度合成」。
        #expect(preview.height <= ImageStudioViewModel.previewMaxHeight + 2)
    }

    @Test("全分辨率合成保持原始布局尺寸")
    func fullResolutionComposition() async throws {
        let model = ImageStudioViewModel(previewDebounceMilliseconds: 0)
        let images = [
            try makeImage(width: 400, height: 300),
            try makeImage(width: 400, height: 300),
        ]
        #expect(model.addImages(images) == 2)

        let full = try #require(await model.composeFullResolutionCollage())
        // 外边距 24 × 2 + 内容宽 400；高度为两张 300 + 间距 8 + 外边距 48。
        #expect(full.width == 448)
        #expect(full.height == 656)
    }

    // MARK: - 空态安全

    @Test("空态安全拒绝：不合成、不复制、不导出")
    func emptyWorkspaceRejectsSafely() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = ImageStudioViewModel(initialMode: .mergePDF, previewDebounceMilliseconds: 0)
        #expect(!model.hasItems)
        await model.waitForPendingPreview()
        #expect(model.previewImage == nil)

        let composed = await model.composeFullResolutionCollage()
        #expect(composed == nil)

        let encoded = await model.encodeCollage(format: .png)
        #expect(encoded == nil)

        model.setMode(.collage)
        let copied = await model.copyCollageToPasteboard()
        #expect(!copied, "空态绝不能改写系统剪贴板")

        model.setMode(.mergePDF)
        let pdfURL = directory.appendingPathComponent("empty.pdf")
        let exported = await model.exportPDF(to: pdfURL)
        #expect(!exported)
        #expect(!FileManager.default.fileExists(atPath: pdfURL.path), "失败时不得留下半截文件")
    }

    // MARK: - PDF 合并

    @Test("合并 PDF：%PDF- 头、页数匹配、按原图模式页面尺寸正确")
    func pdfExportMatchesItemCount() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = ImageStudioViewModel(initialMode: .mergePDF, previewDebounceMilliseconds: 0)
        let images = [
            try makeImage(width: 300, height: 200, tint: (0.9, 0.4, 0.3)),
            try makeImage(width: 200, height: 300, tint: (0.3, 0.7, 0.9)),
            try makeImage(width: 400, height: 150, tint: (0.5, 0.8, 0.4)),
        ]
        #expect(model.addImages(images) == 3)
        #expect(model.itemCount == 3)

        // 合并模式下预览是「第一张的页面模拟」，同样必须产出合法位图。
        await model.waitForPendingPreview()
        #expect(model.previewImage != nil)

        let pdfURL = directory.appendingPathComponent("merged.pdf")
        let exported = await model.exportPDF(to: pdfURL)
        #expect(exported)

        let data = try Data(contentsOf: pdfURL)
        #expect(data.starts(with: Data("%PDF-".utf8)))

        let provider = try #require(CGDataProvider(data: data as CFData))
        let document = try #require(CGPDFDocument(provider))
        #expect(document.numberOfPages == 3, "一张图一页，页数必须与素材数一致")

        // 默认「按原图」+ 18pt 页边距 + 144 DPI：
        // 300×200 px → 150×100 pt，页面 186×136 pt。
        let firstPage = try #require(document.page(at: 1))
        let mediaBox = firstPage.getBoxRect(.mediaBox)
        #expect(abs(mediaBox.width - 186) < 0.5)
        #expect(abs(mediaBox.height - 136) < 0.5)
    }

    @Test("合并 PDF：A4 横向模式固定页面尺寸")
    func pdfExportA4Landscape() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = ImageStudioViewModel(initialMode: .mergePDF, previewDebounceMilliseconds: 0)
        #expect(model.addImages([try makeImage(width: 320, height: 240)]) == 1)
        model.updatePDFPageMode(.a4Landscape)
        model.updatePDFMargin(24)
        model.updatePDFQuality(.light)

        let pdfURL = directory.appendingPathComponent("a4-landscape.pdf")
        let exported = await model.exportPDF(to: pdfURL)
        #expect(exported)

        let data = try Data(contentsOf: pdfURL)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let document = try #require(CGPDFDocument(provider))
        #expect(document.numberOfPages == 1)

        let page = try #require(document.page(at: 1))
        let mediaBox = page.getBoxRect(.mediaBox)
        #expect(abs(mediaBox.width - PDFMergeExporter.a4LandscapeSize.width) < 1)
        #expect(abs(mediaBox.height - PDFMergeExporter.a4LandscapeSize.height) < 1)
    }

    // MARK: - 窗口生命周期

    @Test("窗口延迟创建：init 不建窗，show 后才出现")
    func windowIsCreatedLazily() throws {
        _ = NSApplication.shared
        let image = try makeImage(width: 240, height: 160)
        let controller = ImageStudioWindowController(
            initialMode: .mergePDF,
            initialImages: [image]
        )
        defer { controller.discard() }

        #expect(controller.window == nil, "构造阶段不得创建窗口，维持空闲期零窗口")
        controller.show()
        #expect(controller.window != nil)
        #expect(controller.window?.title == "图片工作室")
        #expect(controller.window?.isVisible == true)
    }

    @Test("窗口关闭：onClose 只回调一次，释放后 weak 归零")
    func controllerReleasesAfterDiscard() async throws {
        _ = NSApplication.shared
        let image = try makeImage(width: 240, height: 160)

        weak var weakController: ImageStudioWindowController?
        var closeCount = 0

        autoreleasepool {
            let controller = ImageStudioWindowController(
                initialMode: .collage,
                initialImages: [image]
            )
            weakController = controller
            controller.onClose = { closeCount += 1 }

            controller.show()
            #expect(controller.window != nil)
            controller.discard()
            // 重复调用必须幂等，不能再次回调或崩溃。
            controller.discard()
        }

        await settle()
        #expect(closeCount == 1)
        #expect(weakController == nil, "discard 后控制器、窗口与素材必须全部释放")
    }

    @Test("点击关闭按钮走同一条释放路径")
    func closingWindowReleasesController() async throws {
        _ = NSApplication.shared
        let image = try makeImage(width: 200, height: 120)

        weak var weakController: ImageStudioWindowController?
        var closeCount = 0

        autoreleasepool {
            let controller = ImageStudioWindowController(initialImages: [image])
            weakController = controller
            controller.onClose = { closeCount += 1 }

            controller.show()
            controller.window?.close()
        }

        await settle()
        #expect(closeCount == 1)
        #expect(weakController == nil)
    }

    // MARK: - 测试辅助

    /// 造一张纯色位图（可带一条浅色横带，便于肉眼区分顺序）。
    private func makeImage(
        width: Int,
        height: Int,
        tint: (CGFloat, CGFloat, CGFloat) = (0.25, 0.55, 0.85)
    ) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: tint.0, green: tint.1, blue: tint.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
        context.fill(CGRect(x: 0, y: 0, width: width, height: max(1, height / 8)))
        return try #require(context.makeImage())
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anshot-image-studio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 让主线程事件循环多跑几轮：AppKit 的 autorelease 与延迟销毁在下一拍完成。
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(40))
        for _ in 0..<3 {
            await Task.yield()
        }
    }
}
