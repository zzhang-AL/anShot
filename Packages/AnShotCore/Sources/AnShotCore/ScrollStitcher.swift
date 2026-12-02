//
//  ScrollStitcher.swift
//  AnShotCore
//
//  长截图拼接的**几何粘合**：把已采纳的帧按世界坐标贴成一张长图。
//
//  ── 它不做什么 ────────────────────────────────────────────
//
//  配准、世界坐标追踪、采纳决策都在 `ScrollshotSession` 里——那里才有
//  「上一帧是谁」「用户往哪个方向滚」「这段世界区间贴过没有」的上下文。
//  本文件只做两件事：按已经定好的行区间复制像素，以及把决策整理成
//  **可审计的计划**（`Plan`）。
//
//  这样拆开之后，换配准算法不动粘合，改粘合不动配准；
//  两层各自有测试，红了的时候能立刻分辨是谁错。
//
//  ── 内存边界 ─────────────────────────────────────────────
//
//  长截图的输出内存是 `宽 × 高 × 4` 字节，很容易到几百 MB。
//  `Options.maxOutputHeight` 是行数硬上限，`Options.maxOutputPixels` 是像素数
//  硬上限（宽屏下同一行数占更多内存），到达任一上限后 `ScrollshotSession`
//  停止采纳新帧，而不是让进程被 OOM 杀掉。
//
//  ── 决策记录是产物，不是调试信息 ──────────────────────────
//
//  用户看到的长图有瑕疵时，需要能回答「是哪一帧、因为什么被丢」，
//  否则只能重截。所以 `Plan` 逐帧保留 `deltaY` / `confidence` / `verdict` /
//  `outputY` / `rows` / `warnings`，以及接缝行号。
//

import CoreGraphics
import Foundation

/// 滚动截图的拼接编排。
public enum ScrollStitcher {

    // MARK: - 参数

    public struct Options: Sendable {
        /// 顶部固定不动的行数（sticky 顶栏）。
        ///
        /// 这些行在输出图里**只应出现一次**（最顶端），后续帧的该区域要跳过，
        /// 同时把它作为配准的忽略区传给 `VerticalOverlap`。
        public var stickyHeaderRows: Int
        /// 帧顶部**不可用**的行数：视口顶部的屏幕固定元素（窗口边框、分隔带、
        /// 纯色工具栏）所占的高度，单位与帧一致（物理像素）。
        ///
        /// ── 与 `stickyHeaderRows` 的区别 ──────────────────────
        /// * `stickyHeaderRows` 是**页面自己的**固定顶栏：它属于内容，应当在
        ///   输出里出现一次（长图顶端那条导航栏），所以只跳过后续帧的该区域；
        /// * `unusableTopRows` 是**屏幕的**固定元素：它不属于页面，出现在输出里
        ///   就是伪影；更糟的是它**遮住的那些真实内容会永久丢失** —— 每帧都丢
        ///   同样多行，接缝处就缺一截，落在文字行上就是「字只有一半」。
        ///
        /// ── 为什么必须由调用方给，而不是自动检测 ──────────────
        /// 这类元素往往是**纯色**，行内对比度为 0，与「页面留白」在单帧里完全
        /// 同形，任何只看单帧像素的判据都分不开（实测：13 组相邻帧投票只有
        /// 1~6 票，而判定需要过半）。所以用**保守下限**兜底。
        ///
        /// 取大不取小：跳过更多行**不会丢内容**（那几行会由后续帧在滚出固定带
        /// 区域后覆盖，只要最小滚动量大于它），而跳得不够就会丢。
        public var unusableTopRows: Int
        /// 帧底部**不可用**的行数（底部状态栏、常驻工具条同理）。
        public var unusableBottomRows: Int
        /// 位移 ≤ 此值视为「没滚动」（重复帧）。
        public var duplicateDeltaThreshold: Int
        /// 置信度低于此值的帧需要额外判断。
        public var minConfidence: Double
        /// 「小位移」的上界：低置信度帧的位移不超过它 → 按瞬态噪声丢弃；
        /// 超过它 → 保留并告警（FAIL-OPEN）。设为 0 可关闭该判定。
        public var transientDeltaThreshold: Int
        /// 输出高度上限（像素）。
        ///
        /// 长截图的内存是 `宽 × 高 × 4` 字节，很快就是几百 MB。
        /// 必须有硬上限，到达后停止接受新帧并告警，而不是让进程被 OOM 杀掉。
        public var maxOutputHeight: Int
        /// 输出**像素数**上限（宽 × 高），默认 4800 万（约 192MB RGBA8）。
        ///
        /// 输出字节数是 `宽 × 高 × 4`，所以**固定的行数上限对宽屏不够**：
        /// 同一行数在 2 倍宽度下占 2 倍内存（例如 4K 宽 3840px、
        /// `maxOutputHeight` 32768 行 = 约 503MB）。因此行数上限之外再加一道
        /// 像素预算硬上限：会话据此把有效行数上限压到
        /// `maxOutputPixels / 宽`，两者取小。
        ///
        /// 默认值 4800 万像素 ≈ 192MB，常见窗口宽度（≤ 1920px）下
        /// 折算行数 ≥ 25000，不会改变原有的行数上限语义。
        public var maxOutputPixels: Int
        /// 传给配准的参数（`ignoreTopRows` 会自动取 `stickyHeaderRows`）。
        public var overlap: VerticalOverlap.Options
        /// 在已对齐的重叠正文中接缝，并替换接缝外的旧帧区域。
        /// 保留整个选区及两端界面，避免将旧帧底部输入栏留在长图中段。
        public var joinsInsideOverlap: Bool
        /// 保留全部采纳原图供调用方审计；关闭时只存输出实际需要的像素段。
        public var retainsSourceFrames: Bool
        /// 未滚出第二段时是否静默兜底输出首帧（交互式长截图开启，纯拼接测试默认关闭以维持既有契约）。
        public var allowsSingleFrameFallback: Bool
        /// 探测到静态固定侧边栏时，是否对首帧之外的侧栏延伸区做洁净纯底色延展覆写以消除腰斩重复。
        public var cleanStaticSidebar: Bool
        /// 是否探测窗口底部左右圆角并自动归入底帽安全余量，消除接缝黑角。
        public var detectBottomWindowCorners: Bool

