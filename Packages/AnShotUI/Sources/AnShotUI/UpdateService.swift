//
//  UpdateService.swift
//  AnShotUI
//
//  GitHub Releases 的查询与缓存。
//
//  ── 为什么不用 Sparkle ───────────────────────────────────────
//
//  项目约束是「无第三方依赖」，而更新只需要三件事：读一个 JSON、
//  下载一个 zip、校验后替换 bundle。Sparkle 解决的是「多频道 + 增量包 +
//  签名 appcast」这一类更大问题，代价是引入整套框架与嵌套代码签名。
//  这里用 GitHub API 直接实现，代价是必须自己处理速率限制与缓存。
//
//  ── 缓存为什么是必需的 ───────────────────────────────────────
//
//  GitHub 对**未认证**请求限制为每小时 60 次，按 IP 计。菜单栏程序每 24
//  小时检查一次，看似离上限很远；但同一出口 IP（公司、家庭路由器后）可能
//  有很多台机器，而且用户手动点「检查更新」也会计数。
//
//  所以这里走标准的 `ETag` / `If-None-Match`：第二次起回 304，
//  GitHub **不计入**速率限制，响应体也为空。缓存的正是上一次的 JSON
//  与 ETag——304 不代表「没有新版本」，只代表「和上次看到的一样」，
//  所以仍然要用缓存里的 release 与当前版本比较。
//
//  ── 404 不是错误 ─────────────────────────────────────────────
//
//  仓库还没有发布任何 release 时，`/releases/latest` 返回 404。
//  这对一个刚建仓库的项目是正常状态，弹「检查更新失败」只会让用户困惑。
//  但它也**不能**被显示成「已是最新」——那是在撒谎（根本还没有版本可更新）。
//  因此 `UpdateCheckResult` 增加 `.noRelease` 一档，UI 据此给出准确文案。
//

import AnShotCore
import Foundation

// MARK: - 结果类型

/// 一个可安装的发布版本。
struct UpdateRelease: Equatable, Sendable {
    /// 从 tag 解析出的版本号。
    let version: AppVersion
    /// 可选的构建号（解析自 `+build` 后缀或标题），用于在语义版本相同时识别热修。
    let buildNumber: Int?
    /// 原始 tag（可能带 v 前缀），用于向用户展示与排查。
    let tag: String
    /// release 标题；为空时退回 tag。
    let title: String
    /// 发布说明，纯文本（GitHub 上是 Markdown，但这里不做渲染）。
    let notes: String
    /// 发布页 URL，失败时永远可以退回到这里手动下载。
    let pageURL: URL
    /// zip 资产下载地址；没有 zip 时为 nil（窗口会禁用「下载并安装」）。
    let zipURL: URL?
    /// `SHA256SUMS` 资产地址；没有时为 nil。
    let checksumURL: URL?
    /// 资产自带的 `digest`（GitHub 新字段，形如 `sha256:…`）。
    let expectedSHA256: String?
    /// zip 资产大小（字节）；未知为 0。
    let size: Int
    let publishedAt: Date?

    init(
        version: AppVersion,
        buildNumber: Int? = nil,
        tag: String,
        title: String,
        notes: String,
        pageURL: URL,
        zipURL: URL?,
        checksumURL: URL?,
        expectedSHA256: String?,
        size: Int,
        publishedAt: Date?
    ) {
        self.version = version
        self.buildNumber = buildNumber
        self.tag = tag
        self.title = title
        self.notes = notes
        self.pageURL = pageURL
        self.zipURL = zipURL
        self.checksumURL = checksumURL
        self.expectedSHA256 = expectedSHA256
        self.size = size
        self.publishedAt = publishedAt
    }

    /// 包含构建号的版本展示文本，供热修更新日志与忽略版本号区分使用。
    var displayVersion: String {
        if let buildNumber {
            return "\(version) (\(buildNumber))"
        }
        return version.description
    }
}

