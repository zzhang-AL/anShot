//
//  ImageEncoding.swift
//  AnShotCapture
//
//  图像的落盘编码。使用 ImageIO（CGImageDestination），不引入第三方编码器。
//
//  资源纪律：编码过程由 ImageIO 管理中间缓冲，本模块不预先构造
//  完整像素缓冲再交给编码器——那是「用两份内存做一件事」。
//

import AnShotCore
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// 支持的图像输出格式。
public enum ImageFormat: Sendable, Equatable {
    case png
    case jpeg(quality: CGFloat)
    case heic(quality: CGFloat)
    case webpLossless

    /// 对应的 UTType 标识符。
    public var utType: UTType {
        switch self {
        case .png:            return .png
        case .jpeg:           return .jpeg
        case .heic:           return .heic
        case .webpLossless:   return .webP
        }
    }

    /// 默认的文件扩展名。
    public var fileExtension: String {
        switch self {
        case .png:            return "png"
        case .jpeg:           return "jpg"
        case .heic:           return "heic"
        case .webpLossless:   return "webp"
        }
    }

    /// 构造带 Retina 物理分辨率元数据的编码选项（统一复用 `AnShotCore.ImageCodec`）。
    func properties(backingScale: CGFloat) -> CFDictionary {
        switch self {
        case .png, .webpLossless:
            return ImageCodec.resolutionProperties(backingScale: backingScale, includePNG: true)
        case .jpeg(let quality):
            return ImageCodec.resolutionProperties(
                backingScale: backingScale,
                includeJFIF: true,
                lossyQuality: quality
            )
        case .heic(let quality):
            return ImageCodec.resolutionProperties(
                backingScale: backingScale,
                lossyQuality: quality
            )
        }
    }
}

/// 图像编码错误。
public enum ImageEncodingError: Error, Sendable {
    /// 无法创建编码目标（格式不被支持或参数非法）。
    case cannotCreateDestination(ImageFormat)
    /// 最终写入失败（通常是磁盘问题）。
    case finalizeFailed
}

extension ImageEncodingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cannotCreateDestination: return "无法创建图像编码目标"
        case .finalizeFailed:          return "图像写入失败"
        }
    }
}

/// 图像编码工具。
public enum ImageEncoding {

    /// 把 `CGImage` 编码为指定格式的数据。
    ///
    /// - Parameters:
    ///   - image: 待编码图像。
    ///   - format: 输出格式。
    ///   - backingScale: 屏幕物理缩放系数（2x Retina 屏写入 144 DPI）。
    /// - Returns: 编码后的数据。若选择 `.webpLossless` 但任一边超过 `16384px` 规格上限，自动降级为 PNG 保留 DPI。
    public static func data(
        from image: CGImage,
        format: ImageFormat,
        backingScale: CGFloat = 1.0
    ) throws -> Data {
        if case .webpLossless = format {
            if image.width <= WebPEncoder.maximumDimension && image.height <= WebPEncoder.maximumDimension {
                return try WebPEncoder.encodeLossless(image, backingScale: backingScale)
            }
            // 超出 WebP 16384px 规格上限时安全降级 PNG（契约 `ux-polish/model.md` §1.2）。
            return try data(from: image, format: .png, backingScale: backingScale)
        }
        guard let encoded = ImageCodec.encodeData(
            image,
            utType: format.utType,
            properties: format.properties(backingScale: backingScale)
        ) else {
            throw ImageEncodingError.finalizeFailed
        }
        return encoded
    }

    /// 把 `CGImage` 写入文件，并返回实际落盘的格式（WebP 超限时会自动降级为 `.png`）。
    ///
    /// 采用「先编码到内存再整体写入」还是「直接写入 URL」取决于是否有后续用途：
    /// 需要同时复制到剪贴板时用 `data(from:format:)` 复用同一份编码结果，
    /// 仅需落盘时用此方法避免多一份内存占用。
    public static func write(
        _ image: CGImage,
        to url: URL,
        format: ImageFormat,
        backingScale: CGFloat = 1.0
    ) throws {
        if case .webpLossless = format {
            let encoded = try data(from: image, format: .webpLossless, backingScale: backingScale)
            try encoded.write(to: url, options: .atomic)
            return
        }
        guard ImageCodec.write(
            image,
            to: url,
            utType: format.utType,
            properties: format.properties(backingScale: backingScale)
        ) else {
            throw ImageEncodingError.finalizeFailed
        }
    }

    /// 解析实际可落盘的图像格式（用于超 16384px 长图在保存前把 `.webp` 扩展名降级为 `.png`）。
    public static func effectiveFormat(
        for image: CGImage,
        requested: ImageFormat
    ) -> ImageFormat {
        if case .webpLossless = requested,
           (image.width > WebPEncoder.maximumDimension || image.height > WebPEncoder.maximumDimension) {
            return .png
        }
        return requested
    }
}