        public init(
            stickyHeaderRows: Int = 0,
            duplicateDeltaThreshold: Int = 2,
            minConfidence: Double = 0.5,
            transientDeltaThreshold: Int = 40,
            maxOutputHeight: Int = 32_768,
            maxOutputPixels: Int = 48_000_000,
            overlap: VerticalOverlap.Options = VerticalOverlap.Options(),
            unusableTopRows: Int = 0,
            unusableBottomRows: Int = 0,
            joinsInsideOverlap: Bool = false,
            retainsSourceFrames: Bool = false,
            allowsSingleFrameFallback: Bool = false,
            cleanStaticSidebar: Bool = false,
            detectBottomWindowCorners: Bool = false
        ) {
            self.stickyHeaderRows = stickyHeaderRows
            self.duplicateDeltaThreshold = duplicateDeltaThreshold
            self.minConfidence = minConfidence
            self.transientDeltaThreshold = transientDeltaThreshold
            self.maxOutputHeight = maxOutputHeight
            self.maxOutputPixels = maxOutputPixels
            self.overlap = overlap
            self.unusableTopRows = unusableTopRows
            self.unusableBottomRows = unusableBottomRows
            self.joinsInsideOverlap = joinsInsideOverlap
            self.retainsSourceFrames = retainsSourceFrames
            self.allowsSingleFrameFallback = allowsSingleFrameFallback
            self.cleanStaticSidebar = cleanStaticSidebar
            self.detectBottomWindowCorners = detectBottomWindowCorners
        }
    }

    /// 一帧的处置结果。
    public struct FrameDecision: Equatable, Sendable {
        /// 在输入数组里的下标（含被丢弃的帧，因此可能不连续）。
        public let inputIndex: Int
        /// 相对上一**观察**帧的位移（像素，有符号：向下滚为正，回滚为负）；
        /// 被丢弃时仍是配准给出的值——审计需要知道「它当时被认为动了多少」。
        public let deltaY: Int
        /// 该帧的配准置信度。
        public let confidence: Double
        /// 该帧视口顶部在世界坐标中的位置。
        public let worldOffset: Int
        /// 处置结论（决定这一帧为什么被采纳或被丢）。
        public let verdict: ScrollshotSession.Verdict
        /// 该帧在输出图里的起始行；被丢弃时为 nil。
        public let outputY: Int?
        /// 该帧贡献的行数；被丢弃时为 0。
        public let rows: Int
        /// 与该帧有关的告警。
        public let warnings: [String]

