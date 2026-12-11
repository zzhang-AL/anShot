//
//  ShelfLANRelayServer.swift
//  AnShotUI
//
//  内置极轻量局域网直连同步中继服务（基于 Apple 原生 Network.framework，零第三方依赖）。
//
//  ── 设计目标 ─────────────────────────────────────────────────
//
//  1. 零部署傻瓜化：用户无需购买服务器、无需 Docker，在设置页选择「局域网直连」
//     并打开开关，本机 Mac 即刻在局域网提供 WebSocket 实时中继 + Android/iOS E2EE PWA；
//  2. 100% 协议兼容：与自部署 Go 版 `sync-server` 完全一致的 HTTP / WS / Blob / 快捷指令协议，
//     `ShelfSyncService` 与移动端 PWA 无需任何特殊适配；
//  3. 极低后台内存：单串行队列管理全部连接与房态，图片 Blob 直接落盘缓存并自动淘汰，
//     关闭同步即 `cancel()` 监听并断开全部连接、释放缓存，严格遵守 0 后台残留约束。
//

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Network
import SystemConfiguration

// MARK: - 局域网与公网 IPv6 网卡自动探测

/// 本机可用网络接口语义分类（用于优先级排序与界面标注）。
public enum ShelfLANInterfaceKind: String, Equatable, Sendable {
    case wifi
    case hotspot
    case ethernet
    case globalIPv6
    case tailscale
    case other

    /// 供界面下拉与提示展示的简洁中文标签。
    public var badgeText: String {
        switch self {
        case .wifi: return "Wi-Fi ★"
        case .hotspot: return "个人热点"
        case .ethernet: return "有线网络"
        case .globalIPv6: return "公网 IPv6 · 跨网"
        case .tailscale: return "Tailscale"
        case .other: return "局域网"
        }
    }
}

/// 本机可用局域网 / 跨网直连网卡信息（用于生成手机扫码地址）。
public struct ShelfLANInterface: Equatable, Sendable {
    /// 系统网卡名（如 `en0`、`en5`）。
    public let name: String
    /// 友好显示名（如 `Wi-Fi (en0)`、`公网 IPv6 (en0)`）。
    public let displayName: String
    /// IPv4 或全球单播 IPv6 地址（如 `192.168.1.25` 或 `240e:...`）。
    public let ipAddress: String
    /// 排序优先级（越小越优先）。
    public let priority: Int
    /// 语义分类。
    public let kind: ShelfLANInterfaceKind
    /// 是否为 IPv6 地址。
    public let isIPv6: Bool

    public init(
        name: String,
        displayName: String,
        ipAddress: String,
        priority: Int,
        kind: ShelfLANInterfaceKind = .other,
        isIPv6: Bool = false
    ) {
        self.name = name
        self.displayName = displayName
        self.ipAddress = ipAddress
        self.priority = priority
        self.kind = kind
        self.isIPv6 = isIPv6
    }

    /// 唯一稳定选择键（区分同一物理网卡上的 IPv4 与公网 IPv6）。
    public var selectionIdentifier: String {
        isIPv6 ? "\(name)#v6" : name
    }
}

public enum ShelfLANNetworkInspector {

