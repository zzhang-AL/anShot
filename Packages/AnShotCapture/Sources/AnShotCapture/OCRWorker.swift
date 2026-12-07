//
//  OCRWorker.swift
//  AnShotCapture
//
//  本地 Apple Vision OCR 独立短命工作子进程（内存隔离专项）。
//
//  ── 为什么必须将本地 Vision OCR 移出主进程 ─────────────────────
//
//  Apple `Vision.framework` 的 `VNRecognizeTextRequest` 会在当前进程内
//  全局缓存加载过的 Espresso / CoreML 深度学习识别模型权重（实测约 35–45 MB，
//  含单个 12 MB 的 `Espresso::blob<float, 4>` 权重张量与数千个算子内核），
//  且系统不提供任何卸载 API。一旦在主进程执行过一次本地 OCR，这部分内存会
//  永久锁死到 App 退出，`malloc_zone_pressure_relief` 也无法回收。
//
//  ── 工作机制（按需懒启动 + 热复用 + 空闲自动退出）──────────────
//
//  1. 平时未调用 OCR 时：0 子进程、0 Vision / Espresso 内存占用。
//  2. 首次触发本地 OCR（或二维码检测）：主进程通过 `Process` 拉起自身二进制
//     的 `--ocr-worker` 无界面子进程，经由私有匿名 stdin/stdout 管道发送
//     长度前缀二进制请求帧 + 原始 RGBA 像素数据（零磁盘截图文件残留）。
//  3. 连续多次 OCR / 原位翻译：复用同一温热子进程，规避冷加载延迟。
//  4. 空闲达到阈值（默认 45 秒）无新请求：子进程在 `poll()` 超时后自行
//     `exit(0)`，操作系统 100% 瞬间回收全部 Espresso / CoreML 模型与堆碎片。
//  5. 主进程退出或意外崩溃：内核自动关闭管道，子进程收到 EOF 立即退出，
//     天然 0 孤儿进程。
//  6. 子进程不可用或启动异常：自动记录日志并安全降级到进程内执行，确保用户
//     文字识别功能永不中断。
//

import AnShotCore
import CoreGraphics
import Darwin
import Foundation
import os

private let workerLogger = Logger(subsystem: "com.anshot.app", category: "ocr-worker")

// MARK: - 跨进程二进制协议

/// OCR 工作子进程的命令行标志、限额与帧协议工具。
public enum OCRWorkerProtocol {

    /// 子进程入口启动标志（必须在 `main.swift` 中早于 `NSApplication` 拦截）。
    public static let workerFlag = "--ocr-worker"

    /// 可选空闲退出秒数标志（默认 120 秒；单测可注入更短值验证自动退出）。
    public static let idleTimeoutFlag = "--ocr-worker-idle-seconds"

    /// 默认空闲自动退出时长（秒）：2 分钟内连续识字保持热复用，超时自动退出 100% 释放模型内存。
    public static let defaultIdleTimeout: TimeInterval = 120

    /// 单次请求元数据 JSON 上限（64 KB）。
    static let maxHeaderBytes = 64 * 1024

    /// 单帧图像 RGBA 原始像素上限（256 MB，足以容纳 6400 万像素超长图）。
    static let maxImageBytes = 256 * 1024 * 1024

    /// 单次响应 JSON 上限（16 MB）。
    static let maxResponseBytes = 16 * 1024 * 1024

    /// 跨进程请求头。
    struct Request: Codable, Sendable {
        enum Operation: String, Codable, Sendable {
            case recognizeText
            case detectBarcodes
            case ping
        }

        let operation: Operation
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let languages: [String]?
        let languagePreference: OCRLanguagePreference
        let detectBarcodes: Bool
    }

    /// 跨进程 OCR 单行载荷（与 `OCRTextLine` 一一无损映射）。
    struct LinePayload: Codable, Sendable, Equatable {
        let text: String
        let candidates: [String]
        let confidence: Double
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        init(from line: OCRTextLine) {
            self.text = line.text
            self.candidates = line.candidates
            self.confidence = line.confidence
            self.x = line.boundingBox.origin.x
            self.y = line.boundingBox.origin.y
            self.width = line.boundingBox.size.width
            self.height = line.boundingBox.size.height
        }