/// 一次检查的结论。
enum UpdateCheckResult: Equatable, Sendable {
    /// GitHub 上还没有任何发布版本（404）。与「已是最新」是两件事。
    case noRelease
    /// 远端版本不高于当前版本。
    case upToDate(current: AppVersion)
    /// 有可用的新版本。
    case available(UpdateRelease)
}

/// 检查失败的**用户可读**原因。
enum UpdateCheckError: LocalizedError, Sendable {
    case network(String)
    case invalidResponse
    case httpStatus(Int)
    case rateLimited(reset: Date?)
    case unparsableVersion(String)

    var errorDescription: String? {
        switch self {
        case .network(let detail):
            return "网络请求失败：\(detail)"
        case .invalidResponse:
            return "GitHub 返回了无法识别的响应。"
        case .httpStatus(let code):
            return "GitHub 返回了 HTTP \(code)。"
        case .rateLimited(let reset):
            if let reset {
                let formatter = DateFormatter()
                // 只关心「大概什么时候能再试」，用中等的本地时间就够了。
                formatter.dateStyle = .none
                formatter.timeStyle = .short
                return "GitHub 接口请求过于频繁，请在 \(formatter.string(from: reset)) 之后重试。"
            }
            return "GitHub 接口请求过于频繁，请稍后再试。"
        case .unparsableVersion(let tag):
            return "无法解析发布版本号「\(tag)」。"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .network, .invalidResponse, .httpStatus:
            return "检查网络后重试；也可以直接打开发布页手动下载。"
        case .rateLimited:
            return "稍后重试，或直接打开发布页查看。"
        case .unparsableVersion:
            return "请打开发布页手动下载，并把这个 tag 反馈给开发者。"
        }
    }
}

// MARK: - 服务

/// GitHub Releases 查询。
///
/// 刻意做成实例而不是全静态：`URLSession` 与 `UserDefaults` 都能注入，
/// 这样缓存逻辑（304 命中、缓存损坏后重取）不需要真的联网也能验证。
@MainActor
final class UpdateService {

    /// 分端发布后通过 Releases 列表按平台筛选，避免被 Android / 服务端发版覆盖 `/releases/latest`。
    static let latestReleaseEndpoint = URL(
        string: "https://api.github.com/repos/zzhang-AL/anShot/releases?per_page=30"
    )!

    /// 手动下载的兜底入口（所有失败态都保留它）。
    static let releasesPage = URL(string: "https://github.com/zzhang-AL/anShot/releases")!

    private enum CacheKey {
        // 切换为列表端点后使用独立缓存键，避免复用旧版 `/releases/latest` 的 ETag。
        static let etag = "update.macosReleases.etag"
        static let body = "update.macosReleases.body"
    }

    private let injectedSession: URLSession?
    private let defaults: UserDefaults

    /// - Parameter session: 测试可注入自定义 `URLSession`；生产路径传 `nil` 时按次使用零缓存 ephemeral 会话并用完即毁。
    init(session: URLSession? = nil, defaults: UserDefaults = .standard) {
        self.injectedSession = session
        self.defaults = defaults
    }

    /// 查询最新版本并与 `currentVersion` / `currentBuild` 比较。
    ///
    /// 网络与 JSON 错误统一抛 `UpdateCheckError`；404 返回 `.noRelease`。
    func check(currentVersion: AppVersion, currentBuild: Int? = nil) async throws -> UpdateCheckResult {
        try await fetch(
            currentVersion: currentVersion,
            currentBuild: currentBuild,
            sendingConditionalRequest: true
        )
    }

    // MARK: - 请求

