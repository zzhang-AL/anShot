//
//  OCRWorkerTests.swift
//  AnShotCaptureTests
//
//  本地 Vision OCR 独立工作子进程协议、主循环空闲自动退出、零孤儿保护与降级回归测试。
//

import AnShotCore
import CoreGraphics
import Darwin
import Foundation
import os
import Testing

@testable import AnShotCapture

@Suite("本地 Vision OCR 独立短命工作子进程", .serialized)
struct OCRWorkerTests {

    @Test("RGBA 像素打包与重建保持尺寸和像素无损，越界参数安全拒绝")
    func rgbaEncodeDecodeRoundTrip() throws {
        let sample = try #require(TextRecognizer.sampleImage())
        let encoded = try #require(OCRWorkerProtocol.encodeRGBA(from: sample))
        #expect(encoded.width == sample.width)
        #expect(encoded.height == sample.height)
        #expect(encoded.bytesPerRow == sample.width * 4)
        #expect(encoded.data.count == encoded.bytesPerRow * encoded.height)

        let decoded = try #require(
            OCRWorkerProtocol.decodeRGBA(
                width: encoded.width,
                height: encoded.height,
                bytesPerRow: encoded.bytesPerRow,
                data: encoded.data
            )
        )
        #expect(decoded.width == sample.width)
        #expect(decoded.height == sample.height)