        func toModel() -> OCRTextLine {
            OCRTextLine(
                text: text,
                candidates: candidates,
                confidence: confidence,
                boundingBox: PixelRect(
                    origin: PixelPoint(x: x, y: y),
                    size: PixelSize(width: width, height: height)
                )
            )
        }
    }

    /// 跨进程 OCR 结果载荷（与 `OCRResult` 一一无损映射）。
    struct ResultPayload: Codable, Sendable, Equatable {
        let lines: [LinePayload]
        let imagePixelWidth: Double
        let imagePixelHeight: Double
        let coordinateCapability: String
        let barcodes: [BarcodeItem]

        init(from result: OCRResult) {
            self.lines = result.lines.map(LinePayload.init)
            self.imagePixelWidth = result.imagePixelSize.width
            self.imagePixelHeight = result.imagePixelSize.height
            self.coordinateCapability = result.coordinateCapability.rawValue
            self.barcodes = result.barcodes
        }

        func toModel() -> OCRResult {
            let capability = OCRCoordinateCapability(rawValue: coordinateCapability) ?? .precise
            return OCRResult(
                lines: lines.map { $0.toModel() },
                imagePixelSize: PixelSize(width: imagePixelWidth, height: imagePixelHeight),
                coordinateCapability: capability,
                barcodes: barcodes
            )
        }
    }

    /// 跨进程响应体。
    struct Response: Codable, Sendable {
        let ok: Bool
        let errorMessage: String?
        let result: ResultPayload?
        let barcodes: [BarcodeItem]?
    }

    /// 将任意 `CGImage` 规范化为紧致 8-bit sRGB RGBA 原始字节缓冲（零磁盘落盘）。
    static func encodeRGBA(from image: CGImage) -> (width: Int, height: Int, bytesPerRow: Int, data: Data)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (byteCount, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, byteCount > 0, byteCount <= maxImageBytes else { return nil }

        return autoreleasepool {
            var data = Data(count: byteCount)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

            let drawn: Bool = data.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      let context = CGContext(
                          data: baseAddress,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            return (width, height, bytesPerRow, data)
        }
    }

    /// 从紧致 8-bit sRGB RGBA 原始字节缓冲零拷贝重建 `CGImage`。
    static func decodeRGBA(width: Int, height: Int, bytesPerRow: Int, data: Data) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (minRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= minRowBytes else { return nil }
        let (expectedBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, expectedBytes > 0, expectedBytes <= maxImageBytes, data.count == expectedBytes else {
            return nil
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // MARK: 底层长度前缀管道读写

    enum FrameIOError: Error, Equatable {
        case eof
        case timedOut
        case brokenPipe(Int32)
        case payloadTooLarge(Int)
        case invalidEncoding
    }

    /// 对单个管道文件描述符开启 `F_SETNOSIGPIPE`，防止对端退出时触发全局 `SIGPIPE` 终止进程。
    static func suppressSIGPIPE(on fd: Int32) {
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    /// 写入单帧（4 字节大端长度头 + 原始载荷）。
    static func writeFrame(_ payload: Data, to fd: Int32) throws {
        guard payload.count <= Int(UInt32.max) else {
            throw FrameIOError.payloadTooLarge(payload.count)
        }
        var bigEndianLength = UInt32(payload.count).bigEndian
        let header = withUnsafeBytes(of: &bigEndianLength) { Data($0) }
        try writeAll(header, to: fd)
        if !payload.isEmpty {
            try writeAll(payload, to: fd)
        }
    }

    /// 读取单帧（4 字节大端长度头 + 原始载荷），支持带超时的 `poll` 阻塞等待。
    static func readFrame(from fd: Int32, maxBytes: Int, timeoutMs: Int32) throws -> Data {
        let header = try readExact(from: fd, count: 4, timeoutMs: timeoutMs)
        let rawLength = header.withUnsafeBytes { ptr -> UInt32 in
            var value: UInt32 = 0
            memcpy(&value, ptr.baseAddress!, 4)
            return UInt32(bigEndian: value)
        }
        let length = Int(rawLength)
        guard length <= maxBytes else {
            throw FrameIOError.payloadTooLarge(length)
        }
        if length == 0 {
            return Data()
        }
        return try readExact(from: fd, count: length, timeoutMs: timeoutMs)
    }

    /// 等待文件描述符变为可读（`true` 表示可读或对端关闭，`false` 表示空闲超时）。
    static func waitForReadable(fd: Int32, timeoutMs: Int32) throws -> Bool {
        var remaining = timeoutMs
        let deadlineNs: UInt64? = timeoutMs >= 0
            ? DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
            : nil

        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, remaining)
            if rc > 0 {
                if (pfd.revents & Int16(POLLNVAL)) != 0 {
                    throw FrameIOError.brokenPipe(EBADF)
                }
                return true
            }
            if rc == 0 {
                return false
            }
            let err = errno
            if err == EINTR {
                if let deadlineNs {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now >= deadlineNs {
                        return false
                    }
                    remaining = Int32(min(UInt64(Int32.max), (deadlineNs - now) / 1_000_000))
                }
                continue
            }
            throw FrameIOError.brokenPipe(err)
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw FrameIOError.brokenPipe(err)
                } else {
                    throw FrameIOError.brokenPipe(EPIPE)
                }
            }
        }
    }

    private static func readExact(from fd: Int32, count: Int, timeoutMs: Int32) throws -> Data {
        guard count > 0 else { return Data() }
        var result = Data(count: count)
        let deadlineNs: UInt64? = timeoutMs >= 0
            ? DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
            : nil

        try result.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let waitMs: Int32
                if let deadlineNs {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now >= deadlineNs {
                        throw FrameIOError.timedOut
                    }
                    waitMs = Int32(min(UInt64(Int32.max), max(1, (deadlineNs - now) / 1_000_000)))
                } else {
                    waitMs = -1
                }

                let ready = try waitForReadable(fd: fd, timeoutMs: waitMs)
                guard ready else {
                    throw FrameIOError.timedOut
                }

                let readBytes = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if readBytes > 0 {
                    offset += readBytes
                } else if readBytes == 0 {
                    throw FrameIOError.eof
                } else {
                    let err = errno
                    if err == EINTR || err == EAGAIN { continue }
                    throw FrameIOError.brokenPipe(err)
                }
            }
        }
        return result
    }
}

