//
//  ShelfSyncService.swift
//  AnShotUI
//
//  暂存坞多端实时加密同步引擎（macOS ↔ iOS / Android 自部署中继）。
//
//  ── 设计原则 ─────────────────────────────────────────────────
//
//  1. 零第三方依赖：原生 CryptoKit（HKDF-SHA256 + AES-256-GCM）+
//     URLSessionWebSocketTask + CoreImage（CIQRCodeGenerator）。
//  2. 毫秒级低延迟：单一 WebSocket 长连接实时收发，断线指数退避自动重连并
//     按单调递增 seq 增量追平；支持监听系统唤醒立即恢复。
//  3. 极低后台内存：
//     - 未启用或关闭时 0 连接、0 Timer、0 URLSession、0 缓冲；
//     - URLSessionConfiguration.ephemeral + urlCache = nil，杜绝大图片常驻内存缓存；
//     - 图片不塞进 JSON，后台按需降采样压缩后加密为独立 Blob 流式上传/下载落盘，
//       完成后立即释放临时 Data，主线程永不持有大图字节。
//  4. 端到端加密（E2EE）与跨端 100% 字节互通：
//     与 sync-server/web/crypto.js 共享同一套 HKDF-SHA256 盐值与 info，
//     密文格式统一为 Base64(nonce12 || ciphertext || tag16)；
//     二维码配对参数放在 URL `#s=` 片段中，不经过服务端。
//

import AppKit
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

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

// MARK: - 持久化偏好

/// 多端同步工作模式。
public enum ShelfSyncMode: String, CaseIterable, Sendable {
    /// 局域网直连：Mac 本机内置轻量中继，零服务器、零命令行、同一 Wi-Fi 扫码即用。
    case lan
    /// 局域网优先 + 自部署兜底：同 Wi-Fi 自动走 1ms 局域网直连，切 5G / 异地时自动切自部署服务器不断连。
    case lanWithSelfHosted
    /// 局域网优先 + Tailscale 兜底：同 Wi-Fi 自动走局域网直连，切 5G / 异地时自动通过 Tailscale 虚拟内网直连 Mac。
    case lanWithTailscale
    /// 纯自部署服务器：所有设备直连公网/私有部署的 sync-server，跨网络随时互通。
    case selfHosted

    public var displayName: String {
        switch self {
        case .lan: return "局域网直连（去中心化 · 免部署）"
        case .lanWithSelfHosted: return "服务器中心 + 自动局域网加速与断网兜底（推荐）"
        case .lanWithTailscale: return "局域网 + Tailscale 跨网"
        case .selfHosted: return "自部署服务器（中心化）"
        }
    }

    public var segmentTitle: String {
        switch self {
        case .lan: return "局域网"
        case .lanWithSelfHosted: return "服务器+局域网"
        case .lanWithTailscale: return "局域网+Tailscale"
        case .selfHosted: return "自部署"
        }
    }

    /// 是否启动 Mac 本机局域网内置中继。
    public var usesLANRelay: Bool {
        switch self {
        case .lan, .lanWithSelfHosted, .lanWithTailscale: return true
        case .selfHosted: return false
        }
    }

    /// 是否使用外部自部署 sync-server。
    public var usesSelfHostedServer: Bool {
        switch self {
        case .selfHosted, .lanWithSelfHosted: return true
        case .lan, .lanWithTailscale: return false
        }
    }

    /// 是否使用 Tailscale 虚拟内网作为跨网兜底。
    public var usesTailscaleFallback: Bool {
        self == .lanWithTailscale
    }
}

/// 扫码与快捷指令使用的解析后连接端点（支持主/备双通道无缝兜底）。
public struct ShelfSyncPairingEndpoints: Equatable, Sendable {
    public let primaryURL: String
    public let primaryAccessKey: String
    public let fallbackURL: String?
    public let fallbackAccessKey: String
    public let lanURL: String?
    public let tailscaleURL: String?
    public let selfHostedURL: String?
}

/// 多端同步偏好配置（独立 `UserDefaults` 前缀 `shelfSync.*`，支持单测注入独立 suite）。
@MainActor
public final class ShelfSyncPreferences {

    public enum Keys {
        public static let isEnabled = "shelfSync.isEnabled"
        public static let mode = "shelfSync.mode"
        public static let lanPort = "shelfSync.lanPort"
        public static let lanPreferredInterface = "shelfSync.lanPreferredInterface"
        public static let enableIPv6Fallback = "shelfSync.enableIPv6Fallback"
        public static let tailscaleHost = "shelfSync.tailscaleHost"
        public static let serverURL = "shelfSync.serverURL"
        public static let passphrase = "shelfSync.passphrase"
        public static let serverAccessKey = "shelfSync.serverAccessKey"
        public static let deviceName = "shelfSync.deviceName"
        public static let deviceID = "shelfSync.deviceID"
        public static let syncImages = "shelfSync.syncImages"
        public static let maxSyncImageMB = "shelfSync.maxSyncImageMB"
        public static let autoCopyRemoteToPasteboard = "shelfSync.autoCopyRemoteToPasteboard"
        public static let syncPinnedAndFavorites = "shelfSync.syncPinnedAndFavorites"
        public static let allowPlaintextShortcuts = "shelfSync.allowPlaintextShortcuts"
        public static let lastSyncedSeq = "shelfSync.lastSyncedSeq"
        public static let fallbackLastSyncedSeq = "shelfSync.fallbackLastSyncedSeq"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 是否开启多端实时同步（默认关闭：关闭时 0 网络连接、0 内存占用）。
    public var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.isEnabled) }
        set { defaults.set(newValue, forKey: Keys.isEnabled) }
    }

    /// 同步模式：默认「局域网直连（免部署）」；若曾填过服务器地址且未显式选模式则自动兼容为自部署。
    public var mode: ShelfSyncMode {
        get {
            if let raw = defaults.string(forKey: Keys.mode), let parsed = ShelfSyncMode(rawValue: raw) {
                return parsed
            }
            if !(defaults.string(forKey: Keys.serverURL) ?? "").isEmpty {
                return .selfHosted
            }
            return .lan
        }
        set {
            let old = mode
            defaults.set(newValue.rawValue, forKey: Keys.mode)
            if old != newValue {
                lastSyncedSeq = 0
                fallbackLastSyncedSeq = 0
            }
        }
    }

    /// 局域网直连首选端口（默认 8787，冲突时自动顺延）。
    public var lanPort: Int {
        get {
            let v = defaults.integer(forKey: Keys.lanPort)
            return (1024...65535).contains(v) ? v : 8787
        }
        set {
            let clamped = min(max(newValue, 1024), 65535)
            defaults.set(clamped, forKey: Keys.lanPort)
        }
    }

    /// 局域网直连优先使用的网卡标识（空字符串表示自动选择主 Wi-Fi / 以太网 IP；支持 `en0#v6` 指定公网 IPv6）。
    public var lanPreferredInterface: String {
        get { defaults.string(forKey: Keys.lanPreferredInterface) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.lanPreferredInterface) }
    }

    /// 纯局域网模式下是否将本机探测到的公网 IPv6 (`2000::/3`) 写入配对二维码作为 5G/跨网直连兜底（默认关闭以保持纯内网边界）。
    public var enableIPv6Fallback: Bool {
        get { defaults.bool(forKey: Keys.enableIPv6Fallback) }
        set { defaults.set(newValue, forKey: Keys.enableIPv6Fallback) }
    }

    /// 可选自定义 Tailscale 地址（留空则自动探测本机 `100.64.0.0/10` IP；也可填 MagicDNS 如 `mac.tailxxx.ts.net` 或完整 `https://...`）。
    public var tailscaleHost: String {
        get { defaults.string(forKey: Keys.tailscaleHost) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.tailscaleHost) }
    }

    /// 自部署同步服务器地址（例如 `https://sync.example.com` 或 `http://192.168.1.10:8787`）。
    public var serverURL: String {
        get { defaults.string(forKey: Keys.serverURL) ?? "" }
        set {
            let normalized = ShelfSyncCrypto.normalizeServerURLString(newValue)
            if normalized != (defaults.string(forKey: Keys.serverURL) ?? "") {
                lastSyncedSeq = 0
                fallbackLastSyncedSeq = 0
            }
            defaults.set(normalized, forKey: Keys.serverURL)
        }
    }

    /// 端到端加密同步口令（同房间全部设备共享，仅存于本机）。
    public var passphrase: String {
        get { defaults.string(forKey: Keys.passphrase) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != (defaults.string(forKey: Keys.passphrase) ?? "") {
                lastSyncedSeq = 0
                fallbackLastSyncedSeq = 0
            }
            defaults.set(trimmed, forKey: Keys.passphrase)
        }
    }

    /// 可选全局服务器访问密钥（对应服务端 `ANSHOT_SERVER_ACCESS_KEY`）。
    public var serverAccessKey: String {
        get { defaults.string(forKey: Keys.serverAccessKey) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.serverAccessKey) }
    }

    /// 本机展示给手机端的设备名。
    public var deviceName: String {
        get {
            if let saved = defaults.string(forKey: Keys.deviceName)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !saved.isEmpty
            {
                return saved
            }
            return Host.current().localizedName ?? "Mac"
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed, forKey: Keys.deviceName)
        }
    }

    /// 本机稳定设备唯一 ID（用于防自回环）。
    public var deviceID: String {
        if let saved = defaults.string(forKey: Keys.deviceID), !saved.isEmpty {
            return saved
        }
        let generated = "mac-\(UUID().uuidString.lowercased())"
        defaults.set(generated, forKey: Keys.deviceID)
        return generated
    }

    /// 是否同步图片（图片走独立加密 Blob 流式收发，不进 JSON）。
    public var syncImages: Bool {
        get {
            guard defaults.object(forKey: Keys.syncImages) != nil else { return true }
            return defaults.bool(forKey: Keys.syncImages)
        }
        set { defaults.set(newValue, forKey: Keys.syncImages) }
    }

    /// 单张图片同步上限（MB，默认 5MB，范围 1~20MB）。
    public var maxSyncImageMB: Int {
        get {
            let v = defaults.integer(forKey: Keys.maxSyncImageMB)
            return v > 0 ? min(max(v, 1), 20) : 5
        }
        set { defaults.set(min(max(newValue, 1), 20), forKey: Keys.maxSyncImageMB) }
    }

    /// 收到手机端同步过来的内容时，自动写入 Mac 系统剪贴板（实现手机复制、Mac 直接 ⌘V）。
    public var autoCopyRemoteToPasteboard: Bool {
        get {
            guard defaults.object(forKey: Keys.autoCopyRemoteToPasteboard) != nil else { return true }
            return defaults.bool(forKey: Keys.autoCopyRemoteToPasteboard)
        }
        set { defaults.set(newValue, forKey: Keys.autoCopyRemoteToPasteboard) }
    }

    /// 是否同步置顶与星标收藏状态。
    public var syncPinnedAndFavorites: Bool {
        get {
            guard defaults.object(forKey: Keys.syncPinnedAndFavorites) != nil else { return true }
            return defaults.bool(forKey: Keys.syncPinnedAndFavorites)
        }
        set { defaults.set(newValue, forKey: Keys.syncPinnedAndFavorites) }
    }

    /// 是否启用 iOS 快捷指令或第三方 HTTP 自动化明文热槽通道（默认关闭，保护端到端加密且节省双份上传流量；按需开启）。
    public var allowPlaintextShortcuts: Bool {
        get {
            guard defaults.object(forKey: Keys.allowPlaintextShortcuts) != nil else { return false }
            return defaults.bool(forKey: Keys.allowPlaintextShortcuts)
        }
        set { defaults.set(newValue, forKey: Keys.allowPlaintextShortcuts) }
    }

    /// 上次同步完成的服务端单调递增序列号（用于重启/断线后零遗漏增量追平）。
    public var lastSyncedSeq: Int64 {
        get { Int64(defaults.integer(forKey: Keys.lastSyncedSeq)) }
        set { defaults.set(Int(max(0, newValue)), forKey: Keys.lastSyncedSeq) }
    }

    /// 双通道模式下自部署兜底服务器独立维护的序列号，避免与本机局域网中继序列号互相污染。
    public var fallbackLastSyncedSeq: Int64 {
        get { Int64(defaults.integer(forKey: Keys.fallbackLastSyncedSeq)) }
        set { defaults.set(Int(max(0, newValue)), forKey: Keys.fallbackLastSyncedSeq) }
    }

    /// 规范化后的服务器基础 URL。
    public var normalizedServerURL: URL? {
        let s = ShelfSyncCrypto.normalizeServerURLString(serverURL)
        guard !s.isEmpty else { return nil }
        return URL(string: s)
    }

    /// 是否具备启动连接所需的最小配置。
    public var isConfigured: Bool {
        switch mode {
        case .lan, .lanWithTailscale:
            return !passphrase.isEmpty
        case .selfHosted, .lanWithSelfHosted:
            return normalizedServerURL != nil && !passphrase.isEmpty
        }
    }

    /// 解析当前局域网中继基础地址（如 `http://192.168.1.25:8787` 或选中 IPv6 时的 `http://[240e:...]:8787`）。
    public func resolveLANServerURL(
        activeLANPort: UInt16? = nil,
        interfaces: [ShelfLANInterface]? = nil
    ) -> String? {
        let list = interfaces ?? ShelfLANNetworkInspector.detectSelectableLANInterfaces()
        let chosen = list.first(where: {
            $0.selectionIdentifier == lanPreferredInterface || $0.name == lanPreferredInterface
        }) ?? list.first
        guard let ip = chosen?.ipAddress else { return nil }
        let port = Int(activeLANPort ?? 0) > 0 ? Int(activeLANPort!) : lanPort
        let host = ShelfLANNetworkInspector.formatHostForURL(ip)
        return "http://\(host):\(port)"
    }

    /// 解析本机公网 IPv6 (`2000::/3`) 无中介跨网直连地址（优先匹配用户所选接口对应的公网 IPv6）。
    public func resolveGlobalIPv6ServerURL(
        activeLANPort: UInt16? = nil,
        ipv6Interfaces: [ShelfLANInterface]? = nil
    ) -> String? {
        let list = ipv6Interfaces ?? ShelfLANNetworkInspector.detectGlobalIPv6Interfaces()
        guard !list.isEmpty else { return nil }
        let pref = lanPreferredInterface
        let baseName = pref.hasSuffix("#v6") ? String(pref.dropLast(3)) : pref
        let chosen = list.first(where: { $0.selectionIdentifier == pref })
            ?? (!baseName.isEmpty ? list.first(where: { $0.name == baseName }) : nil)
            ?? list.first
        guard let target = chosen else { return nil }
        let port = Int(activeLANPort ?? 0) > 0 ? Int(activeLANPort!) : lanPort
        let host = ShelfLANNetworkInspector.formatHostForURL(target.ipAddress)
        return "http://\(host):\(port)"
    }

    /// 解析本机 Tailscale 兜底访问地址：优先使用用户手填 `tailscaleHost`，留空则自动探测本机 `100.64.0.0/10` 地址。
    public func resolveTailscaleServerURL(
        activeLANPort: UInt16? = nil,
        tailscaleInterfaces: [ShelfLANInterface]? = nil
    ) -> String? {
        let port = Int(activeLANPort ?? 0) > 0 ? Int(activeLANPort!) : lanPort
        let custom = tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            if custom.contains("://") {
                return ShelfSyncCrypto.normalizeServerURLString(custom)
            }
            let stripped = custom.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !stripped.isEmpty else { return nil }
            // 已自带端口号（如 100.88.1.2:8787 或 mac.tailxxx.ts.net:8787）则直接保留
            if stripped.contains(":") {
                return ShelfSyncCrypto.normalizeServerURLString("http://\(stripped)")
            }
            return "http://\(stripped):\(port)"
        }
        let tsList = tailscaleInterfaces ?? ShelfLANNetworkInspector.detectTailscaleInterfaces()
        guard let ip = tsList.first?.ipAddress else { return nil }
        return "http://\(ip):\(port)"
    }

    /// 按当前模式解析用于手机扫码配对的主地址与兜底地址。
    public func resolvePairingEndpoints(
        activeLANPort: UInt16? = nil,
        interfaces: [ShelfLANInterface]? = nil,
        tailscaleInterfaces: [ShelfLANInterface]? = nil,
        ipv6Interfaces: [ShelfLANInterface]? = nil
    ) -> ShelfSyncPairingEndpoints? {
        let lanURL = resolveLANServerURL(activeLANPort: activeLANPort, interfaces: interfaces)
        let tsURL = resolveTailscaleServerURL(activeLANPort: activeLANPort, tailscaleInterfaces: tailscaleInterfaces)
        let normSelf = ShelfSyncCrypto.normalizeServerURLString(serverURL)
        let selfURL = normSelf.isEmpty ? nil : normSelf

        switch mode {
        case .lan:
            guard let lanURL else { return nil }
            let ipv6Fallback: String?
            if enableIPv6Fallback {
                let candidate = resolveGlobalIPv6ServerURL(activeLANPort: activeLANPort, ipv6Interfaces: ipv6Interfaces)
                ipv6Fallback = (candidate != nil && candidate != lanURL) ? candidate : nil
            } else {
                ipv6Fallback = nil
            }
            return ShelfSyncPairingEndpoints(
                primaryURL: lanURL,
                primaryAccessKey: "",
                fallbackURL: ipv6Fallback,
                fallbackAccessKey: "",
                lanURL: lanURL,
                tailscaleURL: nil,
                selfHostedURL: nil
            )

        case .selfHosted:
            guard let selfURL else { return nil }
            return ShelfSyncPairingEndpoints(
                primaryURL: selfURL,
                primaryAccessKey: serverAccessKey,
                fallbackURL: nil,
                fallbackAccessKey: "",
                lanURL: nil,
                tailscaleURL: nil,
                selfHostedURL: selfURL
            )

        case .lanWithSelfHosted:
            // 有服务器时严格以自部署服务器为中心：二维码宿主与主连接均指向服务器（互联网/局域网均可扫码直连），
            // 局域网地址作为可选大文件直传与断外网离线兜底附带下发。
            if let selfURL {
                let optionalLAN = (lanURL != nil && lanURL != selfURL) ? lanURL : nil
                return ShelfSyncPairingEndpoints(
                    primaryURL: selfURL,
                    primaryAccessKey: serverAccessKey,
                    fallbackURL: optionalLAN,
                    fallbackAccessKey: "",
                    lanURL: optionalLAN,
                    tailscaleURL: nil,
                    selfHostedURL: selfURL
                )
            }
            if let lanURL {
                return ShelfSyncPairingEndpoints(
                    primaryURL: lanURL,
                    primaryAccessKey: "",
                    fallbackURL: nil,
                    fallbackAccessKey: "",
                    lanURL: lanURL,
                    tailscaleURL: nil,
                    selfHostedURL: nil
                )
            }
            return nil

        case .lanWithTailscale:
            if let lanURL, let tsURL {
                return ShelfSyncPairingEndpoints(
                    primaryURL: lanURL,
                    primaryAccessKey: "",
                    fallbackURL: tsURL,
                    fallbackAccessKey: "",
                    lanURL: lanURL,
                    tailscaleURL: tsURL,
                    selfHostedURL: nil
                )
            }
            if let tsURL {
                return ShelfSyncPairingEndpoints(
                    primaryURL: tsURL,
                    primaryAccessKey: "",
                    fallbackURL: nil,
                    fallbackAccessKey: "",
                    lanURL: nil,
                    tailscaleURL: tsURL,
                    selfHostedURL: nil
                )
            }
            if let lanURL {
                return ShelfSyncPairingEndpoints(
                    primaryURL: lanURL,
                    primaryAccessKey: "",
                    fallbackURL: nil,
                    fallbackAccessKey: "",
                    lanURL: lanURL,
                    tailscaleURL: nil,
                    selfHostedURL: nil
                )
            }
            return nil
        }
    }

    /// 解析用于手机扫码配对的服务器主地址（兼容旧接口）。
    public func effectivePairingServerURL(
        activeLANPort: UInt16? = nil,
        interfaces: [ShelfLANInterface]? = nil
    ) -> String? {
        resolvePairingEndpoints(activeLANPort: activeLANPort, interfaces: interfaces)?.primaryURL
    }

    /// 派生当前房间密钥（口令为空返回 nil）。
    public var derivedKeys: ShelfSyncCrypto.DerivedKeys? {
        guard !passphrase.isEmpty else { return nil }
        return ShelfSyncCrypto.deriveKeys(passphrase: passphrase)
    }

    /// 确保已有一个默认高强度同步口令（首次打开设置页或点击生成时调用）。
    @discardableResult
    public func ensurePassphraseIfEmpty() -> String {
        if passphrase.isEmpty {
            passphrase = ShelfSyncCrypto.generateStrongPassphrase()
        }
        return passphrase
    }
}