    /// 查询系统配置中的硬件网卡类型（BSD 名 -> `.wifi` / `.ethernet`）。
    private static func hardwareInterfaceKindsByBSDName() -> [String: ShelfLANInterfaceKind] {
        guard let rawList = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return [:]
        }
        var map: [String: ShelfLANInterfaceKind] = [:]
        for iface in rawList {
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                  let type = SCNetworkInterfaceGetInterfaceType(iface) as String?
            else { continue }
            if type == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                map[bsd] = .wifi
            } else if type == (kSCNetworkInterfaceTypeEthernet as String) {
                map[bsd] = .ethernet
            }
        }
        return map
    }

    /// 判断网卡名是否属于隧道、虚拟机或系统内部虚拟口（不适合普通局域网扫码）。
    public static func isVirtualOrProxyInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let blockedPrefixes = [
            "utun", "awdl", "llw", "anpi", "ap", "gif", "stf", "lo",
            "vmnet", "vnic", "vmenet", "feth", "pktap", "ipsec", "ppp", "tap", "tun",
        ]
        if blockedPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        // 常规 bridge* 为虚拟网桥（Docker/虚拟机），但 bridge100 可能承载 macOS 互联网共享热点
        if lower.hasPrefix("bridge"), lower != "bridge100" {
            return true
        }
        return false
    }

    /// 判断 IPv4 地址是否属于回环、链路自配、代理软件 Fake-IP（`198.18.0.0/15`）或虚拟机 Host-Only 默认网段。
    public static func isNonRoutableOrProxyIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4,
              let a = Int(parts[0]),
              let b = Int(parts[1]),
              let c = Int(parts[2]),
              let d = Int(parts[3]),
              (0...255).contains(a), (0...255).contains(b),
              (0...255).contains(c), (0...255).contains(d)
        else { return true }

        if a == 0 || a == 127 { return true }
        // APIPA 链路本地自配地址
        if a == 169 && b == 254 { return true }
        // RFC 2544 / 常见代理内核 Fake-IP 虚拟段 198.18.0.0/15
        if a == 198 && (b == 18 || b == 19) { return true }
        // VirtualBox 默认 Host-Only 网卡地址
        if a == 192 && b == 168 && c == 56 && d == 1 { return true }
        return false
    }

    /// 纯函数分类单个 IPv4 候选网卡，便于单元测试完整覆盖物理/热点/代理/虚拟机边界。
    public static func classifyIPv4Candidate(
        name: String,
        ip: String,
        hardwareKind: ShelfLANInterfaceKind? = nil
    ) -> ShelfLANInterface? {
        guard !ip.isEmpty, !isNonRoutableOrProxyIPv4(ip) else { return nil }
        let lower = name.lowercased()
        // macOS 互联网共享热点（bridge100，常见网关 192.168.2.1）
        if lower == "bridge100" {
            guard isPrivateLANIPv4(ip) else { return nil }
            return ShelfLANInterface(
                name: name,
                displayName: "个人热点 (\(name))",
                ipAddress: ip,
                priority: 1,
                kind: .hotspot,
                isIPv6: false
            )
        }
        guard !isVirtualOrProxyInterfaceName(name) else { return nil }
        // Tailscale CGNAT 网段由 `detectTailscaleInterfaces()` 独立探测，避免混入局域网首选
        guard !isTailscaleIPv4(ip) else { return nil }

        let isPrivate = isPrivateLANIPv4(ip)
        let resolvedKind: ShelfLANInterfaceKind
        if let hardwareKind {
            resolvedKind = hardwareKind
        } else if name == "en0" {
            resolvedKind = .wifi
        } else if name.hasPrefix("en") {
            resolvedKind = .ethernet
        } else {
            resolvedKind = .other
        }

        let priority: Int
        let label: String
        switch resolvedKind {
        case .wifi:
            priority = isPrivate ? 0 : 10
            label = "Wi-Fi (\(name))"
        case .hotspot:
            priority = isPrivate ? 1 : 11
            label = "个人热点 (\(name))"
        case .ethernet:
            priority = isPrivate ? 2 : 12
            label = "有线网络 (\(name))"
        default:
            priority = isPrivate ? 5 : 20
            label = "局域网 (\(name))"
        }

        return ShelfLANInterface(
            name: name,
            displayName: label,
            ipAddress: ip,
            priority: priority,
            kind: resolvedKind,
            isIPv6: false
        )
    }

    /// 枚举当前 Mac 上所有适合手机扫码连接的局域网 IPv4 地址（已过滤回环、虚拟网卡与代理 Fake-IP）。
    public static func detectLocalIPv4Interfaces() -> [ShelfLANInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        let hwKinds = hardwareInterfaceKindsByBSDName()
        var results: [ShelfLANInterface] = []
        var seenIPs = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let endIdx = hostname.firstIndex(of: 0) ?? hostname.count
            let ip = String(decoding: hostname[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard seenIPs.insert(ip).inserted else { continue }

            if let candidate = classifyIPv4Candidate(name: name, ip: ip, hardwareKind: hwKinds[name]) {
                results.append(candidate)
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }
    }

    /// 判断 16 字节 IPv6 地址是否属于可公网直连的全球单播段（`2000::/3`，排除 Teredo、6to4 与文档保留段）。
    public static func isGlobalUnicastIPv6Bytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // 必须位于 2000::/3（高 3 位为 001）
        guard (bytes[0] & 0xE0) == 0x20 else { return false }
        // 排除 Teredo 隧道 2001:0000::/32
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00 { return false }
        // 排除文档示例保留段 2001:0db8::/32
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return false }
        // 排除 6to4 过渡段 2002::/16
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
        return true
    }

    /// 判断字符串形式的 IPv6 地址是否为全球单播公网地址（自动忽略 `%en0` 作用域后缀与方括号）。
    public static func isGlobalUnicastIPv6(_ rawIP: String) -> Bool {
        let stripped = stripIPv6BracketsAndScope(rawIP)
        guard !stripped.isEmpty else { return false }
        var addr6 = in6_addr()
        guard stripped.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else {
            return false
        }
        let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
        return isGlobalUnicastIPv6Bytes(bytes)
    }

    /// 去除 IPv6 字面量外部方括号与 `%interface` 作用域标识符。
    public static func stripIPv6BracketsAndScope(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        return s
    }

    /// 严格判断裸字符串（不含方括号和端口）是否为合法的 IPv6 地址字面量。
    public static func isValidBareIPv6Literal(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("["),
              !trimmed.contains("]"),
              !trimmed.contains("/"),
              trimmed.contains(":")
        else { return false }
        let noScope: String
        if let pct = trimmed.firstIndex(of: "%") {
            noScope = String(trimmed[..<pct])
        } else {
            noScope = trimmed
        }
        var addr6 = in6_addr()
        return noScope.withCString { inet_pton(AF_INET6, $0, &addr6) } == 1
    }

    /// 将主机地址格式化为合法 URL Host 部分（裸 IPv6 地址自动包裹方括号 `[...]`）。
    public static func formatHostForURL(_ host: String) -> String {
        let clean = stripIPv6BracketsAndScope(host)
        guard !clean.isEmpty else { return "127.0.0.1" }
        if clean.contains(":") {
            return "[\(clean)]"
        }
        return clean
    }

    /// 枚举当前 Mac 上可用于 5G/异地无中介直连的公网单播 IPv6 地址（`2000::/3`，自动剔除虚拟与代理接口）。
    public static func detectGlobalIPv6Interfaces() -> [ShelfLANInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        let hwKinds = hardwareInterfaceKindsByBSDName()
        var results: [ShelfLANInterface] = []
        var seenIPs = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET6)
            else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            guard !isVirtualOrProxyInterfaceName(name), !name.lowercased().hasPrefix("bridge") else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let endIdx = hostname.firstIndex(of: 0) ?? hostname.count
            let rawIP = String(decoding: hostname[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let cleanIP = stripIPv6BracketsAndScope(rawIP)
            guard isGlobalUnicastIPv6(cleanIP), seenIPs.insert(cleanIP).inserted else { continue }

            let hw = hwKinds[name]
            let priority = (hw == .wifi || name == "en0") ? 30 : 32
            results.append(
                ShelfLANInterface(
                    name: name,
                    displayName: "公网 IPv6 (\(name))",
                    ipAddress: cleanIP,
                    priority: priority,
                    kind: .globalIPv6,
                    isIPv6: true
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.ipAddress < rhs.ipAddress
        }
    }

    /// 枚举可供用户在界面下拉中选择的全部直连接口（局域网 IPv4 优先，公网 IPv6 紧随其后）。
    public static func detectSelectableLANInterfaces() -> [ShelfLANInterface] {
        detectLocalIPv4Interfaces() + detectGlobalIPv6Interfaces()
    }

    /// 探测本机活跃的 Tailscale 虚拟网卡 IPv4 地址（RFC 6598 CGNAT `100.64.0.0/10`）。
    ///
    /// 严格仅匹配 `100.64.x.x ~ 100.127.x.x`，避免误将代理软件 Fake-IP（如 `198.18.0.0/15`）识别为 Tailscale。
    public static func detectTailscaleInterfaces() -> [ShelfLANInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var results: [ShelfLANInterface] = []
        var seenIPs = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let endIdx = hostname.firstIndex(of: 0) ?? hostname.count
            let ip = String(decoding: hostname[..<endIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard isTailscaleIPv4(ip), seenIPs.insert(ip).inserted else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            let priority = name.lowercased().hasPrefix("utun") ? 0 : 5
            results.append(
                ShelfLANInterface(
                    name: name,
                    displayName: "Tailscale (\(name))",
                    ipAddress: ip,
                    priority: priority,
                    kind: .tailscale,
                    isIPv6: false
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }
    }

    /// 判断 IPv4 地址是否属于 Tailscale 使用的 CGNAT 网段（`100.64.0.0/10`）。
    public static func isTailscaleIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4,
              let first = Int(parts[0]),
              let second = Int(parts[1]),
              let third = Int(parts[2]),
              let fourth = Int(parts[3]),
              (0...255).contains(third),
              (0...255).contains(fourth)
        else { return false }
        return first == 100 && (64...127).contains(second)
    }

    /// 定位配对引导与快捷指令静态资源目录：优先应用包 Resources/web 或 Resources/sync-server/web，其次源码树 sync-server/web。
    public static func locateBundledWebRoot() -> URL? {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL {
            for rel in ["sync-server/web", "web"] {
                let candidate = res.appendingPathComponent(rel, isDirectory: true)
                if fm.fileExists(atPath: candidate.appendingPathComponent("pair.html").path) {
                    return candidate
                }
            }
        }
        if let dir = locateBundledSyncServerDirectory() {
            return dir.appendingPathComponent("web", isDirectory: true)
        }
        return nil
    }

    /// 定位同步服务端与静态引导目录：优先应用包 Resources/sync-server，其次源码树 sync-server。
    public static func locateBundledSyncServerDirectory() -> URL? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("sync-server", isDirectory: true),
           fm.fileExists(atPath: resURL.appendingPathComponent("web/pair.html").path)
        {
            return resURL
        }
        // 开发 / swift test 环境回退到仓库根目录 sync-server/
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // AnShotUI
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let devURL = repoRoot.appendingPathComponent("sync-server", isDirectory: true)
        if fm.fileExists(atPath: devURL.appendingPathComponent("web/pair.html").path) {
            return devURL
        }
        return nil
    }

    /// 判断 IPv4 地址是否属于 RFC 1918 私有局域网段（`10/8`、`172.16/12`、`192.168/16`）。
    public static func isPrivateLANIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4,
              let first = Int(parts[0]),
              let second = Int(parts[1]),
              let third = Int(parts[2]),
              let fourth = Int(parts[3]),
              (0...255).contains(first),
              (0...255).contains(second),
              (0...255).contains(third),
              (0...255).contains(fourth)
        else { return false }
        if first == 10 { return true }
        if first == 192 && second == 168 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        return false
    }
}

// MARK: - 内置轻量局域网 HTTP + WebSocket 同步中继服务器

/// 提供给 iOS 快捷指令拉取的本机最新剪贴板快照（支持纯文本或图片二进制）。
public struct LANShortcutClipboardSnapshot: Sendable {
    public let contentType: String
    public let data: Data
    public let createdAtMs: Int64

    public init(contentType: String, data: Data, createdAtMs: Int64) {
        self.contentType = contentType
        self.data = data
        self.createdAtMs = createdAtMs
    }
}

/// 基于 `Network.framework` 的零依赖单队列局域网中继服务端。
///
/// 在用户开启「局域网直连模式」时按需启动，关闭或销毁即释放全部端口与缓存。
public final class ShelfLANRelayServer: @unchecked Sendable {

    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let maxHTTPBodyBytes = 20 * 1024 * 1024
    private static let maxWSFrameBytes = 2 * 1024 * 1024
    private static let maxItemsPerRoom = 150
    private static let maxRooms = 16
    private static let maxConcurrentConnections = 64
    private static let maxConnectionsPerIP = 16
    private static let maxConcurrentStreamTransfers = 4
    private static let maxActiveUploads = 16
    private static let maxUploadFileBytes: Int64 = 128 * 1024 * 1024 * 1024
    private static let uploadDiskMarginBytes: Int64 = 32 * 1024 * 1024
    private static let uploadIdleTimeoutSeconds: TimeInterval = 30 * 60
    private static let downloadTicketTTLSeconds: TimeInterval = 15 * 60
    private static let maxDownloadTickets = 256
    public static let recommendedUploadChunkBytes = 8 * 1024 * 1024
    private static let maxSingleUploadChunkBytes = 64 * 1024 * 1024

    private let queue = DispatchQueue(label: "com.anshot.shelf-lan-relay", qos: .utility)
    private let shortcutSignQueue = DispatchQueue(label: "com.anshot.shortcut-signer", qos: .userInitiated)
    private let transferIOQueue = DispatchQueue(label: "com.anshot.shelf-lan-transfer-io", qos: .utility, attributes: .concurrent)
    private let blobDirectory: URL
    private let receiveDirectory: URL
    private let webRootURL: URL?
    private let bonjourServiceName: String?
    private let hostDeviceID: String

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: LANConnection] = [:]
    private var wsClientsByRoom: [String: [ObjectIdentifier: LANConnection]] = [:]
    private var rooms: [String: LANRoomState] = [:]
    private var pairedRoom: (roomID: String, authToken: String)?
    private var allowPublicIPv6Storage: Bool
    private var preparedShortcutTickets: [String: LANPreparedShortcutTicket] = [:]
    private var transferDownloadTickets: [String: LANTransferDownloadTicket] = [:]
    private var sharedFiles: [LANSharedFileItem] = []
    private var activeUploads: [String: LANActiveUploadSession] = [:]
    private var maintenanceTimer: DispatchSourceTimer?
    private let authRateLimiter = LANAuthRateLimiter(maxFailures: 15, windowSeconds: 60, exemptLoopback: true)
    private var activeStreamTransferCount: Int = 0
    private var sleepAssertionToken: NSObjectProtocol?
    private var startedAt = Date()
    private var listeningPortStorage: UInt16 = 0
    private var isStopped = true
    private let atomicStateLock = NSLock()
    private var atomicAllowPublicIPv6: Bool
    private var atomicListeningPort: UInt16 = 0
    private var atomicIsRunning: Bool = false
    private var atomicConnectedPeerDeviceIDs: Set<String> = []
    private var latestClipboardProviderStorage: (@Sendable () -> LANShortcutClipboardSnapshot?)?
    private var onFileReceivedStorage: (@Sendable (LANReceivedFileInfo) -> Void)?
    private var onListenerFailedStorage: (@Sendable (Error) -> Void)?
    private var lastAdvertisementRefreshAt: Date = .distantPast

    /// 是否允许来自公网单播 IPv6（`2000::/3`）的入站连接；默认关闭，与「启用公网 IPv6 兜底」开关严格一致。
    public var allowPublicIPv6Connections: Bool {
        get {
            atomicStateLock.lock()
            defer { atomicStateLock.unlock() }
            return atomicAllowPublicIPv6
        }
        set {
            atomicStateLock.lock()
            atomicAllowPublicIPv6 = newValue
            atomicStateLock.unlock()
            queue.async { self.allowPublicIPv6Storage = newValue }
        }
    }

    /// 显式绑定本机当前配对房间：绑定后仅允许该房间通过鉴权，阻断局域网任意设备自建房访问本机共享文件或写入暂存坞。
    public func configurePairedRoom(roomID: String, authToken: String) {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async {
            guard self.isSafeID(cleanRoom), cleanToken.count >= 16 else {
                self.pairedRoom = nil
                return
            }
            self.pairedRoom = (cleanRoom, cleanToken)
            if self.rooms[cleanRoom] == nil {
                self.rooms[cleanRoom] = LANRoomState(roomID: cleanRoom, authToken: cleanToken)
            }
        }
    }

    #if DEBUG
    /// 供测试临时切换回环地址限流豁免（默认生产环境豁免回环地址以防本机自连误伤）。
    internal func setRateLimitExemptLoopbackForTesting(_ exempt: Bool) {
        queue.sync {
            authRateLimiter.exemptLoopback = exempt
            authRateLimiter.clearAll()
        }
    }
    #endif

    /// 计算 `/healthz` 局域网无泄露发现挑战证明：`HMAC-SHA256(authToken, "anshot-discover:<roomID>:<nonce>")`。
    public static func computeDiscoveryProof(roomID: String, authToken: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(authToken.utf8))
        let msg = Data("anshot-discover:\(roomID):\(nonce)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// 供局域网 `/api/v1/shortcuts/latest` 实时读取 Mac 最新剪贴板（文本或图片），避免受 E2EE 密文隔离影响。
    public var latestClipboardProvider: (@Sendable () -> LANShortcutClipboardSnapshot?)? {
        get { queue.sync { latestClipboardProviderStorage } }
        set { queue.async { self.latestClipboardProviderStorage = newValue } }
    }

    /// 当手机通过局域网分片通道上传完成文件时触发（可用于自动收录进暂存坞与提示）。
    public var onFileReceived: (@Sendable (LANReceivedFileInfo) -> Void)? {
        get { queue.sync { onFileReceivedStorage } }
        set { queue.async { self.onFileReceivedStorage = newValue } }
    }

    /// 当已就绪运行中的局域网监听因系统休眠或网络切换异常进入 `.failed` 时触发，供上层自动重建自愈。
    public var onListenerFailed: (@Sendable (Error) -> Void)? {
        get { queue.sync { onListenerFailedStorage } }
        set { queue.async { self.onListenerFailedStorage = newValue } }
    }

    /// 采集当前 Mac 全部适合局域网直连的私有 IPv4 端点（按 Wi-Fi / 有线优先级排序，最多 6 条，参考 T3 Code 多网卡直连路由表）。
    public static func currentAdvertisedLanEndpoints(port: UInt16) -> [String] {
        guard port > 0 else { return [] }
        let interfaces = ShelfLANNetworkInspector.detectLocalIPv4Interfaces()
        var urls: [String] = []
        var seen = Set<String>()
        for iface in interfaces {
            let url = "http://\(iface.ipAddress):\(port)"
            if seen.insert(url).inserted {
                urls.append(url)
                if urls.count >= 6 { break }
            }
        }
        return urls
    }

    /// 规范化本机 mDNS `.local` 主机名（供移动端在 DHCP 变更 IP 后直接通过系统 mDNS 毫秒解析新地址）。
    public static func normalizeLocalHostName(_ rawHostName: String) -> String? {
        let trimmed = rawHostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" {
            return nil
        }
        // 排除纯 IPv4 / IPv6 字面量
        var in4 = in_addr()
        if inet_pton(AF_INET, trimmed, &in4) == 1 { return nil }
        var in6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &in6) == 1 { return nil }

        let normalized: String
        if lower.hasSuffix(".local") {
            normalized = trimmed
        } else if !trimmed.contains(".") {
            normalized = "\(trimmed).local"
        } else {
            // 非 `.local` 的公网/企业多段 FQDN 不作为局域网 mDNS 主机名下发
            return nil
        }
        guard normalized.count <= 128 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-."))
        guard normalized.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return normalized
    }

    /// 获取当前 Mac 的 `.local` 局域网主机名。
    public static func currentLocalHostName() -> String? {
        normalizeLocalHostName(ProcessInfo.processInfo.hostName)
    }

    /// 在 Mac 休眠唤醒或切换 Wi-Fi / 插拔网线后调用：刷新 Bonjour 服务广播，并向所有在线客户端推送最新多网卡直连端点。
    /// 内置 1.5s 最小节流间隔，防止休眠唤醒与网卡路径变更事件连发造成重复 Bonjour 重注册震荡。
    public func refreshNetworkAdvertisement() {
        queue.async { [weak self] in
            guard let self, !self.isStopped, let activeListener = self.listener else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastAdvertisementRefreshAt) >= 1.5 else { return }
            self.lastAdvertisementRefreshAt = now
            if let bonjourName = self.bonjourServiceName, !bonjourName.isEmpty {
                // 重新赋值 service 以触发 mDNSResponder 主动重发广播包，避免唤醒/换网后广播沉寂或残留旧 IP
                activeListener.service = nil
                activeListener.service = NWListener.Service(name: bonjourName, type: "_anshot-sync._tcp")
            }
            let endpoints = Self.currentAdvertisedLanEndpoints(port: self.listeningPortStorage)
            let localHost = Self.currentLocalHostName()
            guard !endpoints.isEmpty || localHost != nil else { return }
            let nowMs = Self.epochMsNow()
            for roomClients in self.wsClientsByRoom.values where !roomClients.isEmpty {
                let msg = LANWSOutbound(
                    type: "presence",
                    seq: nil,
                    peers: roomClients.count,
                    item: nil,
                    items: nil,
                    ts: nowMs,
                    directEndpoints: endpoints.isEmpty ? nil : endpoints,
                    lanHostName: localHost
                )
                guard let payload = try? JSONEncoder().encode(msg) else { continue }
                for client in roomClients.values {
                    client.sendWSText(payload)
                }
            }
        }
    }

    /// 实际监听端口（未运行时为 0，无锁队列等待）。
    public var actualPort: UInt16 {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicListeningPort
    }

    public var isRunning: Bool {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicIsRunning
    }

    /// 当前已入站连接到本机中继的远端设备 ID 集合（用于去中心化局域网对等连接去重，无队列阻塞）。
    public var connectedPeerDeviceIDs: Set<String> {
        atomicStateLock.lock()
        defer { atomicStateLock.unlock() }
        return atomicConnectedPeerDeviceIDs
    }

    private func refreshAtomicConnectedPeerDeviceIDs() {
        var ids = Set<String>()
        for roomClients in wsClientsByRoom.values {
            for client in roomClients.values where !client.wsDeviceID.isEmpty {
                ids.insert(client.wsDeviceID)
            }
        }
        atomicStateLock.lock()
        atomicConnectedPeerDeviceIDs = ids
        atomicStateLock.unlock()
    }

    private func updateAtomicRuntimeState(port: UInt16, running: Bool) {
        atomicStateLock.lock()
        atomicListeningPort = port
        atomicIsRunning = running
        atomicStateLock.unlock()
    }

    #if DEBUG
    /// 仅用于测试验证防休眠活动计数是否在传输结束后彻底归零。
    internal var hasActiveSleepAssertionForTesting: Bool {
        queue.sync { sleepAssertionToken != nil }
    }
    #endif

    /// - Parameters:
    ///   - blobDirectory: 局域网图片 Blob 磁盘缓存目录（不常驻内存）。
    ///   - receiveDirectory: 局域网直传大文件接收目录（默认 `~/Downloads/anShot`）。
    ///   - webRootURL: 移动端引导与临时工作台静态目录（默认自动定位随包或仓库中的 `sync-server/web`）。
    ///   - bonjourServiceName: 可选 Bonjour 广播名（测试传 nil 避免局域网噪声）。
    ///   - pairedRoomID: 本机当前配对房间号（设置后严格仅放行该配对房间，禁止局域网任意自建房）。
    ///   - pairedAuthToken: 与 `pairedRoomID` 对应的房间认证令牌。
    ///   - allowPublicIPv6Connections: 是否允许公网单播 IPv6 入站连接（默认 false）。
    public init(
        blobDirectory: URL? = nil,
        receiveDirectory: URL? = nil,
        webRootURL: URL? = nil,
        bonjourServiceName: String? = Host.current().localizedName,
        pairedRoomID: String? = nil,
        pairedAuthToken: String? = nil,
        allowPublicIPv6Connections: Bool = false,
        hostDeviceID: String = ""
    ) {
        if let blobDirectory {
            self.blobDirectory = blobDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.blobDirectory = caches
                .appendingPathComponent("anShot", isDirectory: true)
                .appendingPathComponent("lan-sync-blobs", isDirectory: true)
        }
        if let receiveDirectory {
            self.receiveDirectory = receiveDirectory
        } else {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.receiveDirectory = downloads.appendingPathComponent("anShot", isDirectory: true)
        }
        self.webRootURL = webRootURL ?? ShelfLANNetworkInspector.locateBundledWebRoot()
        self.bonjourServiceName = bonjourServiceName
        self.hostDeviceID = hostDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowPublicIPv6Storage = allowPublicIPv6Connections
        self.atomicAllowPublicIPv6 = allowPublicIPv6Connections
        if let rid = pairedRoomID?.trimmingCharacters(in: .whitespacesAndNewlines),
           let tok = pairedAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isSafeIDStatic(rid), tok.count >= 16
        {
            self.pairedRoom = (rid, tok)
            self.rooms[rid] = LANRoomState(roomID: rid, authToken: tok)
        }
    }

    deinit {
        stop()
    }

    /// 启动局域网中继，若首选端口被占用会自动顺延尝试后续 12 个端口（传入 `0` 则由系统分配空闲端口）。
    public func start(preferredPort: UInt16 = 8787) async throws -> UInt16 {
        let candidatePorts: [UInt16]
        if preferredPort == 0 {
            candidatePorts = [0]
        } else {
            let start = Int(preferredPort)
            candidatePorts = (0..<12).compactMap { offset in
                let p = start + offset
                return (p >= 1024 && p <= 65535) ? UInt16(p) : nil
            }
        }

        var lastError: Error = NSError(
            domain: "ShelfLANRelayServer",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "无法绑定局域网端口"]
        )

        for port in candidatePorts {
            // 先检测 127.0.0.1:<port> 与 0.0.0.0:<port> 是否已被其他进程（如本机 node/dev server）占用，
            // 避免因 SO_REUSEADDR 导致 0.0.0.0 表面绑定成功却在连 127.0.0.1 时错连到其他服务。
            if port != 0, Self.isPortInUseLocally(port) {
                continue
            }
            do {
                let bound = try await startOnPort(port)
                return bound
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    #if DEBUG
    /// 仅供单元测试在模拟服务器停机重启时复用同一端口（绕过 kernel TIME_WAIT 端口顺延）。
    internal func startOnExactPortForTesting(_ port: UInt16) async throws -> UInt16 {
        try await startOnPort(port)
    }
    #endif

    /// 精确探测本机 TCP 端口是否已被任何进程（包括仅绑 IPv4/IPv6 loopback 或通配地址的服务）监听占用。
    public static func isPortInUseLocally(_ port: UInt16) -> Bool {
        // 1) 检查 IPv4 loopback (127.0.0.1) 与通配地址 (0.0.0.0) 能否无复用独占绑定
        for ip in ["127.0.0.1", "0.0.0.0"] {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            _ = ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                return true
            }
        }
        // 2) 检查 IPv6 loopback (::1) 与通配地址 (::) 占用冲突（双栈监听场景防端口碰撞）
        for ip6 in ["::1", "::"] {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var v6Only: Int32 = 1
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            _ = ip6.withCString { inet_pton(AF_INET6, $0, &addr6.sin6_addr) }
            let bindResult = withUnsafePointer(to: &addr6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bindResult != 0, errno == EADDRINUSE {
                return true
            }
        }
        return false
    }

    /// 彻底停止监听、关闭全部客户端连接并释放内存与临时缓冲。
    public func stop() {
        queue.sync {
            isStopped = true
            listeningPortStorage = 0
            updateAtomicRuntimeState(port: 0, running: false)
            lastAdvertisementRefreshAt = .distantPast
            onListenerFailedStorage = nil
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            maintenanceTimer?.cancel()
            maintenanceTimer = nil

            for conn in connections.values {
                conn.close()
            }
            connections.removeAll(keepingCapacity: false)
            wsClientsByRoom.removeAll(keepingCapacity: false)
            refreshAtomicConnectedPeerDeviceIDs()
            rooms.removeAll(keepingCapacity: false)
            if let paired = pairedRoom {
                rooms[paired.roomID] = LANRoomState(roomID: paired.roomID, authToken: paired.authToken)
            }
            preparedShortcutTickets.removeAll(keepingCapacity: false)
            transferDownloadTickets.removeAll(keepingCapacity: false)
            sharedFiles.removeAll(keepingCapacity: false)
            for session in activeUploads.values {
                try? FileManager.default.removeItem(at: session.tempURL)
            }
            activeUploads.removeAll(keepingCapacity: false)
            authRateLimiter.clearAll()
            activeStreamTransferCount = 0
            if let token = sleepAssertionToken {
                ProcessInfo.processInfo.endActivity(token)
                sleepAssertionToken = nil
            }
        }
    }

    // MARK: 局域网共享文件列表管理（仅登记路径，零内存拷贝）

    /// 将本地文件或文件夹登记到本机局域网直传列表，供手机端免装浏览器流式下载。
    @discardableResult
    public func shareLocalFile(at url: URL) -> LANSharedFileItem? {
        let stdURL = url.standardizedFileURL
        var isDirObj: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDirObj) else {
            return nil
        }
        let isDir = isDirObj.boolValue
        let name = stdURL.lastPathComponent.isEmpty ? stdURL.path : stdURL.lastPathComponent
        let fileSize: Int64
        if isDir {
            fileSize = 0
        } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: stdURL.path)
            fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        let item: LANSharedFileItem = queue.sync {
            if let existing = sharedFiles.first(where: { $0.path == stdURL.path }) {
                return existing
            }
            let created = LANSharedFileItem(
                id: "f_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
                path: stdURL.path,
                name: name,
                size: fileSize,
                isDirectory: isDir,
                fileCount: isDir ? 0 : 1,
                mime: isDir ? "application/zip" : LANFileTransferUtilities.guessMimeType(forFileName: name),
                createdAtMs: Self.epochMsNow()
            )
            sharedFiles.insert(created, at: 0)
            if sharedFiles.count > 64 {
                sharedFiles.removeLast(sharedFiles.count - 64)
            }
            self.broadcastTransferChanged()
            return created
        }

        if isDir {
            let itemID = item.id
            transferIOQueue.async { [weak self] in
                let files = LANFileTransferUtilities.collectFilesRecursively(in: stdURL, archivePrefix: name)
                let regularFiles = files.filter { !$0.isDirectory }
                let totalBytes = regularFiles.reduce(Int64(0)) { $0 + $1.size }
                let totalCount = regularFiles.count
                self?.queue.async { [weak self] in
                    guard let self, let idx = self.sharedFiles.firstIndex(where: { $0.id == itemID }) else { return }
                    self.sharedFiles[idx].size = totalBytes
                    self.sharedFiles[idx].fileCount = totalCount
                    self.broadcastTransferChanged()
                }
            }
        }
        return item
    }

    public func removeSharedFile(id: String) {
        queue.async {
            let before = self.sharedFiles.count
            self.sharedFiles.removeAll { $0.id == id }
            if self.sharedFiles.count != before {
                self.broadcastTransferChanged()
            }
        }
    }

    public func clearSharedFiles() {
        queue.async {
            guard !self.sharedFiles.isEmpty else { return }
            self.sharedFiles.removeAll(keepingCapacity: false)
            self.broadcastTransferChanged()
        }
    }

    public func listSharedFiles() -> [LANSharedFileItem] {
        queue.sync { sharedFiles }
    }

    private func beginStreamTransferActivity() {
        activeStreamTransferCount += 1
        if sleepAssertionToken == nil {
            sleepAssertionToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "anShot 局域网流式文件传输"
            )
        }
    }

    private func endStreamTransferActivity() {
        activeStreamTransferCount = max(0, activeStreamTransferCount - 1)
        if activeStreamTransferCount == 0, let token = sleepAssertionToken {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertionToken = nil
        }
    }

    /// 统一执行房间鉴权与按 IP 滑动窗口防爆破限流（超限直接返回 HTTP 429）。
    /// - Parameter allowAutoCreate: 对 `/api/v1/transfer/*` 必须传 `false`，严禁任意新房间触发建房访问本机共享文件或写入磁盘。
    private func authorizeRoomWithRateLimit(
        _ req: LANHTTPRequest,
        on client: LANConnection,
        allowAutoCreate: Bool = true
    ) -> (roomID: String, authToken: String)? {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(
                status: 429,
                reason: "Too Many Requests",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"ok\":false,\"error\":\"too many failed auth attempts\"}".utf8),
                extraHeaders: ["Retry-After": "60"]
            )
            return nil
        }
        let (roomID, authToken) = extractRoomAndToken(from: req)
        let ok = allowAutoCreate
            ? authorizeOrCreateRoom(roomID: roomID, authToken: authToken)
            : authorizeExistingRoom(roomID: roomID, authToken: authToken)
        guard ok else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("unauthorized".utf8))
            return nil
        }
        authRateLimiter.reset(ip: ip)
        return (roomID, authToken)
    }

    /// 为网页下载链接与图片内联预览签发 15 分钟短时只读票据，避免长期房间令牌暴露在浏览器 URL 与历史记录中。
    private func issueDownloadTicket(roomID: String, fileID: String?) -> String {
        pruneExpiredDownloadTickets()
        let now = Date()
        let reuseThreshold = now.addingTimeInterval(5 * 60)
        if let existing = transferDownloadTickets.first(where: {
            $0.value.roomID == roomID && $0.value.fileID == fileID && $0.value.expiresAt > reuseThreshold
        }) {
            return existing.key
        }
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let expiresAt = now.addingTimeInterval(Self.downloadTicketTTLSeconds)
        transferDownloadTickets[ticket] = LANTransferDownloadTicket(
            roomID: roomID,
            fileID: fileID,
            expiresAt: expiresAt
        )
        if transferDownloadTickets.count > Self.maxDownloadTickets {
            let sorted = transferDownloadTickets.sorted { $0.value.expiresAt < $1.value.expiresAt }
            for (oldKey, _) in sorted.prefix(transferDownloadTickets.count - Self.maxDownloadTickets) {
                transferDownloadTickets.removeValue(forKey: oldKey)
            }
        }
        return ticket
    }

    private func pruneExpiredDownloadTickets() {
        let now = Date()
        transferDownloadTickets = transferDownloadTickets.filter { $0.value.expiresAt > now }
    }

    /// 校验局域网文件下载与打包请求：支持短时 `?ticket=` 票据，也兼容原生客户端 `Authorization` Header（均禁止 auto-create）。
    private func authorizeTransferDownload(
        _ req: LANHTTPRequest,
        fileID: String?,
        on client: LANConnection
    ) -> Bool {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(
                status: 429,
                reason: "Too Many Requests",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"ok\":false,\"error\":\"too many failed auth attempts\"}".utf8),
                extraHeaders: ["Retry-After": "60"]
            )
            return false
        }
        if let ticket = req.query["ticket"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ticket.isEmpty {
            pruneExpiredDownloadTickets()
            if let entry = transferDownloadTickets[ticket],
               entry.fileID == fileID,
               (pairedRoom == nil || pairedRoom?.roomID == entry.roomID)
            {
                authRateLimiter.reset(ip: ip)
                return true
            }
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain", body: Data("invalid or expired download ticket".utf8))
            return false
        }
        return authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) != nil
    }

    /// 启动周期维护定时器（每 5 分钟清理过期上传分片会话与过期票据），并在后台清理重启遗留超过 24 小时的孤儿 `.part` 文件。
    private func startMaintenanceTimerAndCleanupOrphans() {
        maintenanceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 300, repeating: 300)
        timer.setEventHandler { [weak self] in
            self?.pruneStaleUploads()
            self?.pruneExpiredDownloadTickets()
            self?.pruneExpiredShortcutTickets()
        }
        timer.resume()
        maintenanceTimer = timer

        let dir = receiveDirectory
        transferIOQueue.async {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            ) else { return }
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            for url in items {
                let name = url.lastPathComponent
                guard name.hasPrefix(".up_"), name.hasSuffix(".part") else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mtime < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private func pruneStaleUploads(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.uploadIdleTimeoutSeconds)
        var expiredIDs: [String] = []
        for (id, session) in activeUploads {
            if !session.isWritingChunk && session.lastActivityAt < cutoff {
                expiredIDs.append(id)
            }
        }
        for id in expiredIDs {
            if let removed = activeUploads.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: removed.tempURL)
            }
        }
    }

    // MARK: 启动单个端口

    private func startOnPort(_ port: UInt16) async throws -> UInt16 {
        try FileManager.default.createDirectory(at: blobDirectory, withIntermediateDirectories: true)

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "ShelfLANRelayServer", code: -2))
                    return
                }
                self.listener?.cancel()
                self.listener = nil

                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let nwPort: NWEndpoint.Port? = (port == 0) ? nil : NWEndpoint.Port(rawValue: port)

                let newListener: NWListener
                do {
                    if let nwPort {
                        newListener = try NWListener(using: params, on: nwPort)
                    } else {
                        newListener = try NWListener(using: params)
                    }
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                if let bonjourName = self.bonjourServiceName, !bonjourName.isEmpty {
                    newListener.service = NWListener.Service(name: bonjourName, type: "_anshot-sync._tcp")
                }

                final class ResumeOnceBox: @unchecked Sendable {
                    private var resumed = false
                    var didBecomeReady = false
                    private let continuation: CheckedContinuation<UInt16, Error>
                    init(_ c: CheckedContinuation<UInt16, Error>) { self.continuation = c }
                    func resume(_ result: Result<UInt16, Error>) {
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(with: result)
                    }
                }
                let resumeBox = ResumeOnceBox(continuation)

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener else { return }
                    switch state {
                    case .ready:
                        resumeBox.didBecomeReady = true
                        let bound = newListener.port?.rawValue ?? port
                        self.listeningPortStorage = bound
                        self.startedAt = Date()
                        self.isStopped = false
                        self.updateAtomicRuntimeState(port: bound, running: self.listener != nil)
                        self.startMaintenanceTimerAndCleanupOrphans()
                        resumeBox.resume(.success(bound))
                    case .failed(let error):
                        newListener.cancel()
                        let wasActiveListener = (self.listener === newListener)
                        if wasActiveListener {
                            self.listener = nil
                            self.listeningPortStorage = 0
                            self.updateAtomicRuntimeState(port: 0, running: false)
                        }
                        resumeBox.resume(.failure(error))
                        if wasActiveListener && resumeBox.didBecomeReady && !self.isStopped,
                           let failureHandler = self.onListenerFailedStorage
                        {
                            DispatchQueue.global(qos: .utility).async {
                                failureHandler(error)
                            }
                        }
                    case .cancelled:
                        resumeBox.resume(.failure(NSError(domain: "ShelfLANRelayServer", code: -3, userInfo: [NSLocalizedDescriptionKey: "监听已取消"])))
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] nwConn in
                    self?.acceptConnection(nwConn)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            }
        }
    }

    // MARK: 连接与协议分发（全程在 self.queue 串行执行）

    /// 判断是否允许指定来源 IP 建立 TCP 连接（用于强制执行公网 IPv6 开关与连接上限策略）。
    internal func shouldAcceptConnection(fromRemoteIP remoteIP: String) -> Bool {
        if !allowPublicIPv6Storage && ShelfLANNetworkInspector.isGlobalUnicastIPv6(remoteIP) {
            return false
        }
        if connections.count >= Self.maxConcurrentConnections {
            return false
        }
        if !Self.isLoopbackIP(remoteIP) {
            let sameIPCount = connections.values.reduce(0) { $0 + ($1.remoteIP == remoteIP ? 1 : 0) }
            if sameIPCount >= Self.maxConnectionsPerIP {
                return false
            }
        }
        return true
    }

    #if DEBUG
    /// 供测试线程安全地校验指定来源 IP 的入站访问控制策略。
    internal func shouldAcceptConnectionForTesting(remoteIP: String) -> Bool {
        queue.sync { shouldAcceptConnection(fromRemoteIP: remoteIP) }
    }
    #endif

    private func acceptConnection(_ nwConn: NWConnection) {
        guard !isStopped else {
            nwConn.cancel()
            return
        }
        let remoteIP = Self.extractRemoteIP(from: nwConn.endpoint)
        guard shouldAcceptConnection(fromRemoteIP: remoteIP) else {
            nwConn.cancel()
            return
        }
        let client = LANConnection(connection: nwConn, server: self, queue: queue)
        connections[client.id] = client
        client.start()
    }

    fileprivate func connectionDidClose(_ client: LANConnection) {
        connections.removeValue(forKey: client.id)
        if let roomID = client.wsRoomID {
            wsClientsByRoom[roomID]?.removeValue(forKey: client.id)
            refreshAtomicConnectedPeerDeviceIDs()
            let remaining = wsClientsByRoom[roomID]?.count ?? 0
            if remaining == 0 {
                wsClientsByRoom.removeValue(forKey: roomID)
            } else {
                broadcastPresence(roomID: roomID, peers: remaining)
            }
        }
    }

    fileprivate func handleHTTPRequest(_ req: LANHTTPRequest, on client: LANConnection) {
        // 统一 CORS 预检
        if req.method == "OPTIONS" {
            client.sendHTTP(status: 204, reason: "No Content", contentType: "text/plain", body: Data())
            return
        }

        let path = req.path
        if path == "/healthz" {
            let uptimeMs = Int64(Date().timeIntervalSince(startedAt) * 1000)
            var obj: [String: Any] = [
                "ok": true,
                "service": "anshot-lan-relay",
                "version": "1.0.0",
                "uptimeMs": uptimeMs,
            ]
            if let queryRoom = req.query["room"], !queryRoom.isEmpty {
                var tokenForProof: String?
                var active = false
                if let paired = pairedRoom, paired.roomID == queryRoom {
                    tokenForProof = paired.authToken
                    active = true
                } else if let existing = rooms[queryRoom] {
                    tokenForProof = existing.authToken
                    active = true
                } else if wsClientsByRoom[queryRoom]?.isEmpty == false {
                    active = true
                }
                obj["roomActive"] = active
                if let nonce = req.query["nonce"],
                   let tok = tokenForProof,
                   Self.isValidDiscoveryNonce(nonce)
                {
                    obj["roomProof"] = Self.computeDiscoveryProof(roomID: queryRoom, authToken: tok, nonce: nonce)
                    if !hostDeviceID.isEmpty {
                        obj["deviceId"] = hostDeviceID
                    }
                }
            }
            client.sendJSON(status: 200, object: obj)
            return
        }

        if path == "/ws" {
            handleWebSocketUpgrade(req, on: client)
            return
        }

        if path == "/api/v1/items" {
            handleItemsEndpoint(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/items/") {
            let itemID = String(path.dropFirst("/api/v1/items/".count))
            handleItemDeleteEndpoint(req, itemID: itemID, on: client)
            return
        }

        if path.hasPrefix("/api/v1/blobs/") {
            let blobID = String(path.dropFirst("/api/v1/blobs/".count))
            handleBlobEndpoint(req, blobID: blobID, on: client)
            return
        }

        if path == "/api/v1/shortcuts/profile" {
            handleShortcutProfile(on: client)
            return
        }

        if path == "/api/v1/shortcuts/prepare" {
            handleShortcutPrepare(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/shortcuts/file/") {
            let filePart = String(path.dropFirst("/api/v1/shortcuts/file/".count))
            handleShortcutTicketFile(req, filePart: filePart, on: client)
            return
        }

        if path == "/api/v1/shortcuts/download" {
            handleShortcutDownload(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/sync" {
            handleShortcutSmartSync(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/push" {
            handleShortcutPush(req, on: client)
            return
        }

        if path == "/api/v1/shortcuts/latest" {
            handleShortcutLatest(req, on: client)
            return
        }

        if path == "/api/v1/transfer/files" {
            handleTransferFilesList(req, on: client)
            return
        }

        if path.hasPrefix("/api/v1/transfer/download/") {
            let fileID = String(path.dropFirst("/api/v1/transfer/download/".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            handleTransferDownload(req, fileID: fileID, on: client)
            return
        }

        if path == "/api/v1/transfer/bundle.zip" {
            handleTransferBundleZip(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/init" {
            handleTransferUploadInit(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/finish" {
            handleTransferUploadFinish(req, on: client)
            return
        }

        if path == "/api/v1/transfer/upload/cancel" {
            handleTransferUploadCancel(req, on: client)
            return
        }

        // 智能配对与安装引导页（/pair 与兼容路径 /、/m）
        if path == "/m" || path == "/m/" {
            client.sendRedirect(location: "/pair")
            return
        }
        serveStaticPairingPage(req, path: path, on: client)
    }

    // MARK: WebSocket 升级与实时消息处理

    private func handleWebSocketUpgrade(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, authToken) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }

        guard let wsKey = req.header("sec-websocket-key"), !wsKey.isEmpty else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("missing websocket key".utf8))
            return
        }

        let acceptDigest = Insecure.SHA1.hash(data: Data((wsKey + Self.wsGUID).utf8))
        let acceptValue = Data(acceptDigest).base64EncodedString()

        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(acceptValue)\r\n\r\n"

        client.wsRoomID = roomID
        client.wsAuthToken = authToken
        client.wsDeviceID = req.query["deviceId"]?.isEmpty == false ? req.query["deviceId"]! : UUID().uuidString
        client.wsDeviceName = req.query["deviceName"]?.isEmpty == false ? req.query["deviceName"]! : "Device"
        client.wsPlatform = req.query["platform"]?.isEmpty == false ? req.query["platform"]! : "web"
        client.upgradeToWebSocket(handshakeResponse: Data(response.utf8))

        var roomSet = wsClientsByRoom[roomID] ?? [:]
        roomSet[client.id] = client
        wsClientsByRoom[roomID] = roomSet
        refreshAtomicConnectedPeerDeviceIDs()
        let peers = roomSet.count

        let sinceSeq = Int64(req.query["since"] ?? "0") ?? 0
        let (items, latestSeq) = listEnvelopesSince(roomID: roomID, sinceSeq: sinceSeq, limit: 100)
        let directEndpoints = Self.currentAdvertisedLanEndpoints(port: listeningPortStorage)
        let lanHostName = Self.currentLocalHostName()
        let hello = LANWSOutbound(
            type: "hello",
            seq: latestSeq,
            peers: peers,
            item: nil,
            items: items,
            ts: Self.epochMsNow(),
            directEndpoints: directEndpoints.isEmpty ? nil : directEndpoints,
            lanHostName: lanHostName,
            hostDeviceId: hostDeviceID.isEmpty ? nil : hostDeviceID
        )
        if let data = try? JSONEncoder().encode(hello) {
            client.sendWSText(data)
        }
        broadcastPresence(roomID: roomID, peers: peers)
    }

    fileprivate func handleWebSocketText(_ data: Data, from client: LANConnection) {
        guard let roomID = client.wsRoomID,
              let inbound = try? JSONDecoder().decode(LANWSInbound.self, from: data)
        else { return }

        let peers = wsClientsByRoom[roomID]?.count ?? 1

        switch inbound.type {
        case "ping":
            let pong = LANWSOutbound(type: "pong", seq: nil, peers: peers, item: nil, items: nil, ts: inbound.ts)
            if let out = try? JSONEncoder().encode(pong) {
                client.sendWSText(out)
            }

        case "sync":
            let (items, curSeq) = listEnvelopesSince(roomID: roomID, sinceSeq: inbound.since ?? 0, limit: 100)
            let snap = LANWSOutbound(type: "snapshot", seq: curSeq, peers: peers, item: nil, items: items, ts: nil)
            if let out = try? JSONEncoder().encode(snap) {
                client.sendWSText(out)
            }

        case "manifest":
            let (toClient, missingIDs, curSeq) = reconcile(
                roomID: roomID,
                clientManifest: inbound.manifest ?? [],
                maxItems: 100
            )
            let resp = LANWSOutbound(
                type: "reconcile",
                seq: curSeq,
                peers: peers,
                item: nil,
                items: toClient,
                ts: Self.epochMsNow(),
                missingIds: missingIDs.isEmpty ? nil : missingIDs
            )
            if let out = try? JSONEncoder().encode(resp) {
                client.sendWSText(out)
            }

        case "push":
            var env: SyncEnvelopeDTO
            if let nested = inbound.item {
                env = nested
            } else {
                env = SyncEnvelopeDTO(
                    seq: nil,
                    id: inbound.id ?? UUID().uuidString,
                    room: roomID,
                    originDeviceId: inbound.originDeviceId ?? client.wsDeviceID,
                    originDeviceName: inbound.originDeviceName ?? client.wsDeviceName,
                    platform: inbound.platform ?? client.wsPlatform,
                    op: inbound.op ?? "upsert",
                    encrypted: inbound.encrypted ?? true,
                    payload: inbound.payload,
                    blobId: inbound.blobId,
                    blobSize: inbound.blobSize,
                    contentType: inbound.contentType,
                    createdAt: Self.epochMsNow()
                )
            }
            if env.id.isEmpty { env.id = UUID().uuidString }
            if (env.originDeviceId ?? "").isEmpty { env.originDeviceId = client.wsDeviceID }
            if (env.originDeviceName ?? "").isEmpty { env.originDeviceName = client.wsDeviceName }
            if (env.platform ?? "").isEmpty { env.platform = client.wsPlatform }

            let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
            let ack = LANWSOutbound(type: "ack", seq: saved.seq, peers: nil, item: saved, items: nil, ts: nil)
            if let ackData = try? JSONEncoder().encode(ack) {
                client.sendWSText(ackData)
            }
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: client.id)
            }

        default:
            break
        }
    }

    // MARK: REST API（Items / Blobs / Shortcuts）

    private func handleItemsEndpoint(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        switch req.method {
        case "GET":
            let since = Int64(req.query["since"] ?? "0") ?? 0
            let limit = Int(req.query["limit"] ?? "200") ?? 200
            let (items, seq) = listEnvelopesSince(roomID: roomID, sinceSeq: since, limit: limit)
            let peers = wsClientsByRoom[roomID]?.count ?? 0
            let resp = LANItemsResponse(seq: seq, peers: peers, items: items)
            if let body = try? JSONEncoder().encode(resp) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
        case "POST":
            guard var env = try? JSONDecoder().decode(SyncEnvelopeDTO.self, from: req.body) else {
                client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("bad request".utf8))
                return
            }
            if env.id.isEmpty { env.id = UUID().uuidString }
            let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            }
            if let body = try? JSONEncoder().encode(saved) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    private func handleItemDeleteEndpoint(_ req: LANHTTPRequest, itemID: String, on client: LANConnection) {
        guard req.method == "DELETE" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        guard !itemID.isEmpty else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("missing id".utf8))
            return
        }
        let env = SyncEnvelopeDTO(
            seq: nil,
            id: itemID,
            room: roomID,
            originDeviceId: req.header("x-device-id"),
            originDeviceName: req.header("x-device-name"),
            platform: req.header("x-platform") ?? "web",
            op: "delete",
            encrypted: true,
            payload: nil,
            blobId: nil,
            blobSize: nil,
            contentType: nil,
            createdAt: Self.epochMsNow()
        )
        let (saved, changed) = appendEnvelope(roomID: roomID, envelope: env)
        if changed {
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
        }
        if let body = try? JSONEncoder().encode(saved) {
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
        }
    }

    private func handleBlobEndpoint(_ req: LANHTTPRequest, blobID: String, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        guard isSafeID(blobID) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("invalid blob id".utf8))
            return
        }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        switch req.method {
        case "PUT", "POST":
            let body = req.body
            transferIOQueue.async { [weak self] in
                do {
                    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try body.write(to: fileURL, options: .atomic)
                    self?.queue.async {
                        guard !client.isClosed else { return }
                        client.sendJSON(status: 200, object: ["blobId": blobID, "size": body.count])
                    }
                } catch {
                    self?.queue.async {
                        guard !client.isClosed else { return }
                        client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data("write failed".utf8))
                    }
                }
            }
        case "GET":
            transferIOQueue.async { [weak self] in
                let loaded = try? Data(contentsOf: fileURL)
                self?.queue.async {
                    guard !client.isClosed else { return }
                    guard let data = loaded else {
                        client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain", body: Data("not found".utf8))
                        return
                    }
                    client.sendHTTP(status: 200, reason: "OK", contentType: "application/octet-stream", body: data)
                }
            }
        default:
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
        }
    }

    private func handleShortcutProfile(on client: LANConnection) {
        let obj: [String: Any] = [
            "mode": "lan",
            "dynamicShortcuts": IOSShortcutGenerator.isSystemSignerAvailable,
            "lanFileTransfer": true,
            "chunkSize": Self.recommendedUploadChunkBytes,
            "androidApkUrl": ShelfSyncDistribution.androidAPKDownloadURL,
            "androidReleasesUrl": ShelfSyncDistribution.androidReleasesPageURL,
        ]
        client.sendJSON(status: 200, object: obj)
    }

    // MARK: 局域网零内存流式文件直传（Range 206 下载 / 流式 ZIP / 8 MB 分片断点续传）

    private func handleTransferFilesList(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "GET" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        let existing = sharedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.count != sharedFiles.count {
            sharedFiles = existing
        }
        let dtoItems = existing.map { item in
            LANTransferListItemDTO(
                id: item.id,
                name: item.name,
                size: item.size,
                isDirectory: item.isDirectory,
                fileCount: item.fileCount,
                mime: item.mime,
                createdAtMs: item.createdAtMs,
                downloadTicket: issueDownloadTicket(roomID: roomID, fileID: item.id)
            )
        }
        let bundleTicket = existing.isEmpty ? "" : issueDownloadTicket(roomID: roomID, fileID: nil)
        let payload = LANTransferListResponse(
            ok: true,
            chunkSize: Self.recommendedUploadChunkBytes,
            bundleTicket: bundleTicket,
            items: dtoItems
        )
        if let body = try? JSONEncoder().encode(payload) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "application/json; charset=utf-8",
                body: body,
                extraHeaders: ["Cache-Control": "no-store"]
            )
        }
    }

    private func handleTransferDownload(_ req: LANHTTPRequest, fileID: String, on client: LANConnection) {
        guard req.method == "GET" || req.method == "HEAD" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard authorizeTransferDownload(req, fileID: fileID, on: client) else { return }
        guard let item = sharedFiles.first(where: { $0.id == fileID }) else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "shared file not found"])
            return
        }

        let targetURL = URL(fileURLWithPath: item.path)
        var isDirObj: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDirObj) else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "file missing on disk"])
            return
        }

        if isDirObj.boolValue {
            let zipName = "\(item.name).zip"
            if req.method == "HEAD" {
                client.sendHTTP(
                    status: 200,
                    reason: "OK",
                    contentType: "application/zip",
                    body: Data(),
                    extraHeaders: [
                        "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
                        "Cache-Control": "no-store",
                    ]
                )
                return
            }
            guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                return
            }
            let archivePrefix = item.name
            transferIOQueue.async { [weak self] in
                let collected = LANFileTransferUtilities.collectFilesRecursively(in: targetURL, archivePrefix: archivePrefix)
                let entries = collected.map {
                    LANStreamingZipWriter.EntryInput(
                        entryName: $0.entryName,
                        fileURL: $0.fileURL,
                        modifiedAt: $0.modifiedAt,
                        size: $0.size,
                        isDirectory: $0.isDirectory
                    )
                }
                let boundsOK = LANStreamingZipWriter.validateZip32Bounds(entries: entries)
                self?.queue.async { [weak self] in
                    guard let self, !client.isClosed else { return }
                    guard boundsOK else {
                        client.sendJSON(status: 413, object: ["ok": false, "error": "zip archive exceeds 4 GiB or 65535 entry ZIP32 limit"])
                        return
                    }
                    guard self.activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                        client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                        return
                    }
                    self.streamZipEntries(entries, zipName: zipName, on: client)
                }
            }
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        // 仅允许安全栅格图片内联预览，严禁 HTML / SVG / 脚本文件以 inline 方式在同源域执行
        let inlinePreview = (req.query["inline"] == "1") && LANFileTransferUtilities.isSafeInlinePreviewMime(item.mime)
        let rangeResult = LANHTTPRangeParser.parse(header: req.header("range"), fileSize: fileSize)

        let startOffset: Int64
        let endOffset: Int64
        let isPartial: Bool
        switch rangeResult {
        case .full:
            startOffset = 0
            endOffset = max(0, fileSize - 1)
            isPartial = false
        case .partial(let s, let e):
            startOffset = s
            endOffset = e
            isPartial = true
        case .unsatisfiable:
            client.sendHTTP(
                status: 416,
                reason: "Range Not Satisfiable",
                contentType: "text/plain",
                body: Data(),
                extraHeaders: ["Content-Range": "bytes */\(fileSize)"]
            )
            return
        }

        let sendLen = fileSize == 0 ? 0 : (endOffset - startOffset + 1)
        var headers: [String: String] = [
            "Content-Type": item.mime,
            "Content-Length": String(sendLen),
            "Accept-Ranges": "bytes",
            "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: inlinePreview, fileName: item.name),
            "Cache-Control": "no-cache",
        ]
        if isPartial {
            headers["Content-Range"] = "bytes \(startOffset)-\(endOffset)/\(fileSize)"
        }

        if req.method == "HEAD" || sendLen == 0 {
            client.sendHTTPHeadOnly(
                status: isPartial ? 206 : 200,
                reason: isPartial ? "Partial Content" : "OK",
                headers: headers
            )
            return
        }

        guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
            client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: targetURL) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot open file"])
            return
        }
        do {
            if startOffset > 0 {
                try handle.seek(toOffset: UInt64(startOffset))
            }
        } catch {
            try? handle.close()
            client.sendJSON(status: 500, object: ["ok": false, "error": "seek failed"])
            return
        }

        beginStreamTransferActivity()
        client.sendFileStream(
            status: isPartial ? 206 : 200,
            reason: isPartial ? "Partial Content" : "OK",
            headers: headers,
            fileHandle: handle,
            remainingBytes: sendLen
        ) { [weak self] in
            self?.endStreamTransferActivity()
        }
    }

    private func handleTransferBundleZip(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "GET" || req.method == "HEAD" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard authorizeTransferDownload(req, fileID: nil, on: client) else { return }
        let items = sharedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !items.isEmpty else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "no shared files"])
            return
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let zipName = "anShot_Bundle_\(formatter.string(from: Date())).zip"
        if req.method == "HEAD" {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "application/zip",
                body: Data(),
                extraHeaders: [
                    "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
                    "Cache-Control": "no-store",
                ]
            )
            return
        }

        guard activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
            client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
            return
        }

        let snapshotItems = items
        transferIOQueue.async { [weak self] in
            var entries: [LANStreamingZipWriter.EntryInput] = []
            var usedNames = Set<String>()
            func dedupe(_ desired: String, isDir: Bool) -> String {
                let cleanKey = desired.lowercased()
                if usedNames.insert(cleanKey).inserted { return desired }
                let trimmed = isDir && desired.hasSuffix("/") ? String(desired.dropLast()) : desired
                let ext = isDir ? "" : URL(fileURLWithPath: trimmed).pathExtension
                let stem = ext.isEmpty ? trimmed : String(trimmed.dropLast(ext.count + 1))
                for n in 1..<10_000 {
                    let base = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                    let candidate = isDir ? base + "/" : base
                    if usedNames.insert(candidate.lowercased()).inserted { return candidate }
                }
                let fallback = "\(UUID().uuidString.prefix(8))_\(trimmed)"
                return isDir ? fallback + "/" : fallback
            }

            for item in snapshotItems {
                let url = URL(fileURLWithPath: item.path)
                if item.isDirectory {
                    let sub = LANFileTransferUtilities.collectFilesRecursively(in: url, archivePrefix: item.name)
                    for s in sub {
                        entries.append(
                            LANStreamingZipWriter.EntryInput(
                                entryName: dedupe(s.entryName, isDir: s.isDirectory),
                                fileURL: s.fileURL,
                                modifiedAt: s.modifiedAt,
                                size: s.size,
                                isDirectory: s.isDirectory
                            )
                        )
                    }
                } else {
                    let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    let mtime = vals?.contentModificationDate ?? Date()
                    let fsize = Int64(vals?.fileSize ?? 0)
                    entries.append(
                        LANStreamingZipWriter.EntryInput(
                            entryName: dedupe(item.name, isDir: false),
                            fileURL: url,
                            modifiedAt: mtime,
                            size: fsize,
                            isDirectory: false
                        )
                    )
                }
            }
            let zipEntries = entries
            let boundsOK = LANStreamingZipWriter.validateZip32Bounds(entries: zipEntries)
            self?.queue.async { [weak self] in
                guard let self, !client.isClosed else { return }
                guard boundsOK else {
                    client.sendJSON(status: 413, object: ["ok": false, "error": "zip archive exceeds 4 GiB or 65535 entry ZIP32 limit"])
                    return
                }
                guard self.activeStreamTransferCount < Self.maxConcurrentStreamTransfers else {
                    client.sendJSON(status: 503, object: ["ok": false, "error": "too many concurrent stream transfers"])
                    return
                }
                self.streamZipEntries(zipEntries, zipName: zipName, on: client)
            }
        }
    }

    private func streamZipEntries(
        _ entries: [LANStreamingZipWriter.EntryInput],
        zipName: String,
        on client: LANConnection
    ) {
        let headers: [String: String] = [
            "Content-Type": "application/zip",
            "Transfer-Encoding": "chunked",
            "Content-Disposition": LANFileTransferUtilities.contentDisposition(inline: false, fileName: zipName),
            "Cache-Control": "no-store",
        ]
        beginStreamTransferActivity()
        client.sendStreamingZip(headers: headers, entries: entries, ioQueue: transferIOQueue) { [weak self] in
            self?.queue.async { [weak self] in
                self?.endStreamTransferActivity()
            }
        }
    }

    private func handleTransferUploadInit(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        pruneStaleUploads()
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let rawName = obj["name"] as? String,
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let sizeNum = obj["size"] as? NSNumber
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "missing name or size"])
            return
        }
        let totalSize = sizeNum.int64Value
        guard totalSize >= 0, totalSize <= Self.maxUploadFileBytes else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "invalid or oversized file size"])
            return
        }
        let lastModifiedMs = (obj["lastModified"] as? NSNumber)?.int64Value ?? 0
        let safeName = LANFileTransferUtilities.sanitizeFileName(rawName)

        // 若同房间同文件已有未完成的 .part 分片，直接返回已落盘偏移量支持断点续传
        if let existing = activeUploads.values.first(where: {
            $0.roomID == roomID
                && $0.fileName == safeName
                && $0.totalBytes == totalSize
                && $0.lastModifiedMs == lastModifiedMs
                && FileManager.default.fileExists(atPath: $0.tempURL.path)
        }) {
            let diskSize = ((try? FileManager.default.attributesOfItem(atPath: existing.tempURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let safeOffset = min(max(0, min(diskSize, existing.receivedBytes)), totalSize)
            existing.receivedBytes = safeOffset
            existing.lastActivityAt = Date()
            client.sendJSON(
                status: 200,
                object: [
                    "ok": true,
                    "uploadId": existing.uploadId,
                    "offset": safeOffset,
                    "chunkSize": Self.recommendedUploadChunkBytes,
                ]
            )
            return
        }

        guard activeUploads.count < Self.maxActiveUploads else {
            client.sendJSON(status: 429, object: ["ok": false, "error": "too many active upload sessions"])
            return
        }

        do {
            try FileManager.default.createDirectory(at: receiveDirectory, withIntermediateDirectories: true)
        } catch {
            client.sendJSON(status: 500, object: ["ok": false, "error": "failed to prepare receive directory"])
            return
        }

        // 预检目标卷剩余可用空间（保留 32 MB 安全余量，防 Int64 溢出），不足返回 HTTP 507
        if let values = try? receiveDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let avail = values.volumeAvailableCapacityForImportantUsage
        {
            let required = (totalSize <= Int64.max - Self.uploadDiskMarginBytes)
                ? (totalSize + Self.uploadDiskMarginBytes)
                : Int64.max
            if avail < required {
                client.sendJSON(status: 507, object: ["ok": false, "error": "insufficient disk space"])
                return
            }
        }

        let uploadId = "up_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let tempURL = receiveDirectory.appendingPathComponent(".\(uploadId).part")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: Data()) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot create staging file"])
            return
        }

        let session = LANActiveUploadSession(
            uploadId: uploadId,
            roomID: roomID,
            fileName: safeName,
            tempURL: tempURL,
            totalBytes: totalSize,
            lastModifiedMs: lastModifiedMs
        )
        activeUploads[uploadId] = session
        client.sendJSON(
            status: 200,
            object: [
                "ok": true,
                "uploadId": uploadId,
                "offset": 0,
                "chunkSize": Self.recommendedUploadChunkBytes,
            ]
        )
    }

    /// 供 `LANConnection` 在收到 `PUT /api/v1/transfer/upload/chunk` 请求头后立即切入零内存流式直写模式。
    fileprivate func prepareStreamingUploadChunk(
        headerReq: LANHTTPRequest,
        contentLength: Int64,
        on client: LANConnection
    ) -> LANStreamingUploadContext? {
        guard let (roomID, _) = authorizeRoomWithRateLimit(headerReq, on: client, allowAutoCreate: false) else {
            return nil
        }
        guard let uploadId = headerReq.query["uploadId"],
              let offsetStr = headerReq.query["offset"],
              let offset = Int64(offsetStr),
              offset >= 0
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "invalid chunk params"])
            return nil
        }
        guard let session = activeUploads[uploadId], session.roomID == roomID else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "upload session not found"])
            return nil
        }
        guard !session.isWritingChunk else {
            client.sendJSON(status: 409, object: ["ok": false, "error": "concurrent chunk write in progress"])
            return nil
        }
        // 使用减法替代加法，彻底杜绝 Int64.max 溢出 trap
        guard contentLength >= 0,
              contentLength <= Int64(Self.maxSingleUploadChunkBytes),
              contentLength <= session.totalBytes,
              offset <= session.totalBytes - contentLength
        else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "chunk out of declared bounds"])
            return nil
        }
        // 禁止跳跃偏移制造稀疏空洞文件，确保每字节均经过顺序写入或幂等重传
        guard offset <= session.receivedBytes else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "non-contiguous chunk offset"])
            return nil
        }
        guard let handle = try? FileHandle(forWritingTo: session.tempURL) else {
            client.sendJSON(status: 500, object: ["ok": false, "error": "cannot open staging file"])
            return nil
        }
        do {
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            try? handle.close()
            client.sendJSON(status: 500, object: ["ok": false, "error": "seek failed"])
            return nil
        }
        session.isWritingChunk = true
        session.lastActivityAt = Date()
        beginStreamTransferActivity()
        return LANStreamingUploadContext(
            uploadId: uploadId,
            offset: offset,
            expectedBytes: contentLength,
            fileHandle: handle
        )
    }

    fileprivate func completeStreamingUploadChunk(
        _ ctx: LANStreamingUploadContext,
        succeeded: Bool,
        on client: LANConnection
    ) {
        try? ctx.fileHandle.synchronize()
        try? ctx.fileHandle.close()
        endStreamTransferActivity()
        if let session = activeUploads[ctx.uploadId] {
            session.isWritingChunk = false
            session.lastActivityAt = Date()
            if succeeded {
                let receivedEnd = ctx.offset + ctx.writtenBytes
                session.receivedBytes = max(session.receivedBytes, receivedEnd)
            }
        }
        guard succeeded else { return }
        let receivedEnd = ctx.offset + ctx.writtenBytes
        client.sendJSON(status: 200, object: ["ok": true, "received": receivedEnd])
    }

    private func handleTransferUploadFinish(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        guard let uploadId = req.query["uploadId"], !uploadId.isEmpty else {
            client.sendJSON(status: 400, object: ["ok": false, "error": "missing uploadId"])
            return
        }
        guard let session = activeUploads[uploadId], session.roomID == roomID else {
            client.sendJSON(status: 404, object: ["ok": false, "error": "upload session not found"])
            return
        }
        guard !session.isWritingChunk else {
            client.sendJSON(status: 409, object: ["ok": false, "error": "upload chunk still writing"])
            return
        }
        activeUploads.removeValue(forKey: uploadId)

        let diskSize = ((try? FileManager.default.attributesOfItem(atPath: session.tempURL.path)[.size]) as? NSNumber)?.int64Value ?? -1
        guard diskSize == session.totalBytes, session.receivedBytes == session.totalBytes else {
            try? FileManager.default.removeItem(at: session.tempURL)
            client.sendJSON(status: 400, object: ["ok": false, "error": "incomplete upload byte count"])
            return
        }

        let targetDir = receiveDirectory
        let safeName = session.fileName
        let tempURL = session.tempURL
        let totalBytes = session.totalBytes
        let lastModMs = session.lastModifiedMs
        let receivedCallback = onFileReceivedStorage

        transferIOQueue.async { [weak self] in
            let sha256 = (try? LANFileTransferUtilities.computeFileSHA256Hex(at: tempURL)) ?? ""
            guard let self else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            self.queue.async { [weak self] in
                guard self != nil else { return }
                let finalURL = LANFileTransferUtilities.resolveCollisionSafeURL(in: targetDir, fileName: safeName)
                do {
                    try FileManager.default.moveItem(at: tempURL, to: finalURL)
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    client.sendJSON(status: 500, object: ["ok": false, "error": "failed to finalize file"])
                    return
                }
                if lastModMs > 946_684_800_000 && lastModMs < 4_102_444_800_000 {
                    let modDate = Date(timeIntervalSince1970: Double(lastModMs) / 1000.0)
                    try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: finalURL.path)
                }
                let finalName = finalURL.lastPathComponent
                let info = LANReceivedFileInfo(
                    uploadId: uploadId,
                    fileURL: finalURL,
                    fileName: finalName,
                    size: totalBytes,
                    sha256: sha256,
                    mime: LANFileTransferUtilities.guessMimeType(forFileName: finalName)
                )
                client.sendJSON(
                    status: 200,
                    object: [
                        "ok": true,
                        "fileName": finalName,
                        "size": totalBytes,
                        "sha256": sha256,
                    ]
                )
                if let cb = receivedCallback {
                    DispatchQueue.global(qos: .userInitiated).async {
                        cb(info)
                    }
                }
            }
        }
    }

    private func handleTransferUploadCancel(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client, allowAutoCreate: false) else { return }
        if let uploadId = req.query["uploadId"],
           let session = activeUploads[uploadId],
           session.roomID == roomID
        {
            activeUploads.removeValue(forKey: uploadId)
            try? FileManager.default.removeItem(at: session.tempURL)
        }
        client.sendJSON(status: 200, object: ["ok": true])
    }

    private func parseShortcutRequestConfig(_ req: LANHTTPRequest) -> (kind: IOSShortcutKind, roomID: String, authToken: String, config: IOSShortcutConfig)? {
        var params = req.query
        if req.method == "POST", !req.body.isEmpty {
            let ct = (req.header("content-type") ?? "").lowercased()
            if ct.contains("application/json"),
               let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
            {
                for (k, v) in obj {
                    if let s = v as? String { params[k] = s }
                }
            } else if let bodyText = String(data: req.body, encoding: .utf8) {
                for pair in bodyText.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    guard let rawK = kv.first else { continue }
                    let k = String(rawK).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawK)
                    let rawV = kv.count > 1 ? String(kv[1]) : ""
                    let v = rawV.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawV
                    params[k] = v
                }
            }
        }

        let kind = IOSShortcutKind(rawValue: (params["kind"] ?? "sync").lowercased()) ?? .sync
        let roomID = (params["room"] ?? req.header("x-sync-room") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let authToken = (params["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = (params["key"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var serverURL = (params["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if serverURL.isEmpty, let host = req.header("host"), !host.isEmpty {
            serverURL = "http://\(host)"
        }
        let config = IOSShortcutConfig(
            serverURL: serverURL,
            roomID: roomID,
            authToken: authToken,
            accessKey: accessKey
        )
        guard config.isValid else { return nil }
        return (kind, roomID, authToken, config)
    }

    /// 极速准备快捷指令下载票据：
    /// - 命中内存/磁盘缓存时 0ms 直接返回预填版 `.shortcut` 票据；
    /// - 未命中缓存时在后台静默预热签名，仅等待极短窗口（默认 1200ms，可通过 `waitMs` 覆盖），
    ///   超时立即返回 `pending: true` 与 0ms 可用的预签名通用模板路径，绝不让 iPhone 卡在「正在准备快捷指令…」15~30 秒。
    private func handleShortcutPrepare(_ req: LANHTTPRequest, on client: LANConnection) {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(status: 429, reason: "Too Many Requests", contentType: "text/plain; charset=utf-8", body: Data("too many attempts".utf8), extraHeaders: ["Retry-After": "60"])
            return
        }
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }
        authRateLimiter.reset(ip: ip)

        let kind = parsed.kind
        let config = parsed.config

        // 1) 0ms 缓存直出（内存 + 磁盘持久化缓存）
        if let cached = IOSShortcutGenerator.cachedSignedShortcut(kind: kind, config: config) {
            let ticket = storePreparedShortcutTicket(data: cached, filename: kind.filename)
            client.sendJSON(status: 200, object: [
                "ready": true,
                "cached": true,
                "ticket": ticket,
                "path": "/api/v1/shortcuts/file/\(ticket).shortcut",
                "filename": kind.filename,
            ])
            return
        }

        // 2) 解析可选短等待窗口（默认 1200ms，兼容单元测试传 waitMs=0 或更长超时）
        var waitMs = 1200
        if let rawWait = req.query["waitMs"], let parsedWait = Int(rawWait) {
            waitMs = min(max(parsedWait, 0), 25_000)
        } else if !req.body.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let jsonWait = obj["waitMs"] as? Int
        {
            waitMs = min(max(jsonWait, 0), 25_000)
        }

        let fallbackPath = "/shortcuts/\(kind.filename)"
        guard IOSShortcutGenerator.isSystemSignerAvailable else {
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": false,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
            return
        }

        // 3) 若 waitMs == 0，仅触发后台预热并立刻返回 pending，不阻塞等待也不持有连接
        if waitMs <= 0 {
            IOSShortcutGenerator.prewarmSignedShortcut(kind: kind, config: config)
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": true,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
            return
        }

        // 4) 触发后台非阻塞签名预热（落盘缓存），仅在短窗口内等待；未完成则立即返回通用模板路径零等待
        final class ReplyGate: @unchecked Sendable {
            private let lock = NSLock()
            private var replied = false
            func tryClaim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if replied { return false }
                replied = true
                return true
            }
        }
        let gate = ReplyGate()

        IOSShortcutGenerator.prewarmSignedShortcut(kind: kind, config: config) { [weak self, weak client] signedData in
            guard gate.tryClaim(), let server = self, let client else { return }
            server.queue.async { [weak server, weak client] in
                guard let server, let client else { return }
                if let signedData, !signedData.isEmpty {
                    let ticket = server.storePreparedShortcutTicket(data: signedData, filename: kind.filename)
                    client.sendJSON(status: 200, object: [
                        "ready": true,
                        "cached": false,
                        "ticket": ticket,
                        "path": "/api/v1/shortcuts/file/\(ticket).shortcut",
                        "filename": kind.filename,
                    ])
                } else {
                    client.sendJSON(status: 200, object: [
                        "ready": false,
                        "pending": false,
                        "fallbackPath": fallbackPath,
                        "filename": kind.filename,
                    ])
                }
            }
        }

        queue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak client] in
            guard gate.tryClaim(), let client else { return }
            client.sendJSON(status: 200, object: [
                "ready": false,
                "pending": true,
                "fallbackPath": fallbackPath,
                "filename": kind.filename,
            ])
        }
    }

    /// 供 iPhone Safari 下载已预热签名的 `.shortcut` 二进制（支持 HEAD/GET，attachment 头确保 Safari 弹出原生下载而非乱码预览）。
    private func handleShortcutTicketFile(_ req: LANHTTPRequest, filePart: String, on client: LANConnection) {
        let ticket = filePart.hasSuffix(".shortcut")
            ? String(filePart.dropLast(".shortcut".count))
            : filePart
        pruneExpiredShortcutTickets()
        guard !ticket.isEmpty, let entry = preparedShortcutTickets[ticket] else {
            client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("ticket expired".utf8))
            return
        }
        let headers: [String: String] = [
            "Content-Type": "application/x-apple-shortcut",
            "Content-Length": "\(entry.data.count)",
            "Content-Disposition": "attachment; filename=\"\(entry.filename)\"",
            "Cache-Control": "no-store",
        ]
        if req.method == "HEAD" {
            client.sendHTTPHeadOnly(status: 200, reason: "OK", headers: headers)
            return
        }
        client.sendHTTP(
            status: 200,
            reason: "OK",
            contentType: "application/x-apple-shortcut",
            body: entry.data,
            extraHeaders: [
                "Content-Disposition": "attachment; filename=\"\(entry.filename)\"",
                "Cache-Control": "no-store",
            ]
        )
    }

    private func storePreparedShortcutTicket(data: Data, filename: String) -> String {
        pruneExpiredShortcutTickets()
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let expiresAt = Date().addingTimeInterval(600)
        preparedShortcutTickets[ticket] = LANPreparedShortcutTicket(data: data, filename: filename, expiresAt: expiresAt)
        if preparedShortcutTickets.count > 12 {
            let sorted = preparedShortcutTickets.sorted { $0.value.expiresAt < $1.value.expiresAt }
            for (oldKey, _) in sorted.prefix(preparedShortcutTickets.count - 12) {
                preparedShortcutTickets.removeValue(forKey: oldKey)
            }
        }
        return ticket
    }

    private func pruneExpiredShortcutTickets() {
        let now = Date()
        preparedShortcutTickets = preparedShortcutTickets.filter { $0.value.expiresAt > now }
    }

    private func handleShortcutDownload(_ req: LANHTTPRequest, on client: LANConnection) {
        let ip = client.remoteIP
        if authRateLimiter.isBlocked(ip: ip) {
            client.sendHTTP(status: 429, reason: "Too Many Requests", contentType: "text/plain; charset=utf-8", body: Data("too many attempts".utf8), extraHeaders: ["Retry-After": "60"])
            return
        }
        guard let parsed = parseShortcutRequestConfig(req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("invalid shortcut config".utf8))
            return
        }
        guard authorizeOrCreateRoom(roomID: parsed.roomID, authToken: parsed.authToken) else {
            authRateLimiter.recordFailure(ip: ip)
            client.sendHTTP(status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8", body: Data("unauthorized".utf8))
            return
        }
        authRateLimiter.reset(ip: ip)

        let fallbackRoot = webRootURL
        let kind = parsed.kind
        let config = parsed.config
        shortcutSignQueue.async { [weak self] in
            let data: Data?
            if let signed = try? IOSShortcutGenerator.generateSignedShortcut(kind: kind, config: config) {
                data = signed
            } else if let fallback = fallbackRoot?
                .appendingPathComponent("shortcuts", isDirectory: true)
                .appendingPathComponent(kind.filename),
                let bundled = try? Data(contentsOf: fallback)
            {
                data = bundled
            } else {
                data = nil
            }

            self?.queue.async {
                guard let data, !data.isEmpty else {
                    client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("shortcut generation failed".utf8))
                    return
                }
                client.sendHTTP(
                    status: 200,
                    reason: "OK",
                    contentType: "application/x-apple-shortcut",
                    body: data,
                    extraHeaders: [
                        "Content-Disposition": "attachment; filename=\"\(kind.filename)\"",
                        "Cache-Control": "no-store",
                    ]
                )
            }
        }
    }

    private static let shortcutSyncedSentinel = "__ANSHOT_SYNCED__"

    private func handleShortcutSmartSync(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }

        let forcePush = (req.query["force"] ?? "").lowercased() == "push"
        let deviceName = req.header("x-device-name") ?? req.query["device"] ?? "iPhone"
        let platform = req.header("x-platform") ?? req.query["platform"] ?? "ios"
        let clientItem = parseShortcutInboundBody(req: req)
        let serverLatest = resolveLatestShortcutSnapshot(roomID: roomID)
        let lastSynced = rooms[roomID]?.lastSyncedFingerprint

        func sendSyncedSentinel(action: String) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: "text/plain; charset=utf-8",
                body: Data(Self.shortcutSyncedSentinel.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": action,
                ]
            )
        }

        func sendPulledSnapshot(_ snap: LANShortcutClipboardSnapshot, precomputedFP: LANShortcutFingerprint? = nil) {
            let fp = precomputedFP ?? Self.computeShortcutFingerprint(contentType: snap.contentType, data: snap.data)
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: fp)
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: snap.contentType,
                body: snap.data,
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "X-AnShot-Action": "pulled",
                ]
            )
        }

        func pushClientItem(_ item: LANShortcutParsedItem) {
            if persistShortcutInboundItem(item, roomID: roomID, deviceName: deviceName, platform: platform) != nil {
                updateLastSyncedFingerprint(roomID: roomID, fingerprint: item.fingerprint)
                sendSyncedSentinel(action: "pushed")
            } else {
                client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data())
            }
        }

        let serverFP: LANShortcutFingerprint? = serverLatest.map {
            Self.computeShortcutFingerprint(contentType: $0.contentType, data: $0.data)
        }

        // 1) 来自系统「共享菜单」强制推送
        if forcePush, let clientItem {
            if let serverFP, clientItem.fingerprint.matches(serverFP) {
                updateLastSyncedFingerprint(roomID: roomID, fingerprint: clientItem.fingerprint)
                sendSyncedSentinel(action: "noop")
            } else {
                pushClientItem(clientItem)
            }
            return
        }

        // 2) 手机剪贴板为空 → 若 Mac 有内容则直接拉取
        guard let clientItem else {
            if let serverLatest {
                sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
            } else {
                sendSyncedSentinel(action: "noop")
            }
            return
        }

        // 3) Mac 暂无内容 → 直接推送手机剪贴板到 Mac
        guard let serverLatest, let serverFP else {
            pushClientItem(clientItem)
            return
        }

        // 4) 两边内容一致 → 无需操作
        if clientItem.fingerprint.matches(serverFP) {
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: serverFP)
            sendSyncedSentinel(action: "noop")
            return
        }

        // 5) 手机剪贴板自上次同步后未变化 → Mac 有新内容，直接拉取到手机
        if let lastSynced, clientItem.fingerprint.matches(lastSynced) {
            sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
            return
        }

        // 6) 首次同步且 Mac 在最近 60 秒内刚产生新截图/复制 → 优先拉取 Mac 最新内容
        let nowMs = Self.epochMsNow()
        if lastSynced == nil, serverLatest.createdAtMs > 0, (nowMs - serverLatest.createdAtMs) <= 60_000 {
            sendPulledSnapshot(serverLatest, precomputedFP: serverFP)
            return
        }

        // 7) 手机复制了新内容 → 自动推送到 Mac
        pushClientItem(clientItem)
    }

    private func handleShortcutPush(_ req: LANHTTPRequest, on client: LANConnection) {
        guard req.method == "POST" else {
            client.sendHTTP(status: 405, reason: "Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }
        let deviceName = req.header("x-device-name") ?? req.query["device"] ?? "Mobile Shortcut"
        let platform = req.header("x-platform") ?? req.query["platform"] ?? "ios"
        guard let parsed = parseShortcutInboundBody(req: req) else {
            client.sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("empty text".utf8))
            return
        }
        // 短时重复推送去重：30 秒内连点快捷指令或重试推送相同内容时直接返回上次信封，避免两端出现重复条目。
        let nowMs = Self.epochMsNow()
        if let lastPush = rooms[roomID]?.lastShortcutPush,
           (nowMs - lastPush.updatedAtMs) <= 30_000,
           parsed.fingerprint.matches(lastPush.fingerprint)
        {
            updateLastSyncedFingerprint(roomID: roomID, fingerprint: parsed.fingerprint)
            if let body = try? JSONEncoder().encode(lastPush.envelope) {
                client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
            }
            return
        }
        guard let saved = persistShortcutInboundItem(parsed, roomID: roomID, deviceName: deviceName, platform: platform) else {
            client.sendHTTP(status: 500, reason: "Internal Server Error", contentType: "text/plain", body: Data())
            return
        }
        updateLastSyncedFingerprint(roomID: roomID, fingerprint: parsed.fingerprint)
        if let body = try? JSONEncoder().encode(saved) {
            client.sendHTTP(status: 200, reason: "OK", contentType: "application/json; charset=utf-8", body: body)
        }
    }

    private func parseShortcutInboundBody(req: LANHTTPRequest) -> LANShortcutParsedItem? {
        guard !req.body.isEmpty else { return nil }
        let rawContentType = (req.header("content-type") ?? "").lowercased()
        // iOS 快捷指令用 File Body 发送截图时经常带上 application/octet-stream，须通过魔数自动识别图片类型
        let sniffedImageMime = Self.sniffImageContentType(req.body)
        let imageMime: String? = rawContentType.hasPrefix("image/")
            ? rawContentType.split(separator: ";").first.map(String.init)
            : sniffedImageMime

        if let imageMime {
            let fp = Self.computeShortcutFingerprint(contentType: imageMime, data: req.body)
            return LANShortcutParsedItem(contentType: imageMime, data: req.body, text: nil, isImage: true, fingerprint: fp)
        }

        var text = String(data: req.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawContentType.contains("application/json"),
           let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
           obj.keys.contains("text")
        {
            // 明确含 text 键时（含 {"text":""} 空剪贴板）必须覆盖原始 JSON，避免把 {"text":""} 误当作正文推送
            text = (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        guard !text.isEmpty else { return nil }
        let textData = Data(text.utf8)
        let fp = Self.computeShortcutFingerprint(contentType: "text/plain; charset=utf-8", data: textData)
        return LANShortcutParsedItem(contentType: "text/plain; charset=utf-8", data: textData, text: text, isImage: false, fingerprint: fp)
    }

    private func persistShortcutInboundItem(
        _ item: LANShortcutParsedItem,
        roomID: String,
        deviceName: String,
        platform: String
    ) -> SyncEnvelopeDTO? {
        let nowMs = Self.epochMsNow()
        if item.isImage {
            let blobID = "sc-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
            let fileURL = blobFileURL(roomID: roomID, blobID: String(blobID))
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try item.data.write(to: fileURL, options: .atomic)
            } catch {
                return nil
            }
            let payloadObj = SyncedItemPayload(
                kind: "image",
                title: "\(deviceName) 图片",
                sourceAppName: deviceName,
                imageMime: item.contentType,
                blobId: String(blobID),
                createdAtMs: nowMs
            )
            let payloadStr = (try? String(data: JSONEncoder().encode(payloadObj), encoding: .utf8)) ?? "{}"
            let (saved, changed) = appendEnvelope(
                roomID: roomID,
                envelope: SyncEnvelopeDTO(
                    seq: nil,
                    id: UUID().uuidString,
                    room: roomID,
                    originDeviceId: "shortcut-\(platform)",
                    originDeviceName: deviceName,
                    platform: platform,
                    op: "upsert",
                    encrypted: false,
                    payload: payloadStr,
                    blobId: String(blobID),
                    blobSize: Int64(item.data.count),
                    contentType: item.contentType,
                    createdAt: nowMs
                )
            )
            recordLastShortcutPush(roomID: roomID, fingerprint: item.fingerprint, envelope: saved)
            if changed {
                broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
            }
            return saved
        }

        let text = item.text ?? String(data: item.data, encoding: .utf8) ?? ""
        let payloadObj = SyncedItemPayload(
            kind: "text",
            title: String(text.prefix(80)),
            textContent: text,
            sourceAppName: deviceName,
            createdAtMs: nowMs
        )
        let payloadStr = (try? String(data: JSONEncoder().encode(payloadObj), encoding: .utf8)) ?? "{}"
        let (saved, changed) = appendEnvelope(
            roomID: roomID,
            envelope: SyncEnvelopeDTO(
                seq: nil,
                id: UUID().uuidString,
                room: roomID,
                originDeviceId: "shortcut-\(platform)",
                originDeviceName: deviceName,
                platform: platform,
                op: "upsert",
                encrypted: false,
                payload: payloadStr,
                blobId: nil,
                blobSize: nil,
                contentType: nil,
                createdAt: nowMs
            )
        )
        recordLastShortcutPush(roomID: roomID, fingerprint: item.fingerprint, envelope: saved)
        if changed {
            broadcastEvent(roomID: roomID, saved: saved, exclude: nil)
        }
        return saved
    }

    private func recordLastShortcutPush(roomID: String, fingerprint: LANShortcutFingerprint, envelope: SyncEnvelopeDTO) {
        guard var room = rooms[roomID] else { return }
        room.lastShortcutPush = LANShortcutLastPush(
            fingerprint: fingerprint,
            envelope: envelope,
            updatedAtMs: Self.epochMsNow()
        )
        rooms[roomID] = room
    }

    private func updateLastSyncedFingerprint(roomID: String, fingerprint: LANShortcutFingerprint) {
        guard var room = rooms[roomID] else { return }
        room.lastSyncedFingerprint = fingerprint
        rooms[roomID] = room
    }

    private func resolveLatestShortcutSnapshot(roomID: String) -> LANShortcutClipboardSnapshot? {
        let localSnapshot = latestClipboardProviderStorage?()
        let latestPlainEnv = rooms[roomID]?.envelopes.reversed().first(where: {
            ($0.op ?? "upsert") == "upsert" && !$0.encrypted && !($0.payload ?? "").isEmpty
        })
        let plainTime = latestPlainEnv?.createdAt ?? 0

        if let localSnapshot, !localSnapshot.data.isEmpty, localSnapshot.createdAtMs >= plainTime {
            return localSnapshot
        }

        if let env = latestPlainEnv {
            if let blobID = env.blobId, !blobID.isEmpty,
               let imgData = try? Data(contentsOf: blobFileURL(roomID: roomID, blobID: blobID)),
               !imgData.isEmpty
            {
                return LANShortcutClipboardSnapshot(
                    contentType: env.contentType ?? "image/png",
                    data: imgData,
                    createdAtMs: env.createdAt ?? Self.epochMsNow()
                )
            }
            if let raw = env.payload?.data(using: .utf8),
               let payload = try? JSONDecoder().decode(SyncedItemPayload.self, from: raw),
               let text = payload.textContent,
               !text.isEmpty
            {
                return LANShortcutClipboardSnapshot(
                    contentType: "text/plain; charset=utf-8",
                    data: Data(text.utf8),
                    createdAtMs: env.createdAt ?? Self.epochMsNow()
                )
            }
        }

        if let localSnapshot, !localSnapshot.data.isEmpty {
            return localSnapshot
        }
        return nil
    }

    private func handleShortcutLatest(_ req: LANHTTPRequest, on client: LANConnection) {
        guard let (roomID, _) = authorizeRoomWithRateLimit(req, on: client) else {
            return
        }

        if let snap = resolveLatestShortcutSnapshot(roomID: roomID) {
            client.sendHTTP(
                status: 200,
                reason: "OK",
                contentType: snap.contentType,
                body: snap.data,
                extraHeaders: ["Cache-Control": "no-store"]
            )
            return
        }
        client.sendHTTP(status: 204, reason: "No Content", contentType: "text/plain", body: Data())
    }

    /// 计算剪贴板内容指纹（文本走规范化 SHA-256，图片额外计算 8×8 灰度感知哈希以抵御 iOS 重编码造成的字节差异）。
    static func computeShortcutFingerprint(contentType: String, data: Data) -> LANShortcutFingerprint {
        let lower = contentType.lowercased()
        let isImage = lower.hasPrefix("image/") || sniffImageContentType(data) != nil
        if isImage {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let perceptual = computeImageAverageHash(data)
            return LANShortcutFingerprint(
                isImage: true,
                sha256: digest,
                imageAHash: perceptual?.hash,
                imageWidth: perceptual?.width,
                imageHeight: perceptual?.height
            )
        }
        let normalized = (String(data: data, encoding: .utf8) ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        return LANShortcutFingerprint(isImage: false, sha256: digest, imageAHash: nil, imageWidth: nil, imageHeight: nil)
    }

    private static func computeImageAverageHash(_ data: Data) -> (hash: UInt64, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: 32,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        if width <= 0 { width = cgImage.width }
        if height <= 0 { height = cgImage.height }
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: 64)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 8, height: 8))

        let sum = pixels.reduce(0) { $0 + Int($1) }
        let mean = sum / 64
        var hash: UInt64 = 0
        for (idx, val) in pixels.enumerated() where Int(val) >= mean {
            hash |= (UInt64(1) << UInt64(idx))
        }
        return (hash, width, height)
    }

    /// 通过文件头魔数识别主流图片格式（PNG / JPEG / GIF / WebP），兼容 iOS 快捷指令二进制上传。
    static func sniffImageContentType(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A
        {
            return "image/png"
        }
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 {
            return "image/gif"
        }
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50
        {
            return "image/webp"
        }
        return nil
    }

    // MARK: 智能配对引导页与预签名快捷指令静态服务

    private func serveStaticPairingPage(_ req: LANHTTPRequest, path: String, on client: LANConnection) {
        var rel = path
        if rel == "/" || rel == "/pair" || rel == "/pair/" {
            rel = "pair.html"
        } else if rel.hasPrefix("/m/") {
            rel = String(rel.dropFirst(3))
        } else if rel.hasPrefix("/") {
            rel = String(rel.dropFirst(1))
        }
        if rel.isEmpty { rel = "pair.html" }
        guard !rel.contains(".."), !rel.hasPrefix("/") else {
            client.sendHTTP(status: 403, reason: "Forbidden", contentType: "text/plain", body: Data())
            return
        }
        guard let webRoot = webRootURL else {
            let fallback = "<html><meta charset='utf-8'><body><h3>anShot 局域网同步已就绪</h3></body></html>"
            client.sendHTTP(status: 200, reason: "OK", contentType: "text/html; charset=utf-8", body: Data(fallback.utf8))
            return
        }
        let target = webRoot.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: target) else {
            client.sendHTTP(status: 404, reason: "Not Found", contentType: "text/plain", body: Data("not found".utf8))
            return
        }
        let ext = target.pathExtension.lowercased()
        let mime: String
        var extra: [String: String] = [:]
        switch ext {
        case "html":
            mime = "text/html; charset=utf-8"
        case "js":
            mime = "application/javascript; charset=utf-8"
        case "json":
            mime = "application/json; charset=utf-8"
        case "svg":
            mime = "image/svg+xml"
        case "css":
            mime = "text/css; charset=utf-8"
        case "shortcut":
            mime = "application/x-apple-shortcut"
            extra["Content-Disposition"] = "attachment; filename=\"\(target.lastPathComponent)\""
            extra["Cache-Control"] = "no-store"
        default:
            mime = "application/octet-stream"
        }
        if req.method == "HEAD" {
            var headHeaders = extra
            headHeaders["Content-Type"] = mime
            headHeaders["Content-Length"] = "\(data.count)"
            client.sendHTTPHeadOnly(status: 200, reason: "OK", headers: headHeaders)
            return
        }
        client.sendHTTP(status: 200, reason: "OK", contentType: mime, body: data, extraHeaders: extra)
    }

    // MARK: 房间状态与广播辅助

    private func authorizeOrCreateRoom(roomID: String, authToken: String) -> Bool {
        guard isSafeID(roomID), authToken.count >= 16 else { return false }
        if let paired = pairedRoom {
            guard roomID == paired.roomID, Self.constantTimeEquals(paired.authToken, authToken) else {
                return false
            }
            if rooms[roomID] == nil {
                rooms[roomID] = LANRoomState(roomID: roomID, authToken: paired.authToken)
            }
            return true
        }
        if let existing = rooms[roomID] {
            return Self.constantTimeEquals(existing.authToken, authToken)
        }
        guard rooms.count < Self.maxRooms else { return false }
        rooms[roomID] = LANRoomState(roomID: roomID, authToken: authToken)
        return true
    }

    /// 严格校验已存在或已配对的房间凭证，严禁通过此路径自动创建新房间（专供局域网直传文件 API 使用）。
    private func authorizeExistingRoom(roomID: String, authToken: String) -> Bool {
        guard isSafeID(roomID), authToken.count >= 16 else { return false }
        if let paired = pairedRoom {
            return roomID == paired.roomID && Self.constantTimeEquals(paired.authToken, authToken)
        }
        guard let existing = rooms[roomID] else { return false }
        return Self.constantTimeEquals(existing.authToken, authToken)
    }

    /// 本地零延迟写入加密 Blob 到本机局域网中继缓存（供同 Wi-Fi 设备直拉，不绕公网）。
    public func saveLocalEncryptedBlob(roomID: String, blobID: String, data: Data) {
        guard Self.isSafeIDStatic(roomID), Self.isSafeIDStatic(blobID), !data.isEmpty else { return }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        queue.async {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 本地零延迟读取本机局域网中继已收到的加密 Blob（请在后台线程调用，经串行队列与写入/淘汰互斥）。
    public func readLocalEncryptedBlob(roomID: String, blobID: String) -> Data? {
        guard Self.isSafeIDStatic(roomID), Self.isSafeIDStatic(blobID) else { return nil }
        let fileURL = blobFileURL(roomID: roomID, blobID: blobID)
        return queue.sync {
            try? Data(contentsOf: fileURL)
        }
    }

    private func appendEnvelope(roomID: String, envelope: SyncEnvelopeDTO) -> (SyncEnvelopeDTO, Bool) {
        var room = rooms[roomID] ?? LANRoomState(roomID: roomID, authToken: "")
        var env = envelope
        env.room = roomID
        env.id = env.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if (env.createdAt ?? 0) <= 0 { env.createdAt = Self.epochMsNow() }
        if (env.op ?? "").isEmpty { env.op = "upsert" }

        // 粘性删除墓碑 + 抗时钟偏差删除 + 重复内容抑制（ID 大小写无关匹配）：
        // 1. 已删除墓碑不可被任何非 delete 信封复活；
        // 2. 删除操作即使存在设备时钟偏差也强制生效，并将时间戳钳制为 >= 旧记录；
        // 3. 过期或完全重复写入返回 changed=false，防止局域网网格回环广播。
        let canonEnvID = env.id.lowercased()
        if !canonEnvID.isEmpty,
           let existing = room.envelopes.first(where: { $0.id.lowercased() == canonEnvID })
        {
            let oldTs = existing.createdAt ?? 0
            let newTs = env.createdAt ?? 0
            let oldOp = (existing.op ?? "").isEmpty ? "upsert" : (existing.op ?? "upsert")
            let newOp = (env.op ?? "").isEmpty ? "upsert" : (env.op ?? "upsert")
            if oldOp == "delete" {
                return (existing, false)
            }
            if newOp == "delete" {
                if newTs < oldTs {
                    env.createdAt = oldTs
                }
            } else {
                if newTs < oldTs {
                    return (existing, false)
                }
                if newTs == oldTs && existing.payload == env.payload && existing.blobId == env.blobId {
                    return (existing, false)
                }
            }
        }

        room.nextSeq += 1
        env.seq = room.nextSeq

        // 同 ID 去重保留最新一条，避免重复置顶/收藏积压
        if !canonEnvID.isEmpty {
            room.envelopes.removeAll { old in
                if old.id.lowercased() == canonEnvID {
                    if let oldBlob = old.blobId, !oldBlob.isEmpty, oldBlob != env.blobId {
                        try? FileManager.default.removeItem(at: blobFileURL(roomID: roomID, blobID: oldBlob))
                    }
                    return true
                }
                return false
            }
        }
        room.envelopes.append(env)
        while room.envelopes.count > Self.maxItemsPerRoom {
            let dropped = room.envelopes.removeFirst()
            if let oldBlob = dropped.blobId, !oldBlob.isEmpty {
                try? FileManager.default.removeItem(at: blobFileURL(roomID: roomID, blobID: oldBlob))
            }
        }
        rooms[roomID] = room
        return (env, true)
    }

    private func reconcile(
        roomID: String,
        clientManifest: [LANManifestEntry],
        maxItems: Int
    ) -> ([SyncEnvelopeDTO], [String], Int64) {
        let cappedMax = min(max(maxItems, 1), Self.maxItemsPerRoom)
        let boundedManifest = clientManifest.prefix(512)
        var clientByID: [String: (rawID: String, updatedAt: Int64, op: String)] = [:]
        clientByID.reserveCapacity(boundedManifest.count)
        for entry in boundedManifest {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 128 else { continue }
            let canonID = id.lowercased()
            let op = (entry.op ?? "").isEmpty ? "upsert" : (entry.op ?? "upsert")
            let ts = entry.updatedAt ?? 0
            if let prev = clientByID[canonID] {
                if (op == "delete" && prev.op != "delete") || (prev.op != "delete" && ts > prev.updatedAt) || (op == "delete" && prev.op == "delete" && ts > prev.updatedAt) {
                    clientByID[canonID] = (id, ts, op)
                }
            } else {
                clientByID[canonID] = (id, ts, op)
            }
        }

        guard let room = rooms[roomID] else {
            let missing = clientByID.values
                .filter { $0.op != "delete" }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(min(cappedMax, 64))
                .map(\.rawID)
            return ([], Array(missing), 0)
        }

        var serverByID: [String: SyncEnvelopeDTO] = [:]
        serverByID.reserveCapacity(room.envelopes.count)
        var toClient: [SyncEnvelopeDTO] = []
        for env in room.envelopes {
            let canonID = env.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !canonID.isEmpty else { continue }
            serverByID[canonID] = env
            let sTs = env.createdAt ?? 0
            let sOp = (env.op ?? "").isEmpty ? "upsert" : (env.op ?? "upsert")
            if let cm = clientByID[canonID] {
                if sOp == "delete" {
                    if cm.op != "delete" {
                        toClient.append(env)
                    }
                } else if cm.op != "delete" && sTs > cm.updatedAt {
                    toClient.append(env)
                }
            } else {
                toClient.append(env)
            }
        }
        if toClient.count > cappedMax {
            toClient = Array(toClient.suffix(cappedMax))
        }

        var missingCandidates: [(rawID: String, updatedAt: Int64, isDelete: Bool)] = []
        for (canonID, cm) in clientByID {
            if let sEnv = serverByID[canonID] {
                let sTs = sEnv.createdAt ?? 0
                let sOp = (sEnv.op ?? "").isEmpty ? "upsert" : (sEnv.op ?? "upsert")
                if sOp == "delete" {
                    continue
                }
                if cm.op == "delete" || cm.updatedAt > sTs {
                    missingCandidates.append((cm.rawID, cm.updatedAt, cm.op == "delete"))
                }
            } else if cm.op != "delete" {
                missingCandidates.append((cm.rawID, cm.updatedAt, false))
            }
        }
        // 按更新时间倒序（删除墓碑优先）截断，确保最新离线变更与删除绝不被旧条目挤掉
        missingCandidates.sort { lhs, rhs in
            if lhs.isDelete != rhs.isDelete { return lhs.isDelete }
            return lhs.updatedAt > rhs.updatedAt
        }
        let missingIDs = Array(missingCandidates.prefix(min(cappedMax, 64)).map(\.rawID))
        return (toClient, missingIDs, room.nextSeq)
    }

    private func listEnvelopesSince(roomID: String, sinceSeq: Int64, limit: Int) -> ([SyncEnvelopeDTO], Int64) {
        guard let room = rooms[roomID] else { return ([], 0) }
        let cappedLimit = min(max(limit, 1), 300)
        let filtered = room.envelopes.filter { ($0.seq ?? 0) > sinceSeq }
        if filtered.count > cappedLimit {
            return (Array(filtered.suffix(cappedLimit)), room.nextSeq)
        }
        return (filtered, room.nextSeq)
    }

    private func broadcastEvent(roomID: String, saved: SyncEnvelopeDTO, exclude: ObjectIdentifier?) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "event", seq: saved.seq, peers: roomClients.count, item: saved, items: nil, ts: nil)
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for (id, client) in roomClients where id != exclude {
            client.sendWSText(payload)
        }
    }

    private func broadcastPresence(roomID: String, peers: Int) {
        guard let roomClients = wsClientsByRoom[roomID], !roomClients.isEmpty else { return }
        let msg = LANWSOutbound(type: "presence", seq: nil, peers: peers, item: nil, items: nil, ts: Self.epochMsNow())
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for client in roomClients.values {
            client.sendWSText(payload)
        }
    }

    private func broadcastTransferChanged() {
        guard !wsClientsByRoom.isEmpty else { return }
        let msg = LANWSOutbound(type: "transfer_changed", seq: nil, peers: nil, item: nil, items: nil, ts: Self.epochMsNow())
        guard let payload = try? JSONEncoder().encode(msg) else { return }
        for roomClients in wsClientsByRoom.values {
            for client in roomClients.values {
                client.sendWSText(payload)
            }
        }
    }

    private func extractRoomAndToken(from req: LANHTTPRequest) -> (String, String) {
        let room = req.header("x-sync-room") ?? req.query["room"] ?? ""
        var token = ""
        if let auth = req.header("authorization"), auth.lowercased().hasPrefix("bearer ") {
            token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if token.isEmpty {
            token = req.query["token"] ?? ""
        }
        return (room.trimmingCharacters(in: .whitespacesAndNewlines), token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func blobFileURL(roomID: String, blobID: String) -> URL {
        blobDirectory
            .appendingPathComponent(roomID, isDirectory: true)
            .appendingPathComponent("\(blobID).bin")
    }

    private func isSafeID(_ s: String) -> Bool {
        Self.isSafeIDStatic(s)
    }

    private static func isSafeIDStatic(_ s: String) -> Bool {
        guard s.count >= 8 && s.count <= 128 else { return false }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
        }
    }

    private static func isValidDiscoveryNonce(_ s: String) -> Bool {
        guard s.count >= 8 && s.count <= 64 else { return false }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
        }
    }

    private static func isLoopbackIP(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip == "localhost"
    }

    internal static func extractRemoteIP(from endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            let raw = "\(host)"
            var clean = ShelfLANNetworkInspector.stripIPv6BracketsAndScope(raw)
            if clean.lowercased().hasPrefix("::ffff:") {
                clean = String(clean.dropFirst(7))
            }
            return clean.isEmpty ? "unknown" : clean
        default:
            return "unknown"
        }
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private static func epochMsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

// MARK: - 内部连接状态机（HTTP/1.1 解析 + RFC 6455 WebSocket 帧解析）

struct LANShortcutFingerprint: Equatable, Sendable {
    let isImage: Bool
    let sha256: String
    let imageAHash: UInt64?
    let imageWidth: Int?
    let imageHeight: Int?

    func matches(_ other: LANShortcutFingerprint) -> Bool {
        guard isImage == other.isImage else { return false }
        if sha256 == other.sha256 { return true }
        guard isImage,
              let h1 = imageAHash, let h2 = other.imageAHash
        else { return false }
        if let w1 = imageWidth, let ht1 = imageHeight, let w2 = other.imageWidth, let ht2 = other.imageHeight,
           ht1 > 0, ht2 > 0
        {
            let r1 = Double(w1) / Double(ht1)
            let r2 = Double(w2) / Double(ht2)
            let maxR = max(r1, r2)
            if maxR > 0, abs(r1 - r2) / maxR > 0.15 {
                return false
            }
        }
        return (h1 ^ h2).nonzeroBitCount <= 4
    }
}

private struct LANShortcutParsedItem {
    let contentType: String
    let data: Data
    let text: String?
    let isImage: Bool
    let fingerprint: LANShortcutFingerprint
}

private struct LANPreparedShortcutTicket {
    let data: Data
    let filename: String
    let expiresAt: Date
}

private struct LANShortcutLastPush {
    let fingerprint: LANShortcutFingerprint
    let envelope: SyncEnvelopeDTO
    let updatedAtMs: Int64
}

private struct LANRoomState {
    let roomID: String
    let authToken: String
    var nextSeq: Int64 = 0
    var envelopes: [SyncEnvelopeDTO] = []
    var lastSyncedFingerprint: LANShortcutFingerprint?
    var lastShortcutPush: LANShortcutLastPush?
}

private struct LANHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    func header(_ lowerName: String) -> String? {
        headers[lowerName.lowercased()]
    }
}