// MARK: - 子进程入口（`--ocr-worker`）

/// 本地 Vision OCR 独立短命工作子进程主入口。
public enum OCRWorkerMain {

    /// 判断命令行参数是否为独立 OCR 工作子进程模式。
    public static func isWorkerLaunch(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.dropFirst().contains(OCRWorkerProtocol.workerFlag)
    }

    /// 从命令行参数解析空闲退出秒数（非法或缺失时回退默认值）。
    public static func parseIdleTimeout(from arguments: [String]) -> TimeInterval {
        let args = Array(arguments.dropFirst())
        for (index, token) in args.enumerated() {
            if token == OCRWorkerProtocol.idleTimeoutFlag, index + 1 < args.count,
               let parsed = Double(args[index + 1]), parsed.isFinite {
                return min(600, max(0.2, parsed))
            }
            let prefix = OCRWorkerProtocol.idleTimeoutFlag + "="
            if token.hasPrefix(prefix),
               let parsed = Double(token.dropFirst(prefix.count)), parsed.isFinite {
                return min(600, max(0.2, parsed))
            }
        }
        return OCRWorkerProtocol.defaultIdleTimeout
    }

    /// 以无界面纯计算模式运行 OCR 工作子进程，空闲超时或父进程断开后自动退出并返回退出码 `0`。
    public static func runBlocking(arguments: [String] = CommandLine.arguments) -> Int32 {
        // 禁止子进程再次派生子进程，彻底杜绝递归。
        TextRecognizer.disableIsolatedWorker()

        // 屏蔽 SIGPIPE，防止父进程提前退出导致异常信号终止。
        signal(SIGPIPE, SIG_IGN)

        // 将协议输出通道独立保存到专用 fd，并把 STDOUT 重定向到 /dev/null，
        // 杜绝 Vision / CoreML / Metal 底层框架向 stdout 打印调试信息破坏二进制协议帧。
        let protocolOutFD = dup(STDOUT_FILENO)
        guard protocolOutFD >= 0 else { return 1 }
        OCRWorkerProtocol.suppressSIGPIPE(on: protocolOutFD)

        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            dup2(devNull, STDOUT_FILENO)
            close(devNull)
        }

