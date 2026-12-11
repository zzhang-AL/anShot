//
//  ImageCodec.swift
//  AnShotCore
//
//  全仓统一的 ImageIO 图像编码、Retina DPI 元数据、白底展平与 sRGB 降采样单源实现。
//  供 Exporter、ImageEncoding、CloudOCRProvider、BaiduPPOCRProvider 共用，消除重复编码样板。
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 统一 ImageIO 编解码与图像预处理工具。
public enum ImageCodec {

    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// 构造携带屏幕原生 Retina 物理分辨率的编码属性（`72 × backingScale` DPI 及可选 PNG `pHYs` / JFIF / 有损质量）。
    public static func resolutionProperties(
        backingScale: CGFloat,
        includePNG: Bool = false,
        includeJFIF: Bool = false,
        lossyQuality: CGFloat? = nil
    ) -> CFDictionary {
        let scale = max(1.0, backingScale)
        let dpi = 72.0 * scale
        var dict: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFXResolution: dpi,
                kCGImagePropertyTIFFYResolution: dpi,
                kCGImagePropertyTIFFResolutionUnit: 2,
            ] as [CFString: Any],
        ]
        if let lossyQuality {
            dict[kCGImageDestinationLossyCompressionQuality] = lossyQuality
        }
        if includePNG {
            let ppm = Int((dpi / 0.0254).rounded())
            dict[kCGImagePropertyPNGDictionary] = [
                kCGImagePropertyPNGXPixelsPerMeter: ppm,
                kCGImagePropertyPNGYPixelsPerMeter: ppm,
            ] as [CFString: Any]
        }
        if includeJFIF {
            let roundedDPI = Int(dpi.rounded())
            dict[kCGImagePropertyJFIFDictionary] = [
                kCGImagePropertyJFIFXDensity: roundedDPI,
                kCGImagePropertyJFIFYDensity: roundedDPI,
                kCGImagePropertyJFIFDensityUnit: 1,
            ] as [CFString: Any]
        }
        return dict as CFDictionary
    }

    /// 把 `CGImage` 编码为指定 `UTType` 的字节流。
    public static func encodeData(
        _ image: CGImage,
        utType: UTType,
        properties: CFDictionary? = nil
    ) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer as CFMutableData,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return buffer as Data
    }

    /// 把 `CGImage` 直接流式编码到目标文件路径，避免先在内存中生成整份字节副本。
    public static func write(
        _ image: CGImage,
        to url: URL,
        utType: UTType,
        properties: CFDictionary? = nil
    ) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination)
    }

    /// 将带 Alpha 通道的图像合成到纯白不透明底板上（防 JPEG 编码产生黑边）；本身不透明时零拷贝原样返回。
    public static func flattenToOpaqueWhite(_ image: CGImage) -> CGImage {
        let alpha = image.alphaInfo
        if alpha == .none || alpha == .noneSkipLast || alpha == .noneSkipFirst {
            return image
        }
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }

    /// 最长边超过 `maxLongEdge` 时使用高质量 sRGB 画布等比降采样，并返回实际缩放比；未超限时零拷贝原样返回。
    public static func downsample(
        _ image: CGImage,
        maxLongEdge: Double
    ) -> (image: CGImage, scaleX: Double, scaleY: Double) {
        let longest = Double(max(image.width, image.height))
        guard maxLongEdge > 0, longest > maxLongEdge, image.width > 0, image.height > 0 else {
            return (image, 1.0, 1.0)
        }
        let ratio = maxLongEdge / longest
        let width = max(Int((Double(image.width) * ratio).rounded()), 1)
        let height = max(Int((Double(image.height) * ratio).rounded()), 1)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (image, 1.0, 1.0)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else {
            return (image, 1.0, 1.0)
        }
        return (
            scaled,
            Double(scaled.width) / Double(image.width),
            Double(scaled.height) / Double(image.height)
        )
    }

    /// 编码为 JPEG（默认自动将透明通道合成白底防止黑边）。
    public static func encodeJPEG(
        _ image: CGImage,
        quality: CGFloat = 0.88,
        backingScale: CGFloat? = nil,
        flattenAlphaToWhite: Bool = true
    ) -> Data? {
        let prepared = flattenAlphaToWhite ? flattenToOpaqueWhite(image) : image
        let properties: CFDictionary
        if let backingScale {
            properties = resolutionProperties(
                backingScale: backingScale,
                includeJFIF: true,
                lossyQuality: quality
            )
        } else {
            properties = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        }
        return encodeData(prepared, utType: .jpeg, properties: properties)
    }

    /// 编码为 PNG（`backingScale` 为 nil 时不附加 DPI 元数据，适合云端上传）。
    public static func encodePNG(
        _ image: CGImage,
        backingScale: CGFloat? = nil
    ) -> Data? {
        let properties = backingScale.map {
            resolutionProperties(backingScale: $0, includePNG: true)
        }
        return encodeData(image, utType: .png, properties: properties)
    }
}