        /// 是否按「重复帧」（没滚动）丢弃。
        public var discardedAsDuplicate: Bool { verdict == .duplicate }
        /// 是否按「瞬态噪声」（小位移 + 低置信度）丢弃。
        public var discardedAsTransient: Bool { verdict == .transient }

        public init(
            inputIndex: Int,
            deltaY: Int,
            confidence: Double,
            worldOffset: Int,
            verdict: ScrollshotSession.Verdict,
            outputY: Int?,
            rows: Int,
            warnings: [String]
        ) {
            self.inputIndex = inputIndex
            self.deltaY = deltaY
            self.confidence = confidence
            self.worldOffset = worldOffset
            self.verdict = verdict
            self.outputY = outputY
            self.rows = rows
            self.warnings = warnings
        }
    }

    /// 拼接计划：**逐帧的决策记录**。
    public struct Plan: Sendable {
        public let frames: [FrameDecision]
        /// 接缝在输出图里的行号。
        public let seamRows: [Int]
        public let outputWidth: Int
        public let outputHeight: Int
        /// 整体告警（配准失败、达到高度上限等）。
        public let warnings: [String]

        public init(
            frames: [FrameDecision],
            seamRows: [Int],
            outputWidth: Int,
            outputHeight: Int,
            warnings: [String]
        ) {
            self.frames = frames
            self.seamRows = seamRows
            self.outputWidth = outputWidth
            self.outputHeight = outputHeight
            self.warnings = warnings
        }
    }

    /// 没有东西可交付时的原因。
    public enum Failure: Error, Equatable {
        /// 输入不足 2 帧：拼出来的只会等于第一帧。
        case notEnoughFrames(Int)
        /// 除首帧外没有任何帧被接受，输出只会等于第一帧。
        case noAcceptedFrame
        /// 首帧为空（宽或高为 0）。
        case emptyFirstFrame
    }

    public struct Result: Sendable {
        /// 拼好的长图；失败时为 nil。
        public let image: ScrollshotImage?
        public let plan: Plan
        public let failure: Failure?

        public init(image: ScrollshotImage?, plan: Plan, failure: Failure?) {
            self.image = image
            self.plan = plan
            self.failure = failure
        }
    }

    // MARK: - 入口

    /// 一次性拼接：帧序列 → 世界坐标追踪 → 粘合。
    ///
    /// 会话（`ScrollshotController`）为了实时门控与预览会自己驱动
    /// `ScrollshotSession`；这个入口服务于「手上已经有一串帧」的调用方与测试。
    ///
    /// 只要还有一帧可用就产出结果；只有「确实没有东西可交付」才返回 `failure`。
    public static func stitch(frames: [ScrollshotImage], options: Options = Options()) -> Result {
        var session = ScrollshotSession(options: options)
        for frame in frames {
            session.submit(frame)
        }
        return session.result()
    }

    // MARK: - 合成