private struct LANManifestEntry: Decodable {
    let id: String
    let updatedAt: Int64?
    let op: String?
}

private struct LANWSOutbound: Encodable {
    let type: String
    let seq: Int64?
    let peers: Int?
    let item: SyncEnvelopeDTO?
    let items: [SyncEnvelopeDTO]?
    let ts: Int64?
    var missingIds: [String]? = nil
    var directEndpoints: [String]? = nil
    var lanHostName: String? = nil
    var hostDeviceId: String? = nil
}

private struct LANItemsResponse: Encodable {
    let seq: Int64
    let peers: Int
    let items: [SyncEnvelopeDTO]
}

private struct LANWSInbound: Decodable {
    let type: String
    let id: String?
    let op: String?
    let encrypted: Bool?
    let payload: String?
    let blobId: String?
    let blobSize: Int64?
    let contentType: String?
    let originDeviceId: String?
    let originDeviceName: String?
    let platform: String?
    let since: Int64?
    let ts: Int64?
    let item: SyncEnvelopeDTO?
    let manifest: [LANManifestEntry]?
}

private struct LANTransferDownloadTicket {
    let roomID: String
    let fileID: String?
    let expiresAt: Date
}

private struct LANTransferListItemDTO: Encodable {
    let id: String
    let name: String
    let size: Int64
    let isDirectory: Bool
    let fileCount: Int
    let mime: String
    let createdAtMs: Int64
    let downloadTicket: String
}