        let idleTimeout = parseIdleTimeout(from: arguments)
        let exitCode = runLoop(
            inputFD: STDIN_FILENO,
            outputFD: protocolOutFD,
            idleTimeout: idleTimeout
        ) { request, imageData in
            handleRequest(request, imageData: imageData)
        }
        close(protocolOutFD)
        return exitCode
    }

    /// 可测试的同步请求主循环：阻塞等待新帧，空闲超时或 EOF 干净退出。
    static func runLoop(
        inputFD: Int32,
        outputFD: Int32,
        idleTimeout: TimeInterval,
        handler: (OCRWorkerProtocol.Request, Data) -> OCRWorkerProtocol.Response
    ) -> Int32 {
        OCRWorkerProtocol.suppressSIGPIPE(on: outputFD)
        let idleTimeoutMs = Int32(min(Double(Int32.max), max(50, idleTimeout * 1000.0)))
        let frameReadTimeoutMs: Int32 = 30_000
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while true {
            let ready: Bool
            do {
                ready = try OCRWorkerProtocol.waitForReadable(fd: inputFD, timeoutMs: idleTimeoutMs)
            } catch {
                return 0
            }
            // 空闲到期无新请求：优雅退出，交由操作系统 100% 回收 Espresso / CoreML 模型内存。
            if !ready {
                return 0
            }

            let keepGoing: Bool = autoreleasepool {
                let headerData: Data
                let imageData: Data
                do {
                    headerData = try OCRWorkerProtocol.readFrame(
                        from: inputFD,
                        maxBytes: OCRWorkerProtocol.maxHeaderBytes,
                        timeoutMs: frameReadTimeoutMs
                    )
                    imageData = try OCRWorkerProtocol.readFrame(
                        from: inputFD,
                        maxBytes: OCRWorkerProtocol.maxImageBytes,
                        timeoutMs: frameReadTimeoutMs
                    )
                } catch OCRWorkerProtocol.FrameIOError.eof {
                    return false
                } catch {
                    return false
                }

                let response: OCRWorkerProtocol.Response
                if let request = try? decoder.decode(OCRWorkerProtocol.Request.self, from: headerData) {
                    response = handler(request, imageData)
                } else {
                    response = OCRWorkerProtocol.Response(
                        ok: false,
                        errorMessage: "OCR 工作子进程收到无法解析的请求头",
                        result: nil,
                        barcodes: nil
                    )
                }

                guard let responseData = try? encoder.encode(response) else {
                    return false
                }
                do {
                    try OCRWorkerProtocol.writeFrame(responseData, to: outputFD)
                } catch {
                    return false
                }
                return true
            }

            // 每次识别收尾顺手压缩 worker 自身临时堆页。
            _ = malloc_zone_pressure_relief(nil, 0)
            if !keepGoing {
                return 0
            }
        }
    }

    private static func handleRequest(
        _ request: OCRWorkerProtocol.Request,
        imageData: Data
    ) -> OCRWorkerProtocol.Response {
        switch request.operation {
        case .ping:
            return OCRWorkerProtocol.Response(ok: true, errorMessage: nil, result: nil, barcodes: nil)

        case .recognizeText:
            guard let cgImage = OCRWorkerProtocol.decodeRGBA(
                width: request.width,
                height: request.height,
                bytesPerRow: request.bytesPerRow,
                data: imageData
            ) else {
                return OCRWorkerProtocol.Response(
                    ok: false,
                    errorMessage: "图像尺寸或像素数据非法",
                    result: nil,
                    barcodes: nil
                )
            }
            do {
                let result = try TextRecognizer.recognizeInProcessSync(
                    in: cgImage,
                    languages: request.languages,
                    languagePreference: request.languagePreference,
                    detectBarcodes: request.detectBarcodes
                )
                return OCRWorkerProtocol.Response(
                    ok: true,
                    errorMessage: nil,
                    result: OCRWorkerProtocol.ResultPayload(from: result),
                    barcodes: nil
                )
            } catch {
                return OCRWorkerProtocol.Response(
                    ok: false,
                    errorMessage: error.localizedDescription,
                    result: nil,
                    barcodes: nil
                )
            }

        case .detectBarcodes:
            guard let cgImage = OCRWorkerProtocol.decodeRGBA(
                width: request.width,
                height: request.height,
                bytesPerRow: request.bytesPerRow,
                data: imageData
            ) else {
                return OCRWorkerProtocol.Response(
                    ok: false,
                    errorMessage: "图像尺寸或像素数据非法",
                    result: nil,
                    barcodes: nil
                )
            }
            let barcodes = TextRecognizer.detectBarcodesSync(in: cgImage)
            return OCRWorkerProtocol.Response(
                ok: true,
                errorMessage: nil,
                result: nil,
                barcodes: barcodes
            )
        }
    }
}

