//
//  ContinuousCornerClipTests.swift
//  AnShotCoreTests
//
//  Apple G2 连续曲率圆角裁切的几何与像素级验证。
//

import CoreGraphics
import Foundation
import Testing

@testable import AnShotCore

@Suite("连续曲率圆角裁切")
struct ContinuousCornerClipTests {

    // MARK: - 半径与平滑系数

    @Test("圆角半径夹取：负数归零，超过短边一半归半边长")
    func clampedRadius() {
        let size = CGSize(width: 100, height: 60)
        #expect(ContinuousCornerClip.clampedCornerRadius(0, in: size) == 0)
        #expect(ContinuousCornerClip.clampedCornerRadius(-8, in: size) == 0)
        #expect(ContinuousCornerClip.clampedCornerRadius(12, in: size) == 12)
        #expect(ContinuousCornerClip.clampedCornerRadius(999, in: size) == 30)
        #expect(ContinuousCornerClip.clampedCornerRadius(.infinity, in: size) == 0)
    }

    @Test("空间充足时采用标准平滑系数，空间不足时按比例衰减")
    func smoothingFactor() {
        let size = CGSize(width: 100, height: 100)
        // 半径 10：延伸距 2×15.28 = 30.57 << 100，可满平滑。
        #expect(
            abs(ContinuousCornerClip.smoothingFactor(radius: 10, in: size)
                - ContinuousCornerClip.standardSmoothing) < 1e-9
        )
        // 半径 40：(100−80)/80 = 0.25，空间不足，衰减到 0.25。
        #expect(abs(ContinuousCornerClip.smoothingFactor(radius: 40, in: size) - 0.25) < 1e-9)
        // 半径 50：刚好等于半边长，平滑系数归零（退化为纯圆弧）。
        #expect(ContinuousCornerClip.smoothingFactor(radius: 50, in: size) == 0)
        // 非方形取短边：60×100、半径 20 → (60−40)/40 = 0.5。
        #expect(
            abs(ContinuousCornerClip.smoothingFactor(
                radius: 20,
                in: CGSize(width: 60, height: 100)
            ) - 0.5) < 1e-9
        )
    }

    @Test("标准延伸系数为 1.528665")
    func standardExtensionFactor() {
        #expect(abs(ContinuousCornerClip.standardExtensionFactor - 1.528665) < 1e-9)
    }

    // MARK: - 路径

    @Test("路径包围盒等于目标矩形，且包含矩形中心")
    func pathBoundsAndCenter() {
        let rect = CGRect(x: 12, y: 20, width: 120, height: 80)
        let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 24)
        let bounds = path.boundingBox
        #expect(abs(bounds.minX - rect.minX) < 0.001)
        #expect(abs(bounds.minY - rect.minY) < 0.001)
        #expect(abs(bounds.maxX - rect.maxX) < 0.001)
        #expect(abs(bounds.maxY - rect.maxY) < 0.001)
        #expect(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
        // 四个直角顶点必须落在路径外——连续曲率把它们切掉了。
        #expect(!path.contains(CGPoint(x: rect.minX + 0.2, y: rect.minY + 0.2)))
        #expect(!path.contains(CGPoint(x: rect.maxX - 0.2, y: rect.maxY - 0.2)))
    }

    @Test("半径为零时返回普通矩形路径")
    func zeroRadiusPath() {
        let rect = CGRect(x: 0, y: 0, width: 50, height: 30)
        let path = ContinuousCornerClip.continuousRoundedPath(in: rect, cornerRadius: 0)
        #expect(!path.isEmpty)
        #expect(path.boundingBox == rect)
        #expect(path.contains(CGPoint(x: 0.5, y: 0.5)))
    }

    // MARK: - 图像裁切

    @Test("半径 <= 0 时零开销原样返回同一对象")
    func nonPositiveRadiusReturnsSameImage() {
        let image = solidImage(width: 40, height: 30, color: red)
        #expect(ContinuousCornerClip.applyContinuousCornerClip(to: image, cornerRadius: 0) === image)
        #expect(ContinuousCornerClip.applyContinuousCornerClip(to: image, cornerRadius: -3) === image)
    }

    @Test("四角透明、边缘与中心保持不透明")
    func cornersTransparentEdgesOpaque() throws {
        let image = solidImage(width: 100, height: 80, color: red)
        let clipped = try #require(
            ContinuousCornerClip.applyContinuousCornerClip(to: image, cornerRadius: 20)
        )

        #expect(clipped.width == 100)
        #expect(clipped.height == 80)

        let pixels = PixelBuffer(clipped)
        // 四角像素中心落在路径外，alpha 必须为 0。
        for (x, y, label) in [
            (0, 0, "左上"), (99, 0, "右上"), (0, 79, "左下"), (99, 79, "右下"),
        ] {
            #expect(pixels.rgba(x: x, y: y).a == 0, "\(label)角应透明")
        }
        // 四条边的中点位于直线上，仍然完全不透明。
        for (x, y, label) in [
            (0, 40, "左边中点"), (99, 40, "右边中点"),
            (50, 0, "上边中点"), (50, 79, "下边中点"),
        ] {
            #expect(pixels.rgba(x: x, y: y).a == 255, "\(label)应不透明")
        }

        let center = pixels.rgba(x: 50, y: 40)
        #expect(center.a == 255)
        expectColor((center.r, center.g, center.b), (255, 0, 0), "中心应保持红色")
    }

    @Test("超大半径自动夹取，小图不自交且中心仍不透明")
    func oversizedRadiusIsSafe() throws {
        let image = solidImage(width: 20, height: 20, color: blueColor)
        let clipped = try #require(
            ContinuousCornerClip.applyContinuousCornerClip(to: image, cornerRadius: 10_000)
        )
        #expect(clipped.width == 20)
        #expect(clipped.height == 20)

        let pixels = PixelBuffer(clipped)
        #expect(pixels.rgba(x: 0, y: 0).a == 0)
        #expect(pixels.rgba(x: 19, y: 0).a == 0)
        #expect(pixels.rgba(x: 0, y: 19).a == 0)
        #expect(pixels.rgba(x: 19, y: 19).a == 0)
        #expect(pixels.rgba(x: 10, y: 10).a == 255)
    }

    @Test("非方形图像裁切保持尺寸并按短边夹取")
    func nonSquareImage() throws {
        let image = solidImage(width: 120, height: 40, color: green)
        let clipped = try #require(
            ContinuousCornerClip.applyContinuousCornerClip(to: image, cornerRadius: 18)
        )
        #expect(clipped.width == 120)
        #expect(clipped.height == 40)

        let pixels = PixelBuffer(clipped)
        #expect(pixels.rgba(x: 0, y: 0).a == 0)
        #expect(pixels.rgba(x: 119, y: 39).a == 0)
        #expect(pixels.rgba(x: 60, y: 20).a == 255)
    }

    // MARK: - AnnotationRenderer.crop 扩展

    @Test("crop 带 cornerRadius：尺寸不变、四角透明、中心保留底图")
    func cropWithCornerRadius() throws {
        let backdrop = regionedImage(
            width: 200,
            height: 100,
            background: white,
            regions: [(x: 80, y: 40, width: 40, height: 20, color: red)]
        )

        let result = try #require(AnnotationRenderer.crop(
            backdrop: backdrop,
            selection: rect(0, 0, 200, 100),
            cornerRadius: 24
        ))

        #expect(result.width == 200)
        #expect(result.height == 100)

        let pixels = PixelBuffer(result)
        #expect(pixels.rgba(x: 0, y: 0).a == 0)
        #expect(pixels.rgba(x: 199, y: 99).a == 0)
        #expect(pixels.rgba(x: 100, y: 50).a == 255)
        expectColor(pixels.rgb(x: 100, y: 50), (255, 0, 0), "中心红色块应完整保留")
    }

    @Test("crop 不带 cornerRadius 的旧调用保持直角不透明")
    func cropLegacyBehaviorUnchanged() throws {
        let backdrop = solidImage(width: 60, height: 40, color: yellow)
        let result = try #require(AnnotationRenderer.crop(
            backdrop: backdrop,
            selection: rect(0, 0, 60, 40)
        ))
        let pixels = PixelBuffer(result)
        #expect(pixels.rgba(x: 0, y: 0).a == 255)
        #expect(pixels.rgba(x: 59, y: 39).a == 255)
    }
}