private struct LANTransferListResponse: Encodable {
    let ok: Bool
    let chunkSize: Int
    let bundleTicket: String
    let items: [LANTransferListItemDTO]
}

private final class LANActiveUploadSession {
    let uploadId: String
    let roomID: String
    let fileName: String
    let tempURL: URL
    let totalBytes: Int64
    let lastModifiedMs: Int64
    var receivedBytes: Int64 = 0
    var isWritingChunk: Bool = false
    var lastActivityAt = Date()

    init(
        uploadId: String,
        roomID: String,
        fileName: String,
        tempURL: URL,
        totalBytes: Int64,
        lastModifiedMs: Int64
    ) {
        self.uploadId = uploadId
        self.roomID = roomID
        self.fileName = fileName
        self.tempURL = tempURL
        self.totalBytes = totalBytes
        self.lastModifiedMs = lastModifiedMs
    }
}

private final class LANStreamingUploadContext {
    let uploadId: String
    let offset: Int64
    let expectedBytes: Int64
    var writtenBytes: Int64 = 0
    let fileHandle: FileHandle

    init(uploadId: String, offset: Int64, expectedBytes: Int64, fileHandle: FileHandle) {
        self.uploadId = uploadId
        self.offset = offset
        self.expectedBytes = expectedBytes
        self.fileHandle = fileHandle
    }
}

