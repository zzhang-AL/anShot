//
//  ScrollshotPhase4Tests.swift
//  AnShotCoreTests
//
//  Phase 4 核心算法专项单测：
//    - 分段撤销 `undoLastSegment()`；
//    - 未滚出第二段首帧兜底 `allowsSingleFrameFallback`；
//    - 固定左侧栏洁净背景延展覆写 `extendSidebarBackground`；
//    - 窗口底部左右圆角检测 `detectBottomCornerHeight`。
//

import Foundation
import Testing

@testable import AnShotCore

@Suite("Phase 4 · 长截图撤销、首帧兜底与美学收口")
struct ScrollshotPhase4Tests {

    /// 构造带明显唯一行特征的测试长卷，按起止行裁出模拟滚动帧。
    private func makeRichScrollCanvas(width: Int, totalHeight: Int) -> ScrollshotImage {
        var data = Data(count: width * totalHeight * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<totalHeight {
                // 每 20 行绘制不同颜色横条与不规则纹理块，确保纵向配准单峰高置信度。
                let band = y / 20
                let baseR = UInt8((band * 53 + 40) % 210 + 20)
                let baseG = UInt8((band * 97 + 70) % 200 + 30)
                let baseB = UInt8((band * 131 + 20) % 200 + 30)
                let markerX = (band * 37 + y * 3) % max(1, width - 24)
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let isAccent = (y % 20 >= 4 && y % 20 <= 12) && (x >= markerX && x < markerX + 20)
                    ptr[i] = isAccent ? UInt8(255 - Int(baseR)) : baseR
                    ptr[i + 1] = isAccent ? UInt8(255 - Int(baseG)) : baseG
                    ptr[i + 2] = isAccent ? UInt8(255 - Int(baseB)) : baseB
                    ptr[i + 3] = 255
                }
            }
        }
        return ScrollshotImage(width: width, height: totalHeight, data: data)!
    }

    private func cropFrame(from canvas: ScrollshotImage, top: Int, height: Int) -> ScrollshotImage {
        ScrollshotViewport(x: 0, y: top, width: canvas.width, height: height).crop(canvas)!
    }

    @Test("分段撤销精准回退上一段高度与世界坐标，退回首帧后不可再撤")
    func segmentUndoRestoresPreviousCoverage() {
        let canvas = makeRichScrollCanvas(width: 240, totalHeight: 800)
        let frame0 = cropFrame(from: canvas, top: 0, height: 300)
        let frame1 = cropFrame(from: canvas, top: 120, height: 300)
        let frame2 = cropFrame(from: canvas, top: 260, height: 300)

        var session = ScrollshotSession(options: .init(joinsInsideOverlap: true, allowsSingleFrameFallback: true))
        _ = session.submit(frame0)
        #expect(!session.canUndoSegment)
        #expect(session.coveredWorldHeight == 300)

        let d1 = session.submit(frame1)
        #expect(d1.isAccepted)
        let heightAfter1 = session.coveredWorldHeight
        #expect(heightAfter1 > 300)
        #expect(session.canUndoSegment)

        let d2 = session.submit(frame2)
        #expect(d2.isAccepted)
        let heightAfter2 = session.coveredWorldHeight
        #expect(heightAfter2 > heightAfter1)

        // 撤销第 2 段 → 精确回到第 1 段后的高度
        let undone2 = session.undoLastSegment()
        #expect(undone2)
        #expect(session.coveredWorldHeight == heightAfter1)
        #expect(session.acceptedFrameCount == 2)

        // 再撤销第 1 段 → 精确回到首帧 300px，且无可继续撤销
        let undone1 = session.undoLastSegment()
        #expect(undone1)
        #expect(session.coveredWorldHeight == 300)
        #expect(session.acceptedFrameCount == 1)
        #expect(!session.canUndoSegment)
        let undone0 = session.undoLastSegment()
        #expect(!undone0)

        // 首帧兜底开启时此时完成直接产出首帧
        let res = session.result()
        #expect(res.failure == nil)
        #expect(res.image?.height == 300)
    }

    @Test("开启 allowsSingleFrameFallback 时未滚出第二段静默输出首帧")
    func singleFrameFallbackOutputsFirstFrameWithoutError() {
        let canvas = makeRichScrollCanvas(width: 200, totalHeight: 300)
        let frame0 = cropFrame(from: canvas, top: 0, height: 240)

        // 仅提交首帧即完成
        var single = ScrollshotSession(options: .init(allowsSingleFrameFallback: true))
        _ = single.submit(frame0)
        let res1 = single.result()
        #expect(res1.failure == nil)
        #expect(res1.image?.width == 200)
        #expect(res1.image?.height == 240)

        // 提交重复静止帧后完成同样静默输出首帧
        var still = ScrollshotSession(options: .init(allowsSingleFrameFallback: true))
        _ = still.submit(frame0)
        _ = still.submit(frame0)
        let res2 = still.result()
        #expect(res2.failure == nil)
        #expect(res2.image?.height == 240)
    }

    @Test("静态左侧栏洁净背景延展覆写首帧以下区域并保留分隔线与首帧原文")
    func sidebarBackgroundExtensionCleansBelowFirstFrame() {
        let width = 200
        let height = 360
        let firstHeight = 200
        let leftWidth = 60
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    if x == leftWidth - 1 {
                        // 1px 分隔线（深灰）
                        ptr[i] = 80; ptr[i + 1] = 80; ptr[i + 2] = 80; ptr[i + 3] = 255
                    } else if x < leftWidth - 1 {
                        if y < firstHeight {
                            // 首帧顶部有导航按钮色块，首帧底部留有纯净浅灰底色 (240, 242, 245)
                            if y >= 20 && y < 60 && x >= 10 && x < 45 {
                                ptr[i] = 30; ptr[i + 1] = 120; ptr[i + 2] = 220; ptr[i + 3] = 255
                            } else {
                                ptr[i] = 240; ptr[i + 1] = 242; ptr[i + 2] = 245; ptr[i + 3] = 255
                            }
                        } else {
                            // 模拟中段被腰斩重复的脏侧栏按钮（红块）
                            ptr[i] = 220; ptr[i + 1] = 40; ptr[i + 2] = 40; ptr[i + 3] = 255
                        }
                    } else {
                        // 正文区
                        ptr[i] = 255; ptr[i + 1] = 255; ptr[i + 2] = 255; ptr[i + 3] = 255
                    }
                }
            }
        }
        let raw = ScrollshotImage(width: width, height: height, data: data)!
        let cleaned = ScrollStitcher.extendSidebarBackground(
            in: raw,
            firstFrameHeight: firstHeight,
            leftWidth: leftWidth
        )

        cleaned.withPixels { pixels in
            // 首帧内的侧栏导航按钮完整保留
            let topBtn = (30 * width + 20) * 4
            #expect(pixels[topBtn] == 30 && pixels[topBtn + 1] == 120 && pixels[topBtn + 2] == 220)

            // 首帧以下原脏红块被洁净延展底色 (240, 242, 245) 覆盖
            let lowerSidebar = (260 * width + 20) * 4
            #expect(pixels[lowerSidebar] == 240 && pixels[lowerSidebar + 1] == 242 && pixels[lowerSidebar + 2] == 245)

            // 1px 竖直分隔线笔直保留
            let sep = (260 * width + (leftWidth - 1)) * 4
            #expect(pixels[sep] == 80 && pixels[sep + 1] == 80 && pixels[sep + 2] == 80)
        }
    }

    @Test("窗口底部左右对称圆角可被准确探测，纯平直窗口不误判")
    func detectsBottomWindowCorners() {
        let width = 200
        let height = 200

        func makeWindowFrame(cornerRadius: Int, shift: Int) -> ScrollshotImage {
            var data = Data(count: width * height * 4)
            data.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for y in 0..<height {
                    for x in 0..<width {
                        let i = (y * width + x) * 4
                        // 白色正文底 + 随滚动移动的文字条
                        let isStripe = ((y + shift) % 30) < 6 && x > 30 && x < width - 30
                        var r: UInt8 = isStripe ? 40 : 250
                        var g: UInt8 = isStripe ? 40 : 250
                        var b: UInt8 = isStripe ? 40 : 250

                        // 在底部左右角绘制固定深色桌面圆角弧区
                        if cornerRadius > 0, y >= height - cornerRadius {
                            let dy = y - (height - cornerRadius)
                            if x < cornerRadius {
                                let dx = cornerRadius - 1 - x
                                if dx * dx + dy * dy >= cornerRadius * cornerRadius {
                                    r = 20; g = 25; b = 30
                                }
                            } else if x >= width - cornerRadius {
                                let dx = x - (width - cornerRadius)
                                if dx * dx + dy * dy >= cornerRadius * cornerRadius {
                                    r = 20; g = 25; b = 30
                                }
                            }
                        }
                        ptr[i] = r; ptr[i + 1] = g; ptr[i + 2] = b; ptr[i + 3] = 255
                    }
                }
            }
            return ScrollshotImage(width: width, height: height, data: data)!
        }

        let roundedA = makeWindowFrame(cornerRadius: 12, shift: 0)
        let roundedB = makeWindowFrame(cornerRadius: 12, shift: 40)
        let detected = ScrollshotViewport.detectBottomCornerHeight(previous: roundedA, next: roundedB)
        #expect(detected >= 6 && detected <= 14)

        let sharpA = makeWindowFrame(cornerRadius: 0, shift: 0)
        let sharpB = makeWindowFrame(cornerRadius: 0, shift: 40)
        #expect(ScrollshotViewport.detectBottomCornerHeight(previous: sharpA, next: sharpB) == 0)
    }

    @Test("Deck 类柔和浅色固定侧栏在 joinsInsideOverlap 下完整保留首帧侧栏、消除腰斩重复并净化右侧滚动条")
    func deckStyleSoftSidebarAndOverlayScrollbarEndToEnd() throws {
        // 模拟 Deck 设置窗口：宽 400、单屏高 260、左侧固定白底侧栏 84px（与右侧 #F4F5F7 浅灰正文仅差 10~12），
        // 右侧正文长卷高 700，且窗口最右缘 x=390..395 带有随滚动移动的灰色叠加滚动条滑块。
        let width = 400
        let frameHeight = 260
        let sidebarWidth = 84
        let totalWorldHeight = 700
        let bodyCanvas = makeRichScrollCanvas(width: width - sidebarWidth - 20, totalHeight: totalWorldHeight)

        func makeDeckFrame(scrollY: Int, thumbTop: Int) -> ScrollshotImage {
            var data = Data(count: width * frameHeight * 4)
            data.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                bodyCanvas.withPixels { body in
                    for y in 0..<frameHeight {
                        let worldY = scrollY + y
                        for x in 0..<width {
                            let i = (y * width + x) * 4
                            if x < sidebarWidth - 1 {
                                // 左侧固定侧边栏：纯白底色 (254,254,254)，每 28px 放一条固定菜单项（到 y=175 为止，底部纯白留白）
                                let isMenuItem = y >= 24 && y < 176 && (y % 28 >= 6 && y % 28 <= 14) && x >= 14 && x <= 64
                                if isMenuItem {
                                    // 最后一个菜单项（y=146..154）用特殊鲜明标记色（模拟“光标助手”），用于断言不会在下方重复出现！
                                    if y >= 140 {
                                        ptr[i] = 42; ptr[i + 1] = 110; ptr[i + 2] = 210; ptr[i + 3] = 255
                                    } else {
                                        ptr[i] = 55; ptr[i + 1] = 60; ptr[i + 2] = 68; ptr[i + 3] = 255
                                    }
                                } else {
                                    ptr[i] = 254; ptr[i + 1] = 254; ptr[i + 2] = 254; ptr[i + 3] = 255
                                }
                            } else if x == sidebarWidth - 1 {
                                // 极柔和 1px 浅灰分隔线 (240,240,242)，色差远小于旧阈值 24！
                                ptr[i] = 240; ptr[i + 1] = 240; ptr[i + 2] = 242; ptr[i + 3] = 255
                            } else if x >= sidebarWidth && x < sidebarWidth + bodyCanvas.width {
                                // 右侧滚动正文区
                                let bx = x - sidebarWidth
                                let bi = (min(totalWorldHeight - 1, worldY) * bodyCanvas.width + bx) * 4
                                ptr[i] = body[bi]; ptr[i + 1] = body[bi + 1]; ptr[i + 2] = body[bi + 2]; ptr[i + 3] = 255
                            } else {
                                // 最右缘浅灰轨道底色 (245,246,248) + 叠加式灰色滚动条滑块 (120,120,120)
                                let isThumb = x >= width - 10 && x <= width - 5 && y >= thumbTop && y < thumbTop + 42
                                if isThumb {
                                    ptr[i] = 120; ptr[i + 1] = 120; ptr[i + 2] = 120; ptr[i + 3] = 255
                                } else {
                                    ptr[i] = 245; ptr[i + 1] = 246; ptr[i + 2] = 248; ptr[i + 3] = 255
                                }
                            }
                        }
                    }
                }
            }
            return ScrollshotImage(width: width, height: frameHeight, data: data)!
        }

        let frames = [
            makeDeckFrame(scrollY: 0, thumbTop: 28),
            makeDeckFrame(scrollY: 110, thumbTop: 62),
            makeDeckFrame(scrollY: 220, thumbTop: 96),
            makeDeckFrame(scrollY: 330, thumbTop: 130),
        ]

        var session = ScrollshotSession(options: .init(
            joinsInsideOverlap: true,
            allowsSingleFrameFallback: true,
            cleanStaticSidebar: true,
            detectBottomWindowCorners: false
        ))
        for frame in frames {
            _ = session.submit(frame)
        }
        let result = session.result()
        let output = try #require(result.image)
        #expect(output.height >= 580)
        #expect(session.detectedSidebarLeftWidth >= 76 && session.detectedSidebarLeftWidth <= 88,
                "即使分隔线极柔和，仍必须精准检出左侧固定侧边栏宽度，实际=\(session.detectedSidebarLeftWidth)")
        #expect(session.detectedScrollbarBand != nil, "必须检出窗口最右缘的叠加式滚动条窄带")

        output.withPixels { pixels in
            // 1. 首帧里的“光标助手”蓝条（y=148）即使在 joinsInsideOverlap 下（首段在 y≈185 或更早被接缝切过）也必须完整保留！
            let markerIdx = (148 * width + 36) * 4
            #expect(pixels[markerIdx] == 42 && pixels[markerIdx + 1] == 110 && pixels[markerIdx + 2] == 210)

            // 2. 在首帧高度以下（y >= 200），左侧边栏区域绝不允许再次出现任何蓝色“光标助手”残影！
            var repeatedMarkerPixels = 0
            for y in 200..<output.height {
                let idx = (y * width + 36) * 4
                if abs(Int(pixels[idx]) - 42) < 20 && abs(Int(pixels[idx + 2]) - 210) < 20 {
                    repeatedMarkerPixels += 1
                }
            }
            #expect(repeatedMarkerPixels == 0, "左侧固定侧边栏在下方绝不能重复切片出现残影，发现=\(repeatedMarkerPixels)")

            // 3. 右侧边缘不再残留深灰滚动条滑块 (120,120,120)。
            var residualThumbPixels = 0
            for y in 40..<(output.height - 20) {
                let idx = (y * width + (width - 8)) * 4
                if abs(Int(pixels[idx]) - 120) < 15 && abs(Int(pixels[idx + 1]) - 120) < 15 {
                    residualThumbPixels += 1
                }
            }
            #expect(residualThumbPixels == 0, "右侧叠加式滚动条滑块残影应被平滑消除，发现=\(residualThumbPixels)")
        }
    }

    @Test("后期帧在左侧出现宽滚动内容时自动撤销侧栏判定，绝不误涂正文")
    func laterWideMovingContentCancelsSidebarDetection() throws {
        let width = 360
        let frameHeight = 240
        let fullCanvas = makeRichScrollCanvas(width: width, totalHeight: 720)

        // 前两帧把左侧 80px 伪装成静态列表，第 3 帧左侧开始出现真正的全宽滚动内容。
        func makeFrame(scrollY: Int, maskLeftAsStatic: Bool) -> ScrollshotImage {
            var data = Data(count: width * frameHeight * 4)
            data.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                fullCanvas.withPixels { src in
                    for y in 0..<frameHeight {
                        for x in 0..<width {
                            let i = (y * width + x) * 4
                            if maskLeftAsStatic && x < 76 {
                                let isBar = y >= 24 && y < 180 && (y % 26 < 8) && x >= 12 && x <= 56
                                let v: UInt8 = isBar ? 50 : 250
                                ptr[i] = v; ptr[i + 1] = v; ptr[i + 2] = v; ptr[i + 3] = 255
                            } else {
                                let si = ((scrollY + y) * width + x) * 4
                                ptr[i] = src[si]; ptr[i + 1] = src[si + 1]; ptr[i + 2] = src[si + 2]; ptr[i + 3] = 255
                            }
                        }
                    }
                }
            }
            return ScrollshotImage(width: width, height: frameHeight, data: data)!
        }

        var session = ScrollshotSession(options: .init(
            joinsInsideOverlap: true,
            allowsSingleFrameFallback: true,
            cleanStaticSidebar: true
        ))
        _ = session.submit(makeFrame(scrollY: 0, maskLeftAsStatic: true))
        _ = session.submit(makeFrame(scrollY: 100, maskLeftAsStatic: true))
        _ = session.submit(makeFrame(scrollY: 200, maskLeftAsStatic: false))
        _ = session.submit(makeFrame(scrollY: 300, maskLeftAsStatic: false))

        #expect(session.detectedSidebarLeftWidth == 0, "当后续帧在左侧出现真实滚动内容时，必须撤销左侧栏判定以免误涂正文")
    }
}
