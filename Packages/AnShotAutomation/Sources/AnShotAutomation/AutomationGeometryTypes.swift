//
//  AutomationGeometryTypes.swift
//  AnShotAutomation
//
//  自动化 JSON 输出共用的单一几何模型（尺寸与矩形）。
//  不使用 CGSize / CGRect 直接编码，以保持扁平字段契约稳定且与坐标系解耦。
//

import CoreGraphics
import Foundation

/// 可序列化的二维尺寸（JSON 扁平字段 `width` / `height`）。
public struct AutomationSize: Codable, Sendable, Equatable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public init(_ size: CGSize) {
        self.width = Double(size.width)
        self.height = Double(size.height)
    }
}

/// 可序列化的矩形（JSON 扁平字段 `x` / `y` / `width` / `height`）。
public struct AutomationRect: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }
}