private final class LANConnection: @unchecked Sendable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    private let connection: NWConnection
    private weak var server: ShelfLANRelayServer?
    private let queue: DispatchQueue

    private struct PendingHTTPHeader {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let bodyStart: Int
        let contentLength: Int
    }

    private var buffer = Data()
    private var pendingHTTPHeader: PendingHTTPHeader?
    private var isWebSocket = false
    fileprivate private(set) var isClosed = false
    private var fragmentedOpcode: UInt8 = 0
    private var fragmentedPayload = Data()
    private var streamingUpload: LANStreamingUploadContext?
    private var activeDownloadHandle: FileHandle?
    private var activeDownloadCompletion: (() -> Void)?
    private var idleTimer: DispatchSourceTimer?

    var wsRoomID: String?
    var wsAuthToken: String?
    var wsDeviceID: String = ""
    var wsDeviceName: String = ""
    var wsPlatform: String = "web"

    /// 提取来源客户端的标准化 IP 地址（兼容 IPv4 / IPv6 与 IPv4-mapped IPv6，供限流器与连接上限使用）。
    var remoteIP: String {
        ShelfLANRelayServer.extractRemoteIP(from: connection.endpoint)
    }

    init(connection: NWConnection, server: ShelfLANRelayServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
    }

    private func resetIdleTimer(seconds: TimeInterval = 45) {
        guard !isClosed, !isWebSocket else { return }
        if let existing = idleTimer {
            existing.schedule(deadline: .now() + seconds)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            self?.close()
        }
        timer.resume()
        idleTimer = timer
    }

    private func cancelIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        resetIdleTimer(seconds: 45)
        receiveNextChunk()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pendingHTTPHeader = nil
        cancelIdleTimer()
        if let upload = streamingUpload {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(upload, succeeded: false, on: self)
        }
        if let handle = activeDownloadHandle {
            activeDownloadHandle = nil
            try? handle.close()
        }
        if let onDone = activeDownloadCompletion {
            activeDownloadCompletion = nil
            onDone()
        }
        buffer.removeAll(keepingCapacity: false)
        fragmentedPayload.removeAll(keepingCapacity: false)
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.connectionDidClose(self)
    }

    func sendHTTPHeadOnly(
        status: Int,
        reason: String,
        headers: [String: String]
    ) {
        var lines = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            lines += "\(k): \(v)\r\n"
        }
        lines += "X-Content-Type-Options: nosniff\r\n"
        lines += "Referrer-Policy: no-referrer\r\n"
        lines += "Connection: close\r\n\r\n"
        sendAndClose(Data(lines.utf8))
    }

    /// 零内存流式文件发送（256 KB 分块顺序驱动，发完一块再读下一块，天然背压）。
    func sendFileStream(
        status: Int,
        reason: String,
        headers: [String: String],
        fileHandle: FileHandle,
        remainingBytes: Int64,
        onComplete: @escaping () -> Void
    ) {
        guard !isClosed else {
            try? fileHandle.close()
            onComplete()
            return
        }
        activeDownloadHandle = fileHandle
        activeDownloadCompletion = onComplete
        resetIdleTimer(seconds: 45)

        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "Connection: close\r\n\r\n"

        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] err in
            guard let self, !self.isClosed else { return }
            if err != nil {
                self.close()
                return
            }
            self.resetIdleTimer(seconds: 45)
            self.pumpNextFileChunk(remaining: remainingBytes)
        })
    }

    private func pumpNextFileChunk(remaining: Int64) {
        guard !isClosed, let handle = activeDownloadHandle else { return }
        if remaining <= 0 {
            close()
            return
        }
        let readLen = Int(min(remaining, 256 * 1024))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: readLen) ?? Data()
        } catch {
            close()
            return
        }
        if chunk.isEmpty {
            close()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self, !self.isClosed else { return }
            if err != nil || nextRemaining <= 0 {
                self.close()
                return
            }
            self.resetIdleTimer(seconds: 45)
            self.pumpNextFileChunk(remaining: nextRemaining)
        })
    }

    /// 零临时磁盘流式 ZIP 分块发送（后台 I/O 队列按 HTTP chunked 帧输出，严格背压防堆积，单块 30s 看门狗防线程挂死）。
    func sendStreamingZip(
        headers: [String: String],
        entries: [LANStreamingZipWriter.EntryInput],
        ioQueue: DispatchQueue,
        onComplete: @escaping @Sendable () -> Void
    ) {
        guard !isClosed else {
            onComplete()
            return
        }
        cancelIdleTimer()
        var head = "HTTP/1.1 200 OK\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "Connection: close\r\n\r\n"

        let headData = Data(head.utf8)
        ioQueue.async { [weak self] in
            let weakSelf = self
            defer {
                onComplete()
                weakSelf?.queue.async { [weak weakSelf] in weakSelf?.close() }
            }
            guard let self = weakSelf else { return }

            func sendBlocking(_ raw: Data) -> Bool {
                let sema = DispatchSemaphore(value: 0)
                final class SendResultBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value = false
                    func set(_ ok: Bool) {
                        lock.lock(); value = ok; lock.unlock()
                    }
                    func get() -> Bool {
                        lock.lock(); defer { lock.unlock() }
                        return value
                    }
                }
                let box = SendResultBox()
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else {
                        sema.signal()
                        return
                    }
                    self.connection.send(content: raw, completion: .contentProcessed { err in
                        box.set(err == nil)
                        sema.signal()
                    })
                }
                if sema.wait(timeout: .now() + .seconds(30)) == .timedOut {
                    self.queue.async { [weak self] in self?.close() }
                    return false
                }
                return box.get()
            }

            guard sendBlocking(headData) else { return }

            let writer = LANStreamingZipWriter()
            let finished = writer.streamArchive(entries: entries, chunkSize: 128 * 1024) { slice in
                var framed = Data(capacity: slice.count + 16)
                framed.append(Data("\(String(slice.count, radix: 16))\r\n".utf8))
                framed.append(slice)
                framed.append(Data("\r\n".utf8))
                return sendBlocking(framed)
            }
            if finished {
                _ = sendBlocking(Data("0\r\n\r\n".utf8))
            }
        }
    }

    func upgradeToWebSocket(handshakeResponse: Data) {
        isWebSocket = true
        cancelIdleTimer()
        connection.send(content: handshakeResponse, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
    }

    func sendRedirect(location: String) {
        let raw =
            "HTTP/1.1 302 Found\r\n" +
            "Location: \(location)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            "Content-Length: 0\r\n" +
            "Connection: close\r\n\r\n"
        sendAndClose(Data(raw.utf8))
    }

    func sendJSON(status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        sendHTTP(status: status, reason: status == 200 ? "OK" : "Error", contentType: "application/json; charset=utf-8", body: data)
    }

    func sendHTTP(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        var extraLines = ""
        for (k, v) in extraHeaders {
            extraLines += "\(k): \(v)\r\n"
        }
        let head =
            "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            extraLines +
            "Connection: close\r\n\r\n"
        let headData = Data(head.utf8)
        if body.isEmpty {
            sendAndClose(headData)
        } else {
            guard !isClosed else { return }
            connection.send(content: headData, completion: .contentProcessed { _ in })
            sendAndClose(body)
        }
    }

    private func sendAndClose(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    func sendWSText(_ payload: Data) {
        sendWSFrame(opcode: 0x1, payload: payload)
    }

    private func sendWSFrame(opcode: UInt8, payload: Data) {
        guard !isClosed, isWebSocket else { return }
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() }
        })
    }

    private func receiveNextChunk() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.resetIdleTimer(seconds: 45)
                if self.streamingUpload != nil {
                    self.consumeStreamingUploadData(data)
                } else {
                    self.buffer.append(data)
                    if self.isWebSocket {
                        self.drainWebSocketFrames()
                    } else {
                        self.tryParseHTTPRequest()
                    }
                }
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.receiveNextChunk()
        }
    }

    private func tryParseHTTPRequest() {
        if let pending = pendingHTTPHeader {
            guard buffer.count - pending.bodyStart >= pending.contentLength else {
                return // 等待剩余 HTTP Body（复用已解析的请求头）
            }
            pendingHTTPHeader = nil
            let body = pending.contentLength > 0
                ? buffer.subdata(in: pending.bodyStart..<(pending.bodyStart + pending.contentLength))
                : Data()
            buffer.removeSubrange(buffer.startIndex..<(pending.bodyStart + pending.contentLength))
            let req = LANHTTPRequest(
                method: pending.method,
                path: pending.path,
                query: pending.query,
                headers: pending.headers,
                body: body
            )
            server?.handleHTTPRequest(req, on: self)
            if isWebSocket, !buffer.isEmpty {
                drainWebSocketFrames()
            }
            return
        }

        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerEndRange = buffer.range(of: delimiter) else {
            if buffer.count > 64 * 1024 { close() }
            return
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            close()
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { close(); return }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { close(); return }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        var rawContentLengths: [String] = []
        var hasTransferEncoding = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if k == "content-length" {
                rawContentLengths.append(contentsOf: v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            } else if k == "transfer-encoding" {
                hasTransferEncoding = true
            }
            if let existing = headers[k] {
                headers[k] = existing + ", " + v
            } else {
                headers[k] = v
            }
        }

        if hasTransferEncoding {
            sendHTTP(status: 501, reason: "Not Implemented", contentType: "text/plain", body: Data("transfer-encoding not supported".utf8))
            return
        }

        var contentLength64: Int64 = 0
        if !rawContentLengths.isEmpty {
            let uniqueLengths = Set(rawContentLengths)
            guard uniqueLengths.count == 1,
                  let only = uniqueLengths.first,
                  let parsed = Int64(only),
                  parsed >= 0
            else {
                sendHTTP(status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("invalid content-length".utf8))
                return
            }
            contentLength64 = parsed
        }
        let (path, query) = parseTarget(rawTarget)
        let bodyStart = headerEndRange.upperBound

        // 分片上传路由直接切入零内存流式写盘模式，不受常规 20 MB 内存缓冲上限限制
        if method == "PUT", path == "/api/v1/transfer/upload/chunk" {
            let headerReq = LANHTTPRequest(method: method, path: path, query: query, headers: headers, body: Data())
            let prefetched = buffer.subdata(in: bodyStart..<buffer.endIndex)
            buffer.removeAll(keepingCapacity: false)
            guard let ctx = server?.prepareStreamingUploadChunk(
                headerReq: headerReq,
                contentLength: contentLength64,
                on: self
            ) else {
                return
            }
            streamingUpload = ctx
            if !prefetched.isEmpty {
                consumeStreamingUploadData(prefetched)
            } else if ctx.expectedBytes == 0 {
                streamingUpload = nil
                server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
            }
            return
        }

        if contentLength64 < 0 || contentLength64 > 20 * 1024 * 1024 {
            sendHTTP(status: 413, reason: "Payload Too Large", contentType: "text/plain", body: Data("too large".utf8))
            return
        }
        let contentLength = Int(contentLength64)

        guard buffer.count - bodyStart >= contentLength else {
            pendingHTTPHeader = PendingHTTPHeader(
                method: method,
                path: path,
                query: query,
                headers: headers,
                bodyStart: bodyStart,
                contentLength: contentLength
            )
            return // 等待剩余 HTTP Body
        }

        let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
        buffer.removeSubrange(buffer.startIndex..<(bodyStart + contentLength))

        let req = LANHTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
        server?.handleHTTPRequest(req, on: self)

        // 若刚刚升级成了 WebSocket 且同包紧跟着客户端 WS 帧，立刻处理
        if isWebSocket, !buffer.isEmpty {
            drainWebSocketFrames()
        }
    }

    private func consumeStreamingUploadData(_ incoming: Data) {
        guard let ctx = streamingUpload else { return }
        let remaining = ctx.expectedBytes - ctx.writtenBytes
        if remaining <= 0 {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
            return
        }
        let take = Int(min(Int64(incoming.count), remaining))
        let slice = take == incoming.count ? incoming : incoming.prefix(take)
        do {
            try ctx.fileHandle.write(contentsOf: slice)
            ctx.writtenBytes += Int64(slice.count)
        } catch {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: false, on: self)
            sendJSON(status: 500, object: ["ok": false, "error": "disk write error"])
            return
        }
        if ctx.writtenBytes >= ctx.expectedBytes {
            streamingUpload = nil
            server?.completeStreamingUploadChunk(ctx, succeeded: true, on: self)
        }
    }

    private func drainWebSocketFrames() {
        while !isClosed {
            guard buffer.count >= 2 else { return }
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var length = UInt64(b1 & 0x7F)
            var offset = 2

            if length == 126 {
                guard buffer.count >= offset + 2 else { return }
                let hi = UInt64(buffer[buffer.startIndex + offset])
                let lo = UInt64(buffer[buffer.startIndex + offset + 1])
                length = (hi << 8) | lo
                offset += 2
            } else if length == 127 {
                guard buffer.count >= offset + 8 else { return }
                length = 0
                for i in 0..<8 {
                    length = (length << 8) | UInt64(buffer[buffer.startIndex + offset + i])
                }
                offset += 8
            }

            if length > 2 * 1024 * 1024 {
                close()
                return
            }

            let maskLen = masked ? 4 : 0
            let totalLen = offset + maskLen + Int(length)
            guard buffer.count >= totalLen else { return }

            var maskKey: [UInt8] = [0, 0, 0, 0]
            if masked {
                for i in 0..<4 {
                    maskKey[i] = buffer[buffer.startIndex + offset + i]
                }
                offset += 4
            }

            var payload = buffer.subdata(in: (buffer.startIndex + offset)..<(buffer.startIndex + totalLen))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + totalLen))

            if masked, !payload.isEmpty {
                payload.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<raw.count {
                        ptr[i] ^= maskKey[i & 3]
                    }
                }
            }

            switch opcode {
            case 0x8: // Close
                sendWSFrame(opcode: 0x8, payload: Data())
                close()
                return
            case 0x9: // Ping
                sendWSFrame(opcode: 0xA, payload: payload.prefix(125))
            case 0xA: // Pong
                break
            case 0x1, 0x2:
                if fin {
                    if opcode == 0x1 {
                        server?.handleWebSocketText(payload, from: self)
                    }
                } else {
                    fragmentedOpcode = opcode
                    fragmentedPayload = payload
                }
            case 0x0:
                guard fragmentedOpcode != 0 else { close(); return }
                fragmentedPayload.append(payload)
                if fragmentedPayload.count > 2 * 1024 * 1024 {
                    close()
                    return
                }
                if fin {
                    let assembled = fragmentedPayload
                    let op = fragmentedOpcode
                    fragmentedOpcode = 0
                    fragmentedPayload.removeAll(keepingCapacity: false)
                    if op == 0x1 {
                        server?.handleWebSocketText(assembled, from: self)
                    }
                }
            default:
                close()
                return
            }
        }
    }

    private func parseTarget(_ rawTarget: String) -> (String, [String: String]) {
        guard let comps = URLComponents(string: "http://local" + rawTarget) else {
            return (rawTarget, [:])
        }
        var query: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        return (comps.path.isEmpty ? "/" : comps.path, query)
    }
}