    /// 把各段的指定行贴到输出缓冲上。
    ///
    /// 只做整数下标的内存复制；区间合法性已在决策阶段保证，这里仍做防御性裁剪
    /// （越界的 `memcpy` 会直接崩进程，而不是产出一张错图）。
    static func compose(
        segments: [(source: ScrollshotImage, sourceY: Int, rows: Int, outputY: Int)],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace? = nil
    ) -> ScrollshotImage? {
        guard width > 0, height > 0 else { return nil }
        var buffer = Data(count: width * height * 4)
        // 直接在预分配缓冲上写完，再把这块内存**移交**给结果。
        //
        // 早期版本在闭包里把指针缓冲再复制成数组后返回：那会额外复制一整张
        // 宽×高×4 的输出图（长图常达数百 MB），峰值内存瞬间翻倍——正是本模块
        // 要防的 OOM。闭包只负责填像素，结果在闭包外用同一块 `buffer` 构造。
        let filled = buffer.withUnsafeMutableBytes { rawOutput -> Bool in
            guard let out = rawOutput.bindMemory(to: UInt8.self).baseAddress else { return false }
            let bytesPerRow = width * 4
            let totalBytes = width * height * 4
            for segment in segments {
                let rows = min(segment.rows, height - segment.outputY)
                guard rows > 0 else { continue }
                segment.source.withPixels { source in
                    guard let src = source.baseAddress else { return }
                    for row in 0..<rows {
                        let sourceOffset = (segment.sourceY + row) * bytesPerRow
                        let outputOffset = (segment.outputY + row) * bytesPerRow
                        guard sourceOffset >= 0, sourceOffset + bytesPerRow <= source.count,
                              outputOffset >= 0, outputOffset + bytesPerRow <= totalBytes else { continue }
                        memcpy(out + outputOffset, src + sourceOffset, bytesPerRow)
                    }
                }
            }
            return true
        }
        guard filled else { return nil }
        return ScrollshotImage(
            width: width,
            height: height,
            data: buffer,
            colorSpace: colorSpace ?? segments.first?.source.colorSpace
        )
    }

