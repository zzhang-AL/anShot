//
//  ShelfSyncCrypto.swift
//  AnShotUI
//
//  跨端端到端加密（HKDF-SHA256 + AES-256-GCM）、配对码编解码与二维码生成工具。
//

import AppKit
import CoreImage
import CryptoKit
import Foundation

// MARK: - 跨端端到端加密与扫码配对工具

/// 多端同步加密与配对工具（纯函数，线程安全）。
public enum ShelfSyncCrypto: Sendable {

    /// 与移动端 PWA（`sync-server/web/crypto.js`）严格对齐的 HKDF 固定盐。
    public static let hkdfSalt = Data("anShot-sync-v1-salt".utf8)

    /// 从同步口令派生的三组用途隔离密钥。
    public struct DerivedKeys: Sendable {
        /// 房间标识（16 字节小写 hex，32 字符；仅此值与认证令牌发往服务端）。
        public let roomID: String
        /// 房间 Bearer 鉴权令牌（32 字节小写 hex，64 字符）。
        public let authToken: String
        /// 256-bit AES-GCM 内容加密密钥（永不离开客户端设备）。
        public let aesKey: SymmetricKey
    }

    private final class DerivedKeyCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: DerivedKeys] = [:]
        private var order: [String] = []

        func get(_ passphrase: String) -> DerivedKeys? {
            lock.lock()
            defer { lock.unlock() }
            return entries[passphrase]
        }

        func set(_ passphrase: String, keys: DerivedKeys) {
            lock.lock()
            defer { lock.unlock() }
            if entries[passphrase] == nil {
                order.append(passphrase)
                if order.count > 8, let oldest = order.first {
                    order.removeFirst()
                    entries.removeValue(forKey: oldest)
                }
            }
            entries[passphrase] = keys
        }
    }

    private static let derivedKeyCache = DerivedKeyCache()

    /// 通过 HKDF-SHA256 从单个用户同步口令派生房间号、鉴权令牌与 AES-256-GCM 密钥（按口令线程安全缓存）。
    public static func deriveKeys(passphrase: String) -> DerivedKeys {
        if let cached = derivedKeyCache.get(passphrase) {
            return cached
        }
        let ikm = SymmetricKey(data: Data(passphrase.utf8))
        let roomKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: hkdfSalt,
            info: Data("room".utf8),
            outputByteCount: 16
        )
        let authKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: hkdfSalt,
            info: Data("auth".utf8),
            outputByteCount: 32
        )
        let aesKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: hkdfSalt,
            info: Data("e2ee-aes256gcm".utf8),
            outputByteCount: 32
        )
        let derived = DerivedKeys(
            roomID: hexString(from: roomKey),
            authToken: hexString(from: authKey),
            aesKey: aesKey
        )
        derivedKeyCache.set(passphrase, keys: derived)
        return derived
    }

    /// 使用 AES-256-GCM 加密字节序列，输出标准 `nonce(12) || ciphertext || tag(16)`。
    public static func encrypt(
        _ plaintext: Data,
        using key: SymmetricKey,
        nonce: AES.GCM.Nonce? = nil
    ) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce ?? AES.GCM.Nonce())
        guard let combined = sealed.combined else {
            throw NSError(domain: "ShelfSyncCrypto", code: -1, userInfo: [NSLocalizedDescriptionKey: "AES-GCM 打包失败"])
        }
        return combined
    }

    /// 使用 AES-256-GCM 解密 `nonce(12) || ciphertext || tag(16)`。
    public static func decrypt(_ combined: Data, using key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key)
    }

    /// 生成易读高强度同步口令（5 组 4 字符，约 100+ bit 熵，排除易混淆字符）。
    public static func generateStrongPassphrase() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var groups: [String] = []
        groups.reserveCapacity(5)
        for _ in 0..<5 {
            var chars: [Character] = []
            chars.reserveCapacity(4)
            for _ in 0..<4 {
                let idx = Int.random(in: 0..<alphabet.count)
                chars.append(alphabet[idx])
            }
            groups.append(String(chars))
        }
        return groups.joined(separator: "-")
    }

    /// 构造原生手机客户端配对协议链接：`anshot-sync://pair?s=<base64url(JSON)>`。
    ///
    /// 系统相机或 Android/iOS 原生「anShot 同步」客户端扫码后直接拉起 App 完成配对，不打开浏览器网页。
    /// 支持可选 `fallbackServerURL` / `fallbackAccessKey`，用于「局域网优先 + 自部署/Tailscale 兜底」自动切网不断连。
    public static func appPairingURL(
        serverURL: String,
        passphrase: String,
        accessKey: String = "",
        fallbackServerURL: String? = nil,
        fallbackAccessKey: String = ""
    ) -> URL? {
        guard let encoded = encodePairingPayload(
            serverURL: serverURL,
            passphrase: passphrase,
            accessKey: accessKey,
            fallbackServerURL: fallbackServerURL,
            fallbackAccessKey: fallbackAccessKey
        ) else {
            return nil
        }
        return URL(string: "anshot-sync://pair?s=\(encoded)")
    }

    /// 判断规范化后的 URL 是否指向私有局域网或本机回环地址。
    public static func isPrivateLANOrLoopbackURL(_ raw: String) -> Bool {
        let norm = normalizeServerURLString(raw)
        guard !norm.isEmpty, let comps = URLComponents(string: norm), let rawHost = comps.host else {
            return false
        }
        let host = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(rawHost).lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        if ShelfLANNetworkInspector.isPrivateLANIPv4(host) {
            return true
        }
        if host.contains(":") {
            return host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        return false
    }

    /// 判断 URL 是否为可通过互联网访问的公网/自部署服务器地址（排除私网、回环与 Tailscale 内网）。
    public static func isPublicInternetURL(_ raw: String) -> Bool {
        let norm = normalizeServerURLString(raw)
        guard !norm.isEmpty,
              let comps = URLComponents(string: norm),
              let rawHost = comps.host,
              !rawHost.isEmpty
        else {
            return false
        }
        if isPrivateLANOrLoopbackURL(norm) {
            return false
        }
        let host = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(rawHost).lowercased()
        if host.hasSuffix(".ts.net") || ShelfLANNetworkInspector.isTailscaleIPv4(host) {
            return false
        }
        return true
    }

    /// 构造智能扫码配对与安装引导链接：`<pageBaseURL>/pair#s=<base64url(JSON)>`。
    ///
    /// 系统相机扫码打开后：
    /// - 有公网/自部署服务器时，引导页宿主始终优先使用公网服务器地址，确保 5G 互联网与局域网均可打开；
    /// - 已安装 Android 原生客户端 → 自动唤起 `anshot-sync://pair` 秒配对（自动写入主地址与备用地址）；
    /// - 未安装 Android 客户端 → 引导从 GitHub Releases 下载 APK 并一键配对；
    /// - iPhone → 引导一键下载免证书苹果官方签名快捷指令（支持文本与图片双向直写系统剪贴板）。
    /// 配对参数位于 URL `#` 片段中，按 HTTP 规范不会发送到服务端或反向代理日志。
    public static func smartPairingURL(
        serverURL: String,
        passphrase: String,
        accessKey: String = "",
        fallbackServerURL: String? = nil,
        fallbackAccessKey: String = "",
        pageBaseURL: String? = nil
    ) -> URL? {
        let trimmedServer = normalizeServerURLString(serverURL)
        guard let encoded = encodePairingPayload(
            serverURL: serverURL,
            passphrase: passphrase,
            accessKey: accessKey,
            fallbackServerURL: fallbackServerURL,
            fallbackAccessKey: fallbackAccessKey
        ) else {
            return nil
        }
        let resolvedHostBase: String
        if let explicit = pageBaseURL.map(normalizeServerURLString), !explicit.isEmpty, URL(string: explicit) != nil {
            resolvedHostBase = explicit
        } else if isPublicInternetURL(trimmedServer) {
            resolvedHostBase = trimmedServer
        } else if let fb = fallbackServerURL.map(normalizeServerURLString), isPublicInternetURL(fb) {
            resolvedHostBase = fb
        } else {
            resolvedHostBase = trimmedServer
        }
        return URL(string: "\(resolvedHostBase)/pair#s=\(encoded)")
    }

    private static func encodePairingPayload(
        serverURL: String,
        passphrase: String,
        accessKey: String,
        fallbackServerURL: String? = nil,
        fallbackAccessKey: String = ""
    ) -> String? {
        let trimmedServer = normalizeServerURLString(serverURL)
        let trimmedPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty, !trimmedPass.isEmpty, URL(string: trimmedServer) != nil else {
            return nil
        }
        var payload: [String: String] = [
            "u": trimmedServer,
            "p": trimmedPass,
        ]
        let trimmedKey = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            payload["k"] = trimmedKey
        }
        if let rawFallback = fallbackServerURL {
            let trimmedFallback = normalizeServerURLString(rawFallback)
            if !trimmedFallback.isEmpty, trimmedFallback != trimmedServer, URL(string: trimmedFallback) != nil {
                payload["f"] = trimmedFallback
                let trimmedFallbackKey = fallbackAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedFallbackKey.isEmpty {
                    payload["fk"] = trimmedFallbackKey
                }
            }
        }
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 从配对二维码或配对链接中解析出的同步参数（与 Android `AnShotCrypto.PairingConfig` 100% 互通）。
    public struct ParsedPairingConfig: Equatable, Sendable {
        public let serverURL: String
        public let passphrase: String
        public let accessKey: String
        public let fallbackServerURL: String
        public let fallbackAccessKey: String

        public init(
            serverURL: String,
            passphrase: String,
            accessKey: String = "",
            fallbackServerURL: String = "",
            fallbackAccessKey: String = ""
        ) {
            self.serverURL = serverURL
            self.passphrase = passphrase
            self.accessKey = accessKey
            self.fallbackServerURL = fallbackServerURL
            self.fallbackAccessKey = fallbackAccessKey
        }
    }

    /// 解析来自其他设备（Android / macOS / Web）的配对串：
    /// - 原生客户端协议：`anshot-sync://pair?s=<base64url(JSON)>`
    /// - 智能引导链接：`http(s)://<host>/pair#s=<base64url(JSON)>`
    /// - 兼容历史链接：`http(s)://<host>/m/#s=<base64url(JSON)>`
    public static func parsePairingString(_ raw: String) -> ParsedPairingConfig? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let sParam = extractPairingParam(from: trimmed) else {
            return nil
        }
        var b64 = sParam
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 {
            b64.append("=")
        }
        guard let jsonData = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        else {
            return nil
        }
        let rawURL = (obj["u"] as? String) ?? ""
        let serverURL = normalizeServerURLString(rawURL)
        let passphrase = ((obj["p"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverURL.isEmpty, !passphrase.isEmpty, URL(string: serverURL) != nil else {
            return nil
        }
        let accessKey = ((obj["k"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawFallback = normalizeServerURLString((obj["f"] as? String) ?? "")
        let fallbackServerURL = (!rawFallback.isEmpty && rawFallback != serverURL && URL(string: rawFallback) != nil)
            ? rawFallback
            : ""
        let fallbackAccessKey = fallbackServerURL.isEmpty
            ? ""
            : (((obj["fk"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        return ParsedPairingConfig(
            serverURL: serverURL,
            passphrase: passphrase,
            accessKey: accessKey,
            fallbackServerURL: fallbackServerURL,
            fallbackAccessKey: fallbackAccessKey
        )
    }

    private static func extractPairingParam(from input: String) -> String? {
        if let comps = URLComponents(string: input) {
            if let value = comps.queryItems?.first(where: { $0.name == "s" })?.value, !value.isEmpty {
                return value
            }
            if let fragment = comps.fragment, !fragment.isEmpty {
                for part in fragment.split(separator: "&") {
                    if let eq = part.firstIndex(of: "=") {
                        let key = String(part[..<eq])
                        let val = String(part[part.index(after: eq)...])
                        if key == "s", !val.isEmpty {
                            return val.removingPercentEncoding ?? val
                        }
                    }
                }
            }
        }
        guard let regex = try? NSRegularExpression(pattern: #"[?#&]s=([A-Za-z0-9\-_]+)"#) else {
            return nil
        }
        let nsRange = NSRange(input.startIndex..<input.endIndex, in: input)
        guard let match = regex.firstMatch(in: input, range: nsRange),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: input)
        else {
            return nil
        }
        return String(input[range])
    }

    /// 规范化服务器地址（去末尾斜杠，缺协议时默认补 `http://`，并自动给裸 IPv6 地址补方括号）。
    public static func normalizeServerURLString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        guard !s.isEmpty else { return "" }
        if !s.contains("://") {
            if ShelfLANNetworkInspector.isValidBareIPv6Literal(s) {
                // 仅对严格合法的裸 IPv6 地址自动包裹方括号，避免误包 host:port 或非法字符串
                let clean = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(s)
                s = "http://[\(clean)]"
            } else {
                s = "http://" + s
            }
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    /// 使用系统 CoreImage 生成带纯白静区的高清无模糊二维码图片。
    @MainActor
    public static func generateQRCodeImage(for text: String, size: CGFloat = 200) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        // 屏幕展示无物理污损，采用低密度 L 级纠错让每个二维码模块更大、手机对焦更轻松迅速
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let padding: CGFloat = max(12, floor(size * 0.06))
        let drawSize = max(64, size - padding * 2)
        let scale = max(1, floor(drawSize / max(extent.width, extent.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        let canvasSize = NSSize(width: size, height: size)
        let image = NSImage(size: canvasSize)
        image.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: canvasSize), xRadius: 10, yRadius: 10).fill()
        NSGraphicsContext.current?.imageInterpolation = .none
        let renderedW = CGFloat(cgImage.width)
        let renderedH = CGFloat(cgImage.height)
        let drawRect = NSRect(
            x: floor((size - renderedW) / 2),
            y: floor((size - renderedH) / 2),
            width: renderedW,
            height: renderedH
        )
        NSImage(cgImage: cgImage, size: NSSize(width: renderedW, height: renderedH))
            .draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        image.unlockFocus()
        return image
    }

    private static func hexString(from key: SymmetricKey) -> String {
        key.withUnsafeBytes { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
    }
}