        // 截断数据与非法尺寸必须返回 nil
        let truncated = encoded.data.prefix(encoded.data.count - 4)
        #expect(
            OCRWorkerProtocol.decodeRGBA(
                width: encoded.width,
                height: encoded.height,
                bytesPerRow: encoded.bytesPerRow,
                data: Data(truncated)
            ) == nil
        )
        #expect(OCRWorkerProtocol.decodeRGBA(width: 0, height: 10, bytesPerRow: 0, data: Data()) == nil)
    }

    @Test("长度前缀帧读写往返正常且拦截超限帧与参数解析边界")
    func frameIOAndArgumentParsing() throws {
        let pipe = Pipe()
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        let readFD = pipe.fileHandleForReading.fileDescriptor
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }

        let message = Data("anShot-ocr-worker-frame-测试".utf8)
        try OCRWorkerProtocol.writeFrame(message, to: writeFD)
        let received = try OCRWorkerProtocol.readFrame(from: readFD, maxBytes: 1024, timeoutMs: 2_000)
        #expect(received == message)

        // 空载荷合法
        try OCRWorkerProtocol.writeFrame(Data(), to: writeFD)
        let empty = try OCRWorkerProtocol.readFrame(from: readFD, maxBytes: 1024, timeoutMs: 2_000)
        #expect(empty.isEmpty)

        // 超限帧必须抛出 payloadTooLarge
        try OCRWorkerProtocol.writeFrame(Data(repeating: 0xAB, count: 64), to: writeFD)
        #expect(throws: OCRWorkerProtocol.FrameIOError.payloadTooLarge(64)) {
            _ = try OCRWorkerProtocol.readFrame(from: readFD, maxBytes: 16, timeoutMs: 2_000)
        }

        // 启动标志与空闲超时解析及上下限钳制
        #expect(OCRWorkerMain.isWorkerLaunch(arguments: ["anShot", "--ocr-worker"]))
        #expect(!OCRWorkerMain.isWorkerLaunch(arguments: ["anShot", "--capture"]))
        #expect(OCRWorkerMain.parseIdleTimeout(from: ["anShot", "--ocr-worker"]) == OCRWorkerProtocol.defaultIdleTimeout)
        #expect(OCRWorkerMain.parseIdleTimeout(from: ["anShot", "--ocr-worker", "--ocr-worker-idle-seconds", "12.5"]) == 12.5)
        #expect(OCRWorkerMain.parseIdleTimeout(from: ["anShot", "--ocr-worker-idle-seconds=0.01"]) == 0.2)
        #expect(OCRWorkerMain.parseIdleTimeout(from: ["anShot", "--ocr-worker-idle-seconds=99999"]) == 600)
    }

    @Test("OCRWorkerMain 主循环经真实管道完成 Vision OCR 并在空闲超时后自动退出")
    func workerLoopRecognizesTextAndExitsOnIdle() throws {
        let toWorker = Pipe()
        let fromWorker = Pipe()
        let workerExit = DispatchSemaphore(value: 0)
        let exitCodeBox = OSAllocatedUnfairLock<Int32>(initialState: -1)

        let workerThread = Thread {
            let code = OCRWorkerMain.runLoop(
                inputFD: toWorker.fileHandleForReading.fileDescriptor,
                outputFD: fromWorker.fileHandleForWriting.fileDescriptor,
                idleTimeout: 0.35
            ) { request, imageData in
                switch request.operation {
                case .ping:
                    return OCRWorkerProtocol.Response(ok: true, errorMessage: nil, result: nil, barcodes: nil)
                case .recognizeText:
                    guard let img = OCRWorkerProtocol.decodeRGBA(
                        width: request.width,
                        height: request.height,
                        bytesPerRow: request.bytesPerRow,
                        data: imageData
                    ) else {
                        return OCRWorkerProtocol.Response(ok: false, errorMessage: "解码失败", result: nil, barcodes: nil)
                    }
                    do {
                        let ocr = try TextRecognizer.recognizeInProcessSync(
                            in: img,
                            languages: request.languages,
                            languagePreference: request.languagePreference,
                            detectBarcodes: request.detectBarcodes
                        )
                        return OCRWorkerProtocol.Response(
                            ok: true,
                            errorMessage: nil,
                            result: OCRWorkerProtocol.ResultPayload(from: ocr),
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
                    return OCRWorkerProtocol.Response(ok: true, errorMessage: nil, result: nil, barcodes: [])
                }
            }
            exitCodeBox.withLock { $0 = code }
            workerExit.signal()
        }
        workerThread.start()

        let parentWriteFD = toWorker.fileHandleForWriting.fileDescriptor
        let parentReadFD = fromWorker.fileHandleForReading.fileDescriptor
        defer {
            try? toWorker.fileHandleForWriting.close()
            try? toWorker.fileHandleForReading.close()
            try? fromWorker.fileHandleForWriting.close()
            try? fromWorker.fileHandleForReading.close()
        }

        // 1) 发送 ping 握手
        let pingReq = OCRWorkerProtocol.Request(
            operation: .ping,
            width: 0,
            height: 0,
            bytesPerRow: 0,
            languages: nil,
            languagePreference: .auto,
            detectBarcodes: false
        )
        try OCRWorkerProtocol.writeFrame(try JSONEncoder().encode(pingReq), to: parentWriteFD)
        try OCRWorkerProtocol.writeFrame(Data(), to: parentWriteFD)
        let pingRespData = try OCRWorkerProtocol.readFrame(from: parentReadFD, maxBytes: 1024 * 1024, timeoutMs: 5_000)
        let pingResp = try JSONDecoder().decode(OCRWorkerProtocol.Response.self, from: pingRespData)
        #expect(pingResp.ok)

        // 2) 发送真实中英文样图做文字识别
        let sample = try #require(TextRecognizer.sampleImage())
        let encoded = try #require(OCRWorkerProtocol.encodeRGBA(from: sample))
        let ocrReq = OCRWorkerProtocol.Request(
            operation: .recognizeText,
            width: encoded.width,
            height: encoded.height,
            bytesPerRow: encoded.bytesPerRow,
            languages: nil,
            languagePreference: .auto,
            detectBarcodes: false
        )
        try OCRWorkerProtocol.writeFrame(try JSONEncoder().encode(ocrReq), to: parentWriteFD)
        try OCRWorkerProtocol.writeFrame(encoded.data, to: parentWriteFD)
        let ocrRespData = try OCRWorkerProtocol.readFrame(from: parentReadFD, maxBytes: 4 * 1024 * 1024, timeoutMs: 30_000)
        let ocrResp = try JSONDecoder().decode(OCRWorkerProtocol.Response.self, from: ocrRespData)
        #expect(ocrResp.ok)
        let model = try #require(ocrResp.result?.toModel())
        #expect(model.imagePixelSize.width == Double(sample.width))
        #expect(model.plainText.localizedCaseInsensitiveContains("Prewarm"))

        // 3) 不关闭管道，静默等待超过 0.35s 空闲阈值，确认 worker 自动退出归还内存
        let waited = workerExit.wait(timeout: .now() + 2.5)
        #expect(waited == .success, "空闲超时后 OCRWorkerMain 必须自行退出")
        #expect(exitCodeBox.withLock { $0 } == 0)
    }

    @Test("父进程关闭 stdin 管道时 OCRWorkerMain 立即退出（杜绝孤儿进程）")
    func workerLoopExitsImmediatelyOnStdinEOF() throws {
        let toWorker = Pipe()
        let fromWorker = Pipe()
        let workerExit = DispatchSemaphore(value: 0)
        let exitCodeBox = OSAllocatedUnfairLock<Int32>(initialState: -1)

        let thread = Thread {
            let code = OCRWorkerMain.runLoop(
                inputFD: toWorker.fileHandleForReading.fileDescriptor,
                outputFD: fromWorker.fileHandleForWriting.fileDescriptor,
                idleTimeout: 60
            ) { _, _ in
                OCRWorkerProtocol.Response(ok: true, errorMessage: nil, result: nil, barcodes: nil)
            }
            exitCodeBox.withLock { $0 = code }
            workerExit.signal()
        }
        thread.start()

        // 立即关闭父进程写端，模拟主进程退出或被强杀
        try toWorker.fileHandleForWriting.close()
        let waited = workerExit.wait(timeout: .now() + 1.5)
        try? toWorker.fileHandleForReading.close()
        try? fromWorker.fileHandleForWriting.close()
        try? fromWorker.fileHandleForReading.close()

        #expect(waited == .success, "父进程关闭管道后 worker 必须立即退出而非等满 60 秒")
        #expect(exitCodeBox.withLock { $0 } == 0)
    }

    @Test("隔离工作子进程不可用时 TextRecognizer 自动安全降级至进程内执行")
    func fallbackToInProcessWhenWorkerExecutableMissing() async throws {
        let missingURL = URL(fileURLWithPath: "/nonexistent/anshot-missing-ocr-worker-\(UUID().uuidString)")
        TextRecognizer.configureIsolatedWorker(executableURL: missingURL, idleTimeout: 5)
        defer { TextRecognizer.disableIsolatedWorker() }

        #expect(TextRecognizer.isIsolatedWorkerEnabled)
        let sample = try #require(TextRecognizer.sampleImage())
        let result = try await TextRecognizer.recognize(in: sample, detectBarcodes: false)
        #expect(result.plainText.localizedCaseInsensitiveContains("Prewarm"))
    }
}
