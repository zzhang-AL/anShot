//
//  PDFMergeExporter.swift
//  AnShotCore
//
//  原生多图 PDF 合并导出器。
//
//  ── 为什么用 CoreGraphics 而不是第三方库 ──────────────────────
//
//  PDF 是 macOS 系统级格式，`CGPDFContext` 原生支持多页、物理尺寸与 JPEG
//  有损压缩，零依赖、零供应链风险，也不需要为了导出一个 PDF 引入几十 MB 的库。
//
//  ── 两种页面模式 ────────────────────────────────────────────
//
//  - `.fitImage`：页面尺寸严格等于「图片像素 ÷ DPI × 72」点，一页一图、
//    不裁切、不缩放（`marginPoints` 以留白形式加在页面四周）；
//    Retina 截图默认 144 DPI，因此按物理尺寸打印/阅读时大小正确。
//  - `.a4Portrait` / `.a4Landscape`：固定 A4 页面，图片等比缩放并居中留白，
//    适合「多张截图合成一份可打印文档」。
//
//  可选 `jpegQuality` 会在嵌入前把图片重编码为 JPEG，显著降低多图 PDF 体积；
//  该模式会压平透明通道（PDF 页面按白底显示）。
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 页面模式

/// PDF 页面尺寸模式。
public enum PDFPageMode: String, Codable, Equatable, Sendable, CaseIterable {
    /// 每页精确匹配图片物理尺寸（按 DPI 换算），无裁切。
    case fitImage

    /// A4 纵向，图片等比缩放居中。
    case a4Portrait

    /// A4 横向，图片等比缩放居中。
    case a4Landscape
}

// MARK: - 导出参数

/// PDF 合并参数。
public struct PDFMergeOptions: Codable, Equatable, Sendable {
    /// 页面模式。
    public var pageMode: PDFPageMode

    /// 页边距（点，1 点 = 1/72 英寸）。
    ///
    /// `.fitImage` 模式下会加在图片四周并扩大页面；A4 模式下作为内容区内缩。
    public var marginPoints: Double

    /// 图片 DPI，用于把像素换算为 PDF 点。
    ///
    /// 默认 144（macOS Retina 截图的物理分辨率）；普通 72 DPI 图可显式传 72。
    public var imageDPI: Double

    /// 可选 JPEG 压缩质量（`0...1`）；`nil` 表示保持无损嵌入。
    public var jpegQuality: Double?

    public init(
        pageMode: PDFPageMode = .fitImage,
        marginPoints: Double = 0,
        imageDPI: Double = 144,
        jpegQuality: Double? = nil
    ) {
        self.pageMode = pageMode
        self.marginPoints = marginPoints
        self.imageDPI = imageDPI
        self.jpegQuality = jpegQuality
    }
}

// MARK: - 错误

/// PDF 合并导出错误。
public enum PDFMergeError: Error, LocalizedError, Equatable {
    /// 没有可导出的图片。
    case noImages

    /// 页面尺寸非法（为 0、非有限值或超出 PDF 规范上限）。
    case pageSizeInvalid

    /// PDF 上下文创建失败。
    case contextCreationFailed

    /// 写文件失败。
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noImages:
            return "没有可合并的图片"
        case .pageSizeInvalid:
            return "图片尺寸或页边距非法，无法生成 PDF 页面"
        case .contextCreationFailed:
            return "无法创建 PDF 上下文"
        case let .writeFailed(path):
            return "无法写入 PDF 文件：\(path)"
        }
    }
}

// MARK: - 导出器

/// 多图 PDF 合并导出器（纯 CoreGraphics + ImageIO）。
public enum PDFMergeExporter {

    /// A4 纵向页面尺寸（点）：210mm × 297mm。
    public static let a4PortraitSize = CGSize(width: 595.2756, height: 841.8898)

    /// A4 横向页面尺寸（点）：297mm × 210mm。
    public static let a4LandscapeSize = CGSize(width: 841.8898, height: 595.2756)

    /// PDF 规范允许的页面单边上限（200 英寸 = 14 400 点）。
    public static let maxPageDimensionPoints: Double = 14_400

    // MARK: 输出

    /// 把多张图片合并为多页 PDF 数据。
    ///
    /// - Parameters:
    ///   - images: 图片数组，数组顺序即页序；空数组返回 `nil`。
    ///   - options: 页面模式、边距、DPI 与压缩参数。
    /// - Returns: 完整的 PDF 字节流；无图片、尺寸非法或上下文创建失败时返回 `nil`。
    public static func exportPDFData(
        images: [CGImage],
        options: PDFMergeOptions = PDFMergeOptions()
    ) -> Data? {
        guard !images.isEmpty else { return nil }

        let mutableData = NSMutableData()
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData) else {
            return nil
        }

        // 默认页框只是创建上下文时的占位；每页的真实页框由 pageInfo 覆盖。
        var defaultMediaBox = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let context = CGContext(
            consumer: consumer,
            mediaBox: &defaultMediaBox,
            nil
        ) else {
            return nil
        }