// MARK: - 连接状态与跨端协议载荷

/// 多端同步实时连接状态。
public enum ShelfSyncConnectionState: Equatable, Sendable {
    case disabled
    case unconfigured(String)
    case connecting
    case connected(peers: Int, rttMs: Int?)
    case reconnecting(attempt: Int, reason: String)
    case error(String)

    public var displayText: String {
        switch self {
        case .disabled:
            return "未开启（后台零占用）"
        case .unconfigured(let hint):
            return hint
        case .connecting:
            return "正在建立加密通道…"
        case .connected(let peers, let rttMs):
            if let rttMs {
                return "已连接 · \(peers) 台设备在线 · 延迟 \(rttMs) ms"
            }
            return "已连接 · \(peers) 台设备在线"
        case .reconnecting(let attempt, let reason):
            return "重连中（第 \(attempt) 次）· \(reason)"
        case .error(let message):
            return "连接异常：\(message)"
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 跨端同步明文 JSON 载荷（经 AES-256-GCM 加密后装入 `SyncEnvelopeDTO.payload`）。
public struct SyncedItemPayload: Codable, Sendable, Equatable {
    public var v: Int?
    public var id: String?
    public var kind: String
    public var title: String?
    public var textContent: String?
    public var sourceAppName: String?
    public var colorHex: String?
    public var imageMime: String?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var blobId: String?
    public var contentHash: String?
    public var isPinned: Bool?
    public var isFavorite: Bool?
    public var createdAtMs: Int64?
    public var lastUsedAtMs: Int64?

    public init(
        v: Int? = 1,
        id: String? = nil,
        kind: String,
        title: String? = nil,
        textContent: String? = nil,
        sourceAppName: String? = nil,
        colorHex: String? = nil,
        imageMime: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        blobId: String? = nil,
        contentHash: String? = nil,
        isPinned: Bool? = nil,
        isFavorite: Bool? = nil,
        createdAtMs: Int64? = nil,
        lastUsedAtMs: Int64? = nil
    ) {
        self.v = v
        self.id = id
        self.kind = kind
        self.title = title
        self.textContent = textContent
        self.sourceAppName = sourceAppName
        self.colorHex = colorHex
        self.imageMime = imageMime
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.blobId = blobId
        self.contentHash = contentHash
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.createdAtMs = createdAtMs
        self.lastUsedAtMs = lastUsedAtMs
    }
}

/// 服务端信封 DTO（与 `sync-server/store.go` 的 `SyncEnvelope` 字段 1:1 对齐）。
public struct SyncEnvelopeDTO: Codable, Sendable {
    public var seq: Int64?
    public var id: String
    public var room: String?
    public var originDeviceId: String?
    public var originDeviceName: String?
    public var platform: String?
    public var op: String?
    public var encrypted: Bool
    public var payload: String?
    public var blobId: String?
    public var blobSize: Int64?
    public var contentType: String?
    public var createdAt: Int64?
}

internal struct WSManifestEntryDTO: Codable, Sendable, Equatable {
    let id: String
    let updatedAt: Int64
    let op: String
}

internal struct WSManifestMessageDTO: Encodable, Sendable {
    let type: String
    let manifest: [WSManifestEntryDTO]
}

internal struct WSAnnounceMessageDTO: Encodable, Sendable {
    let type: String
    let lanEndpoints: [String]
}

internal struct WSPeerLanInfoDTO: Decodable, Sendable, Equatable {
    let deviceId: String?
    let deviceName: String?
    let platform: String?
    let endpoints: [String]?
}

internal struct WSServerMessageDTO: Decodable, Sendable {
    let type: String
    let seq: Int64?
    let peers: Int?
    let item: SyncEnvelopeDTO?
    let items: [SyncEnvelopeDTO]?
    let missingIds: [String]?
    let peerLanEndpoints: [WSPeerLanInfoDTO]?
    let ts: Int64?
    let error: String?
    let hostDeviceId: String?
}

internal struct WSPushMessageDTO: Encodable, Sendable {
    let type: String
    let item: SyncEnvelopeDTO
}

internal struct WSControlMessageDTO: Encodable, Sendable {
    let type: String
    let ts: Int64?
    let since: Int64?
}

// MARK: - macOS 多端同步主服务

/// macOS 端低延迟极低内存多端同步服务。
@MainActor
public final class ShelfSyncService {

    public let preferences: ShelfSyncPreferences
    public weak var store: ClipboardHistoryStore?

    public private(set) var state: ShelfSyncConnectionState = .disabled {
        didSet {
            guard state != oldValue else { return }
            onStateChange?(state)
        }
    }

    public private(set) var lastSyncDate: Date? {
        didSet {
            if let lastSyncDate { onLastSyncChange?(lastSyncDate) }
        }
    }

    public var onStateChange: (@MainActor (ShelfSyncConnectionState) -> Void)?
    public var onLastSyncChange: (@MainActor (Date) -> Void)?
    /// 当本机网络接口（Wi-Fi / IPv4 / 公网 IPv6 / Tailscale）发生变化时触发，用于实时刷新设置页地址与二维码。
    public var onNetworkInterfacesChange: (@MainActor () -> Void)?

    private enum TransportChannel {
        case primary
        case fallback
    }

    /// 有界 HTTP 短请求专用会话（健康检查、Blob 上传下载、HTTP 兜底推送）。
    /// 严禁承载 WebSocket 长连接，避免短请求的 `timeoutIntervalForResource` 定时掐断长连接。
    private var urlSession: URLSession?

    /// 主通道 WebSocket 专属长连接会话。
    ///
    /// 每次断线/重连必须彻底 `invalidateAndCancel()` 旧会话并新建，杜绝 macOS CFNetwork
    /// 在复用同一 `URLSession` 时无限堆积已结束的 `__NSURLSessionWebSocketTask`、TLS 证书链、
    /// `NWConcrete_nw_endpoint_flow` 与串行队列。
    private var primaryWebSocketSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    /// 局域网运行期间按需启用的网络拓扑监听器（Wi-Fi / DHCP 变动时自动通知界面刷新二维码；停止时立即取消零残留）。
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastNetworkSnapshotSignature: String = ""

    // 双活兜底通道（仅在 `lanWithSelfHosted` 模式下启用，使用独立长连接会话防任务堆积）
    private var fallbackServerURL: URL?
    private var fallbackWebSocketSession: URLSession?
    private var fallbackWebSocketTask: URLSessionWebSocketTask?
    private var fallbackReceiveTask: Task<Void, Never>?
    private var fallbackHeartbeatTask: Task<Void, Never>?
    private var fallbackReconnectTask: Task<Void, Never>?
    private var fallbackReconnectAttempt = 0

    // 仅供单元测试观测 WebSocket 专属会话的创建与回收计数，确保每次重连 100% 释放旧会话。
    internal private(set) var primaryWebSocketSessionCreateCountForTesting = 0
    internal private(set) var primaryWebSocketSessionInvalidateCountForTesting = 0
    internal private(set) var fallbackWebSocketSessionCreateCountForTesting = 0
    internal private(set) var fallbackWebSocketSessionInvalidateCountForTesting = 0
    internal var hasActivePrimaryWebSocketSessionForTesting: Bool { primaryWebSocketSession != nil }
    internal var hasActiveFallbackWebSocketSessionForTesting: Bool { fallbackWebSocketSession != nil }

    private var isRunning = false
    private var activeMode: ShelfSyncMode?
    private var lanRelayServer: ShelfLANRelayServer?
    private var lanPeerMesh: ShelfLANPeerMesh?
    private var pendingSeedPeerURLs: [String] = []
    private var lanStartTask: Task<Void, Never>?
    private var lanRecoveryTask: Task<Void, Never>?
    private var lanRecoveryAttempt: Int = 0
    private var didSeedLANHistory = false
    private var reconnectAttempt = 0
    private var primaryConnected = false
    private var currentPeers = 1
    private var currentRTTMs: Int?
    private var activeKeys: ShelfSyncCrypto.DerivedKeys?
    private var activeServerURL: URL?

    /// 双通道模式下自部署兜底通道的实时连接状态（供设置页清晰呈现主/备健康度）。
    public private(set) var fallbackConnected = false
    public private(set) var fallbackPeers = 1
    public private(set) var fallbackRTTMs: Int?
    public private(set) var fallbackStatusMessage: String?
    /// 服务器中心模式下因公网/服务器不可达而自动启用的局域网去中心化兜底网格状态。
    public private(set) var isLANFailoverActive = false

    /// 服务器下发的同房间其他设备私有局域网端点（用于同 Wi-Fi 大图直拉加速）。
    private var peerLanEndpointsByDeviceID: [String: [URL]] = [:]
    /// 已通过 `/healthz` HMAC `roomProof` 验签的局域网直拉端点缓存（防止跨同网段陌生 Wi-Fi 泄露 authToken）。
    private var verifiedPeerLANBlobCache: [String: (verifiedAt: Date, ok: Bool)] = [:]
    /// 本地最近删除墓碑时间戳（用于无游标 Manifest 差集对账，防离线删除被旧副本复活）。
    private var recentDeletedItemTimestamps: [UUID: Int64] = [:]
    /// 记录远端条目的原始 ID 文本与已同步时间戳，保证 Manifest 对账零误判与大小写一致。
    private var rawRemoteIDByUUID: [UUID: String] = [:]
    private var syncedTimestampByUUID: [UUID: Int64] = [:]
    private var lastActiveRoomID: String = ""
    private var sessionGeneration: UInt64 = 0
    private var activeReconcileTasks: [Task<Void, Never>] = []

    /// 局域网直连模式下实际绑定的监听端口（未启用局域网中继时为 0）。
    public private(set) var activeLANPort: UInt16 = 0

    /// 局域网模式是否启用 Bonjour 广播（单元测试可关闭避免局域网噪声）。
    public var bonjourEnabledForLAN: Bool = true

    /// 可选覆盖局域网监听端口（测试传入 `0` 由系统分配空闲端口；生产留 `nil` 读取 `preferences.lanPort`）。
    public var lanPortOverrideForTesting: UInt16?

    /// 去中心化局域网模式下供单测观测已接入的出站对等节点。
    internal var connectedLANMeshPeersForTesting: [ShelfLANPeerMesh.PeerLinkSummary] {
        lanPeerMesh?.activeLinkSummariesForTesting ?? []
    }

    /// 显式登记已知局域网对等节点地址（如导入 Android 局域网配对码时直接接入去中心化对等网，无需等待 Bonjour）。
    public func addLANSeedPeerURL(_ rawURL: String) {
        let norm = ShelfSyncCrypto.normalizeServerURLString(rawURL)
        guard !norm.isEmpty else { return }
        if !pendingSeedPeerURLs.contains(norm) {
            pendingSeedPeerURLs.append(norm)
            if pendingSeedPeerURLs.count > 6 {
                pendingSeedPeerURLs.removeFirst()
            }
        }
        lanPeerMesh?.addSeedPeerURL(norm, forceDial: true)
    }

    /// 按当前同步配置后台静默预热 iOS 快捷指令签名并落盘缓存（仅纯局域网/Tailscale 模式需要动态预填签名）。
    public func prewarmIOSShortcutIfAppropriate() {
        guard isRunning,
              preferences.isEnabled,
              preferences.allowPlaintextShortcuts,
              let mode = activeMode,
              mode == .lan || mode == .lanWithTailscale,
              let keys = activeKeys,
              activeLANPort > 0
        else { return }
        guard let endpoints = preferences.resolvePairingEndpoints(activeLANPort: activeLANPort) else { return }
        let targetURL = endpoints.fallbackURL ?? endpoints.primaryURL
        let targetKey = (endpoints.fallbackURL != nil) ? endpoints.fallbackAccessKey : endpoints.primaryAccessKey
        let config = IOSShortcutConfig(
            serverURL: targetURL,
            roomID: keys.roomID,
            authToken: keys.authToken,
            accessKey: targetKey
        )
        IOSShortcutGenerator.prewarmSignedShortcut(kind: .sync, config: config)
    }

    /// 环形去重集合（上限 256，防止长跑内存增长）。
    private var seenEventKeys: [String] = []
    private var seenEventSet: Set<String> = []

    /// 避免并发重复下载同一个 Blob。
    private var downloadingBlobIDs: Set<String> = []

    /// 记录本地图片已上传过的 Blob ID（同一张图仅置顶/收藏变更时无需重复上传 Blob；按 FIFO 淘汰旧条目避免整表清空）。
    private var uploadedBlobByItemID: [UUID: (blobId: String, size: Int64, mime: String)] = [:]
    private var uploadedBlobOrder: [UUID] = []
    private var uploadedFallbackBlobByItemID: [UUID: (blobId: String, size: Int64, mime: String)] = [:]
    private var uploadedFallbackBlobOrder: [UUID] = []

    private func recordUploadedBlob(id: UUID, blobId: String, size: Int64, mime: String) {
        if uploadedBlobByItemID[id] == nil {
            uploadedBlobOrder.append(id)
        }
        uploadedBlobByItemID[id] = (blobId, size, mime)
        if uploadedBlobByItemID.count > 128 {
            let evictCount = min(32, uploadedBlobOrder.count)
            for oldID in uploadedBlobOrder.prefix(evictCount) {
                uploadedBlobByItemID.removeValue(forKey: oldID)
            }
            uploadedBlobOrder.removeFirst(evictCount)
        }
    }

    private func recordUploadedFallbackBlob(id: UUID, blobId: String, size: Int64, mime: String) {
        if uploadedFallbackBlobByItemID[id] == nil {
            uploadedFallbackBlobOrder.append(id)
        }
        uploadedFallbackBlobByItemID[id] = (blobId, size, mime)
        if uploadedFallbackBlobByItemID.count > 128 {
            let evictCount = min(32, uploadedFallbackBlobOrder.count)
            for oldID in uploadedFallbackBlobOrder.prefix(evictCount) {
                uploadedFallbackBlobByItemID.removeValue(forKey: oldID)
            }
            uploadedFallbackBlobOrder.removeFirst(evictCount)
        }
    }

    /// 线程安全保存最近 1 条用于 iOS 快捷指令拉取的剪贴板快照。
    ///
    /// **内存纪律**：本地图片仅存轻量文件路径引用（0 字节常驻图片 Data），仅在手机实际请求
    /// `/api/v1/shortcuts/latest` 时按需读取；仅文本或无本地路径的小快照直接存内联数据。
    private final class LatestShortcutSnapshotBox: @unchecked Sendable {
        private enum Storage {
            case inline(LANShortcutClipboardSnapshot)
            case imageFile(url: URL, maxBytes: Int, createdAtMs: Int64)
        }

        private let lock = NSLock()
        private var storage: Storage?

        func get() -> LANShortcutClipboardSnapshot? {
            let current: Storage? = {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }()
            guard let current else { return nil }
            switch current {
            case .inline(let snap):
                return snap
            case .imageFile(let url, let maxBytes, let createdAtMs):
                guard let compact = ShelfSyncService.prepareCompactImageData(at: url, maxBytes: maxBytes) else {
                    return nil
                }
                return LANShortcutClipboardSnapshot(
                    contentType: compact.mime,
                    data: compact.data,
                    createdAtMs: createdAtMs
                )
            }
        }

        func set(_ newValue: LANShortcutClipboardSnapshot?) {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue.map(Storage.inline)
        }

        func setImageFile(url: URL, maxBytes: Int, createdAtMs: Int64) {
            lock.lock()
            defer { lock.unlock() }
            storage = .imageFile(url: url, maxBytes: maxBytes, createdAtMs: createdAtMs)
        }
    }

    private let latestShortcutSnapshotBox = LatestShortcutSnapshotBox()
    /// 局域网首次建连串行预热任务句柄（避免冷启动并发压多张大图冲高内存峰值，停止时即刻取消）。
    private var lanSeedTask: Task<Void, Never>?

    public init(preferences: ShelfSyncPreferences, store: ClipboardHistoryStore) {
        self.preferences = preferences
        self.store = store
    }

    isolated deinit {
        stopInternal(resetState: false, reclaimMemory: false)
    }

    // MARK: 生命周期

    /// 按当前偏好启停或重连同步服务。
    public func applyPreferences() {
        guard preferences.isEnabled else {
            stop()
            return
        }
        preferences.ensurePassphraseIfEmpty()
        guard let keys = preferences.derivedKeys else {
            stopInternal(resetState: false)
            state = .unconfigured("请设置或生成端到端同步口令")
            return
        }

        switch preferences.mode {
        case .lan, .lanWithTailscale:
            let desiredPort = lanPortOverrideForTesting ?? UInt16(preferences.lanPort)
            if isRunning,
               activeMode == preferences.mode,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken,
               lanRelayServer?.isRunning == true
            {
                syncLANPublicIPv6AccessPolicy()
                return
            }
            startLANMode(preferredPort: desiredPort, keys: keys, mode: preferences.mode)

        case .lanWithSelfHosted:
            guard let fallbackURL = preferences.normalizedServerURL else {
                stopInternal(resetState: false)
                state = .unconfigured("请填写兜底自部署同步服务器地址")
                return
            }
            let desiredPort = lanPortOverrideForTesting ?? UInt16(preferences.lanPort)
            if isRunning,
               activeMode == .lanWithSelfHosted,
               fallbackServerURL == fallbackURL,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken,
               lanRelayServer?.isRunning == true
            {
                syncLANPublicIPv6AccessPolicy()
                return
            }
            startHybridSelfHostedMode(preferredPort: desiredPort, fallbackURL: fallbackURL, keys: keys)

        case .selfHosted:
            guard let serverURL = preferences.normalizedServerURL else {
                stopInternal(resetState: false)
                state = .unconfigured("请填写自部署同步服务器地址")
                return
            }
            if isRunning,
               activeMode == .selfHosted,
               activeServerURL == serverURL,
               activeKeys?.roomID == keys.roomID,
               activeKeys?.authToken == keys.authToken
            {
                return
            }
            startSelfHostedMode(serverURL: serverURL, keys: keys)
        }
    }

    /// 立即启动（或以新配置重启）WebSocket 实时同步。
    public func restart() {
        stopInternal(resetState: false)
        applyPreferences()
    }

    /// 彻底停止并释放全部网络资源、Task 与临时状态，保证关闭后 0 内存残留。
    public func stop() {
        stopInternal(resetState: true)
    }

    /// 局域网直连模式下将本地文件或文件夹加入免装网页流式下载列表（仅记录路径，零拷贝）。
    @discardableResult
    public func shareFileForLANTransfer(_ url: URL) -> LANSharedFileItem? {
        lanRelayServer?.shareLocalFile(at: url)
    }

    /// 列出当前局域网直传共享列表。
    public func listLANSharedFiles() -> [LANSharedFileItem] {
        lanRelayServer?.listSharedFiles() ?? []
    }

    /// 移除指定局域网直传共享条目。
    public func removeLANSharedFile(id: String) {
        lanRelayServer?.removeSharedFile(id: id)
    }

    /// 按当前偏好同步局域网中继的公网 IPv6 入站连接访问控制策略（无需重启服务）。
    public func syncLANPublicIPv6AccessPolicy() {
        lanRelayServer?.allowPublicIPv6Connections = shouldAllowPublicIPv6Connections
    }

    private var shouldAllowPublicIPv6Connections: Bool {
        preferences.enableIPv6Fallback || preferences.lanPreferredInterface.hasSuffix("#v6")
    }

    /// 当手机通过局域网大文件分片通道传完文件后，自动收录进本机暂存坞：
    /// 仅对 25 MB 内且文件头魔数确认为真实栅格图片的文件按图收录，超大或非真实图片直接走零解码文件引用，防止阻塞主线程。
    private func handleIncomingLANReceivedFile(_ info: LANReceivedFileInfo) {
        guard let store else { return }
        let maxInlineImageBytes: Int64 = 25 * 1024 * 1024
        if info.size > 0,
           info.size <= maxInlineImageBytes,
           LANFileTransferUtilities.isSafeInlinePreviewMime(info.mime)
        {
            let fileURL = info.fileURL
            let fileName = info.fileName
            Task.detached(priority: .utility) { [weak self] in
                var isRealImage = false
                if let fh = try? FileHandle(forReadingFrom: fileURL) {
                    let head = (try? fh.read(upToCount: 16)) ?? Data()
                    try? fh.close()
                    isRealImage = (ShelfLANRelayServer.sniffImageContentType(head) != nil)
                }
                await MainActor.run { [weak self] in
                    guard let self, let store = self.store else { return }
                    if isRealImage {
                        store.addImage(
                            filePath: fileURL.path,
                            title: fileName,
                            sourceAppName: "局域网直传"
                        )
                    } else {
                        store.addFiles(paths: [fileURL.path], sourceAppName: "局域网直传")
                    }
                    self.lastSyncDate = Date()
                }
            }
            return
        }
        store.addFiles(paths: [info.fileURL.path], sourceAppName: "局域网直传")
        lastSyncDate = Date()
    }

    /// 立即触发一次增量拉取；若未连接则立刻尝试重连。
    public func syncNow() {
        guard preferences.isEnabled else { return }
        guard isRunning else {
            applyPreferences()
            return
        }
        if let ws = webSocketTask, ws.state == .running {
            sendManifestMessage(channel: .primary)
            sendControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
        } else if activeServerURL != nil {
            reconnectAttempt = 0
            openWebSocketIfRunning()
        }
        if activeMode == .lanWithSelfHosted {
            if let fbWs = fallbackWebSocketTask, fbWs.state == .running {
                sendManifestMessage(channel: .fallback)
                sendFallbackControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
            } else if fallbackServerURL != nil {
                fallbackReconnectAttempt = 0
                openFallbackWebSocketIfRunning()
            }
        }
    }

    /// 主动探测服务器健康度、延迟与房间鉴权状态（设置页「测试连接」按钮使用）。
    public func testConnection() async -> Result<(rttMs: Int, version: String), Error> {
        let targetBaseURL: URL
        let useAccessKey: Bool
        switch preferences.mode {
        case .lan:
            if activeLANPort > 0, let lanLocal = URL(string: "http://127.0.0.1:\(activeLANPort)") {
                targetBaseURL = lanLocal
                useAccessKey = false
            } else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先打开上方「开启多端实时同步」总开关以启动本机局域网服务"]))
            }
        case .lanWithTailscale:
            guard activeLANPort > 0 else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先打开上方「开启多端实时同步」总开关以启动本机服务"]))
            }
            if let tsStr = preferences.resolveTailscaleServerURL(activeLANPort: activeLANPort),
               let tsURL = URL(string: tsStr)
            {
                targetBaseURL = tsURL
                useAccessKey = false
            } else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "未检测到本机 Tailscale（请先启动 Tailscale 或手动填写 Tailscale 地址）"]))
            }
        case .selfHosted, .lanWithSelfHosted:
            guard let baseURL = preferences.normalizedServerURL else {
                return .failure(NSError(domain: "ShelfSync", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先输入有效的服务器地址（如 https://sync.example.com）"]))
            }
            targetBaseURL = baseURL
            useAccessKey = true
        }
        let baseURL = targetBaseURL
        guard let keys = preferences.derivedKeys else {
            return .failure(NSError(domain: "ShelfSync", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先设置同步口令"]))
        }
        let accessKey = useAccessKey ? preferences.serverAccessKey : ""
        let ownedSession: URLSession?
        let session: URLSession
        if let existing = urlSession {
            session = existing
            ownedSession = nil
        } else {
            let temp = Self.makeEphemeralSession(timeout: 8)
            session = temp
            ownedSession = temp
        }
        defer { ownedSession?.invalidateAndCancel() }

        do {
            // 1) 健康检查并预热 TCP / TLS 长连接
            let healthURL = baseURL.appendingPathComponent("healthz")
            var healthReq = URLRequest(url: healthURL)
            healthReq.timeoutInterval = 8
            let (healthData, healthResp) = try await session.data(for: healthReq)
            guard let httpHealth = healthResp as? HTTPURLResponse, httpHealth.statusCode == 200 else {
                let code = (healthResp as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "ShelfSync", code: code, userInfo: [NSLocalizedDescriptionKey: "服务器健康检查失败（HTTP \(code)）"])
            }
            var version = "1.0.0"
            if let obj = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any],
               let v = obj["version"] as? String
            {
                version = v
            }

            // 2) 复用同一热连接校验房间口令鉴权与访问密钥，并单独测算真实单次往返 RTT
            var comps = URLComponents(url: baseURL.appendingPathComponent("api/v1/items"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "since", value: "0"),
                URLQueryItem(name: "limit", value: "1"),
            ]
            guard let itemsURL = comps?.url else {
                throw NSError(domain: "ShelfSync", code: -3, userInfo: [NSLocalizedDescriptionKey: "服务器地址格式无效"])
            }
            var req = URLRequest(url: itemsURL)
            req.timeoutInterval = 8
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            let rttStart = Date()
            let (_, authResp) = try await session.data(for: req)
            guard let httpAuth = authResp as? HTTPURLResponse else {
                throw NSError(domain: "ShelfSync", code: -4, userInfo: [NSLocalizedDescriptionKey: "未收到有效 HTTP 响应"])
            }
            if httpAuth.statusCode == 403 {
                throw NSError(domain: "ShelfSync", code: 403, userInfo: [NSLocalizedDescriptionKey: "服务器访问密钥（Access Key）不正确"])
            }
            if httpAuth.statusCode == 401 {
                throw NSError(domain: "ShelfSync", code: 401, userInfo: [NSLocalizedDescriptionKey: "同步口令与该房间已有密钥不匹配"])
            }
            guard httpAuth.statusCode == 200 else {
                throw NSError(domain: "ShelfSync", code: httpAuth.statusCode, userInfo: [NSLocalizedDescriptionKey: "鉴权接口返回异常（HTTP \(httpAuth.statusCode)）"])
            }
            let rtt = max(1, Int(Date().timeIntervalSince(rttStart) * 1000))
            return .success((rttMs: rtt, version: version))
        } catch {
            return .failure(error)
        }
    }

    // MARK: 本地变更实时上行推送

    /// 将本地新增/更新的暂存坞条目加密并实时推送至服务端。
    public func pushLocalItem(_ item: ShelfClipboardItem) {
        pushLocalItemInternal(item, mirrorToFallback: true, mirrorToLANMesh: true, createdAtMsOverride: nil)
    }

    private func pushLocalItemInternal(
        _ item: ShelfClipboardItem,
        mirrorToFallback: Bool,
        mirrorToLANMesh: Bool = true,
        createdAtMsOverride: Int64? = nil
    ) {
        guard isRunning,
              preferences.isEnabled,
              let keys = activeKeys,
              let primaryURL = activeServerURL ?? fallbackServerURL
        else { return }

        // 本地文件路径（如桌面大文件引用）仅在本机有效，不推送文件内容。
        if item.kind == .file { return }
        if item.kind == .image, !preferences.syncImages { return }
        recentDeletedItemTimestamps.removeValue(forKey: item.id)

        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let accessKey = preferences.serverAccessKey
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024
        let cachedBlob = uploadedBlobByItemID[item.id]
        let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString

        if item.kind == .image {
            guard let path = item.imagePath, !path.isEmpty else { return }
            let imageURL = URL(fileURLWithPath: path)
            Task { [weak self] in
                await self?.pushLocalImageItem(
                    item,
                    imageURL: imageURL,
                    maxImageBytes: maxImageBytes,
                    cachedBlob: cachedBlob,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    serverURL: primaryURL,
                    keys: keys,
                    accessKey: accessKey,
                    syncPinFav: syncPinFav,
                    mirrorToFallback: mirrorToFallback,
                    mirrorToLANMesh: mirrorToLANMesh,
                    createdAtMsOverride: createdAtMsOverride
                )
            }
            return
        }

        let textValue = ShelfClipboardItem.normalizedText(item.textContent ?? item.title)
        guard !textValue.isEmpty else { return }
        let textHash = SHA256.hash(data: Data(("text:" + textValue).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let payload = SyncedItemPayload(
            v: 1,
            id: wireID,
            kind: item.kind.rawValue,
            title: item.displayTitle,
            textContent: textValue,
            sourceAppName: item.sourceAppName ?? deviceName,
            colorHex: item.colorHex,
            imageMime: nil,
            pixelWidth: nil,
            pixelHeight: nil,
            blobId: nil,
            contentHash: textHash,
            isPinned: syncPinFav ? item.isPinned : false,
            isFavorite: syncPinFav ? item.isFavorite : false,
            createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
            lastUsedAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
        )
        encryptAndTransmit(
            itemID: wireID,
            payload: payload,
            blobID: nil,
            blobSize: nil,
            contentType: nil,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            serverURL: primaryURL,
            accessKey: accessKey,
            mirrorToFallback: mirrorToFallback,
            mirrorToLANMesh: mirrorToLANMesh,
            createdAtMs: createdAtMsOverride
        )
        if preferences.allowPlaintextShortcuts, mirrorToFallback {
            recordAndPublishShortcutSnapshot(
                contentType: "text/plain; charset=utf-8",
                data: Data(textValue.utf8),
                createdAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000),
                serverURL: fallbackServerURL ?? primaryURL,
                keys: keys,
                accessKey: accessKey
            )
        }
    }

    /// 同步本地删除事件到其他设备。
    public func pushLocalDelete(id: UUID) {
        uploadedBlobByItemID.removeValue(forKey: id)
        uploadedFallbackBlobByItemID.removeValue(forKey: id)
        let nowMs = Self.epochMsNow()
        recordDeletedTombstone(id: id, timestampMs: nowMs)
        guard isRunning,
              preferences.isEnabled,
              let keys = activeKeys,
              let primaryURL = activeServerURL ?? fallbackServerURL
        else { return }

        let wireID = rawRemoteIDByUUID[id] ?? id.uuidString
        let env = SyncEnvelopeDTO(
            seq: nil,
            id: wireID,
            room: keys.roomID,
            originDeviceId: preferences.deviceID,
            originDeviceName: preferences.deviceName,
            platform: "macos",
            op: "delete",
            encrypted: true,
            payload: nil,
            blobId: nil,
            blobSize: nil,
            contentType: nil,
            createdAt: nowMs
        )
        transmitEnvelope(env, serverURL: primaryURL, keys: keys, accessKey: preferences.serverAccessKey)
    }

    /// 串行/单图上行封装：同一张图只压缩一次，局域网热槽按需读盘（零常驻图片内存），双活模式下同时异步镜像到兜底自部署服务器。
    private func pushLocalImageItem(
        _ item: ShelfClipboardItem,
        imageURL: URL,
        maxImageBytes: Int,
        cachedBlob: (blobId: String, size: Int64, mime: String)?,
        deviceID: String,
        deviceName: String,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        syncPinFav: Bool,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true,
        createdAtMsOverride: Int64? = nil
    ) async {
        guard isRunning else { return }
        let gen = sessionGeneration
        let primaryIsSelfHosted = (activeMode == .selfHosted)
            || (activeMode == .lanWithSelfHosted && activeServerURL == nil && serverURL == fallbackServerURL)
        let isHybrid = mirrorToFallback && (activeMode == .lanWithSelfHosted && fallbackServerURL != nil && !primaryIsSelfHosted)
        let hasLANMeshPeers = mirrorToLANMesh && (lanPeerMesh?.connectedOutboundDeviceIDs.isEmpty == false)
        let needsRemoteShortcutBytes = mirrorToFallback && preferences.allowPlaintextShortcuts
            && ((activeMode == .selfHosted) || (activeMode == .lanWithSelfHosted && fallbackConnected))
        let primaryAccessKey = primaryIsSelfHosted ? accessKey : ""
        let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString

        let uploaded: (blobId: String, size: Int64, mime: String, width: Int, height: Int, shortcutData: Data?, encryptedData: Data?)?
        if let cachedBlob {
            uploaded = (cachedBlob.blobId, cachedBlob.size, cachedBlob.mime, 0, 0, nil, nil)
        } else {
            let sharedSession = urlSession
            uploaded = await Self.prepareAndUploadEncryptedImage(
                fileURL: imageURL,
                maxBytes: maxImageBytes,
                serverURL: serverURL,
                keys: keys,
                accessKey: primaryAccessKey,
                keepCompactDataForShortcut: needsRemoteShortcutBytes,
                keepEncryptedDataForMirror: isHybrid || hasLANMeshPeers,
                session: sharedSession
            )
        }
        guard let uploaded, isRunning, sessionGeneration == gen else { return }
        recordUploadedBlob(id: item.id, blobId: uploaded.blobId, size: uploaded.size, mime: uploaded.mime)
        if primaryIsSelfHosted {
            recordUploadedFallbackBlob(id: item.id, blobId: uploaded.blobId, size: uploaded.size, mime: uploaded.mime)
        }
        let payload = SyncedItemPayload(
            v: 1,
            id: wireID,
            kind: item.kind.rawValue,
            title: item.displayTitle,
            textContent: nil,
            sourceAppName: item.sourceAppName ?? deviceName,
            colorHex: nil,
            imageMime: uploaded.mime,
            pixelWidth: uploaded.width > 0 ? uploaded.width : item.imagePixelWidth,
            pixelHeight: uploaded.height > 0 ? uploaded.height : item.imagePixelHeight,
            blobId: uploaded.blobId,
            contentHash: item.imageContentHash,
            isPinned: syncPinFav ? item.isPinned : false,
            isFavorite: syncPinFav ? item.isFavorite : false,
            createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
            lastUsedAtMs: Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
        )
        // 若为双活模式，先仅向局域网秒发（不等待公网上传）；公网 Blob 传完后再向兜底通道广播同一信封，避免 5G 端拿到 404 Blob。
        encryptAndTransmit(
            itemID: wireID,
            payload: payload,
            blobID: uploaded.blobId,
            blobSize: uploaded.size,
            contentType: uploaded.mime,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            serverURL: serverURL,
            accessKey: primaryAccessKey,
            mirrorToFallback: mirrorToFallback && !isHybrid && !primaryIsSelfHosted,
            mirrorToLANMesh: false,
            createdAtMs: createdAtMsOverride
        )

        if hasLANMeshPeers,
           let mesh = lanPeerMesh,
           let meshEnv = makeEncryptedEnvelope(
               itemID: wireID,
               payload: payload,
               blobID: uploaded.blobId,
               blobSize: uploaded.size,
               contentType: uploaded.mime,
               keys: keys,
               deviceID: deviceID,
               deviceName: deviceName,
               createdAtMs: createdAtMsOverride
           )
        {
            if let encBytes = uploaded.encryptedData {
                mesh.broadcastImageEnvelope(meshEnv, encryptedBlobData: encBytes, blobID: uploaded.blobId)
            } else {
                let blobID = uploaded.blobId
                Task.detached(priority: .utility) { [weak self] in
                    guard let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes),
                          let encBytes = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    else { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                        self.lanPeerMesh?.broadcastImageEnvelope(meshEnv, encryptedBlobData: encBytes, blobID: blobID)
                    }
                }
            }
        }

        if isHybrid, fallbackConnected, let fbURL = fallbackServerURL {
            let cachedFallback = uploadedFallbackBlobByItemID[item.id]
            if cachedFallback != nil {
                // 同一张图置顶/收藏变更：Blob 已在自部署服务器，直接转发元数据更新信封。
                if let env = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: uploaded.blobId,
                    blobSize: uploaded.size,
                    contentType: uploaded.mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: createdAtMsOverride
                ) {
                    transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
                }
            } else {
                let sharedSession = urlSession
                let blobID = uploaded.blobId
                let blobSize = uploaded.size
                let mime = uploaded.mime
                let itemID = item.id
                let preEncrypted = uploaded.encryptedData
                let mirrorEnv = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: blobID,
                    blobSize: blobSize,
                    contentType: mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: createdAtMsOverride
                )
                Task.detached(priority: .utility) { [weak self] in
                    let encryptedMirror: Data
                    if let preEncrypted {
                        encryptedMirror = preEncrypted
                    } else if let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes),
                              let enc = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    {
                        encryptedMirror = enc
                    } else {
                        return
                    }
                    let ok = await Self.uploadEncryptedBlobBytes(
                        encryptedMirror,
                        blobID: blobID,
                        serverURL: fbURL,
                        keys: keys,
                        accessKey: accessKey,
                        session: sharedSession
                    )
                    guard ok, let mirrorEnv else { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                        self.recordUploadedFallbackBlob(id: itemID, blobId: blobID, size: Int64(encryptedMirror.count), mime: mime)
                        self.transmitEnvelopeToFallback(mirrorEnv, serverURL: fbURL, keys: keys, accessKey: accessKey)
                    }
                }
            }
        }

        if preferences.allowPlaintextShortcuts, mirrorToFallback {
            let ts = Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
            // 局域网仅登记轻量文件引用（零常驻图片 Data），真正被手机拉取时才按需读取
            latestShortcutSnapshotBox.setImageFile(url: imageURL, maxBytes: maxImageBytes, createdAtMs: ts)
            if let remoteURL = selfHostedShortcutTargetURL() {
                if let reused = uploaded.shortcutData {
                    publishShortcutSnapshotToSelfHosted(
                        contentType: uploaded.mime,
                        data: reused,
                        serverURL: remoteURL,
                        keys: keys,
                        accessKey: accessKey
                    )
                } else {
                    Task.detached(priority: .utility) { [weak self] in
                        guard let compact = Self.prepareCompactImageData(at: imageURL, maxBytes: maxImageBytes) else { return }
                        await MainActor.run { [weak self] in
                            guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                            self.publishShortcutSnapshotToSelfHosted(
                                contentType: compact.mime,
                                data: compact.data,
                                serverURL: remoteURL,
                                keys: keys,
                                accessKey: accessKey
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: 内部连接与收发循环

    private func resetRoomScopedStateIfRoomChanged(_ newRoomID: String) {
        guard !newRoomID.isEmpty, lastActiveRoomID != newRoomID else { return }
        if !lastActiveRoomID.isEmpty {
            pendingSeedPeerURLs.removeAll(keepingCapacity: false)
            recentDeletedItemTimestamps.removeAll(keepingCapacity: false)
            rawRemoteIDByUUID.removeAll(keepingCapacity: false)
            syncedTimestampByUUID.removeAll(keepingCapacity: false)
        }
        lastActiveRoomID = newRoomID
    }

    private func startLANMode(preferredPort: UInt16, keys: ShelfSyncCrypto.DerivedKeys, mode: ShelfSyncMode = .lan) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = mode
        activeKeys = keys
        didSeedLANHistory = false
        state = .connecting

        let relay = ShelfLANRelayServer(
            bonjourServiceName: bonjourEnabledForLAN ? preferences.deviceName : nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken,
            allowPublicIPv6Connections: shouldAllowPublicIPv6Connections,
            hostDeviceID: preferences.deviceID
        )
        seedLatestShortcutSnapshotFromStore()
        let snapshotBox = latestShortcutSnapshotBox
        relay.latestClipboardProvider = { [weak snapshotBox] in
            snapshotBox?.get()
        }
        relay.onFileReceived = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handleIncomingLANReceivedFile(info)
            }
        }
        relay.onListenerFailed = { [weak self, weak relay] error in
            Task { @MainActor [weak self, weak relay] in
                guard let self, let relay else { return }
                self.handleLANRelayUnexpectedFailure(error, failedRelay: relay)
            }
        }
        lanRelayServer = relay
        lanStartTask = Task { @MainActor [weak self, weak relay] in
            defer {
                if let self, let relay, self.lanRelayServer === relay {
                    self.lanStartTask = nil
                }
            }
            guard let self, let relay else { return }
            do {
                let boundPort = try await relay.start(preferredPort: preferredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.activeLANPort = boundPort
                guard let localURL = URL(string: "http://127.0.0.1:\(boundPort)") else { return }
                self.activeServerURL = localURL
                self.reconnectAttempt = 0
                self.urlSession = Self.makeEphemeralSession(timeout: 30)
                self.bindStoreHooks()
                self.observeSystemWake()
                self.startNetworkPathMonitorIfNeeded()
                self.startLANPeerMesh(localPort: boundPort, keys: keys)
                self.openWebSocketIfRunning()
                self.prewarmIOSShortcutIfAppropriate()
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                self.state = .error("本机局域网服务启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 双活模式：同时启动本机局域网极速中继 + 外部自部署兜底长连接，手机在 Wi-Fi 与 5G 间切换永不断连。
    private func startHybridSelfHostedMode(
        preferredPort: UInt16,
        fallbackURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = .lanWithSelfHosted
        fallbackServerURL = fallbackURL
        activeKeys = keys
        didSeedLANHistory = false
        reconnectAttempt = 0
        fallbackReconnectAttempt = 0
        state = .connecting
        urlSession = Self.makeEphemeralSession(timeout: 30)
        seedLatestShortcutSnapshotFromStore()
        bindStoreHooks()
        observeSystemWake()
        startNetworkPathMonitorIfNeeded()

        // 先行建立自部署兜底长连接，不阻塞局域网端口绑定
        openFallbackWebSocketIfRunning()

        let relay = ShelfLANRelayServer(
            bonjourServiceName: bonjourEnabledForLAN ? preferences.deviceName : nil,
            pairedRoomID: keys.roomID,
            pairedAuthToken: keys.authToken,
            allowPublicIPv6Connections: shouldAllowPublicIPv6Connections,
            hostDeviceID: preferences.deviceID
        )
        let snapshotBox = latestShortcutSnapshotBox
        relay.latestClipboardProvider = { [weak snapshotBox] in
            snapshotBox?.get()
        }
        relay.onFileReceived = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handleIncomingLANReceivedFile(info)
            }
        }
        relay.onListenerFailed = { [weak self, weak relay] error in
            Task { @MainActor [weak self, weak relay] in
                guard let self, let relay else { return }
                self.handleLANRelayUnexpectedFailure(error, failedRelay: relay)
            }
        }
        lanRelayServer = relay
        lanStartTask = Task { @MainActor [weak self, weak relay] in
            defer {
                if let self, let relay, self.lanRelayServer === relay {
                    self.lanStartTask = nil
                }
            }
            guard let self, let relay else { return }
            do {
                let boundPort = try await relay.start(preferredPort: preferredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.activeLANPort = boundPort
                guard let localURL = URL(string: "http://127.0.0.1:\(boundPort)") else { return }
                self.activeServerURL = localURL
                self.reconnectAttempt = 0
                self.openWebSocketIfRunning()
                if self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                } else if self.fallbackReconnectAttempt > 0 {
                    self.activateLANFailoverMeshIfNeeded()
                }
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                // 局域网中继偶发启动失败时，兜底自部署通道保持工作不中断
                self.primaryConnected = false
                if !self.fallbackConnected {
                    self.state = .error("本机局域网启动失败，正在通过自部署兜底重连：\(error.localizedDescription)")
                } else {
                    self.refreshAggregatedState()
                }
            }
        }
    }

    private func startSelfHostedMode(serverURL: URL, keys: ShelfSyncCrypto.DerivedKeys) {
        stopInternal(resetState: false)
        resetRoomScopedStateIfRoomChanged(keys.roomID)
        isRunning = true
        activeMode = .selfHosted
        activeServerURL = serverURL
        activeKeys = keys
        reconnectAttempt = 0
        urlSession = Self.makeEphemeralSession(timeout: 30)
        bindStoreHooks()
        observeSystemWake()
        openWebSocketIfRunning()
    }

    private func stopInternal(resetState: Bool, reclaimMemory: Bool = true) {
        let hadActiveResources = primaryWebSocketSession != nil
            || fallbackWebSocketSession != nil
            || urlSession != nil
        sessionGeneration &+= 1
        isRunning = false
        activeMode = nil
        didSeedLANHistory = false
        lanStartTask?.cancel()
        lanStartTask = nil
        lanRecoveryTask?.cancel()
        lanRecoveryTask = nil
        lanRecoveryAttempt = 0
        lanSeedTask?.cancel()
        lanSeedTask = nil
        for t in activeReconcileTasks { t.cancel() }
        activeReconcileTasks.removeAll(keepingCapacity: false)
        lanPeerMesh?.stop()
        lanPeerMesh = nil
        isLANFailoverActive = false
        lanRelayServer?.stop()
        lanRelayServer = nil
        activeLANPort = 0
        peerLanEndpointsByDeviceID.removeAll(keepingCapacity: false)
        verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
        if resetState {
            recentDeletedItemTimestamps.removeAll(keepingCapacity: false)
            rawRemoteIDByUUID.removeAll(keepingCapacity: false)
            syncedTimestampByUUID.removeAll(keepingCapacity: false)
            pendingSeedPeerURLs.removeAll(keepingCapacity: false)
            lastActiveRoomID = ""
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        teardownPrimaryWebSocket(closeCode: .goingAway, reclaimMemory: false)

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = nil
        teardownFallbackWebSocket(closeCode: .goingAway, reclaimMemory: false)
        fallbackServerURL = nil
        fallbackReconnectAttempt = 0
        primaryConnected = false
        fallbackConnected = false
        fallbackPeers = 1
        fallbackRTTMs = nil
        fallbackStatusMessage = nil

        urlSession?.invalidateAndCancel()
        urlSession = nil

        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopNetworkPathMonitor()

        store?.onLocalItemUpserted = nil
        store?.onLocalItemDeleted = nil
        store?.setPollInterval(ClipboardHistoryStore.defaultPollInterval)

        activeKeys = nil
        activeServerURL = nil
        latestShortcutSnapshotBox.set(nil)
        downloadingBlobIDs.removeAll(keepingCapacity: false)
        uploadedBlobByItemID.removeAll(keepingCapacity: false)
        uploadedBlobOrder.removeAll(keepingCapacity: false)
        uploadedFallbackBlobByItemID.removeAll(keepingCapacity: false)
        uploadedFallbackBlobOrder.removeAll(keepingCapacity: false)
        seenEventKeys.removeAll(keepingCapacity: false)
        seenEventSet.removeAll(keepingCapacity: false)

        if resetState {
            state = .disabled
        }
        if reclaimMemory && hadActiveResources {
            IdleMemoryReclaimer.shared.schedule()
        }
    }

    /// 启动按需 `NWPathMonitor` 监听网卡与 IP 变动（仅在局域网模式活跃时持有，带 600ms 防抖）。
    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        lastNetworkSnapshotSignature = Self.currentNetworkSnapshotSignature()
        let monitor = NWPathMonitor()
        let monitorQueue = DispatchQueue(label: "com.anshot.shelf-sync-path-monitor", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleNetworkInterfaceRefresh()
            }
        }
        pathMonitor = monitor
        monitor.start(queue: monitorQueue)
    }

    private func stopNetworkPathMonitor() {
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetworkSnapshotSignature = ""
    }

    private func scheduleNetworkInterfaceRefresh() {
        guard isRunning else { return }
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, self.isRunning else { return }
            let nextSignature = Self.currentNetworkSnapshotSignature()
            let interfaceChanged = (nextSignature != self.lastNetworkSnapshotSignature)
            if interfaceChanged {
                self.lastNetworkSnapshotSignature = nextSignature
            }
            // 网卡拓扑变动或监听器已意外失效时，立即自愈并刷新 Bonjour 广播与多网卡路由表
            if interfaceChanged {
                self.verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
            }
            self.ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: interfaceChanged)
            self.lanPeerMesh?.refreshAfterNetworkChange()
            if interfaceChanged {
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                self.onNetworkInterfacesChange?()
            }
        }
    }

    /// 监听运行中意外进入 `.failed` 时按指数退避重建局域网中继（保留双活兜底通道不中断，防止极端网络抖动引发高频震荡）。
    private func handleLANRelayUnexpectedFailure(_ error: Error, failedRelay: ShelfLANRelayServer) {
        guard isRunning,
              activeMode?.usesLANRelay == true,
              lanRelayServer === failedRelay
        else { return }
        let backoffStepsMs = [800, 2_000, 5_000, 10_000]
        let stepIndex = min(lanRecoveryAttempt, backoffStepsMs.count - 1)
        lanRecoveryAttempt += 1
        scheduleLANRelayRecovery(delayMs: backoffStepsMs[stepIndex])
    }

    /// 检查本机局域网中继是否仍存活：若失效则原地自愈重建；若正在启动中则等待启动完成；若存活且需要刷新则重推 Bonjour 广播与多网卡端点。
    private func ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: Bool) {
        guard isRunning, activeMode?.usesLANRelay == true else { return }
        if lanRelayServer?.isRunning == true {
            lanRecoveryAttempt = 0
            if forceRefresh {
                lanRelayServer?.refreshNetworkAdvertisement()
            }
        } else if lanStartTask == nil {
            // 仅在没有进行中的启动任务时触发自愈，避免打断刚发起的冷启动监听
            lanRecoveryAttempt = 0
            scheduleLANRelayRecovery(delayMs: 350)
        }
    }

    private func scheduleLANRelayRecovery(delayMs: Int) {
        guard isRunning, activeMode?.usesLANRelay == true, lanRecoveryTask == nil, lanStartTask == nil else { return }
        lanRecoveryTask = Task { @MainActor [weak self] in
            defer { self?.lanRecoveryTask = nil }
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self,
                  !Task.isCancelled,
                  self.isRunning,
                  self.activeMode?.usesLANRelay == true,
                  let keys = self.activeKeys,
                  self.lanRelayServer?.isRunning != true
            else { return }

            let desiredPort = self.lanPortOverrideForTesting ?? UInt16(self.preferences.lanPort)
            let oldRelay = self.lanRelayServer
            oldRelay?.onListenerFailed = nil
            oldRelay?.stop()

            let relay = ShelfLANRelayServer(
                bonjourServiceName: self.bonjourEnabledForLAN ? self.preferences.deviceName : nil,
                pairedRoomID: keys.roomID,
                pairedAuthToken: keys.authToken,
                allowPublicIPv6Connections: self.shouldAllowPublicIPv6Connections,
                hostDeviceID: self.preferences.deviceID
            )
            let snapshotBox = self.latestShortcutSnapshotBox
            relay.latestClipboardProvider = { [weak snapshotBox] in
                snapshotBox?.get()
            }
            relay.onFileReceived = { [weak self] info in
                Task { @MainActor [weak self] in
                    self?.handleIncomingLANReceivedFile(info)
                }
            }
            relay.onListenerFailed = { [weak self, weak relay] error in
                Task { @MainActor [weak self, weak relay] in
                    guard let self, let relay else { return }
                    self.handleLANRelayUnexpectedFailure(error, failedRelay: relay)
                }
            }
            self.lanRelayServer = relay
            do {
                let boundPort = try await relay.start(preferredPort: desiredPort)
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else {
                    relay.stop()
                    return
                }
                self.lanRecoveryAttempt = 0
                self.activeLANPort = boundPort
                if let localURL = URL(string: "http://127.0.0.1:\(boundPort)") {
                    self.activeServerURL = localURL
                }
                self.lanPeerMesh?.updateLocalPort(boundPort)
                self.reconnectAttempt = 0
                self.openWebSocketIfRunning()
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                self.onNetworkInterfacesChange?()
                self.onStateChange?(self.state)
            } catch {
                guard !Task.isCancelled, self.isRunning, self.lanRelayServer === relay else { return }
                self.primaryConnected = false
                self.activeLANPort = 0
                self.activeServerURL = nil
                if self.activeMode == .lanWithSelfHosted, self.fallbackConnected {
                    self.announceLocalLANEndpointsToServer()
                }
                if self.activeMode != .lanWithSelfHosted || !self.fallbackConnected {
                    self.state = .error("本机局域网服务恢复失败：\(error.localizedDescription)")
                } else {
                    self.refreshAggregatedState()
                }
            }
        }
    }

    private static func currentNetworkSnapshotSignature() -> String {
        let lan = ShelfLANNetworkInspector.detectLocalIPv4Interfaces().map { "\($0.name)=\($0.ipAddress)" }
        let v6 = ShelfLANNetworkInspector.detectGlobalIPv6Interfaces().map { "\($0.name)=\($0.ipAddress)" }
        let ts = ShelfLANNetworkInspector.detectTailscaleInterfaces().map { "\($0.name)=\($0.ipAddress)" }
        return (lan + v6 + ts).joined(separator: ";")
    }

    /// 彻底拆除主通道 WebSocket 任务及其专属 `URLSession`，释放底层网络流与 TLS 证书对象。
    private func teardownPrimaryWebSocket(
        closeCode: URLSessionWebSocketTask.CloseCode,
        reclaimMemory: Bool = false
    ) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil

        if let oldTask = webSocketTask {
            webSocketTask = nil
            if oldTask.state == .running {
                oldTask.cancel(with: closeCode, reason: nil)
            }
            oldTask.cancel()
        }

        if let oldSession = primaryWebSocketSession {
            primaryWebSocketSession = nil
            oldSession.invalidateAndCancel()
            primaryWebSocketSessionInvalidateCountForTesting += 1
            if reclaimMemory {
                IdleMemoryReclaimer.shared.schedule()
            }
        }
    }

    /// 彻底拆除双活兜底通道 WebSocket 任务及其专属 `URLSession`。
    private func teardownFallbackWebSocket(
        closeCode: URLSessionWebSocketTask.CloseCode,
        reclaimMemory: Bool = false
    ) {
        fallbackHeartbeatTask?.cancel()
        fallbackHeartbeatTask = nil
        fallbackReceiveTask?.cancel()
        fallbackReceiveTask = nil

        if let oldTask = fallbackWebSocketTask {
            fallbackWebSocketTask = nil
            if oldTask.state == .running {
                oldTask.cancel(with: closeCode, reason: nil)
            }
            oldTask.cancel()
        }

        if let oldSession = fallbackWebSocketSession {
            fallbackWebSocketSession = nil
            oldSession.invalidateAndCancel()
            fallbackWebSocketSessionInvalidateCountForTesting += 1
            if reclaimMemory {
                IdleMemoryReclaimer.shared.schedule()
            }
        }
    }

    private func bindStoreHooks() {
        store?.onLocalItemUpserted = { [weak self] item in
            self?.pushLocalItem(item)
        }
        store?.onLocalItemDeleted = { [weak self] id in
            self?.pushLocalDelete(id: id)
        }
        // 多端同步开启期间将剪贴板变更检测提速至 0.35s（配合 Timer Coalescing 容差，兼顾低延迟同步与更低空闲唤醒）。
        store?.setPollInterval(0.35)
    }

    private func observeSystemWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.reconnectAttempt = 0
                // 休眠唤醒后先自检/自愈局域网监听器并重发 Bonjour 广播，避免手机切回 Wi-Fi 后搜不到沉寂的 Mac
                self.ensureLANRelayHealthyAndRefreshAdvertisement(forceRefresh: true)
                self.lanPeerMesh?.refreshAfterNetworkChange()
                self.openWebSocketIfRunning()
                if self.activeMode == .lanWithSelfHosted {
                    self.fallbackReconnectAttempt = 0
                    self.openFallbackWebSocketIfRunning()
                }
            }
        }
    }

    private func openWebSocketIfRunning() {
        guard isRunning,
              let serverURL = activeServerURL,
              let keys = activeKeys
        else { return }

        reconnectTask?.cancel()
        reconnectTask = nil
        teardownPrimaryWebSocket(closeCode: .goingAway, reclaimMemory: false)

        let useAccessKey = (activeMode == .selfHosted)
        guard let wsURL = buildWebSocketURL(
            baseURL: serverURL,
            keys: keys,
            sinceSeq: preferences.lastSyncedSeq,
            accessKey: useAccessKey ? preferences.serverAccessKey : ""
        ) else {
            if activeMode != .lanWithSelfHosted || !fallbackConnected {
                state = .error("服务器地址无法转换为 WebSocket 地址")
            }
            return
        }

        if activeMode != .lanWithSelfHosted || !fallbackConnected {
            state = reconnectAttempt == 0 ? .connecting : .reconnecting(attempt: reconnectAttempt, reason: "正在重新连接")
        }

        var request = URLRequest(url: wsURL)
        request.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        request.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        if useAccessKey, !preferences.serverAccessKey.isEmpty {
            request.setValue(preferences.serverAccessKey, forHTTPHeaderField: "X-Access-Key")
        }

        let wsSession = Self.makeWebSocketSession()
        self.primaryWebSocketSession = wsSession
        self.primaryWebSocketSessionCreateCountForTesting += 1
        let wsTask = wsSession.webSocketTask(with: request)
        wsTask.maximumMessageSize = 2 * 1024 * 1024
        self.webSocketTask = wsTask
        wsTask.resume()

        // 首次 RTT 在收到服务端 hello（WebSocket 握手彻底完成）后立刻探测，避免将冷握手耗时误算为 RTT。
        startHeartbeatLoop(for: wsTask)
        startReceiveLoop(for: wsTask)
    }

    private func openFallbackWebSocketIfRunning() {
        guard isRunning,
              activeMode == .lanWithSelfHosted,
              let serverURL = fallbackServerURL,
              let keys = activeKeys
        else { return }

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = nil
        teardownFallbackWebSocket(closeCode: .goingAway, reclaimMemory: false)

        guard let wsURL = buildWebSocketURL(
            baseURL: serverURL,
            keys: keys,
            sinceSeq: preferences.fallbackLastSyncedSeq,
            accessKey: preferences.serverAccessKey
        ) else {
            fallbackConnected = false
            fallbackStatusMessage = "自部署兜底地址无效"
            refreshAggregatedState()
            return
        }

        fallbackStatusMessage = fallbackReconnectAttempt == 0 ? "自部署连接中…" : "自部署重连中…"
        var request = URLRequest(url: wsURL)
        request.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        request.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        if !preferences.serverAccessKey.isEmpty {
            request.setValue(preferences.serverAccessKey, forHTTPHeaderField: "X-Access-Key")
        }

        let wsSession = Self.makeWebSocketSession()
        self.fallbackWebSocketSession = wsSession
        self.fallbackWebSocketSessionCreateCountForTesting += 1
        let wsTask = wsSession.webSocketTask(with: request)
        wsTask.maximumMessageSize = 2 * 1024 * 1024
        self.fallbackWebSocketTask = wsTask
        wsTask.resume()

        startFallbackHeartbeatLoop(for: wsTask)
        startFallbackReceiveLoop(for: wsTask)
    }

    private func startFallbackHeartbeatLoop(for wsTask: URLSessionWebSocketTask) {
        fallbackHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.fallbackWebSocketTask === wsTask else { return }
                self.sendFallbackControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
            }
        }
    }

    private func startFallbackReceiveLoop(for wsTask: URLSessionWebSocketTask) {
        fallbackReceiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    guard let self, self.fallbackWebSocketTask === wsTask else { return }
                    switch message {
                    case .string(let text):
                        if let data = text.data(using: .utf8) {
                            self.handleInboundMessageData(data, channel: .fallback)
                        }
                    case .data(let data):
                        self.handleInboundMessageData(data, channel: .fallback)
                    @unknown default:
                        break
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.isRunning, self.fallbackWebSocketTask === wsTask else { return }
                    self.scheduleFallbackReconnect(reason: error.localizedDescription)
                    return
                }
            }
        }
    }

    private func scheduleFallbackReconnect(reason: String) {
        teardownFallbackWebSocket(closeCode: .abnormalClosure, reclaimMemory: true)
        fallbackConnected = false

        // 服务器暂不可达时，自动激活去中心化局域网兜底网格（无需用户手动切换模式），同 Wi-Fi 设备继续无缝同步。
        let rawReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAuthRejected = rawReason.localizedCaseInsensitiveContains("bad response")
        if !isAuthRejected {
            activateLANFailoverMeshIfNeeded()
        }

        fallbackReconnectAttempt += 1
        let delaySec = min(20, Int(pow(2.0, Double(min(fallbackReconnectAttempt - 1, 5)))))
        let compactReason = isAuthRejected
            ? "服务器拒绝连接，请检查访问密钥或同步口令"
            : rawReason
        if isLANFailoverActive {
            fallbackStatusMessage = "已自动切局域网兜底（\(delaySec)s 后探测服务器）"
        } else {
            fallbackStatusMessage = compactReason.isEmpty ? "服务器 \(delaySec)s 后重连" : "服务器异常：\(compactReason)"
        }
        refreshAggregatedState(fallbackReconnectReason: "\(compactReason)（\(delaySec)s 后重试）")

        fallbackReconnectTask?.cancel()
        fallbackReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, self.isRunning, self.activeMode == .lanWithSelfHosted else { return }
            self.openFallbackWebSocketIfRunning()
        }
    }

    private func activateLANFailoverMeshIfNeeded() {
        guard isRunning,
              activeMode == .lanWithSelfHosted,
              !fallbackConnected,
              activeLANPort > 0,
              let keys = activeKeys
        else { return }
        if !isLANFailoverActive {
            isLANFailoverActive = true
        }
        if lanPeerMesh == nil {
            startLANPeerMesh(localPort: activeLANPort, keys: keys)
        }
    }

    private func deactivateLANFailoverMeshIfActive() {
        guard isLANFailoverActive || (activeMode == .lanWithSelfHosted && lanPeerMesh != nil) else { return }
        isLANFailoverActive = false
        lanPeerMesh?.stop()
        lanPeerMesh = nil
    }

    private func refreshAggregatedState(primaryReconnectReason: String? = nil, fallbackReconnectReason: String? = nil) {
        guard isRunning else { return }
        if activeMode != .lanWithSelfHosted {
            if primaryConnected {
                let totalPeers: Int
                let effectiveRTT: Int?
                if activeMode == .lan || activeMode == .lanWithTailscale {
                    var peerIDs = lanRelayServer?.connectedPeerDeviceIDs ?? []
                    peerIDs.remove(preferences.deviceID)
                    if let meshIDs = lanPeerMesh?.connectedOutboundDeviceIDs {
                        peerIDs.formUnion(meshIDs)
                    }
                    totalPeers = max(currentPeers, 1 + peerIDs.count)
                    effectiveRTT = lanPeerMesh?.connectedOutboundRTTMs ?? currentRTTMs
                } else {
                    totalPeers = currentPeers
                    effectiveRTT = currentRTTMs
                }
                let nextState: ShelfSyncConnectionState = .connected(peers: totalPeers, rttMs: effectiveRTT)
                if state == nextState {
                    onStateChange?(nextState)
                } else {
                    state = nextState
                }
            } else if let reason = primaryReconnectReason {
                state = .reconnecting(attempt: max(1, reconnectAttempt), reason: reason)
            }
            return
        }

        // 服务器中心 + 自动局域网加速与断网兜底状态汇总：任意通道在线即视为已连接，零中断感知。
        if primaryConnected || fallbackConnected {
            var lanExternalIDs = lanRelayServer?.connectedPeerDeviceIDs ?? []
            lanExternalIDs.remove(preferences.deviceID)
            if isLANFailoverActive, let meshIDs = lanPeerMesh?.connectedOutboundDeviceIDs {
                lanExternalIDs.formUnion(meshIDs)
            }
            let lanExternal = primaryConnected ? max(max(0, currentPeers - 1), lanExternalIDs.count) : lanExternalIDs.count
            let fbExternal = fallbackConnected ? max(0, fallbackPeers - 1) : 0
            let totalPeers = 1 + (fallbackConnected ? max(fbExternal, lanExternal) : lanExternal)
            let displayRTT: Int?
            if fallbackConnected {
                displayRTT = fallbackRTTMs ?? currentRTTMs
            } else {
                displayRTT = lanPeerMesh?.connectedOutboundRTTMs ?? currentRTTMs
            }
            let nextState: ShelfSyncConnectionState = .connected(peers: totalPeers, rttMs: displayRTT)
            if state == nextState {
                // 即使 peers/rtt 未变，兜底状态变更也主动通知设置页刷新展示文案。
                onStateChange?(nextState)
            } else {
                state = nextState
            }
        } else if let reason = fallbackReconnectReason ?? primaryReconnectReason {
            state = .reconnecting(attempt: max(1, max(reconnectAttempt, fallbackReconnectAttempt)), reason: reason)
        } else {
            state = .connecting
        }
    }

    private func startHeartbeatLoop(for wsTask: URLSessionWebSocketTask) {
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.webSocketTask === wsTask else { return }
                self.sendControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
            }
        }
    }

    private func startReceiveLoop(for wsTask: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    guard let self, self.webSocketTask === wsTask else { return }
                    switch message {
                    case .string(let text):
                        if let data = text.data(using: .utf8) {
                            self.handleInboundMessageData(data, channel: .primary)
                        }
                    case .data(let data):
                        self.handleInboundMessageData(data, channel: .primary)
                    @unknown default:
                        break
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.isRunning, self.webSocketTask === wsTask else { return }
                    self.scheduleReconnect(reason: error.localizedDescription)
                    return
                }
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        teardownPrimaryWebSocket(closeCode: .abnormalClosure, reclaimMemory: true)
        primaryConnected = false

        reconnectAttempt += 1
        let delaySec = min(30, Int(pow(2.0, Double(min(reconnectAttempt - 1, 5)))))
        let rawReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let compactReason: String
        if activeMode == .selfHosted, rawReason.localizedCaseInsensitiveContains("bad response") {
            compactReason = "服务器拒绝连接，请检查访问密钥或同步口令"
        } else {
            compactReason = rawReason
        }
        let displayReason = compactReason.isEmpty ? "\(delaySec)s 后重试" : "\(compactReason)（\(delaySec)s 后重试）"
        refreshAggregatedState(primaryReconnectReason: displayReason)

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.openWebSocketIfRunning()
        }
    }

    private func handleInboundMessageData(_ data: Data, channel: TransportChannel) {
        guard let msg = try? JSONDecoder().decode(WSServerMessageDTO.self, from: data) else {
            return
        }
        if let peers = msg.peers {
            switch channel {
            case .primary: currentPeers = max(1, peers)
            case .fallback: fallbackPeers = max(1, peers)
            }
        }
        let isCentralServerChannel = (channel == .fallback) || (channel == .primary && activeMode == .selfHosted)
        if isCentralServerChannel, (msg.type == "hello" || msg.type == "presence") {
            // 服务器下发 hello/presence 时无论字段是否为空均全量刷新（避免已断线节点的旧 LAN IP 永久残留）
            updatePeerLANEndpoints(from: msg.peerLanEndpoints ?? [])
        }
        switch msg.type {
        case "hello", "snapshot":
            let willSeedFreshLocalRelay = (channel == .primary && activeMode?.usesLANRelay == true && !didSeedLANHistory)
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if msg.type == "hello" {
                    // 握手已就绪：立即发送一次纯长连接 ping 测算真实 RTT；若非刚冷启动的本机空中继则立刻执行无游标 Manifest 对账。
                    sendControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
                    if !willSeedFreshLocalRelay {
                        sendManifestMessage(channel: .primary)
                    }
                }
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if msg.type == "hello" {
                    deactivateLANFailoverMeshIfActive()
                    sendFallbackControlMessage(WSControlMessageDTO(type: "ping", ts: Self.epochMsNow(), since: nil))
                    sendManifestMessage(channel: .fallback)
                    announceLocalLANEndpointsToServer()
                }
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let items = msg.items, !items.isEmpty {
                // 历史批量追平时不覆盖当前剪贴板，并将同批文本条目合并一次入库落盘。
                var pendingBatch: [ShelfClipboardItem] = []
                pendingBatch.reserveCapacity(items.count)
                for env in items {
                    if env.op == "delete", !pendingBatch.isEmpty {
                        store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                        pendingBatch.removeAll(keepingCapacity: true)
                    }
                    handleRemoteEnvelope(env, allowAutoCopy: false, channel: channel, batchBuffer: &pendingBatch)
                }
                if !pendingBatch.isEmpty {
                    store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                }
            }
            // 局域网中继首次建连：把 Mac 暂存坞最近 15 条文本/链接/色值/便签及最近 3 张图预热到本机房间，
            // 让手机一扫码连接立即看到历史内容（严格保留原始时间戳且不广播给对等网，绝不复活已删墓碑）。
            if willSeedFreshLocalRelay {
                didSeedLANHistory = true
                seedRecentItemsToLANRoom()
            }
            lastSyncDate = Date()

        case "reconcile":
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let items = msg.items, !items.isEmpty {
                var pendingBatch: [ShelfClipboardItem] = []
                pendingBatch.reserveCapacity(items.count)
                for env in items {
                    if env.op == "delete", !pendingBatch.isEmpty {
                        store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                        pendingBatch.removeAll(keepingCapacity: true)
                    }
                    handleRemoteEnvelope(env, allowAutoCopy: false, channel: channel, batchBuffer: &pendingBatch)
                }
                if !pendingBatch.isEmpty {
                    store?.applyRemoteSyncedItems(pendingBatch, copyLatestToPasteboard: false)
                }
            }
            if let missing = msg.missingIds, !missing.isEmpty {
                handleReconcileMissingIDs(missing, target: channel == .fallback ? .fallback : .primary)
            }
            lastSyncDate = Date()

        case "event":
            switch channel {
            case .primary:
                reconnectAttempt = 0
                primaryConnected = true
                if let seq = msg.seq, seq > preferences.lastSyncedSeq {
                    preferences.lastSyncedSeq = seq
                }
            case .fallback:
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
                if let seq = msg.seq, seq > preferences.fallbackLastSyncedSeq {
                    preferences.fallbackLastSyncedSeq = seq
                }
            }
            refreshAggregatedState()
            if let env = msg.item {
                handleRemoteEnvelope(env, allowAutoCopy: preferences.autoCopyRemoteToPasteboard, channel: channel)
            }
            lastSyncDate = Date()

        case "ack":
            if let seq = msg.seq {
                switch channel {
                case .primary:
                    if seq > preferences.lastSyncedSeq { preferences.lastSyncedSeq = seq }
                case .fallback:
                    if seq > preferences.fallbackLastSyncedSeq { preferences.fallbackLastSyncedSeq = seq }
                }
            }
            lastSyncDate = Date()

        case "pong":
            switch channel {
            case .primary:
                if let ts = msg.ts {
                    currentRTTMs = max(1, Int(Self.epochMsNow() - ts))
                }
                reconnectAttempt = 0
                primaryConnected = true
            case .fallback:
                if let ts = msg.ts {
                    fallbackRTTMs = max(1, Int(Self.epochMsNow() - ts))
                }
                fallbackReconnectAttempt = 0
                fallbackConnected = true
                fallbackStatusMessage = nil
            }
            refreshAggregatedState()

        case "presence":
            refreshAggregatedState()

        default:
            break
        }
    }

    private func startLANPeerMesh(localPort: UInt16, keys: ShelfSyncCrypto.DerivedKeys) {
        let mesh = ShelfLANPeerMesh()
        mesh.inboundPeerDeviceIDsProvider = { [weak self] in
            var ids = self?.lanRelayServer?.connectedPeerDeviceIDs ?? []
            if let selfID = self?.preferences.deviceID {
                ids.remove(selfID)
            }
            return ids
        }
        mesh.manifestProvider = { [weak self] in
            self?.buildLocalManifest() ?? []
        }
        mesh.onMissingIDsRequested = { [weak self] ids, peerBaseURL in
            self?.handleReconcileMissingIDs(ids, target: .lanMeshPeer(peerBaseURL))
        }
        mesh.onEnvelopeReceived = { [weak self] env, peerBaseURL, allowAutoCopy in
            guard let self else { return }
            self.handleRemoteEnvelope(
                env,
                allowAutoCopy: allowAutoCopy && self.preferences.autoCopyRemoteToPasteboard,
                channel: .primary,
                sourceServerURLOverride: peerBaseURL,
                fromLANMeshPeer: true
            )
        }
        mesh.onPeersChanged = { [weak self] in
            self?.refreshAggregatedState()
        }
        lanPeerMesh = mesh
        mesh.start(
            selfDeviceID: preferences.deviceID,
            selfDeviceName: preferences.deviceName,
            keys: keys,
            localPort: localPort,
            bonjourEnabled: bonjourEnabledForLAN,
            seedPeerURLs: pendingSeedPeerURLs
        )
    }

    private func handleRemoteEnvelope(
        _ env: SyncEnvelopeDTO,
        allowAutoCopy: Bool,
        channel: TransportChannel,
        sourceServerURLOverride: URL? = nil,
        fromLANMeshPeer: Bool = false
    ) {
        var ignored: [ShelfClipboardItem] = []
        handleRemoteEnvelope(
            env,
            allowAutoCopy: allowAutoCopy,
            channel: channel,
            sourceServerURLOverride: sourceServerURLOverride,
            fromLANMeshPeer: fromLANMeshPeer,
            batchBuffer: &ignored,
            commitImmediately: true
        )
    }

    private func handleRemoteEnvelope(
        _ env: SyncEnvelopeDTO,
        allowAutoCopy: Bool,
        channel: TransportChannel,
        sourceServerURLOverride: URL? = nil,
        fromLANMeshPeer: Bool = false,
        batchBuffer: inout [ShelfClipboardItem],
        commitImmediately: Bool = false
    ) {
        if !fromLANMeshPeer, let seq = env.seq {
            switch channel {
            case .primary:
                if seq > preferences.lastSyncedSeq { preferences.lastSyncedSeq = seq }
            case .fallback:
                if seq > preferences.fallbackLastSyncedSeq { preferences.fallbackLastSyncedSeq = seq }
            }
        }
        // 严格防自回环：忽略由本机发出的事件。
        if env.originDeviceId == preferences.deviceID {
            return
        }

        let sourceServerURL: URL? = sourceServerURLOverride ?? ((channel == .fallback) ? fallbackServerURL : activeServerURL)
        let sourceAccessKey: String = (sourceServerURLOverride != nil)
            ? ""
            : ((channel == .fallback || activeMode == .selfHosted) ? preferences.serverAccessKey : "")

        if env.op == "delete" {
            let deleteKey = "\(env.id)#delete"
            guard insertSeenKey(deleteKey) else { return }
            let delUUID = Self.stableUUID(for: env.id)
            recordRemoteItemMetadata(uuid: delUUID, rawID: env.id, timestampMs: env.createdAt ?? Self.epochMsNow())
            recordDeletedTombstone(id: delUUID, timestampMs: env.createdAt ?? Self.epochMsNow())
            store?.applyRemoteDeletedItem(id: delUUID)
            bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
            if fromLANMeshPeer {
                if let localURL = activeServerURL, let keys = activeKeys {
                    var forwarded = env
                    forwarded.seq = nil
                    transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
                }
                lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
            } else if lanPeerMesh != nil {
                lanPeerMesh?.broadcastEnvelope(env)
            }
            return
        }

        if !env.encrypted, !preferences.allowPlaintextShortcuts {
            return
        }

        guard let keys = activeKeys, let rawPayload = env.payload, !rawPayload.isEmpty else {
            return
        }

        let payloadData: Data
        if env.encrypted {
            guard let combined = Data(base64Encoded: rawPayload),
                  let plain = try? ShelfSyncCrypto.decrypt(combined, using: keys.aesKey)
            else {
                return
            }
            payloadData = plain
        } else {
            payloadData = Data(rawPayload.utf8)
        }

        // 跨通道语义内容指纹去重（对明文 JSON 做 SHA-256）：
        // - 同毫秒内连续修改置顶/收藏 → 明文不同、指纹不同，绝不误丢更新；
        // - 同一条事件经局域网与自部署双通道到达（seq 与 AES nonce 均不同）→ 明文相同、指纹相同，100% 去重。
        let payloadDigest = SHA256.hash(data: payloadData).prefix(16).map { String(format: "%02x", $0) }.joined()
        let dedupKey = "\(env.id)#\(env.op ?? "upsert")#\(payloadDigest)"
        guard insertSeenKey(dedupKey) else { return }

        guard let payload = try? JSONDecoder().decode(SyncedItemPayload.self, from: payloadData) else {
            return
        }

        let itemUUID = Self.stableUUID(for: env.id)
        let envTs = max(env.createdAt ?? 0, payload.lastUsedAtMs ?? payload.createdAtMs ?? Self.epochMsNow())
        // 粘性墓碑防复活：重连 hello/snapshot 若携带本地已删除条目的旧 upsert，严格拦截并保留墓碑待 reconcile 回补
        if recentDeletedItemTimestamps[itemUUID] != nil {
            return
        }
        recordRemoteItemMetadata(uuid: itemUUID, rawID: env.id, timestampMs: envTs)
        let createdAt = Date(timeIntervalSince1970: Double(payload.createdAtMs ?? env.createdAt ?? Self.epochMsNow()) / 1000.0)
        let lastUsedAt = payload.lastUsedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        let sourceName = payload.sourceAppName ?? env.originDeviceName ?? "远端设备"
        let isPinned = preferences.syncPinnedAndFavorites ? (payload.isPinned ?? false) : false
        let isFavorite = preferences.syncPinnedAndFavorites ? (payload.isFavorite ?? false) : false

        if payload.kind == ClipboardItemKind.image.rawValue || (payload.blobId ?? env.blobId) != nil {
            guard preferences.syncImages,
                  let blobID = payload.blobId ?? env.blobId,
                  !blobID.isEmpty,
                  let serverURL = sourceServerURL
            else { return }

            // 先检查本地是否已有同 ID 或同精确内容哈希的完好图片（如远端仅修改置顶/收藏或历史重放），
            // 命中时直接合并元数据，避免重复下载 Blob 与重复落盘产生孤儿文件。
            if let existing = store?.findMatchingRemoteImageItem(
                id: itemUUID,
                contentHash: payload.contentHash,
                allowPerceptualMatch: false
            ) {
                let resolvedTitle = Self.resolvedRemoteImageTitle(
                    payloadTitle: payload.title,
                    pixelWidth: payload.pixelWidth ?? existing.imagePixelWidth,
                    pixelHeight: payload.pixelHeight ?? existing.imagePixelHeight
                )
                let mergedItem = ShelfClipboardItem(
                    id: existing.id,
                    kind: .image,
                    createdAt: createdAt,
                    lastUsedAt: lastUsedAt,
                    title: resolvedTitle,
                    imagePath: existing.imagePath,
                    imageContentHash: existing.imageContentHash ?? payload.contentHash,
                    imagePerceptualHash: existing.imagePerceptualHash,
                    imagePixelWidth: existing.imagePixelWidth ?? payload.pixelWidth,
                    imagePixelHeight: existing.imagePixelHeight ?? payload.pixelHeight,
                    sourceAppName: sourceName,
                    isPinned: isPinned,
                    isFavorite: isFavorite
                )
                if commitImmediately {
                    store?.applyRemoteSyncedItem(mergedItem, copyToPasteboard: allowAutoCopy)
                } else {
                    batchBuffer.append(mergedItem)
                }
                // 仅元数据变化（如置顶/收藏）：若目标通道已有同一 blobID 则直接转发轻量信封，避免重复读盘/加密/上传整张大图。
                let targetAlreadyHasBlob: Bool = {
                    switch channel {
                    case .primary:
                        return uploadedFallbackBlobByItemID[existing.id]?.blobId == blobID
                    case .fallback:
                        return uploadedBlobByItemID[existing.id]?.blobId == blobID
                    }
                }()
                if targetAlreadyHasBlob {
                    bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
                } else if let existingPath = existing.imagePath {
                    let pathURL = URL(fileURLWithPath: existingPath)
                    let gen = sessionGeneration
                    Task.detached(priority: .utility) { [weak self] in
                        guard let plainData = try? Data(contentsOf: pathURL) else { return }
                        await MainActor.run { [weak self] in
                            guard let self, self.isRunning, self.sessionGeneration == gen else { return }
                            self.bridgeImageEnvelopeToOtherChannelIfHybrid(
                                env,
                                plainImageData: plainData,
                                blobID: blobID,
                                from: channel,
                                keys: keys
                            )
                        }
                    }
                }
                if fromLANMeshPeer {
                    if let localURL = activeServerURL {
                        var forwarded = env
                        forwarded.seq = nil
                        transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
                    }
                    lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
                } else if lanPeerMesh != nil {
                    lanPeerMesh?.broadcastEnvelope(env)
                }
                return
            }

            guard !downloadingBlobIDs.contains(blobID) else { return }
            downloadingBlobIDs.insert(blobID)
            let encrypted = env.encrypted
            let mime = payload.imageMime ?? env.contentType ?? "image/jpeg"
            let ext = mime.contains("png") ? "png" : "jpg"
            let originID = env.originDeviceId ?? ""
            let lanRaceURLs: [URL] = (sourceServerURLOverride == nil && !originID.isEmpty)
                ? Array((peerLanEndpointsByDeviceID[originID] ?? []).prefix(2))
                : []
            let gen = sessionGeneration

            Task { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        self?.downloadingBlobIDs.remove(blobID)
                    }
                }
                let (sharedSession, localRelay) = await MainActor.run {
                    (self?.urlSession, self?.lanRelayServer)
                }
                // Tier 0: 后台读取本机局域网中继缓存（0ms，不阻塞 MainActor）
                var downloaded: Data? = await Task.detached(priority: .utility) {
                    guard let cached = localRelay?.readLocalEncryptedBlob(roomID: keys.roomID, blobID: blobID) else {
                        return nil
                    }
                    return encrypted ? (try? ShelfSyncCrypto.decrypt(cached, using: keys.aesKey)) : cached
                }.value

                // Tier 1: 同 Wi-Fi 大图直拉竞速（必须先过 /healthz HMAC roomProof 验签，严防向陌生同网段泄露 authToken）
                if downloaded == nil, !lanRaceURLs.isEmpty {
                    downloaded = await self?.raceVerifiedLANBlobDownload(
                        candidateURLs: lanRaceURLs,
                        expectedDeviceID: originID,
                        blobID: blobID,
                        encrypted: encrypted,
                        keys: keys
                    )
                }
                // Tier 2: 中心服务器/来源节点兜底下载
                if downloaded == nil {
                    downloaded = await Self.downloadAndDecryptBlob(
                        blobID: blobID,
                        encrypted: encrypted,
                        serverURL: serverURL,
                        keys: keys,
                        accessKey: sourceAccessKey,
                        timeout: 30,
                        session: sharedSession
                    )
                }
                guard let self, self.isRunning, self.sessionGeneration == gen, let imageData = downloaded, let store = self.store else { return }
                let fp = await Task.detached(priority: .utility) {
                    ClipboardHistoryStore.computeImageFingerprint(data: imageData)
                }.value
                guard self.isRunning, self.sessionGeneration == gen else { return }
                let pixelW = (payload.pixelWidth ?? 0) > 0 ? payload.pixelWidth! : fp.pixelWidth
                let pixelH = (payload.pixelHeight ?? 0) > 0 ? payload.pixelHeight! : fp.pixelHeight
                let resolvedTitle = Self.resolvedRemoteImageTitle(
                    payloadTitle: payload.title,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH
                )

                // 落盘前先基于下载字节的 SHA-256 与严格感知哈希查重（拦截 PNG↔JPEG 跨端重编码回环）。
                let existingMatch = store.findMatchingRemoteImageItem(
                    id: itemUUID,
                    contentHash: payload.contentHash,
                    perceptualHash: nil,
                    allowPerceptualMatch: false
                ) ?? store.findMatchingRemoteImageItem(
                    id: itemUUID,
                    contentHash: fp.sha256,
                    perceptualHash: fp.perceptualHash,
                    pixelWidth: pixelW > 0 ? pixelW : nil,
                    pixelHeight: pixelH > 0 ? pixelH : nil,
                    allowPerceptualMatch: true
                )

                let localURL: URL
                let targetItemID: UUID
                let targetHash: String?
                let targetPerceptualHash: UInt64?
                let finalTitle: String
                let finalSourceName: String
                if let existingMatch, let existingPath = existingMatch.imagePath {
                    localURL = URL(fileURLWithPath: existingPath)
                    targetItemID = existingMatch.id
                    targetHash = existingMatch.imageContentHash ?? fp.sha256
                    targetPerceptualHash = existingMatch.imagePerceptualHash ?? fp.perceptualHash
                    finalTitle = ShelfClipboardItem.isGeneratedUUIDImageTitle(existingMatch.title)
                        ? resolvedTitle
                        : existingMatch.title
                    finalSourceName = (existingMatch.sourceAppName?.isEmpty == false)
                        ? existingMatch.sourceAppName!
                        : sourceName
                } else {
                    guard let savedURL = store.storeRemoteImageData(imageData, fileExtension: ext) else { return }
                    localURL = savedURL
                    targetItemID = itemUUID
                    targetHash = fp.sha256
                    targetPerceptualHash = fp.perceptualHash
                    finalTitle = resolvedTitle
                    finalSourceName = sourceName
                }

                let item = ShelfClipboardItem(
                    id: targetItemID,
                    kind: .image,
                    createdAt: createdAt,
                    lastUsedAt: lastUsedAt,
                    title: finalTitle,
                    imagePath: localURL.path,
                    imageContentHash: targetHash,
                    imagePerceptualHash: targetPerceptualHash,
                    imagePixelWidth: pixelW > 0 ? pixelW : nil,
                    imagePixelHeight: pixelH > 0 ? pixelH : nil,
                    sourceAppName: finalSourceName,
                    isPinned: isPinned,
                    isFavorite: isFavorite
                )
                store.applyRemoteSyncedItem(item, copyToPasteboard: allowAutoCopy)
                let isFromShortcut = (env.originDeviceId ?? "").hasPrefix("shortcut-")
                if self.preferences.allowPlaintextShortcuts {
                    let ts = Int64(createdAt.timeIntervalSince1970 * 1000)
                    let maxBytes = self.preferences.maxSyncImageMB * 1024 * 1024
                    self.latestShortcutSnapshotBox.setImageFile(url: localURL, maxBytes: maxBytes, createdAtMs: ts)
                    if !isFromShortcut, let remoteURL = self.selfHostedShortcutTargetURL() {
                        self.publishShortcutSnapshotToSelfHosted(
                            contentType: mime,
                            data: imageData,
                            serverURL: remoteURL,
                            keys: keys,
                            accessKey: self.preferences.serverAccessKey
                        )
                    }
                }
                // 双活桥接：把手机通过单通道发来的图片同步镜像到另一通道，确保切网后历史记录完整。
                self.bridgeImageEnvelopeToOtherChannelIfHybrid(env, plainImageData: imageData, blobID: blobID, from: channel, keys: keys)
                if fromLANMeshPeer {
                    if let localURL = self.activeServerURL {
                        self.mirrorImageToLocalRelayIfFromMesh(env, plainImageData: imageData, blobID: blobID, localURL: localURL, keys: keys)
                    }
                    if let mesh = self.lanPeerMesh, !mesh.connectedOutboundDeviceIDs.isEmpty {
                        let enc = await Task.detached(priority: .utility) {
                            try? ShelfSyncCrypto.encrypt(imageData, using: keys.aesKey)
                        }.value
                        if let enc, self.isRunning, self.sessionGeneration == gen {
                            mesh.broadcastImageEnvelope(env, encryptedBlobData: enc, blobID: blobID, excludePeerBaseURL: sourceServerURLOverride)
                        }
                    }
                } else if let mesh = self.lanPeerMesh, !mesh.connectedOutboundDeviceIDs.isEmpty {
                    let enc = await Task.detached(priority: .utility) {
                        try? ShelfSyncCrypto.encrypt(imageData, using: keys.aesKey)
                    }.value
                    if let enc, self.isRunning, self.sessionGeneration == gen {
                        mesh.broadcastImageEnvelope(env, encryptedBlobData: enc, blobID: blobID)
                    }
                }
            }
            return
        }

        let rawText = payload.textContent ?? payload.title ?? ""
        let normalizedText = ShelfClipboardItem.normalizedText(rawText)
        guard !normalizedText.isEmpty else { return }

        // 与本地 addText 保持完全一致的分类口径，避免 iOS 快捷指令或 Android 推来的链接/色值被记成普通 text 造成双份重复。
        let requestedKind = ClipboardItemKind(rawValue: payload.kind) ?? .text
        let resolvedKind: ClipboardItemKind
        let resolvedText: String
        let resolvedTitle: String
        let resolvedColorHex: String?
        if requestedKind == .note {
            resolvedKind = .note
            resolvedText = normalizedText
            resolvedTitle = (payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? payload.title!.trimmingCharacters(in: .whitespacesAndNewlines)
                : ShelfClipboardItem.previewTitle(for: normalizedText, maxLength: 60)
            resolvedColorHex = nil
        } else if let color = ClipboardColorParser.parse(normalizedText) {
            resolvedKind = .color
            resolvedText = normalizedText
            resolvedTitle = color.hex
            resolvedColorHex = color.hex
        } else if let link = ClipboardTextClassifier.linkMatch(in: normalizedText) {
            resolvedKind = .link
            resolvedText = link.absoluteString
            resolvedTitle = link.domain
            resolvedColorHex = nil
        } else {
            resolvedKind = .text
            resolvedText = normalizedText
            resolvedTitle = (payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? ShelfClipboardItem.previewTitle(for: payload.title!, maxLength: ClipboardHistoryStore.maximumPreviewLength)
                : ShelfClipboardItem.previewTitle(for: normalizedText, maxLength: ClipboardHistoryStore.maximumPreviewLength)
            resolvedColorHex = nil
        }

        let item = ShelfClipboardItem(
            id: itemUUID,
            kind: resolvedKind,
            createdAt: createdAt,
            lastUsedAt: lastUsedAt,
            title: resolvedTitle,
            textContent: resolvedText,
            colorHex: resolvedColorHex,
            sourceAppName: sourceName,
            isPinned: isPinned,
            isFavorite: isFavorite
        )
        if commitImmediately {
            store?.applyRemoteSyncedItem(item, copyToPasteboard: allowAutoCopy)
        } else {
            batchBuffer.append(item)
        }
        bridgeEnvelopeToOtherChannelIfHybrid(env, from: channel)
        if fromLANMeshPeer {
            if let localURL = activeServerURL {
                var forwarded = env
                forwarded.seq = nil
                transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
            }
            lanPeerMesh?.broadcastEnvelope(env, excludePeerBaseURL: sourceServerURLOverride)
        } else if lanPeerMesh != nil {
            lanPeerMesh?.broadcastEnvelope(env)
        }

        let isFromShortcut = (env.originDeviceId ?? "").hasPrefix("shortcut-")
        if preferences.allowPlaintextShortcuts, let srvURL = selfHostedShortcutTargetURL() ?? activeServerURL {
            let ts = Int64(createdAt.timeIntervalSince1970 * 1000)
            let data = Data(resolvedText.utf8)
            if isFromShortcut {
                latestShortcutSnapshotBox.set(
                    LANShortcutClipboardSnapshot(contentType: "text/plain; charset=utf-8", data: data, createdAtMs: ts)
                )
            } else {
                recordAndPublishShortcutSnapshot(
                    contentType: "text/plain; charset=utf-8",
                    data: data,
                    createdAtMs: ts,
                    serverURL: srvURL,
                    keys: keys,
                    accessKey: preferences.serverAccessKey
                )
            }
        }
    }

    private func selfHostedShortcutTargetURL() -> URL? {
        switch activeMode {
        case .selfHosted:
            return activeServerURL
        case .lanWithSelfHosted:
            return fallbackServerURL
        case .lan, .lanWithTailscale, .none:
            return nil
        }
    }

    /// 双活模式跨通道透传文本/删除信封（保留原始 originDeviceId 防回环；断网兜底期间跳过死服务器避免积压超时请求）。
    private func bridgeEnvelopeToOtherChannelIfHybrid(_ env: SyncEnvelopeDTO, from source: TransportChannel) {
        guard activeMode == .lanWithSelfHosted, let keys = activeKeys else { return }
        var forwarded = env
        forwarded.seq = nil
        switch source {
        case .primary:
            if fallbackConnected, let fbURL = fallbackServerURL {
                transmitEnvelopeToFallback(forwarded, serverURL: fbURL, keys: keys, accessKey: preferences.serverAccessKey)
            }
        case .fallback:
            if let lanURL = activeServerURL {
                transmitEnvelopeToPrimary(forwarded, serverURL: lanURL, keys: keys, accessKey: "")
            }
        }
    }

    /// 双活模式跨通道镜像图片 Blob + 信封（确保手机从 Wi-Fi 切 5G 或反之历史图均可见；断网兜底期间跳过死服务器）。
    private func bridgeImageEnvelopeToOtherChannelIfHybrid(
        _ env: SyncEnvelopeDTO,
        plainImageData: Data,
        blobID: String,
        from source: TransportChannel,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        guard activeMode == .lanWithSelfHosted else { return }
        let targetURL: URL?
        let targetAccessKey: String
        switch source {
        case .primary:
            guard fallbackConnected else { return }
            targetURL = fallbackServerURL
            targetAccessKey = preferences.serverAccessKey
        case .fallback:
            targetURL = activeServerURL
            targetAccessKey = ""
        }
        guard let dstURL = targetURL else { return }
        var forwarded = env
        forwarded.seq = nil
        let sharedSession = urlSession
        Task.detached(priority: .utility) { [weak self] in
            let uploadBytes: Data
            if forwarded.encrypted {
                guard let enc = try? ShelfSyncCrypto.encrypt(plainImageData, using: keys.aesKey) else { return }
                uploadBytes = enc
            } else {
                uploadBytes = plainImageData
            }
            let ok = await Self.uploadEncryptedBlobBytes(
                uploadBytes,
                blobID: blobID,
                serverURL: dstURL,
                keys: keys,
                accessKey: targetAccessKey,
                session: sharedSession
            )
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                switch source {
                case .primary:
                    self.transmitEnvelopeToFallback(forwarded, serverURL: dstURL, keys: keys, accessKey: targetAccessKey)
                case .fallback:
                    self.transmitEnvelopeToPrimary(forwarded, serverURL: dstURL, keys: keys, accessKey: targetAccessKey)
                }
            }
        }
    }

    /// 同步启动时从暂存坞最新一条预热 iOS 快捷指令快照（图片仅登记路径引用，冷启动零读盘零解码）。
    private func seedLatestShortcutSnapshotFromStore() {
        guard preferences.allowPlaintextShortcuts, let latest = store?.items.first else {
            latestShortcutSnapshotBox.set(nil)
            return
        }
        let ts = Int64(latest.lastActivityAt.timeIntervalSince1970 * 1000)
        if latest.kind == .image, preferences.syncImages, let path = latest.imagePath, !path.isEmpty {
            let maxBytes = preferences.maxSyncImageMB * 1024 * 1024
            latestShortcutSnapshotBox.setImageFile(
                url: URL(fileURLWithPath: path),
                maxBytes: maxBytes,
                createdAtMs: ts
            )
        } else if latest.kind != .file {
            let text = latest.textContent ?? latest.title
            if !text.isEmpty {
                latestShortcutSnapshotBox.set(
                    LANShortcutClipboardSnapshot(contentType: "text/plain; charset=utf-8", data: Data(text.utf8), createdAtMs: ts)
                )
            }
        }
    }

    /// 记录最新快捷指令快照（局域网直接读本机内存；自部署模式顺手更新服务端纯内存热槽）。
    private func recordAndPublishShortcutSnapshot(
        contentType: String,
        data: Data,
        createdAtMs: Int64,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard !data.isEmpty else { return }
        latestShortcutSnapshotBox.set(
            LANShortcutClipboardSnapshot(contentType: contentType, data: data, createdAtMs: createdAtMs)
        )
        guard let remoteURL = selfHostedShortcutTargetURL() else { return }
        publishShortcutSnapshotToSelfHosted(
            contentType: contentType,
            data: data,
            serverURL: remoteURL,
            keys: keys,
            accessKey: accessKey
        )
    }

    private func publishShortcutSnapshotToSelfHosted(
        contentType: String,
        data: Data,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard activeMode?.usesSelfHostedServer == true, !data.isEmpty else { return }
        if activeMode == .lanWithSelfHosted, !fallbackConnected { return }
        let endpoint = serverURL.appendingPathComponent("api/v1/shortcuts/latest")
        let sharedSession = urlSession
        Task.detached(priority: .utility) {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "PUT"
            req.timeoutInterval = 12
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            req.httpBody = data
            let tempSession = sharedSession == nil ? Self.makeEphemeralSession(timeout: 12) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            _ = try? await session.data(for: req)
        }
    }

    private func makeEncryptedEnvelope(
        itemID: String,
        payload: SyncedItemPayload,
        blobID: String?,
        blobSize: Int64?,
        contentType: String?,
        keys: ShelfSyncCrypto.DerivedKeys,
        deviceID: String,
        deviceName: String,
        createdAtMs: Int64? = nil
    ) -> SyncEnvelopeDTO? {
        guard let plain = try? JSONEncoder().encode(payload),
              let combined = try? ShelfSyncCrypto.encrypt(plain, using: keys.aesKey)
        else { return nil }
        let stamp = createdAtMs ?? max(payload.lastUsedAtMs ?? 0, Self.epochMsNow())
        recordRemoteItemMetadata(uuid: Self.stableUUID(for: itemID), rawID: itemID, timestampMs: stamp)
        return SyncEnvelopeDTO(
            seq: nil,
            id: itemID,
            room: keys.roomID,
            originDeviceId: deviceID,
            originDeviceName: deviceName,
            platform: "macos",
            op: "upsert",
            encrypted: true,
            payload: combined.base64EncodedString(),
            blobId: blobID,
            blobSize: blobSize,
            contentType: contentType,
            createdAt: stamp
        )
    }

    private func mirrorImageToLocalRelayIfFromMesh(
        _ env: SyncEnvelopeDTO,
        plainImageData: Data,
        blobID: String,
        localURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys
    ) {
        var forwarded = env
        forwarded.seq = nil
        let sharedSession = urlSession
        Task.detached(priority: .utility) { [weak self] in
            let uploadBytes: Data
            if forwarded.encrypted {
                guard let enc = try? ShelfSyncCrypto.encrypt(plainImageData, using: keys.aesKey) else { return }
                uploadBytes = enc
            } else {
                uploadBytes = plainImageData
            }
            let ok = await Self.uploadEncryptedBlobBytes(
                uploadBytes,
                blobID: blobID,
                serverURL: localURL,
                keys: keys,
                accessKey: "",
                session: sharedSession
            )
            guard ok else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                self.transmitEnvelopeToPrimary(forwarded, serverURL: localURL, keys: keys, accessKey: "")
            }
        }
    }

    private func encryptAndTransmit(
        itemID: String,
        payload: SyncedItemPayload,
        blobID: String?,
        blobSize: Int64?,
        contentType: String?,
        keys: ShelfSyncCrypto.DerivedKeys,
        deviceID: String,
        deviceName: String,
        serverURL: URL,
        accessKey: String,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true,
        createdAtMs: Int64? = nil
    ) {
        guard let env = makeEncryptedEnvelope(
            itemID: itemID,
            payload: payload,
            blobID: blobID,
            blobSize: blobSize,
            contentType: contentType,
            keys: keys,
            deviceID: deviceID,
            deviceName: deviceName,
            createdAtMs: createdAtMs
        ) else { return }
        transmitEnvelope(
            env,
            serverURL: serverURL,
            keys: keys,
            accessKey: accessKey,
            mirrorToFallback: mirrorToFallback,
            mirrorToLANMesh: mirrorToLANMesh
        )
    }

    private func transmitEnvelope(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        mirrorToFallback: Bool = true,
        mirrorToLANMesh: Bool = true
    ) {
        let primaryKey = (activeMode == .selfHosted) ? accessKey : ""
        if activeServerURL != nil {
            transmitEnvelopeToPrimary(env, serverURL: serverURL, keys: keys, accessKey: primaryKey)
        }
        if mirrorToFallback, activeMode == .lanWithSelfHosted, fallbackConnected, let fbURL = fallbackServerURL {
            transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
        }
        if mirrorToLANMesh, lanPeerMesh != nil {
            lanPeerMesh?.broadcastEnvelope(env)
        }
    }

    private func transmitEnvelopeToPrimary(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        if let ws = webSocketTask, ws.state == .running,
           let jsonData = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: env)),
           let jsonString = String(data: jsonData, encoding: .utf8)
        {
            ws.send(.string(jsonString)) { [weak self] error in
                if error != nil {
                    Task { @MainActor [weak self] in
                        self?.fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
                    }
                }
            }
            return
        }
        fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
    }

    private func transmitEnvelopeToFallback(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        if let ws = fallbackWebSocketTask, ws.state == .running,
           let jsonData = try? JSONEncoder().encode(WSPushMessageDTO(type: "push", item: env)),
           let jsonString = String(data: jsonData, encoding: .utf8)
        {
            ws.send(.string(jsonString)) { [weak self] error in
                if error != nil {
                    Task { @MainActor [weak self] in
                        self?.fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
                    }
                }
            }
            return
        }
        fallbackHTTPPush(env, serverURL: serverURL, keys: keys, accessKey: accessKey)
    }

    private func fallbackHTTPPush(
        _ env: SyncEnvelopeDTO,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        guard let body = try? JSONEncoder().encode(env) else { return }
        let sharedSession = urlSession
        Task.detached(priority: .utility) {
            let tempSession = sharedSession == nil ? Self.makeEphemeralSession(timeout: 15) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            var req = URLRequest(url: serverURL.appendingPathComponent("api/v1/items"))
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            _ = try? await session.data(for: req)
        }
    }

    private func sendControlMessage(_ msg: WSControlMessageDTO) {
        guard let ws = webSocketTask, ws.state == .running,
              let data = try? JSONEncoder().encode(msg),
              let text = String(data: data, encoding: .utf8)
        else { return }
        ws.send(.string(text)) { _ in }
    }

    private func sendFallbackControlMessage(_ msg: WSControlMessageDTO) {
        guard let ws = fallbackWebSocketTask, ws.state == .running,
              let data = try? JSONEncoder().encode(msg),
              let text = String(data: data, encoding: .utf8)
        else { return }
        ws.send(.string(text)) { _ in }
    }

    // MARK: 无游标 Manifest 差集对账 & 局域网端点通告（跨切网/断网恢复零丢失 + 同 Wi-Fi 大图直拉）

    private enum ReconcileTarget {
        case primary
        case fallback
        case lanMeshPeer(URL)
    }

    private func recordDeletedTombstone(id: UUID, timestampMs: Int64) {
        recentDeletedItemTimestamps[id] = max(recentDeletedItemTimestamps[id] ?? 0, timestampMs)
        syncedTimestampByUUID[id] = max(syncedTimestampByUUID[id] ?? 0, timestampMs)
        if recentDeletedItemTimestamps.count > 128 {
            let sorted = recentDeletedItemTimestamps.sorted { $0.value < $1.value }
            for (oldKey, _) in sorted.prefix(recentDeletedItemTimestamps.count - 96) {
                recentDeletedItemTimestamps.removeValue(forKey: oldKey)
            }
        }
    }

    private func recordRemoteItemMetadata(uuid: UUID, rawID: String, timestampMs: Int64) {
        if !rawID.isEmpty {
            rawRemoteIDByUUID[uuid] = rawID
        }
        if timestampMs > 0 {
            syncedTimestampByUUID[uuid] = max(syncedTimestampByUUID[uuid] ?? 0, timestampMs)
        }
        guard rawRemoteIDByUUID.count > 256 || syncedTimestampByUUID.count > 256 else {
            return
        }
        var protectedIDs = Set<UUID>((store?.items ?? []).map(\.id))
        protectedIDs.formUnion(recentDeletedItemTimestamps.keys)
        protectedIDs.insert(uuid)
        if rawRemoteIDByUUID.count > 256 {
            let removable = rawRemoteIDByUUID.keys.filter { !protectedIDs.contains($0) }
            for k in removable.prefix(max(0, rawRemoteIDByUUID.count - 192)) {
                rawRemoteIDByUUID.removeValue(forKey: k)
            }
        }
        if syncedTimestampByUUID.count > 256 {
            let removable = syncedTimestampByUUID
                .filter { !protectedIDs.contains($0.key) }
                .sorted { $0.value < $1.value }
            for (k, _) in removable.prefix(max(0, syncedTimestampByUUID.count - 192)) {
                syncedTimestampByUUID.removeValue(forKey: k)
            }
        }
    }

    private func buildLocalManifest() -> [WSManifestEntryDTO] {
        var entries: [WSManifestEntryDTO] = []
        var activeUUIDs = Set<UUID>()
        if let items = store?.items {
            for item in items.prefix(64) {
                if item.kind == .file { continue }
                if item.kind == .image, !preferences.syncImages { continue }
                activeUUIDs.insert(item.id)
                let wireID = rawRemoteIDByUUID[item.id] ?? item.id.uuidString
                let localTs = Int64(item.lastActivityAt.timeIntervalSince1970 * 1000)
                let ts = max(localTs, syncedTimestampByUUID[item.id] ?? 0)
                entries.append(WSManifestEntryDTO(id: wireID, updatedAt: ts, op: "upsert"))
            }
        }
        // 删除墓碑按时间倒序且放在清单前部（最多 32 条最近删除），防止被活跃条目挤出 64 条回补上限
        let sortedTombstones = recentDeletedItemTimestamps
            .filter { !activeUUIDs.contains($0.key) }
            .sorted { $0.value > $1.value }
            .prefix(32)
        var tombstoneEntries: [WSManifestEntryDTO] = []
        for (delUUID, delTs) in sortedTombstones {
            let wireID = rawRemoteIDByUUID[delUUID] ?? delUUID.uuidString
            tombstoneEntries.append(WSManifestEntryDTO(id: wireID, updatedAt: delTs, op: "delete"))
        }
        return tombstoneEntries + entries
    }

    private func sendManifestMessage(channel: TransportChannel) {
        let entries = buildLocalManifest()
        let msg = WSManifestMessageDTO(type: "manifest", manifest: entries)
        guard let data = try? JSONEncoder().encode(msg),
              let text = String(data: data, encoding: .utf8)
        else { return }
        switch channel {
        case .primary:
            guard let ws = webSocketTask, ws.state == .running else { return }
            ws.send(.string(text)) { _ in }
        case .fallback:
            guard let ws = fallbackWebSocketTask, ws.state == .running else { return }
            ws.send(.string(text)) { _ in }
        }
    }

    private func collectAnnounceableLANEndpoints() -> [String] {
        guard activeLANPort > 0, lanRelayServer?.isRunning == true else { return [] }
        let ifaces = ShelfLANNetworkInspector.detectLocalIPv4Interfaces()
        var urls: [String] = []
        for iface in ifaces {
            let ip = iface.ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ip.isEmpty else { continue }
            let urlStr = "http://\(ip):\(activeLANPort)"
            if !urls.contains(urlStr) {
                urls.append(urlStr)
            }
            if urls.count >= 4 { break }
        }
        return urls
    }

    private func announceLocalLANEndpointsToServer() {
        guard isRunning, activeMode == .lanWithSelfHosted,
              let ws = fallbackWebSocketTask, ws.state == .running
        else { return }
        let endpoints = collectAnnounceableLANEndpoints()
        let msg = WSAnnounceMessageDTO(type: "announce", lanEndpoints: endpoints)
        guard let data = try? JSONEncoder().encode(msg),
              let text = String(data: data, encoding: .utf8)
        else { return }
        ws.send(.string(text)) { _ in }
    }

    private func updatePeerLANEndpoints(from infos: [WSPeerLanInfoDTO]) {
        var next: [String: [URL]] = [:]
        for info in infos {
            guard let devID = info.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !devID.isEmpty,
                  devID != preferences.deviceID,
                  let rawEndpoints = info.endpoints
            else { continue }
            var urls: [URL] = []
            for raw in rawEndpoints.prefix(6) {
                let norm = ShelfSyncCrypto.normalizeServerURLString(raw)
                guard let comps = URLComponents(string: norm),
                      comps.scheme?.lowercased() == "http",
                      comps.user == nil,
                      (comps.path.isEmpty || comps.path == "/"),
                      comps.query == nil,
                      comps.fragment == nil,
                      let port = comps.port, (1...65535).contains(port),
                      let host = comps.host,
                      ShelfLANNetworkInspector.isPrivateLANIPv4(host),
                      let url = comps.url
                else { continue }
                if !urls.contains(url) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                next[devID] = urls
            }
        }
        peerLanEndpointsByDeviceID = next
    }

    /// 零泄露同 Wi-Fi 大图竞速：先并发完成 `/healthz?room=...&nonce=...` HMAC `roomProof` + `deviceId` 验签，
    /// 验签通过后才发带 `Authorization` 的直拉请求，杜绝跨同名私网段向陌生主机泄露房间密钥。
    private func raceVerifiedLANBlobDownload(
        candidateURLs: [URL],
        expectedDeviceID: String,
        blobID: String,
        encrypted: Bool,
        keys: ShelfSyncCrypto.DerivedKeys
    ) async -> Data? {
        guard !candidateURLs.isEmpty else { return nil }
        let now = Date()
        let cacheTTL: TimeInterval = 90
        var cachedResults: [URL: Bool] = [:]
        for url in candidateURLs {
            let cacheKey = "\(expectedDeviceID)|\(url.absoluteString)"
            if let entry = verifiedPeerLANBlobCache[cacheKey], now.timeIntervalSince(entry.verifiedAt) < cacheTTL {
                cachedResults[url] = entry.ok
            }
        }
        let immutableCached = cachedResults
        let result: (data: Data?, probed: [(URL, Bool)]) = await Task.detached(priority: .utility) {
            await withTaskGroup(of: (URL, Bool, Data?).self) { group in
                for url in candidateURLs {
                    group.addTask {
                        let verified: Bool
                        if let cached = immutableCached[url] {
                            verified = cached
                        } else {
                            verified = await Self.verifyPeerLANRoomProof(
                                baseURL: url,
                                expectedDeviceID: expectedDeviceID,
                                keys: keys,
                                timeout: 0.35
                            )
                        }
                        guard verified else {
                            return (url, false, nil)
                        }
                        let data = await Self.downloadAndDecryptBlob(
                            blobID: blobID,
                            encrypted: encrypted,
                            serverURL: url,
                            keys: keys,
                            accessKey: "",
                            timeout: 1.5,
                            session: nil
                        )
                        return (url, true, data)
                    }
                }
                var probedList: [(URL, Bool)] = []
                for await (url, verified, data) in group {
                    if immutableCached[url] == nil {
                        probedList.append((url, verified))
                    }
                    if let data {
                        group.cancelAll()
                        return (data, probedList)
                    }
                }
                return (nil, probedList)
            }
        }.value
        let stampedAt = Date()
        for (url, ok) in result.probed {
            verifiedPeerLANBlobCache["\(expectedDeviceID)|\(url.absoluteString)"] = (stampedAt, ok)
        }
        if verifiedPeerLANBlobCache.count > 64 {
            verifiedPeerLANBlobCache.removeAll(keepingCapacity: false)
        }
        return result.data
    }

    private nonisolated static func verifyPeerLANRoomProof(
        baseURL: URL,
        expectedDeviceID: String,
        keys: ShelfSyncCrypto.DerivedKeys,
        timeout: TimeInterval
    ) async -> Bool {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("healthz"), resolvingAgainstBaseURL: false) else {
            return false
        }
        comps.queryItems = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "nonce", value: nonce),
        ]
        guard let url = comps.url else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let tempSession = makeEphemeralSession(timeout: timeout)
        defer { tempSession.invalidateAndCancel() }
        guard let (data, resp) = try? await tempSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              let proof = obj["roomProof"] as? String,
              !proof.isEmpty
        else {
            return false
        }
        let remoteDevID = (obj["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !expectedDeviceID.isEmpty && !remoteDevID.isEmpty && remoteDevID != expectedDeviceID {
            return false
        }
        let expected = ShelfLANRelayServer.computeDiscoveryProof(
            roomID: keys.roomID,
            authToken: keys.authToken,
            nonce: nonce
        )
        return proof.lowercased() == expected.lowercased()
    }

    private func handleReconcileMissingIDs(_ missingIDs: [String], target: ReconcileTarget) {
        guard isRunning, let keys = activeKeys else { return }
        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024
        let accessKey = preferences.serverAccessKey

        var imagesToUpload: [(item: ShelfClipboardItem, wireID: String, updatedAtMs: Int64)] = []
        let itemsByUUID: [UUID: ShelfClipboardItem] = Dictionary(
            (store?.items ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for rawID in missingIDs.prefix(64) {
            let uuid = Self.stableUUID(for: rawID)
            if let item = itemsByUUID[uuid] {
                if item.kind == .file { continue }
                let wireID = rawRemoteIDByUUID[uuid] ?? rawID
                let updatedAtMs = max(
                    Int64(item.lastActivityAt.timeIntervalSince1970 * 1000),
                    syncedTimestampByUUID[uuid] ?? 0
                )
                if item.kind == .image {
                    guard preferences.syncImages, imagesToUpload.count < 6 else { continue }
                    imagesToUpload.append((item, wireID, updatedAtMs))
                    continue
                }
                let textValue = ShelfClipboardItem.normalizedText(item.textContent ?? item.title)
                guard !textValue.isEmpty else { continue }
                let textHash = SHA256.hash(data: Data(("text:" + textValue).utf8))
                    .map { String(format: "%02x", $0) }
                    .joined()
                let payload = SyncedItemPayload(
                    v: 1,
                    id: wireID,
                    kind: item.kind.rawValue,
                    title: item.displayTitle,
                    textContent: textValue,
                    sourceAppName: item.sourceAppName ?? deviceName,
                    colorHex: item.colorHex,
                    imageMime: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    blobId: nil,
                    contentHash: textHash,
                    isPinned: syncPinFav ? item.isPinned : false,
                    isFavorite: syncPinFav ? item.isFavorite : false,
                    createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
                    lastUsedAtMs: updatedAtMs
                )
                guard let env = makeEncryptedEnvelope(
                    itemID: wireID,
                    payload: payload,
                    blobID: nil,
                    blobSize: nil,
                    contentType: nil,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: updatedAtMs
                ) else { continue }
                sendReconcileEnvelope(env, to: target, keys: keys, accessKey: accessKey)
            } else if let delTs = recentDeletedItemTimestamps[uuid] {
                let wireID = rawRemoteIDByUUID[uuid] ?? rawID
                let env = SyncEnvelopeDTO(
                    seq: nil,
                    id: wireID,
                    room: keys.roomID,
                    originDeviceId: deviceID,
                    originDeviceName: deviceName,
                    platform: "macos",
                    op: "delete",
                    encrypted: true,
                    payload: nil,
                    blobId: nil,
                    blobSize: nil,
                    contentType: nil,
                    createdAt: delTs
                )
                sendReconcileEnvelope(env, to: target, keys: keys, accessKey: accessKey)
            }
        }

        guard !imagesToUpload.isEmpty else { return }
        let gen = sessionGeneration
        let previousTask = activeReconcileTasks.last
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
            let sharedSession = self.urlSession
            for entry in imagesToUpload {
                guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                let item = entry.item
                guard let path = item.imagePath, !path.isEmpty else { continue }
                let fileURL = URL(fileURLWithPath: path)
                let prepared: (data: Data, mime: String, width: Int, height: Int, encrypted: Data, blobID: String)? = await Task.detached(priority: .utility) {
                    guard let compact = Self.prepareCompactImageData(at: fileURL, maxBytes: maxImageBytes),
                          let encrypted = try? ShelfSyncCrypto.encrypt(compact.data, using: keys.aesKey)
                    else { return nil }
                    let blobID = "mac-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
                    return (compact.data, compact.mime, compact.width, compact.height, encrypted, String(blobID))
                }.value
                guard let prepared, !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { continue }
                let payload = SyncedItemPayload(
                    v: 1,
                    id: entry.wireID,
                    kind: item.kind.rawValue,
                    title: item.displayTitle,
                    textContent: nil,
                    sourceAppName: item.sourceAppName ?? deviceName,
                    colorHex: nil,
                    imageMime: prepared.mime,
                    pixelWidth: prepared.width > 0 ? prepared.width : item.imagePixelWidth,
                    pixelHeight: prepared.height > 0 ? prepared.height : item.imagePixelHeight,
                    blobId: prepared.blobID,
                    contentHash: item.imageContentHash,
                    isPinned: syncPinFav ? item.isPinned : false,
                    isFavorite: syncPinFav ? item.isFavorite : false,
                    createdAtMs: Int64(item.createdAt.timeIntervalSince1970 * 1000),
                    lastUsedAtMs: entry.updatedAtMs
                )
                guard let env = self.makeEncryptedEnvelope(
                    itemID: entry.wireID,
                    payload: payload,
                    blobID: prepared.blobID,
                    blobSize: Int64(prepared.encrypted.count),
                    contentType: prepared.mime,
                    keys: keys,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    createdAtMs: entry.updatedAtMs
                ) else { continue }

                switch target {
                case .primary:
                    guard let dstURL = self.activeServerURL else { continue }
                    let dstKey = (self.activeMode == .selfHosted) ? accessKey : ""
                    let ok = await Self.uploadEncryptedBlobBytes(
                        prepared.encrypted,
                        blobID: prepared.blobID,
                        serverURL: dstURL,
                        keys: keys,
                        accessKey: dstKey,
                        session: sharedSession
                    )
                    guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                    if ok {
                        self.recordUploadedBlob(id: item.id, blobId: prepared.blobID, size: Int64(prepared.encrypted.count), mime: prepared.mime)
                        self.transmitEnvelopeToPrimary(env, serverURL: dstURL, keys: keys, accessKey: dstKey)
                    }
                case .fallback:
                    guard let fbURL = self.fallbackServerURL else { continue }
                    let ok = await Self.uploadEncryptedBlobBytes(
                        prepared.encrypted,
                        blobID: prepared.blobID,
                        serverURL: fbURL,
                        keys: keys,
                        accessKey: accessKey,
                        session: sharedSession
                    )
                    guard !Task.isCancelled, self.isRunning, self.sessionGeneration == gen else { return }
                    if ok {
                        self.recordUploadedFallbackBlob(id: item.id, blobId: prepared.blobID, size: Int64(prepared.encrypted.count), mime: prepared.mime)
                        self.transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
                    }
                case .lanMeshPeer(let peerURL):
                    self.lanPeerMesh?.sendImageEnvelope(
                        env,
                        encryptedBlobData: prepared.encrypted,
                        blobID: prepared.blobID,
                        toPeerBaseURL: peerURL
                    )
                }
            }
        }
        activeReconcileTasks.append(task)
        if activeReconcileTasks.count > 8 {
            activeReconcileTasks.removeFirst()
        }
    }

    private func sendReconcileEnvelope(
        _ env: SyncEnvelopeDTO,
        to target: ReconcileTarget,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String
    ) {
        switch target {
        case .primary:
            guard let dstURL = activeServerURL else { return }
            let dstKey = (activeMode == .selfHosted) ? accessKey : ""
            transmitEnvelopeToPrimary(env, serverURL: dstURL, keys: keys, accessKey: dstKey)
        case .fallback:
            guard let fbURL = fallbackServerURL else { return }
            transmitEnvelopeToFallback(env, serverURL: fbURL, keys: keys, accessKey: accessKey)
        case .lanMeshPeer(let peerURL):
            lanPeerMesh?.sendEnvelope(env, toPeerBaseURL: peerURL)
        }
    }

    private func buildWebSocketURL(
        baseURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        sinceSeq: Int64,
        accessKey: String
    ) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        switch comps.scheme?.lowercased() {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        case "wss", "ws": break
        default: comps.scheme = "ws"
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/ws"
        var items = [
            URLQueryItem(name: "room", value: keys.roomID),
            URLQueryItem(name: "token", value: keys.authToken),
            URLQueryItem(name: "since", value: String(sinceSeq)),
            URLQueryItem(name: "deviceId", value: preferences.deviceID),
            URLQueryItem(name: "deviceName", value: preferences.deviceName),
            URLQueryItem(name: "platform", value: "macos"),
        ]
        if !accessKey.isEmpty {
            items.append(URLQueryItem(name: "accessKey", value: accessKey))
        }
        comps.queryItems = items
        return comps.url
    }

    private func seedRecentItemsToLANRoom() {
        guard let store,
              isRunning,
              let serverURL = activeServerURL,
              let keys = activeKeys
        else { return }

        var textItems: [ShelfClipboardItem] = []
        var imageItems: [ShelfClipboardItem] = []
        // 按从旧到新顺序推送，保持时间线自然
        let recent = Array(store.items.prefix(24)).reversed()
        for item in recent {
            if item.kind == .file { continue }
            if item.kind == .image {
                guard preferences.syncImages, imageItems.count < 3 else { continue }
                imageItems.append(item)
            } else {
                guard textItems.count < 15 else { continue }
                textItems.append(item)
            }
        }

        // 文本轻量条目即时同步（仅预热本机新启动的局域网房间，保留条目原始活动时间戳，绝不伪造 NOW 复活远端删除墓碑）
        for item in textItems {
            let itemTs = max(Int64(item.lastActivityAt.timeIntervalSince1970 * 1000), syncedTimestampByUUID[item.id] ?? 0)
            pushLocalItemInternal(item, mirrorToFallback: false, mirrorToLANMesh: false, createdAtMsOverride: itemTs)
        }

        // 图片条目改为严格串行逐张推送（彻底消除冷启动 3 张大图并发解码叠加内存尖峰），
        // 推送完成后主动归还临时堆页给系统，保持后台常驻极低 Footprint。
        lanSeedTask?.cancel()
        guard !imageItems.isEmpty else { return }
        let deviceID = preferences.deviceID
        let deviceName = preferences.deviceName
        let accessKey = preferences.serverAccessKey
        let syncPinFav = preferences.syncPinnedAndFavorites
        let maxImageBytes = preferences.maxSyncImageMB * 1024 * 1024

        lanSeedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for item in imageItems {
                guard !Task.isCancelled, self.isRunning else { return }
                guard let path = item.imagePath, !path.isEmpty else { continue }
                let itemTs = max(Int64(item.lastActivityAt.timeIntervalSince1970 * 1000), self.syncedTimestampByUUID[item.id] ?? 0)
                await self.pushLocalImageItem(
                    item,
                    imageURL: URL(fileURLWithPath: path),
                    maxImageBytes: maxImageBytes,
                    cachedBlob: self.uploadedBlobByItemID[item.id],
                    deviceID: deviceID,
                    deviceName: deviceName,
                    serverURL: serverURL,
                    keys: keys,
                    accessKey: accessKey,
                    syncPinFav: syncPinFav,
                    mirrorToFallback: false,
                    mirrorToLANMesh: false,
                    createdAtMsOverride: itemTs
                )
            }
            guard !Task.isCancelled else { return }
            IdleMemoryReclaimer.shared.schedule(after: 2.0)
        }
    }

    private func insertSeenKey(_ key: String) -> Bool {
        if seenEventSet.contains(key) { return false }
        seenEventSet.insert(key)
        seenEventKeys.append(key)
        if seenEventKeys.count > 256 {
            let oldest = seenEventKeys.removeFirst()
            seenEventSet.remove(oldest)
        }
        return true
    }

    // MARK: 后台低内存图片压缩、加密上传与流式下载解密

    /// WebSocket 长连接资源存活上限（7 天，与 `URLSessionConfiguration.ephemeral` 默认值一致），
    /// 避免被短请求的 60 秒 `timeoutIntervalForResource` 定时强制掐断。
    internal nonisolated static let webSocketResourceTimeout: TimeInterval = 7 * 24 * 60 * 60

    internal nonisolated static func makeShortRequestSessionConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 60)
        return cfg
    }

    internal nonisolated static func makeWebSocketSessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = webSocketResourceTimeout
        cfg.waitsForConnectivity = false
        return cfg
    }

    private nonisolated static func makeEphemeralSession(timeout: TimeInterval) -> URLSession {
        URLSession(configuration: makeShortRequestSessionConfiguration(timeout: timeout))
    }

    private nonisolated static func makeWebSocketSession() -> URLSession {
        URLSession(configuration: makeWebSocketSessionConfiguration())
    }

    /// 将服务端任意信封 ID（标准 UUID、32 位无连字符 hex 或自定义字符串）稳定映射为确定性 UUID，
    /// 彻底杜绝旧版 `UUID(uuidString:) ?? UUID()` 在重连/重放/双活桥接时每次随机造出重复条目。
    public nonisolated static func stableUUID(for rawID: String) -> UUID {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = UUID(uuidString: trimmed) {
            return direct
        }
        if trimmed.count == 32,
           trimmed.unicodeScalars.allSatisfy({
               ($0.value >= 48 && $0.value <= 57)
                   || ($0.value >= 65 && $0.value <= 70)
                   || ($0.value >= 97 && $0.value <= 102)
           })
        {
            let chars = Array(trimmed)
            let formatted = "\(String(chars[0..<8]))-\(String(chars[8..<12]))-\(String(chars[12..<16]))-\(String(chars[16..<20]))-\(String(chars[20..<32]))"
            if let parsed = UUID(uuidString: formatted) {
                return parsed
            }
        }
        let digest = Array(SHA256.hash(data: Data(("anshot-sync-id:" + trimmed).utf8)))
        var bytes = Array(digest.prefix(16))
        // 按 RFC 4122 标记为确定性版本 5 / 变体 1
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuidTuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuidTuple)
    }

    private nonisolated static func resolvedRemoteImageTitle(
        payloadTitle: String?,
        pixelWidth: Int?,
        pixelHeight: Int?
    ) -> String {
        if let raw = payloadTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           !ShelfClipboardItem.isGeneratedUUIDImageTitle(raw)
        {
            return raw
        }
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            return "图片 \(w)×\(h)"
        }
        return "同步图片"
    }

    private nonisolated static func epochMsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private nonisolated static func uploadEncryptedBlobBytes(
        _ encrypted: Data,
        blobID: String,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        session sharedSession: URLSession? = nil
    ) async -> Bool {
        let url = serverURL.appendingPathComponent("api/v1/blobs/\(blobID)")
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 30
        req.httpBody = encrypted
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
        req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
        if !accessKey.isEmpty {
            req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
        }
        let tempSession = sharedSession == nil ? makeEphemeralSession(timeout: 30) : nil
        let session = sharedSession ?? tempSession!
        defer { tempSession?.invalidateAndCancel() }
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200
        else {
            return false
        }
        return true
    }

    private nonisolated static func prepareAndUploadEncryptedImage(
        fileURL: URL,
        maxBytes: Int,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        keepCompactDataForShortcut: Bool = false,
        keepEncryptedDataForMirror: Bool = false,
        session sharedSession: URLSession? = nil
    ) async -> (blobId: String, size: Int64, mime: String, width: Int, height: Int, shortcutData: Data?, encryptedData: Data?)? {
        await Task.detached(priority: .utility) {
            guard let prepared = prepareCompactImageData(at: fileURL, maxBytes: maxBytes) else {
                return nil
            }
            guard let encrypted = try? ShelfSyncCrypto.encrypt(prepared.data, using: keys.aesKey) else {
                return nil
            }
            let blobID = "mac-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
            let ok = await uploadEncryptedBlobBytes(
                encrypted,
                blobID: String(blobID),
                serverURL: serverURL,
                keys: keys,
                accessKey: accessKey,
                session: sharedSession
            )
            guard ok else { return nil }
            let shortcutBytes = keepCompactDataForShortcut ? prepared.data : nil
            let mirrorBytes = keepEncryptedDataForMirror ? encrypted : nil
            return (String(blobID), Int64(encrypted.count), prepared.mime, prepared.width, prepared.height, shortcutBytes, mirrorBytes)
        }.value
    }

    /// 用 ImageIO 零像素读取元数据并按需降采样压缩图片：
    /// 原始 PNG/JPEG 体积已满足上限时直接透传原字节，彻底避免为读宽高白白解码 10+ MB RGBA 位图。
    private nonisolated static func prepareCompactImageData(
        at fileURL: URL,
        maxBytes: Int
    ) -> (data: Data, mime: String, width: Int, height: Int)? {
        autoreleasepool {
            let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, srcOpts) else {
                return nil
            }

            // 1. 纯文件头读取像素尺寸（0 字节像素内存解码）
            var width = 0
            var height = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                if (5...8).contains(orientation) {
                    width = rawH
                    height = rawW
                } else {
                    width = rawW
                    height = rawH
                }
            }

            // 2. 若原文件已是标准 PNG/JPEG 且体积在上限内，直接发原图保真（完全跳过位图解码，零内存峰值）
            let ext = fileURL.pathExtension.lowercased()
            let isStandardWebFormat = (ext == "png" || ext == "jpg" || ext == "jpeg")
            if isStandardWebFormat,
               let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               fileSize > 0, fileSize <= maxBytes,
               let raw = try? Data(contentsOf: fileURL),
               raw.count <= maxBytes
            {
                let mime = (ext == "jpg" || ext == "jpeg") ? "image/jpeg" : "image/png"
                return (raw, mime, width, height)
            }

            // 3. 仅超限时才通过 ImageIO 硬件降采样并渐进压为高质量 JPEG
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
                return nil
            }
            let outW = cgImage.width
            let outH = cgImage.height

            for quality in [0.85, 0.72, 0.58] {
                let outData = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(
                    outData,
                    UTType.jpeg.identifier as CFString,
                    1,
                    nil
                ) else { continue }
                let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                CGImageDestinationAddImage(dest, cgImage, props)
                if CGImageDestinationFinalize(dest), outData.length <= maxBytes {
                    return (outData as Data, "image/jpeg", outW, outH)
                }
            }
            return nil
        }
    }

    private nonisolated static func downloadAndDecryptBlob(
        blobID: String,
        encrypted: Bool,
        serverURL: URL,
        keys: ShelfSyncCrypto.DerivedKeys,
        accessKey: String,
        timeout: TimeInterval = 30,
        session sharedSession: URLSession? = nil
    ) async -> Data? {
        await Task.detached(priority: .utility) {
            let url = serverURL.appendingPathComponent("api/v1/blobs/\(blobID)")
            var req = URLRequest(url: url)
            req.timeoutInterval = timeout
            req.setValue(keys.roomID, forHTTPHeaderField: "X-Sync-Room")
            req.setValue("Bearer \(keys.authToken)", forHTTPHeaderField: "Authorization")
            if !accessKey.isEmpty {
                req.setValue(accessKey, forHTTPHeaderField: "X-Access-Key")
            }
            let tempSession = sharedSession == nil ? makeEphemeralSession(timeout: timeout) : nil
            let session = sharedSession ?? tempSession!
            defer { tempSession?.invalidateAndCancel() }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  http.statusCode == 200
            else {
                return nil
            }
            if encrypted {
                return try? ShelfSyncCrypto.decrypt(data, using: keys.aesKey)
            }
            return data
        }.value
    }
}