    /// 对静态固定侧边栏在首帧高度之外的延伸区做洁净底色延展，避免左侧栏导航菜单在长图中段被腰斩或反复克隆。
    ///
    /// - Parameters:
    ///   - image: 已合成的整幅长图。
    ///   - firstFrameHeight: 首帧底端在输出图中的行号（首帧内侧栏完整保留）。
    ///   - leftWidth: 左侧固定侧边栏宽度（像素），`< 24` 视为无左侧栏。
    ///   - rightWidth: 右侧固定侧边栏宽度（像素），`< 24` 视为无右侧栏。
    ///   - bottomFooterRows: 输出底部的全宽固定底栏行数（像素），延展涂刷严格避开该区域以免破坏页脚/输入栏。
    ///   - sourceFirstFrame: 原始首帧图像（可选）。当开启 `joinsInsideOverlap` 时，首帧下半截可能已被后续接缝覆盖切片；
    ///     传入首帧后，先将首帧完整的静态侧边栏像素无损还原回长图顶部，再向下做洁净底色延展与分隔线延续。
    ///   - firstFrameOutputTop: 首帧顶部在输出图中的行号（仅向下滚动时恒为 0）。
    /// - Returns: 处理后的长图（无需处理时原样返回，零拷贝）。
    public static func extendSidebarBackground(
        in image: ScrollshotImage,
        firstFrameHeight: Int,
        leftWidth: Int,
        rightWidth: Int = 0,
        bottomFooterRows: Int = 0,
        topHeaderRows: Int = 0,
        sourceFirstFrame: ScrollshotImage? = nil,
        firstFrameOutputTop: Int = 0
    ) -> ScrollshotImage {
        let width = image.width
        let height = image.height
        let header = max(0, min(topHeaderRows, height))
        let footer = max(0, min(bottomFooterRows, height - header))
        let effectiveLeft = (leftWidth >= 24 && leftWidth <= width / 2) ? leftWidth : 0
        let effectiveRight = (rightWidth >= 24 && rightWidth <= width / 2 && effectiveLeft + rightWidth < width - 32) ? rightWidth : 0
        guard effectiveLeft > 0 || effectiveRight > 0 else { return image }

        let topAnchor: Int
        let fillStartY: Int
        if let first = sourceFirstFrame, first.width == width {
            // 有完整首帧时将首帧侧边栏紧贴全宽顶栏下方锚定还原，避免向上滚动时破坏顶部标题栏或让侧栏悬空于中段。
            topAnchor = header
            let sidebarBodyRows = max(0, first.height - header - footer)
            fillStartY = min(height - footer, header + sidebarBodyRows)
        } else {
            topAnchor = max(header, min(height - footer, firstFrameOutputTop))
            fillStartY = max(topAnchor, min(height - footer, firstFrameHeight - footer))
        }
        let fillEndY = max(fillStartY, height - footer)
        guard (fillEndY > fillStartY || topAnchor > header || sourceFirstFrame != nil), fillStartY >= max(16, header) else { return image }

        var data = image.data
        let bytesPerRow = width * 4

        /// 优先对侧边栏主体像素做色桶众数采样，避开按钮文字或选中蓝底；若底部区域本来就是纯净留白，
        /// 则取底部中位色以确保与首帧底缘 0 色差无缝衔接。
        func sampleCleanBackground(
            from source: ScrollshotImage,
            xStart: Int,
            xEnd: Int,
            sourceBottomY: Int
        ) -> (UInt8, UInt8, UInt8, UInt8) {
            let safeStart = max(0, xStart + 4)
            let safeEnd = min(source.width, xEnd - 4)
            guard safeStart < safeEnd else { return (255, 255, 255, 255) }
            let srcBPR = source.width * 4
            let stepX = max(1, (safeEnd - safeStart) / 16)

            // 1) 先检查底部内缩 20px 内是否是一致纯净留白（无文字干扰）
            let rowStart = max(0, min(source.height - 1, sourceBottomY - 20))
            let rowEnd = max(rowStart + 1, min(source.height, sourceBottomY - 4))
            var bottomR: [UInt8] = []
            var bottomG: [UInt8] = []
            var bottomB: [UInt8] = []
            source.withPixels { pixels in
                for y in stride(from: rowStart, to: rowEnd, by: 2) {
                    for x in stride(from: safeStart, to: safeEnd, by: stepX) {
                        let i = y * srcBPR + x * 4
                        guard i + 2 < pixels.count else { continue }
                        bottomR.append(pixels[i])
                        bottomG.append(pixels[i + 1])
                        bottomB.append(pixels[i + 2])
                    }
                }
            }
            if !bottomR.isEmpty {
                bottomR.sort(); bottomG.sort(); bottomB.sort()
                let mid = bottomR.count / 2
                let medR = Int(bottomR[mid]), medG = Int(bottomG[mid]), medB = Int(bottomB[mid])
                var outliers = 0
                for idx in bottomR.indices {
                    let diff = abs(Int(bottomR[idx]) - medR) + abs(Int(bottomG[idx]) - medG) + abs(Int(bottomB[idx]) - medB)
                    if diff > 18 { outliers += 1 }
                }
                // 底部 90% 以上一致：纯留白，直接采底部中位色保证零色差衔接。
                if outliers * 10 <= bottomR.count {
                    return (bottomR[mid], bottomG[mid], bottomB[mid], 255)
                }
            }

            // 2) 底部存在文字或控件时，对整栏做量化色桶众数采样，精准拿到真正的侧栏背景色。
            var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
            let scanEndY = max(1, min(source.height, sourceBottomY))
            let stepY = max(2, scanEndY / 64)
            source.withPixels { pixels in
                for y in stride(from: 8, to: scanEndY, by: stepY) {
                    for x in stride(from: safeStart, to: safeEnd, by: stepX) {
                        let i = y * srcBPR + x * 4
                        guard i + 2 < pixels.count else { continue }
                        let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                        let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                        if var entry = buckets[key] {
                            entry.count += 1
                            entry.sumR += r
                            entry.sumG += g
                            entry.sumB += b
                            buckets[key] = entry
                        } else {
                            buckets[key] = (1, r, g, b)
                        }
                    }
                }
            }
            if let dominant = buckets.values.max(by: { $0.count < $1.count }), dominant.count > 0 {
                return (
                    UInt8(dominant.sumR / dominant.count),
                    UInt8(dominant.sumG / dominant.count),
                    UInt8(dominant.sumB / dominant.count),
                    255
                )
            }
            return (255, 255, 255, 255)
        }

        /// 采样侧栏分隔线列的中位颜色，使延展段的 1px 分隔线笔直连贯、不被脏帧污染。
        func sampleDividerColumnColor(
            from source: ScrollshotImage,
            columnX: Int,
            sourceBottomY: Int
        ) -> (UInt8, UInt8, UInt8, UInt8)? {
            guard columnX >= 0, columnX < source.width else { return nil }
            let srcBPR = source.width * 4
            let yStart = max(8, min(source.height - 1, sourceBottomY / 6))
            let yEnd = max(yStart + 1, min(source.height, sourceBottomY - 8))
            var rs: [UInt8] = [], gs: [UInt8] = [], bs: [UInt8] = []
            let stepY = max(2, (yEnd - yStart) / 32)
            source.withPixels { pixels in
                for y in stride(from: yStart, to: yEnd, by: stepY) {
                    let i = y * srcBPR + columnX * 4
                    guard i + 2 < pixels.count else { continue }
                    rs.append(pixels[i]); gs.append(pixels[i + 1]); bs.append(pixels[i + 2])
                }
            }
            guard !rs.isEmpty else { return nil }
            rs.sort(); gs.sort(); bs.sort()
            let mid = rs.count / 2
            return (rs[mid], gs[mid], bs[mid], 255)
        }

        /// 判断首帧侧栏底缘是否正好切在文字/控件上，避免硬边腰斩。
        func bottomEdgeHasTruncatedContent(
            in source: ScrollshotImage,
            xStart: Int,
            xEnd: Int,
            edgeY: Int,
            bg: (UInt8, UInt8, UInt8, UInt8)
        ) -> Bool {
            let safeStart = max(0, xStart + 4)
            let safeEnd = min(source.width, xEnd - 4)
            let yStart = max(0, edgeY - 8)
            let yEnd = min(source.height, edgeY)
            guard safeStart < safeEnd, yStart < yEnd else { return false }
            let srcBPR = source.width * 4
            var total = 0
            var nonBg = 0
            source.withPixels { pixels in
                for y in yStart..<yEnd {
                    for x in stride(from: safeStart, to: safeEnd, by: 2) {
                        let i = y * srcBPR + x * 4
                        guard i + 2 < pixels.count else { continue }
                        total += 1
                        let diff = abs(Int(pixels[i]) - Int(bg.0))
                            + abs(Int(pixels[i + 1]) - Int(bg.1))
                            + abs(Int(pixels[i + 2]) - Int(bg.2))
                        if diff > 24 { nonBg += 1 }
                    }
                }
            }
            return total > 0 && nonBg * 100 >= total * 6
        }

        let sampleSource = sourceFirstFrame ?? image
        let sampleBottomY = sourceFirstFrame.map { max(16, $0.height - footer) } ?? fillStartY

        let leftColor = effectiveLeft > 0
            ? sampleCleanBackground(from: sampleSource, xStart: 0, xEnd: effectiveLeft, sourceBottomY: sampleBottomY)
            : nil
        let rightColor = effectiveRight > 0
            ? sampleCleanBackground(from: sampleSource, xStart: width - effectiveRight, xEnd: width, sourceBottomY: sampleBottomY)
            : nil

        let leftDividerColor = (effectiveLeft > 0 && sourceFirstFrame != nil)
            ? sampleDividerColumnColor(from: sampleSource, columnX: effectiveLeft - 1, sourceBottomY: sampleBottomY)
            : nil
        let rightDividerColor = (effectiveRight > 0 && sourceFirstFrame != nil)
            ? sampleDividerColumnColor(from: sampleSource, columnX: width - effectiveRight, sourceBottomY: sampleBottomY)
            : nil

        let shouldFeatherLeft = leftColor.map {
            bottomEdgeHasTruncatedContent(in: sampleSource, xStart: 0, xEnd: effectiveLeft, edgeY: sampleBottomY, bg: $0)
        } ?? false
        let shouldFeatherRight = rightColor.map {
            bottomEdgeHasTruncatedContent(in: sampleSource, xStart: width - effectiveRight, xEnd: width, edgeY: sampleBottomY, bg: $0)
        } ?? false

        data.withUnsafeMutableBytes { rawOut in
            guard let out = rawOut.bindMemory(to: UInt8.self).baseAddress else { return }

            // 1) 若传入原始首帧，先无损还原首帧高度内的完整侧边栏像素（严格避开顶部全宽标题栏与底部全宽底栏），
            //    根治 joinsInsideOverlap 在首帧中段造成的腰斩克隆。
            if let first = sourceFirstFrame, first.width == width {
                let restoreRows = min(max(0, first.height - header - footer), max(0, height - footer - header))
                let firstBPR = first.width * 4
                first.withPixels { src in
                    guard let srcBase = src.baseAddress else { return }
                    for dy in 0..<restoreRows {
                        let y = header + dy
                        let srcRow = y * firstBPR
                        let outRow = y * bytesPerRow
                        if effectiveLeft > 0 {
                            memcpy(out + outRow, srcBase + srcRow, effectiveLeft * 4)
                        }
                        if effectiveRight > 0 {
                            let startX = width - effectiveRight
                            memcpy(out + outRow + startX * 4, srcBase + srcRow + startX * 4, effectiveRight * 4)
                        }
                    }
                }
            }

            // 2) 若首帧侧栏底端正好裁切在菜单文字上，对底端 20px 做向洁净底色的平滑渐隐，消除突兀截断。
            let featherRows = 20
            if shouldFeatherLeft, let c = leftColor, fillStartY > topAnchor + featherRows {
                let fillEnd = max(0, effectiveLeft - 1)
                for dy in 0..<featherRows {
                    let y = fillStartY - featherRows + dy
                    let t = Double(dy + 1) / Double(featherRows)
                    let alpha = t * t * (3 - 2 * t)
                    let inv = 1.0 - alpha
                    let rowOffset = y * bytesPerRow
                    for x in 0..<fillEnd {
                        let i = rowOffset + x * 4
                        out[i] = UInt8(min(255, max(0, Int((Double(out[i]) * inv + Double(c.0) * alpha).rounded()))))
                        out[i + 1] = UInt8(min(255, max(0, Int((Double(out[i + 1]) * inv + Double(c.1) * alpha).rounded()))))
                        out[i + 2] = UInt8(min(255, max(0, Int((Double(out[i + 2]) * inv + Double(c.2) * alpha).rounded()))))
                    }
                }
            }
            if shouldFeatherRight, let c = rightColor, fillStartY > topAnchor + featherRows {
                let fillStart = min(width, width - effectiveRight + 1)
                for dy in 0..<featherRows {
                    let y = fillStartY - featherRows + dy
                    let t = Double(dy + 1) / Double(featherRows)
                    let alpha = t * t * (3 - 2 * t)
                    let inv = 1.0 - alpha
                    let rowOffset = y * bytesPerRow
                    for x in fillStart..<width {
                        let i = rowOffset + x * 4
                        out[i] = UInt8(min(255, max(0, Int((Double(out[i]) * inv + Double(c.0) * alpha).rounded()))))
                        out[i + 1] = UInt8(min(255, max(0, Int((Double(out[i + 1]) * inv + Double(c.1) * alpha).rounded()))))
                        out[i + 2] = UInt8(min(255, max(0, Int((Double(out[i + 2]) * inv + Double(c.2) * alpha).rounded()))))
                    }
                }
            }

            // 3) 对首帧上方（向上滚动场景）与首帧以下延伸区做洁净底色延展 + 笔直延续分隔线。
            func fillRow(_ y: Int) {
                let rowOffset = y * bytesPerRow
                if let c = leftColor {
                    let fillEnd = max(0, effectiveLeft - 1)
                    for x in 0..<fillEnd {
                        let i = rowOffset + x * 4
                        out[i] = c.0
                        out[i + 1] = c.1
                        out[i + 2] = c.2
                        out[i + 3] = c.3
                    }
                    if let sep = leftDividerColor, effectiveLeft > 0 {
                        let i = rowOffset + (effectiveLeft - 1) * 4
                        out[i] = sep.0
                        out[i + 1] = sep.1
                        out[i + 2] = sep.2
                        out[i + 3] = sep.3
                    }
                }
                if let c = rightColor {
                    let fillStart = min(width, width - effectiveRight + 1)
                    for x in fillStart..<width {
                        let i = rowOffset + x * 4
                        out[i] = c.0
                        out[i + 1] = c.1
                        out[i + 2] = c.2
                        out[i + 3] = c.3
                    }
                    if let sep = rightDividerColor, effectiveRight > 0 {
                        let i = rowOffset + (width - effectiveRight) * 4
                        out[i] = sep.0
                        out[i + 1] = sep.1
                        out[i + 2] = sep.2
                        out[i + 3] = sep.3
                    }
                }
            }

            if topAnchor > header {
                for y in header..<topAnchor {
                    fillRow(y)
                }
            }
            for y in fillStartY..<fillEndY {
                fillRow(y)
            }
        }
        return ScrollshotImage(width: width, height: height, data: data, colorSpace: image.colorSpace) ?? image
    }