        for image in images {
            guard let page = pageLayout(for: image, options: options) else {
                context.closePDF()
                return nil
            }

            var mediaBox = CGRect(origin: .zero, size: page.pageSize)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: withUnsafeBytes(of: &mediaBox) { buffer in
                    Data(buffer)
                },
            ]
            context.beginPDFPage(pageInfo as CFDictionary)

            // A4 模式显式铺白底，保证「居中留白」在任何阅读器里都是白纸而非棋盘格。
            if options.pageMode != .fitImage {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(origin: .zero, size: page.pageSize))
            }

            let drawImage: CGImage
            if let quality = options.jpegQuality,
               let compressed = compressedJPEG(image, quality: quality) {
                drawImage = compressed
            } else {
                drawImage = image
            }

            context.interpolationQuality = .high
            context.draw(drawImage, in: page.imageRect)
            context.endPDFPage()
        }

        context.closePDF()
        return mutableData as Data
    }

    /// 把多张图片合并为多页 PDF 并直接落盘（原子写入）。
    ///
    /// - Throws: `PDFMergeError`。
    public static func exportPDF(
        images: [CGImage],
        to url: URL,
        options: PDFMergeOptions = PDFMergeOptions()
    ) throws {
        guard !images.isEmpty else {
            throw PDFMergeError.noImages
        }
        guard let data = exportPDFData(images: images, options: options) else {
            throw PDFMergeError.contextCreationFailed
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw PDFMergeError.writeFailed(url.path)
        }
    }

    // MARK: - 页面几何

    private struct PageLayout {
        let pageSize: CGSize
        let imageRect: CGRect
    }

    private static func pageLayout(
        for image: CGImage,
        options: PDFMergeOptions
    ) -> PageLayout? {
        guard image.width > 0, image.height > 0 else { return nil }

        let dpi = (options.imageDPI.isFinite && options.imageDPI > 0)
            ? options.imageDPI
            : 72
        let margin = (options.marginPoints.isFinite && options.marginPoints > 0)
            ? options.marginPoints
            : 0

        // 像素 → 点：1 英寸 = 72 点。
        let pointScale = 72.0 / dpi
        let imageSize = CGSize(
            width: Double(image.width) * pointScale,
            height: Double(image.height) * pointScale
        )
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0 else {
            return nil
        }

        switch options.pageMode {
        case .fitImage:
            let pageSize = CGSize(
                width: imageSize.width + margin * 2,
                height: imageSize.height + margin * 2
            )
            guard isPageSizeValid(pageSize) else { return nil }
            return PageLayout(
                pageSize: pageSize,
                imageRect: CGRect(
                    x: margin,
                    y: margin,
                    width: imageSize.width,
                    height: imageSize.height
                )
            )

        case .a4Portrait:
            return a4Layout(pageSize: a4PortraitSize, imageSize: imageSize, margin: margin)

        case .a4Landscape:
            return a4Layout(pageSize: a4LandscapeSize, imageSize: imageSize, margin: margin)
        }
    }

    private static func a4Layout(
        pageSize: CGSize,
        imageSize: CGSize,
        margin: Double
    ) -> PageLayout? {
        guard isPageSizeValid(pageSize) else { return nil }

        // 边距过大时自动收敛到「至少保留 1pt 内容区」，而不是整页失败。
        let maxMargin = max(0, Double(min(pageSize.width, pageSize.height)) / 2 - 0.5)
        let effectiveMargin = min(margin, maxMargin)
        let contentWidth = Double(pageSize.width) - effectiveMargin * 2
        let contentHeight = Double(pageSize.height) - effectiveMargin * 2
        guard contentWidth > 0, contentHeight > 0 else { return nil }

        let scale = min(
            contentWidth / imageSize.width,
            contentHeight / imageSize.height
        )
        let drawWidth = imageSize.width * scale
        let drawHeight = imageSize.height * scale
        let rect = CGRect(
            x: (Double(pageSize.width) - drawWidth) / 2,
            y: (Double(pageSize.height) - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        )
        return PageLayout(pageSize: pageSize, imageRect: rect)
    }

    private static func isPageSizeValid(_ size: CGSize) -> Bool {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return false
        }
        return size.width <= maxPageDimensionPoints
            && size.height <= maxPageDimensionPoints
    }

    // MARK: - JPEG 压缩

    /// 把图片重编码为指定质量的 JPEG，再解回 `CGImage` 供 PDF 嵌入。
    ///
    /// 编码失败时返回 `nil`，调用方会回退到原图——压缩是优化项，绝不能
    /// 因为它失败而丢页。
    private static func compressedJPEG(_ image: CGImage, quality: Double) -> CGImage? {
        guard quality.isFinite else { return nil }
        let clampedQuality = min(max(quality, 0.01), 1)

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
