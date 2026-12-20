//
//  ShelfSyncPreferences.swift
//  AnShotUI
//
//  多端同步工作模式、配对端点解析与持久化偏好设置。
//

import Foundation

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

    /// 是否启用 iOS 快捷指令或第三方 HTTP 自动化通道（默认开启，与 Android 端保持一致确保 iPhone 扫码即用；可按需关闭以强制仅走 E2EE 密文）。
    public var allowPlaintextShortcuts: Bool {
        get {
            guard defaults.object(forKey: Keys.allowPlaintextShortcuts) != nil else { return true }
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