    private func fetch(
        currentVersion: AppVersion,
        currentBuild: Int?,
        sendingConditionalRequest: Bool
    ) async throws -> UpdateCheckResult {
        var request = URLRequest(url: Self.latestReleaseEndpoint)
        request.httpMethod = "GET"
        // 20 秒足够覆盖慢速网络，又不至于让「检查中」无限转圈。
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub API 要求 User-Agent；不设置会被 403 拒绝。
        request.setValue("anShot", forHTTPHeaderField: "User-Agent")
        // 固定 API 版本，避免将来默认版本变化导致字段改名（GitHub 的兼容承诺）。
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        if sendingConditionalRequest, let etag = defaults.string(forKey: CacheKey.etag) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let ephemeralSession: URLSession?
        let activeSession: URLSession
        if let injectedSession {
            ephemeralSession = nil
            activeSession = injectedSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 30
            let created = URLSession(configuration: config)
            ephemeralSession = created
            activeSession = created
        }
        defer {
            ephemeralSession?.finishTasksAndInvalidate()
        }

        let fetched: (Data, URLResponse)
        do {
            fetched = try await activeSession.data(for: request)
        } catch {
            throw UpdateCheckError.network(error.localizedDescription)
        }
        let (data, response) = fetched

        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.invalidResponse
        }

        switch http.statusCode {
        case 200:
            let payloads = try decode(data)
            let picked = try pickLatestMacOSReleaseWithPayload(from: payloads)
            // ETag 与精简后的目标平台单条发布体成对缓存：避免把 30 条数百 KB 全量 JSON 塞进 UserDefaults 常驻内存。
            if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                defaults.set(etag, forKey: CacheKey.etag)
            } else {
                defaults.removeObject(forKey: CacheKey.etag)
            }
            if let rawPayload = picked?.payload, let compact = try? JSONEncoder().encode([rawPayload]) {
                defaults.set(compact, forKey: CacheKey.body)
            } else if let empty = try? JSONEncoder().encode([GitHubRelease]()) {
                defaults.set(empty, forKey: CacheKey.body)
            } else {
                defaults.set(data, forKey: CacheKey.body)
            }
            guard let release = picked?.release else {
                return .noRelease
            }
            return result(
                from: release,
                currentVersion: currentVersion,
                currentBuild: currentBuild
            )

        case 304:
            // 与上次相同的 release 列表。缓存缺失或损坏时不能当成「无更新」，
            // 必须去掉条件重发一次（304 只可能出现在我们带了 ETag 的请求上）。
            guard let cached = defaults.data(forKey: CacheKey.body),
                  let payloads = try? decode(cached)
            else {
                defaults.removeObject(forKey: CacheKey.etag)
                defaults.removeObject(forKey: CacheKey.body)
                return try await fetch(
                    currentVersion: currentVersion,
                    currentBuild: currentBuild,
                    sendingConditionalRequest: false
                )
            }
            guard let release = try pickLatestMacOSRelease(from: payloads) else {
                return .noRelease
            }
            return result(
                from: release,
                currentVersion: currentVersion,
                currentBuild: currentBuild
            )

        case 404:
            return .noRelease

        case 403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0":
            throw UpdateCheckError.rateLimited(reset: Self.resetDate(from: http))