// MARK: - 父进程客户端控制器

/// 异步串行门闸：保证同一时间仅有一个请求操作 worker 管道，且排队等待可响应 `Task` 取消。
private actor OCRWorkerSerialGate {
    private var isLocked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        if !isLocked {
            isLocked = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append((id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isLocked = false
        }
    }
}

/// 独立 OCR 工作子进程通信客户端。
///
/// 负责懒启动、复用、取消打断、空闲退出后的透明重拉、以及进程退出时彻底清场。
final class IsolatedOCRWorkerClient: @unchecked Sendable {

    enum TransportFailure: Error {
        case workerUnavailable(String)
        case remoteFailure(String)
        case imageEncodingFailed
    }

    /// 持有子进程与管道句柄的引用盒。
    ///
    /// **fd 生命周期纪律**：由 ARC 在最后一个使用者（状态槽 + 正在进行中的 I/O 任务）
    /// 均释放后在 `deinit` 中统一关闭管道 fd，彻底杜绝并发关闭导致 POSIX fd 复用错写。
    private final class ActiveWorker: @unchecked Sendable {
        let process: Process
        let stdinHandle: FileHandle
        let stdoutHandle: FileHandle

        init(process: Process, stdinHandle: FileHandle, stdoutHandle: FileHandle) {
            self.process = process
            self.stdinHandle = stdinHandle
            self.stdoutHandle = stdoutHandle
        }

        func terminateProcess() {
            if process.isRunning {
                process.terminate()
            }
        }

        deinit {
            terminateProcess()
            try? stdinHandle.close()
            try? stdoutHandle.close()
        }
    }

    private struct State {
        var executableURL: URL?
        var idleTimeout: TimeInterval = OCRWorkerProtocol.defaultIdleTimeout
        var worker: ActiveWorker?
        var launchCount: Int = 0
    }

    static let shared = IsolatedOCRWorkerClient()

    private let gate = OCRWorkerSerialGate()
    private let ioQueue = DispatchQueue(label: "com.anshot.ocr.worker.io", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init() {}

    /// 配置工作子进程可执行路径与空闲自动退出时间。
    func configure(executableURL: URL, idleTimeout: TimeInterval = OCRWorkerProtocol.defaultIdleTimeout) {
        let clampedIdle = min(600, max(0.2, idleTimeout))
        let oldWorker = state.withLock { current -> ActiveWorker? in
            let changed = current.executableURL != executableURL || current.idleTimeout != clampedIdle
            current.executableURL = executableURL
            current.idleTimeout = clampedIdle
            guard changed else { return nil }
            let prev = current.worker
            current.worker = nil
            return prev
        }
        if let oldWorker {
            terminate(oldWorker)
        }
    }

    /// 禁用工作子进程模式并立即终止现有子进程。
    func disable() {
        let oldWorker = state.withLock { current -> ActiveWorker? in
            current.executableURL = nil
            let prev = current.worker
            current.worker = nil
            return prev
        }
        if let oldWorker {
            terminate(oldWorker)
        }
    }

    /// 立即同步关闭当前存活的工作子进程（安全供 `atexit` / `willTerminateNotification` 调用）。
    func shutdown() {
        let oldWorker = state.withLock { current -> ActiveWorker? in
            let prev = current.worker
            current.worker = nil
            return prev
        }
        if let oldWorker {
            terminate(oldWorker)
        }
    }

    /// 当前是否已配置工作子进程隔离模式。
    var isEnabled: Bool {
        state.withLock { $0.executableURL != nil }
    }

    /// 当前是否有正在存活的工作子进程（仅供诊断与单测观测）。
    var activeWorkerPIDForTesting: Int32? {
        state.withLock { current in
            guard let worker = current.worker, worker.process.isRunning else { return nil }
            return worker.process.processIdentifier
        }
    }

    /// 累计拉起子进程次数（仅供单测断言复用与重拉行为）。
    var launchCountForTesting: Int {
        state.withLock { $0.launchCount }
    }

    /// 在独立工作子进程中执行本地 Vision 文字识别（含可选二维码检测）。
    func recognize(
        in image: CGImage,
        languages: [String]?,
        languagePreference: OCRLanguagePreference,
        detectBarcodes: Bool
    ) async throws -> OCRResult {
        guard let encoded = OCRWorkerProtocol.encodeRGBA(from: image) else {
            throw TransportFailure.imageEncodingFailed
        }
        let request = OCRWorkerProtocol.Request(
            operation: .recognizeText,
            width: encoded.width,
            height: encoded.height,
            bytesPerRow: encoded.bytesPerRow,
            languages: languages,
            languagePreference: languagePreference,
            detectBarcodes: detectBarcodes
        )
        // 超长图分块识别可能需要更长处理时间，动态放宽响应等待上限。
        let timeoutMs: Int32 = OCRTilePlanner.shouldTile(width: encoded.width, height: encoded.height)
            ? 120_000
            : 60_000
        let response = try await send(request: request, imageData: encoded.data, responseTimeoutMs: timeoutMs)
        guard response.ok, let payload = response.result else {
            throw TransportFailure.remoteFailure(response.errorMessage ?? "OCR 工作子进程返回空结果")
        }
        return payload.toModel()
    }

    /// 在独立工作子进程中执行本地 Vision 二维码/条码检测。
    func detectBarcodes(in image: CGImage) async throws -> [BarcodeItem] {
        guard let encoded = OCRWorkerProtocol.encodeRGBA(from: image) else {
            throw TransportFailure.imageEncodingFailed
        }
        let request = OCRWorkerProtocol.Request(
            operation: .detectBarcodes,
            width: encoded.width,
            height: encoded.height,
            bytesPerRow: encoded.bytesPerRow,
            languages: nil,
            languagePreference: .auto,
            detectBarcodes: true
        )
        let response = try await send(request: request, imageData: encoded.data, responseTimeoutMs: 30_000)
        guard response.ok else {
            throw TransportFailure.remoteFailure(response.errorMessage ?? "条码检测子进程执行失败")
        }
        return response.barcodes ?? []
    }

    /// 发送轻量心跳以预热或探测子进程连通性。
    func ping() async throws {
        let request = OCRWorkerProtocol.Request(
            operation: .ping,
            width: 0,
            height: 0,
            bytesPerRow: 0,
            languages: nil,
            languagePreference: .auto,
            detectBarcodes: false
        )
        let response = try await send(request: request, imageData: Data(), responseTimeoutMs: 15_000)
        guard response.ok else {
            throw TransportFailure.remoteFailure(response.errorMessage ?? "OCR 工作子进程握手失败")
        }
    }

    // MARK: 串行收发与自动重试

    private func send(
        request: OCRWorkerProtocol.Request,
        imageData: Data,
        responseTimeoutMs: Int32
    ) async throws -> OCRWorkerProtocol.Response {
        try await gate.acquire()
        do {
            let response = try await sendLocked(
                request: request,
                imageData: imageData,
                responseTimeoutMs: responseTimeoutMs
            )
            await gate.release()
            return response
        } catch {
            await gate.release()
            throw error
        }
    }

    private func sendLocked(
        request: OCRWorkerProtocol.Request,
        imageData: Data,
        responseTimeoutMs: Int32
    ) async throws -> OCRWorkerProtocol.Response {
        try Task.checkCancellation()

        let headerData: Data
        do {
            headerData = try JSONEncoder().encode(request)
        } catch {
            throw TransportFailure.workerUnavailable("请求序列化失败：\(error.localizedDescription)")
        }

        // 最多尝试 2 次：若复用中的旧子进程刚好在 45 秒空闲边界自动退出，自动无缝重拉一次。
        var lastTransportError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let (worker, wasReused): (ActiveWorker, Bool)
            do {
                (worker, wasReused) = try acquireOrLaunchWorker()
            } catch {
                throw TransportFailure.workerUnavailable(error.localizedDescription)
            }

            do {
                return try await performBlockingRoundTrip(
                    worker: worker,
                    headerData: headerData,
                    imageData: imageData,
                    responseTimeoutMs: responseTimeoutMs
                )
            } catch is CancellationError {
                invalidate(worker)
                throw CancellationError()
            } catch {
                invalidate(worker)
                lastTransportError = error
                if wasReused && attempt == 0 {
                    continue
                }
                break
            }
        }

        let detail = lastTransportError.map { String(describing: $0) } ?? "未知传输错误"
        workerLogger.error("OCR 独立工作子进程通信失败：\(detail, privacy: .public)")
        throw TransportFailure.workerUnavailable(detail)
    }

    private func performBlockingRoundTrip(
        worker: ActiveWorker,
        headerData: Data,
        imageData: Data,
        responseTimeoutMs: Int32
    ) async throws -> OCRWorkerProtocol.Response {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 在闭包内强持有 `worker`，保证 I/O 期间底层管道 fd 永不被提前关闭。
                ioQueue.async {
                    let inFD = worker.stdinHandle.fileDescriptor
                    let outFD = worker.stdoutHandle.fileDescriptor
                    do {
                        try OCRWorkerProtocol.writeFrame(headerData, to: inFD)
                        try OCRWorkerProtocol.writeFrame(imageData, to: inFD)
                        let responseData = try OCRWorkerProtocol.readFrame(
                            from: outFD,
                            maxBytes: OCRWorkerProtocol.maxResponseBytes,
                            timeoutMs: responseTimeoutMs
                        )
                        let response = try JSONDecoder().decode(OCRWorkerProtocol.Response.self, from: responseData)
                        continuation.resume(returning: response)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            // 取消请求时仅向子进程发 SIGTERM 并从状态槽摘除，子进程退出会自动向对端管道送 EOF
            // 唤醒 `ioQueue`，避免跨线程提前 `close(fd)` 引发 POSIX fd 复用竞态。
            self.invalidate(worker)
        }
    }

    private func acquireOrLaunchWorker() throws -> (ActiveWorker, wasReused: Bool) {
        let existing = state.withLock { current -> (worker: ActiveWorker?, url: URL?, idle: TimeInterval) in
            if let active = current.worker, active.process.isRunning {
                return (active, current.executableURL, current.idleTimeout)
            }
            current.worker = nil
            return (nil, current.executableURL, current.idleTimeout)
        }

        if let active = existing.worker {
            return (active, true)
        }

        guard let executableURL = existing.url else {
            throw TransportFailure.workerUnavailable("未配置 OCR 工作子进程可执行路径")
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        OCRWorkerProtocol.suppressSIGPIPE(on: stdinPipe.fileHandleForWriting.fileDescriptor)

        let process = Process()
        process.executableURL = executableURL
        process.arguments = [
            OCRWorkerProtocol.workerFlag,
            OCRWorkerProtocol.idleTimeoutFlag,
            String(format: "%.2f", existing.idle),
        ]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let active = ActiveWorker(
            process: process,
            stdinHandle: stdinPipe.fileHandleForWriting,
            stdoutHandle: stdoutPipe.fileHandleForReading
        )

        process.terminationHandler = { [weak self] terminatedProcess in
            guard let self else { return }
            _ = self.state.withLock { current -> ActiveWorker? in
                guard current.worker?.process === terminatedProcess else { return nil }
                let old = current.worker
                current.worker = nil
                return old
            }
        }

        try process.run()

        // 父进程不再持有子进程侧管道端点，确保子进程退出时能立刻触发 EOF。
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()

        let replaced = state.withLock { current -> ActiveWorker? in
            let prev = current.worker
            current.worker = active
            current.launchCount += 1
            return prev
        }
        if let replaced {
            terminate(replaced)
        }
        return (active, false)
    }

    private func invalidate(_ target: ActiveWorker) {
        let removed = state.withLock { current -> ActiveWorker? in
            guard current.worker?.process === target.process else { return nil }
            let old = current.worker
            current.worker = nil
            return old
        }
        terminate(removed ?? target)
    }

    private func terminate(_ worker: ActiveWorker) {
        worker.terminateProcess()
    }
}
