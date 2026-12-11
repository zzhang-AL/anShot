//
//  ShelfLANNetworkInspector.swift
//  AnShotUI
//
//  本机局域网 IPv4 / 公网单播 IPv6 / Tailscale 网卡自动探测（单次 getifaddrs + 2s TTL 快照缓存）。
//

import Darwin
import Foundation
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

    private struct InterfaceSnapshot: Sendable {
        let ipv4: [ShelfLANInterface]
        let globalIPv6: [ShelfLANInterface]
        let tailscale: [ShelfLANInterface]
        let capturedAtNs: UInt64
    }

    private static let snapshotLock = NSLock()
    private static nonisolated(unsafe) var cachedSnapshot: InterfaceSnapshot?
    private static let cacheTTLNs: UInt64 = 2_000_000_000 // 2 秒 TTL，消除同一帧/同次刷新重复 3× getifaddrs + SCNetworkInterfaceCopyAll

    /// 清空本机网卡探测快照缓存（网络拓扑变动、系统休眠唤醒或用户手动刷新时调用）。
    public static func invalidateCache() {
        snapshotLock.lock()
        cachedSnapshot = nil
        snapshotLock.unlock()
    }

    /// 返回单次 `getifaddrs` 探测后的全量接口快照（2 秒内复用缓存，零重复内核遍历）。
    private static func currentSnapshot(forceRefresh: Bool = false) -> InterfaceSnapshot {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if !forceRefresh {
            snapshotLock.lock()
            let existing = cachedSnapshot
            snapshotLock.unlock()
            if let existing, nowNs >= existing.capturedAtNs, (nowNs - existing.capturedAtNs) < cacheTTLNs {
                return existing
            }
        }
        let fresh = captureInterfaceSnapshot(capturedAtNs: nowNs)
        snapshotLock.lock()
        cachedSnapshot = fresh
        snapshotLock.unlock()
        return fresh
    }

    /// 单次遍历 `getifaddrs` 与 `SCNetworkInterfaceCopyAll`，同时提取局域网 IPv4、公网单播 IPv6 与 Tailscale 网卡。
    private static func captureInterfaceSnapshot(capturedAtNs: UInt64) -> InterfaceSnapshot {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return InterfaceSnapshot(ipv4: [], globalIPv6: [], tailscale: [], capturedAtNs: capturedAtNs)
        }
        defer { freeifaddrs(ifaddrPtr) }

        let hwKinds = hardwareInterfaceKindsByBSDName()
        var ipv4Results: [ShelfLANInterface] = []
        var ipv6Results: [ShelfLANInterface] = []
        var tailscaleResults: [ShelfLANInterface] = []
        var seenIPv4 = Set<String>()
        var seenIPv6 = Set<String>()
        var seenTailscale = Set<String>()

        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr
            else { continue }

            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            if family == UInt8(AF_INET6),
               (isVirtualOrProxyInterfaceName(name) || name.lowercased().hasPrefix("bridge"))
            {
                continue
            }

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

            if family == UInt8(AF_INET) {
                if isTailscaleIPv4(rawIP) {
                    if seenTailscale.insert(rawIP).inserted {
                        let priority = name.lowercased().hasPrefix("utun") ? 0 : 5
                        tailscaleResults.append(
                            ShelfLANInterface(
                                name: name,
                                displayName: "Tailscale (\(name))",
                                ipAddress: rawIP,
                                priority: priority,
                                kind: .tailscale,
                                isIPv6: false
                            )
                        )
                    }
                } else if seenIPv4.insert(rawIP).inserted,
                          let candidate = classifyIPv4Candidate(name: name, ip: rawIP, hardwareKind: hwKinds[name])
                {
                    ipv4Results.append(candidate)
                }
            } else {
                let cleanIP = stripIPv6BracketsAndScope(rawIP)
                guard isGlobalUnicastIPv6(cleanIP), seenIPv6.insert(cleanIP).inserted else { continue }
                let hw = hwKinds[name]
                let priority = (hw == .wifi || name == "en0") ? 30 : 32
                ipv6Results.append(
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
        }

        ipv4Results.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }
        ipv6Results.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.ipAddress < rhs.ipAddress
        }
        tailscaleResults.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.name < rhs.name
        }

        return InterfaceSnapshot(
            ipv4: ipv4Results,
            globalIPv6: ipv6Results,
            tailscale: tailscaleResults,
            capturedAtNs: capturedAtNs
        )
    }

    /// 返回当前全部有效接口的稳定拓扑签名（单次快照，用于监听 Wi-Fi/IP/Tailscale 切换）。
    public static func currentNetworkSnapshotSignature(forceRefresh: Bool = false) -> String {
        let snap = currentSnapshot(forceRefresh: forceRefresh)
        let lan = snap.ipv4.map { "\($0.name)=\($0.ipAddress)" }
        let v6 = snap.globalIPv6.map { "\($0.name)=\($0.ipAddress)" }
        let ts = snap.tailscale.map { "\($0.name)=\($0.ipAddress)" }
        return (lan + v6 + ts).joined(separator: ";")
    }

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
        currentSnapshot().ipv4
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
        currentSnapshot().globalIPv6
    }

    /// 枚举可供用户在界面下拉中选择的全部直连接口（局域网 IPv4 优先，公网 IPv6 紧随其后）。
    public static func detectSelectableLANInterfaces() -> [ShelfLANInterface] {
        let snap = currentSnapshot()
        return snap.ipv4 + snap.globalIPv6
    }

    /// 探测本机活跃的 Tailscale 虚拟网卡 IPv4 地址（RFC 6598 CGNAT `100.64.0.0/10`）。
    ///
    /// 严格仅匹配 `100.64.x.x ~ 100.127.x.x`，避免误将代理软件 Fake-IP（如 `198.18.0.0/15`）识别为 Tailscale。
    public static func detectTailscaleInterfaces() -> [ShelfLANInterface] {
        currentSnapshot().tailscale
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