        default:
            throw UpdateCheckError.httpStatus(http.statusCode)
        }
    }

    // MARK: - 解码

    /// 优先按 `/releases` 数组解码，同时向后兼容单个 Release JSON 对象。
    private func decode(_ data: Data) throws -> [GitHubRelease] {
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([GitHubRelease].self, from: data) {
            return list
        }
        if let single = try? decoder.decode(GitHubRelease.self, from: data) {
            return [single]
        }
        throw UpdateCheckError.invalidResponse
    }

    /// 从 Release 列表中挑选版本号最高的正式 macOS 发布版本。
    ///
    /// - 过滤草稿与预发布版本；
    /// - 仅匹配 `macos-v*` 独立标签及历史合并发布的 `v*` 标签，严格跳过 `android-*`、`server-*` 等其他端；
    /// - 要求包含可安装的 macOS `.zip` 资产（避免误选纯服务端/安卓或空标签）；
    /// - 多条匹配时按语义版本与构建号选最高版本，防止补发旧分支热修遮挡最新版本。
    private func pickLatestMacOSRelease(from payloads: [GitHubRelease]) throws -> UpdateRelease? {
        try pickLatestMacOSReleaseWithPayload(from: payloads)?.release
    }

    private func pickLatestMacOSReleaseWithPayload(
        from payloads: [GitHubRelease]
    ) throws -> (release: UpdateRelease, payload: GitHubRelease)? {
        var best: (release: UpdateRelease, payload: GitHubRelease)?
        for payload in payloads {
            if payload.draft == true || payload.prerelease == true {
                continue
            }
            guard Self.isMacOSTag(payload.tagName) else {
                continue
            }
            guard Self.pickZip(from: payload.assets) != nil else {
                continue
            }
            guard let candidate = try? makeRelease(from: payload) else {
                continue
            }
            if let currentBest = best {
                if Self.isNewer(
                    releaseVersion: candidate.version,
                    releaseBuild: candidate.buildNumber,
                    currentVersion: currentBest.release.version,
                    currentBuild: currentBest.release.buildNumber
                ) {
                    best = (candidate, payload)
                }
            } else {
                best = (candidate, payload)
            }
        }
        return best
    }

    /// 判断 tag 是否属于 macOS 发布轨道（支持 `macos-v*` 与历史 `v*`，排除其他端前缀）。
    static func isMacOSTag(_ rawTag: String) -> Bool {
        let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("android-") || lower.hasPrefix("server-") || lower.hasPrefix("ios-") {
            return false
        }
        if lower.hasPrefix("macos-") {
            let remainder = String(trimmed.dropFirst("macos-".count))
            return AppVersion(remainder) != nil
        }
        return AppVersion(trimmed) != nil
    }

    /// 从 macOS 发布标签或标题解析语义版本号（自动剥离 `macos-` 前缀）。
    static func parseMacOSVersion(tagName: String, releaseName: String? = nil) -> AppVersion? {
        let trimmed = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("android-") || lower.hasPrefix("server-") || lower.hasPrefix("ios-") {
            return nil
        }
        if lower.hasPrefix("macos-") {
            let remainder = String(trimmed.dropFirst("macos-".count))
            if let version = AppVersion(remainder) {
                return version
            }
        }
        if let version = AppVersion(trimmed) {
            return version
        }
        if let releaseName {
            return AppVersion(releaseName)
        }
        return nil
    }

    private func makeRelease(from payload: GitHubRelease) throws -> UpdateRelease {
        // tag 是唯一权威来源；支持新规范 `macos-v1.2.3` 与历史 `v1.2.3`。
        guard let version = Self.parseMacOSVersion(tagName: payload.tagName, releaseName: payload.name) else {
            throw UpdateCheckError.unparsableVersion(payload.tagName)
        }
        let buildNumber = Self.extractBuildNumber(from: payload.tagName)
            ?? Self.extractBuildNumber(from: payload.name)

        let zipAsset = Self.pickZip(from: payload.assets)
        let checksumAsset = Self.pickChecksum(from: payload.assets)
        let title = (payload.name?.isEmpty == false ? payload.name : nil) ?? payload.tagName

        return UpdateRelease(
            version: version,
            buildNumber: buildNumber,
            tag: payload.tagName,
            title: title,
            notes: payload.body ?? "",
            pageURL: URL(string: payload.htmlURL) ?? Self.releasesPage,
            zipURL: zipAsset.flatMap { URL(string: $0.browserDownloadURL) },
            checksumURL: checksumAsset.flatMap { URL(string: $0.browserDownloadURL) },
            expectedSHA256: zipAsset.flatMap { $0.digest }.flatMap(Self.sha256Digest),
            size: zipAsset?.size ?? 0,
            publishedAt: payload.publishedAt.flatMap { Self.parseDate($0) }
        )
    }

    private func result(
        from release: UpdateRelease,
        currentVersion: AppVersion,
        currentBuild: Int?
    ) -> UpdateCheckResult {
        // 只有严格更高才算更新：支持语义版本相同时通过 build 号或构建后缀识别热修。
        guard Self.isNewer(
            releaseVersion: release.version,
            releaseBuild: release.buildNumber,
            currentVersion: currentVersion,
            currentBuild: currentBuild
        ) else {
            return .upToDate(current: currentVersion)
        }
        return .available(release)
    }

    /// 判断远端版本是否严格高于本地版本（支持同语义版本下比较构建号）。
    static func isNewer(
        releaseVersion: AppVersion,
        releaseBuild: Int?,
        currentVersion: AppVersion,
        currentBuild: Int?
    ) -> Bool {
        if releaseVersion != currentVersion {
            return releaseVersion > currentVersion
        }
        guard let releaseBuild, let currentBuild else {
            return false
        }
        return releaseBuild > currentBuild
    }

    /// 从 tag 或版本号字符串提取构建号（支持 `+42`、`+build.42`、`(42)` 等后缀写法）。
    static func extractBuildNumber(from raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 优先提取 `+build...` 构建元数据段中的正整数。
        if let plusIndex = trimmed.firstIndex(of: "+") {
            let suffix = trimmed[trimmed.index(after: plusIndex)...]
            if let value = trailingInteger(in: suffix) {
                return value
            }
        }
        // 兼容在标题或描述中附带 `build 42` 或 `(42)` 的格式。
        let pattern = #"(?:\(\s*|\bbuild[\s.:_-]*)(\d+)\b"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed),
           let value = Int(trimmed[range]) {
            return value
        }
        return nil
    }

    private static func trailingInteger(in text: Substring) -> Int? {
        let components = text.split(whereSeparator: { !$0.isNumber })
        guard let last = components.last, let value = Int(last) else { return nil }
        return value
    }

    // MARK: - 字段选择

    /// 优先选名字里带 anShot 的 zip，其次任意 zip。
    ///
    /// 发布页可能同时挂调试符号包（`*.dSYM.zip`）：把符号包当安装包下载，
    /// 后面所有校验都会失败，而且失败信息指向「解压/签名」而不是「选错了资产」。
    private static func pickZip(from assets: [GitHubAsset]) -> GitHubAsset? {
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        guard !zips.isEmpty else { return nil }
        let installable = zips.filter {
            let name = $0.name.lowercased()
            return !name.contains("dsym") && !name.contains("symbols")
        }
        let pool = installable.isEmpty ? zips : installable
        return pool.first { $0.name.lowercased().contains("anshot") } ?? pool.first
    }

    private static func pickChecksum(from assets: [GitHubAsset]) -> GitHubAsset? {
        assets.first { asset in
            let name = asset.name.uppercased()
            return !name.hasSuffix(".ZIP") && (name.contains("SHA256") || name.contains("CHECKSUM"))
        }
    }

    /// 解析 GitHub 的 `digest` 字段（形如 `sha256:abc…`）。
    ///
    /// 校验和只在能确认是 64 位十六进制时才采用：把一个格式不对的值
    /// 拿去比较只会得到「校验失败」，让用户误以为下载被篡改。
    private static func sha256Digest(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard lower.hasPrefix("sha256:") else { return nil }
        let value = String(lower.dropFirst("sha256:".count))
        guard isSHA256Hex(value) else { return nil }
        return value
    }

    static func isSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        // GitHub 的格式是 ISO8601；不同卡片偶尔带小数秒，两种都试。
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }

    private static func resetDate(from response: HTTPURLResponse) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
              let seconds = TimeInterval(raw)
        else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }
}

// MARK: - GitHub JSON

/// GitHub Release 响应模型。只声明用得到的字段：
/// 多声明一个字段就多一处「上游改名即解码失败」的风险。
private struct GitHubRelease: Codable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let publishedAt: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case draft
        case prerelease
        case assets
    }
}

private struct GitHubAsset: Codable {
    let name: String
    let size: Int?
    let browserDownloadURL: String
    /// GitHub 自 2024 起提供的资产摘要；老资产为 null。
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadURL = "browser_download_url"
        case digest
    }
}
