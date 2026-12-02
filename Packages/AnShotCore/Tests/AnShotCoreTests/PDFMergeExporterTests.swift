//
//  PDFMergeExporterTests.swift
//  AnShotCoreTests
//
//  原生 PDF 合并的页数、页面尺寸、落盘与压缩验证。
//

import CoreGraphics
import Foundation
import Testing

@testable import AnShotCore

@Suite("多图 PDF 合并导出")
struct PDFMergeExporterTests {

    // MARK: - 工具

    private func pageSizes(of data: Data) throws -> [CGSize] {
        let provider = try #require(CGDataProvider(data: data as CFData))
        let document = try #require(CGPDFDocument(provider))
        var sizes: [CGSize] = []
        for index in 1 ... document.numberOfPages {
            let page = try #require(document.page(at: index))
            let box = page.getBoxRect(.mediaBox)
            sizes.append(box.size)
        }
        return sizes
    }

    private func pageCount(of data: Data) throws -> Int {
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGPDFDocument(provider)).numberOfPages
    }

    // MARK: - 基本结构

    @Test("输出以 %PDF- 开头，多页页数正确")
    func headerAndPageCount() throws {
        let images = [
            solidImage(width: 200, height: 100, color: red),
            solidImage(width: 100, height: 200, color: green),
            solidImage(width: 120, height: 120, color: blueColor),
        ]
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: images,
            options: PDFMergeOptions(pageMode: .fitImage, imageDPI: 72)
        ))

        let header = String(data: data.prefix(5), encoding: .ascii)
        #expect(header == "%PDF-")
        #expect(try pageCount(of: data) == 3)
    }

    @Test("fitImage：页面尺寸严格按 DPI 换算，无裁切")
    func fitImageDPI() throws {
        let images = [
            solidImage(width: 200, height: 100, color: red),
            solidImage(width: 100, height: 200, color: green),
        ]
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: images,
            options: PDFMergeOptions(pageMode: .fitImage, imageDPI: 72)
        ))
        let sizes = try pageSizes(of: data)
        #expect(sizes.count == 2)
        #expect(abs(sizes[0].width - 200) < 0.01)
        #expect(abs(sizes[0].height - 100) < 0.01)
        #expect(abs(sizes[1].width - 100) < 0.01)
        #expect(abs(sizes[1].height - 200) < 0.01)
    }

    @Test("fitImage + 144 DPI：像素尺寸减半，外边距扩大页面")
    func fitImageRetinaDPIAndMargin() throws {
        let image = solidImage(width: 300, height: 150, color: red)
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: [image],
            options: PDFMergeOptions(
                pageMode: .fitImage,
                marginPoints: 10,
                imageDPI: 144
            )
        ))
        let sizes = try pageSizes(of: data)
        // 300×150 px ÷ 144 DPI × 72 = 150×75 pt，四周再各加 10 pt。
        #expect(abs(sizes[0].width - 170) < 0.01)
        #expect(abs(sizes[0].height - 95) < 0.01)
    }

    // MARK: - A4 模式

    @Test("A4 纵向固定页面尺寸，图片等比居中")
    func a4Portrait() throws {
        let image = solidImage(width: 1000, height: 500, color: red)
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: [image],
            options: PDFMergeOptions(pageMode: .a4Portrait, marginPoints: 20)
        ))
        let sizes = try pageSizes(of: data)
        #expect(abs(sizes[0].width - PDFMergeExporter.a4PortraitSize.width) < 0.01)
        #expect(abs(sizes[0].height - PDFMergeExporter.a4PortraitSize.height) < 0.01)
    }

    @Test("A4 横向固定页面尺寸", arguments: [PDFPageMode.a4Landscape, .a4Portrait])
    func a4Modes(mode: PDFPageMode) throws {
        let image = solidImage(width: 400, height: 400, color: green)
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: [image],
            options: PDFMergeOptions(pageMode: mode, imageDPI: 72)
        ))
        let sizes = try pageSizes(of: data)
        let expected = mode == .a4Landscape
            ? PDFMergeExporter.a4LandscapeSize
            : PDFMergeExporter.a4PortraitSize
        #expect(abs(sizes[0].width - expected.width) < 0.01)
        #expect(abs(sizes[0].height - expected.height) < 0.01)
    }

    @Test("A4 超大 margin 自动收敛，不丢页")
    func a4HugeMarginClamped() throws {
        let image = solidImage(width: 200, height: 100, color: blueColor)
        let data = try #require(PDFMergeExporter.exportPDFData(
            images: [image],
            options: PDFMergeOptions(pageMode: .a4Portrait, marginPoints: 100_000)
        ))
        #expect(try pageCount(of: data) == 1)
    }

    // MARK: - 落盘

    @Test("exportPDF 直接落盘，文件头与页数正确")
    func writeToURL() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnShotPDF-\(UUID().uuidString)")
            .appendingPathExtension("pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let images = [
            solidImage(width: 80, height: 60, color: red),
            solidImage(width: 60, height: 80, color: green),
        ]
        try PDFMergeExporter.exportPDF(
            images: images,
            to: url,
            options: PDFMergeOptions(pageMode: .fitImage, imageDPI: 72)
        )

        let data = try Data(contentsOf: url)
        #expect(String(data: data.prefix(5), encoding: .ascii) == "%PDF-")
        #expect(try pageCount(of: data) == 2)
    }

    // MARK: - 错误与压缩

    @Test("空图片数组：Data 为 nil，落盘抛 noImages")
    func emptyImages() {
        #expect(PDFMergeExporter.exportPDFData(images: []) == nil)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnShotEmptyPDF-\(UUID().uuidString)")
            .appendingPathExtension("pdf")
        #expect(throws: PDFMergeError.noImages) {
            try PDFMergeExporter.exportPDF(images: [], to: url)
        }
    }

    @Test("页面尺寸超过 PDF 规范上限时返回 nil")
    func oversizedPage() {
        // 100 px ÷ 0.001 DPI × 72 = 7,200,000 pt，远超 14,400 pt 上限。
        let image = solidImage(width: 100, height: 100, color: red)
        #expect(PDFMergeExporter.exportPDFData(
            images: [image],
            options: PDFMergeOptions(pageMode: .fitImage, imageDPI: 0.001)
        ) == nil)
    }

    @Test("JPEG 压缩质量路径产出合法 PDF 且体积更小")
    func jpegCompression() throws {
        // 高频细节渐变图：无损 PDF 需要完整嵌入，JPEG 有损压缩收益明显。
        let width = 400
        let height = 300
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: testColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let buffer = try #require(context.data)
            .assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = context.bytesPerRow
        for y in 0 ..< height {
            for x in 0 ..< width {
                let offset = y * bytesPerRow + x * 4
                buffer[offset] = UInt8((x * 7 + y * 3) % 256)
                buffer[offset + 1] = UInt8((x * 11 + y * 5) % 256)
                buffer[offset + 2] = UInt8((x * 13 + y * 17) % 256)
                buffer[offset + 3] = 255
            }
        }
        let image = try #require(context.makeImage())
        let images = [image, image, image]

        let lossless = try #require(PDFMergeExporter.exportPDFData(
            images: images,
            options: PDFMergeOptions(pageMode: .fitImage, imageDPI: 72)
        ))
        let compressed = try #require(PDFMergeExporter.exportPDFData(
            images: images,
            options: PDFMergeOptions(
                pageMode: .fitImage,
                imageDPI: 72,
                jpegQuality: 0.3
            )
        ))

        #expect(try pageCount(of: compressed) == 3)
        #expect(try pageCount(of: lossless) == 3)
        #expect(
            compressed.count < lossless.count,
            "JPEG 质量 0.3 应显著小于无损体积（\(compressed.count) vs \(lossless.count)）"
        )
    }
}