    /// 消除长图右侧因多帧拼接残留的叠加式滚动条滑块伪影。
    ///
    /// 仅对紧贴右缘的滚动条窄带中与左邻纯色参考背离的中性灰滑块像素进行平滑修复，
    /// 保留非灰度彩色内容与顶部/底部窗口圆角区，不破坏任何正文卡片边框。
    public static func cleanOverlayScrollbar(
        in image: ScrollshotImage,
        band: ScrollshotScrollbarBand,
        topMargin: Int = 0,
        bottomMargin: Int = 0
    ) -> ScrollshotImage {
        let width = image.width
        let height = image.height
        let minX = max(2, min(width - 1, band.minX))
        let maxX = max(minX, min(width - 1, band.maxX))
        guard maxX - minX + 1 <= 28, minX >= 4 else { return image }
        let startY = max(0, min(height, topMargin))
        let endY = max(startY, height - max(0, bottomMargin))
        guard endY > startY else { return image }

        var data = image.data
        let bytesPerRow = width * 4
        let leftRefX = minX - 2
        let rightRefX = min(width - 2, maxX + 1)

        // 先按滚动条中心列采样整幅长图的轨道中位底色，防止邻接行被卡片边框误带。
        let midX = (minX + maxX) / 2
        var trackRs: [UInt8] = [], trackGs: [UInt8] = [], trackBs: [UInt8] = []
        let sampleStep = max(2, (endY - startY) / 64)
        image.withPixels { pixels in
            for y in stride(from: startY, to: endY, by: sampleStep) {
                let i = (y * width + midX) * 4
                trackRs.append(pixels[i]); trackGs.append(pixels[i + 1]); trackBs.append(pixels[i + 2])
            }
        }
        guard !trackRs.isEmpty else { return image }
        trackRs.sort(); trackGs.sort(); trackBs.sort()
        let tMid = trackRs.count / 2
        let trackR = Int(trackRs[tMid]), trackG = Int(trackGs[tMid]), trackB = Int(trackBs[tMid])

        data.withUnsafeMutableBytes { rawOut in
            guard let out = rawOut.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in startY..<endY {
                let rowOffset = y * bytesPerRow
                let lIdx = rowOffset + leftRefX * 4
                let rIdx = rowOffset + rightRefX * 4
                let lDiffTrack = abs(Int(out[lIdx]) - trackR) + abs(Int(out[lIdx + 1]) - trackG) + abs(Int(out[lIdx + 2]) - trackB)
                let rDiffTrack = abs(Int(out[rIdx]) - trackR) + abs(Int(out[rIdx + 1]) - trackG) + abs(Int(out[rIdx + 2]) - trackB)
                // 优先取更贴近轨道底色的那一侧邻接像素（既平滑延续水平分割线，也不受紧邻卡片边框污染）。
                let refIdx = (rightRefX > maxX && rDiffTrack < lDiffTrack) ? rIdx : lIdx
                let rRef = Int(out[refIdx])
                let gRef = Int(out[refIdx + 1])
                let bRef = Int(out[refIdx + 2])
                let aRef = out[refIdx + 3]

                // 只在窄带内确实存在中性灰滑块像素（相对左邻参考色差显著）时修复该行窄带，
                // 水平细分隔线与左邻同色，天然免触碰或保持连贯。
                var hasNeutralThumb = false
                var hasChromaticContent = false
                for x in minX...maxX {
                    let i = rowOffset + x * 4
                    let r = Int(out[i]), g = Int(out[i + 1]), b = Int(out[i + 2])
                    let diffRef = abs(r - rRef) + abs(g - gRef) + abs(b - bRef)
                    guard diffRef >= 24 else { continue }
                    let chroma = max(abs(r - g), max(abs(r - b), abs(g - b)))
                    if chroma <= 22 {
                        hasNeutralThumb = true
                    } else {
                        hasChromaticContent = true
                    }
                }
                guard hasNeutralThumb, !hasChromaticContent else { continue }

                for x in minX...maxX {
                    let i = rowOffset + x * 4
                    out[i] = UInt8(rRef)
                    out[i + 1] = UInt8(gRef)
                    out[i + 2] = UInt8(bRef)
                    out[i + 3] = aRef
                }
            }
        }
        return ScrollshotImage(width: width, height: height, data: data, colorSpace: image.colorSpace) ?? image
    }
}
