//
//  ToolbarCustomization.swift
//  AnShotCore
//
//  多场景工具栏深度自定义持久化模型。
//
//  ── 为什么放在 Core 而不是 UI ────────────────────────────────
//
//  工具栏配置是用户资产：要能 JSON 持久化、跨版本迁移、被单元测试穷举验证。
//  把它写进视图控制器，既没法测，也会让「截图 / 录屏 / 贴图」三套工具栏
//  各自演化出不一致的字段。因此这里只定义**纯数据模型 + 规范化算法**，
//  真正的拖拽/菜单交互由 Wave 2 的 UI 层负责。
//
//  ── 设计要点 ────────────────────────────────────────────────
//
//  - 槽位用 `ToolbarSlot` 有序数组表达，分割线可自由插删；
//  - 隐藏集合与默认属性覆盖按工具标识（字符串）索引，不依赖 UI 枚举，
//    因此新增工具时旧配置依然可解码；
//  - `normalized(against:)` 是**幂等**的：去重、过滤未知工具、补齐新增工具、
//    清掉首尾/连续分割线——界面每次读取配置都先跑一遍即可自愈；
//  - 所有解码对缺失字段容错，旧版本 JSON 可直接读。
//

import Foundation

// MARK: - 槽位

/// 工具栏槽位：普通工具或分割线。
public enum ToolbarSlot: Hashable, Codable, Equatable, Sendable {
    /// 自由插删的分割线。
    case separator

    /// 普通工具标识（如 `"rectangle"`、`"mosaic"`）。
    case tool(String)

    /// 槽位对应的工具标识；分割线返回 `nil`。
    public var toolIdentifier: String? {
        if case let .tool(identifier) = self {
            return identifier
        }
        return nil
    }

    /// 是否为分割线。
    public var isSeparator: Bool {
        self == .separator
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case tool
        case separator
        case kind
        case id
    }

    /// 兼容三种历史/手写格式：
    /// - `{"tool": "rectangle"}` / `{"separator": {}}`（当前格式）；
    /// - `"rectangle"` / `"separator"` / `"|"`（简写）；
    /// - `{"kind": "tool", "id": "rectangle"}`（早期草案）。
    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let text = try? single.decode(String.self) {
            if text == "separator" || text == "|" {
                self = .separator
            } else {
                self = .tool(text)
            }
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let kind = try container.decodeIfPresent(String.self, forKey: .kind) {
            switch kind {
            case "separator":
                self = .separator
                return
            case "tool":
                let identifier = try container.decodeIfPresent(String.self, forKey: .id)
                    ?? container.decodeIfPresent(String.self, forKey: .tool)
                if let identifier {
                    self = .tool(identifier)
                    return
                }
            default:
                break
            }
        }

        if let identifier = try container.decodeIfPresent(String.self, forKey: .tool) {
            self = .tool(identifier)
            return
        }
        if container.contains(.separator) {
            self = .separator
            return
        }

        throw DecodingError.dataCorruptedError(
            forKey: .tool,
            in: container,
            debugDescription: "工具栏槽位既不是工具标识也不是分割线"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .separator:
            try container.encode([String: String](), forKey: .separator)
        case let .tool(identifier):
            try container.encode(identifier, forKey: .tool)
        }
    }
}

// MARK: - 工具默认属性

/// 单个工具的初始默认属性覆盖。
///
/// 所有字段都可选：`nil` 表示「沿用应用内置默认值」。
/// 刻意保持扁平、轻量，避免为每个工具维护一套独立结构。
public struct ToolbarToolDefaults: Codable, Equatable, Sendable {
    /// 默认描边/主色。
    public var color: RGBAColor?

    /// 默认填充色。
    public var fillColor: RGBAColor?

    /// 默认线宽（像素）。
    public var lineWidth: Double?

    /// 默认字号（像素）。
    public var fontSize: Double?

    /// 默认马赛克强度（块边长或模糊半径，像素）。
    public var mosaicIntensity: Double?

    /// 默认不透明度（`0...1`）。
    public var opacity: Double?

    public init(
        color: RGBAColor? = nil,
        fillColor: RGBAColor? = nil,
        lineWidth: Double? = nil,
        fontSize: Double? = nil,
        mosaicIntensity: Double? = nil,
        opacity: Double? = nil
    ) {
        self.color = color
        self.fillColor = fillColor
        self.lineWidth = lineWidth
        self.fontSize = fontSize
        self.mosaicIntensity = mosaicIntensity
        self.opacity = opacity
    }

    /// 是否没有任何覆盖项（规范化时会剔除，避免 JSON 里堆空对象）。
    public var isEmpty: Bool {
        color == nil
            && fillColor == nil
            && lineWidth == nil
            && fontSize == nil
            && mosaicIntensity == nil
            && opacity == nil
    }

    private enum CodingKeys: String, CodingKey {
        case color
        case fillColor
        case lineWidth
        case fontSize
        case mosaicIntensity
        case opacity
    }

    /// 容错解码：任何缺失字段都按「无覆盖」处理。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        color = try container.decodeIfPresent(RGBAColor.self, forKey: .color)
        fillColor = try container.decodeIfPresent(RGBAColor.self, forKey: .fillColor)
        lineWidth = try container.decodeIfPresent(Double.self, forKey: .lineWidth)
        fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize)
        mosaicIntensity = try container.decodeIfPresent(Double.self, forKey: .mosaicIntensity)
        opacity = try container.decodeIfPresent(Double.self, forKey: .opacity)
    }
}

// MARK: - 单场景配置

/// 单个场景的工具栏自定义配置。
public struct ToolbarCustomizationProfile: Codable, Equatable, Sendable {

    /// 有序槽位列表（工具标识 + 分割线）。
    public var slots: [ToolbarSlot]

    /// 隐藏的工具标识集合。
    public var hiddenTools: Set<String>

    /// 每个工具的初始默认属性覆盖，键为工具标识。
    public var toolDefaults: [String: ToolbarToolDefaults]

    public init(
        slots: [ToolbarSlot] = [],
        hiddenTools: Set<String> = [],
        toolDefaults: [String: ToolbarToolDefaults] = [:]
    ) {
        self.slots = slots
        self.hiddenTools = hiddenTools
        self.toolDefaults = toolDefaults
    }

    // MARK: 查询

    /// 工具是否被隐藏。
    public func isHidden(_ toolIdentifier: String) -> Bool {
        hiddenTools.contains(toolIdentifier)
    }

    /// 取某个工具的默认属性覆盖。
    public func defaults(for toolIdentifier: String) -> ToolbarToolDefaults? {
        toolDefaults[toolIdentifier]
    }

    /// 槽位中按顺序排列的可见工具标识（跳过分割线与隐藏项）。
    public var visibleToolIdentifiers: [String] {
        slots.compactMap { slot in
            guard let identifier = slot.toolIdentifier,
                  !hiddenTools.contains(identifier) else {
                return nil
            }
            return identifier
        }
    }

    // MARK: 规范化

    /// 针对当前已知工具清单做幂等规范化。
    ///
    /// 规则（顺序固定，保证幂等）：
    /// 1. 过滤不在 `allKnownTools` 中的工具槽位（未知工具无法显示）；
    /// 2. 同一工具只保留第一次出现的位置（去重）；
    /// 3. 去掉开头分割线、连续分割线与结尾分割线；
    /// 4. 把 `allKnownTools` 中尚未出现在槽位里的**新增工具**按清单顺序补到末尾；
    /// 5. 隐藏集合与默认属性只保留已知工具，并剔除全空的默认覆盖。
    ///
    /// - Parameter allKnownTools: 当前版本支持的全部工具标识（有序）。
    public func normalized(against allKnownTools: [String]) -> ToolbarCustomizationProfile {
        var knownOrder: [String] = []
        var knownSet = Set<String>()
        knownOrder.reserveCapacity(allKnownTools.count)
        knownSet.reserveCapacity(allKnownTools.count)
        for identifier in allKnownTools where !identifier.isEmpty {
            if knownSet.insert(identifier).inserted {
                knownOrder.append(identifier)
            }
        }
        guard !knownSet.isEmpty else {
            return ToolbarCustomizationProfile()
        }

        var normalizedSlots: [ToolbarSlot] = []
        normalizedSlots.reserveCapacity(slots.count + knownOrder.count)
        var seenTools = Set<String>()

        for slot in slots {
            switch slot {
            case .separator:
                // 首部分割线无意义；连续分割线只保留一条。
                guard !normalizedSlots.isEmpty else { continue }
                if normalizedSlots.last?.isSeparator == true { continue }
                normalizedSlots.append(.separator)
            case let .tool(identifier):
                guard knownSet.contains(identifier),
                      seenTools.insert(identifier).inserted else {
                    continue
                }
                normalizedSlots.append(.tool(identifier))
            }
        }

        // 去掉尾部分割线（它后面已没有工具）。
        while let last = normalizedSlots.last, last.isSeparator {
            normalizedSlots.removeLast()
        }

        // 补齐新增工具：保持调用方给定的清单顺序。
        for identifier in knownOrder where !seenTools.contains(identifier) {
            normalizedSlots.append(.tool(identifier))
            seenTools.insert(identifier)
        }

        let normalizedHidden = hiddenTools.intersection(knownSet)
        var normalizedDefaults: [String: ToolbarToolDefaults] = [:]
        normalizedDefaults.reserveCapacity(toolDefaults.count)
        for (identifier, value) in toolDefaults
        where knownSet.contains(identifier) && !value.isEmpty {
            normalizedDefaults[identifier] = value
        }

        return ToolbarCustomizationProfile(
            slots: normalizedSlots,
            hiddenTools: normalizedHidden,
            toolDefaults: normalizedDefaults
        )
    }

    /// 生成「全部工具按给定顺序显示、无隐藏、无覆盖」的默认配置。
    public static func defaultProfile(for allKnownTools: [String]) -> ToolbarCustomizationProfile {
        var seen = Set<String>()
        var slots: [ToolbarSlot] = []
        slots.reserveCapacity(allKnownTools.count)
        for identifier in allKnownTools where !identifier.isEmpty {
            if seen.insert(identifier).inserted {
                slots.append(.tool(identifier))
            }
        }
        return ToolbarCustomizationProfile(slots: slots)
    }

    /// 就地恢复默认配置（保留调用方工具清单顺序）。
    public mutating func restoreDefaults(against allKnownTools: [String]) {
        self = Self.defaultProfile(for: allKnownTools)
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case slots
        case hiddenTools
        case toolDefaults
    }

    /// 容错解码：缺失字段按空值处理，旧版本配置可直接读取。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slots = try container.decodeIfPresent([ToolbarSlot].self, forKey: .slots) ?? []
        hiddenTools = try container.decodeIfPresent(Set<String>.self, forKey: .hiddenTools) ?? []
        toolDefaults = try container.decodeIfPresent(
            [String: ToolbarToolDefaults].self,
            forKey: .toolDefaults
        ) ?? [:]
    }
}

// MARK: - 多场景集合

/// 工具栏所属场景。
public enum ToolbarSceneKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// 截图编辑。
    case screenshot

    /// 录屏。
    case recording

    /// 贴图 / 悬浮窗。
    case pin
}

/// 多场景工具栏配置集合。
///
/// 每个场景一份独立的 `ToolbarCustomizationProfile`，整体作为一个 JSON 对象持久化：
/// `{"screenshot": {...}, "recording": {...}, "pin": {...}}`。
public struct ToolbarCustomizationSuite: Codable, Equatable, Sendable {

    /// 场景 → 配置。
    public var profiles: [ToolbarSceneKind: ToolbarCustomizationProfile]

    public init(profiles: [ToolbarSceneKind: ToolbarCustomizationProfile] = [:]) {
        self.profiles = profiles
    }

    /// 取某场景配置。
    public func profile(for scene: ToolbarSceneKind) -> ToolbarCustomizationProfile? {
        profiles[scene]
    }

    /// 设置某场景配置。
    public mutating func setProfile(
        _ profile: ToolbarCustomizationProfile,
        for scene: ToolbarSceneKind
    ) {
        profiles[scene] = profile
    }

    /// 移除某场景配置。
    public mutating func removeProfile(for scene: ToolbarSceneKind) {
        profiles.removeValue(forKey: scene)
    }

    public subscript(scene: ToolbarSceneKind) -> ToolbarCustomizationProfile? {
        get { profiles[scene] }
        set { profiles[scene] = newValue }
    }

    /// 逐场景规范化。
    ///
    /// - 对 `allKnownTools` 中列出的场景：缺失配置补默认值，已有配置跑规范化；
    /// - 未列出的场景：保留原配置不动（调用方暂不关心该场景）。
    public func normalized(
        against allKnownTools: [ToolbarSceneKind: [String]]
    ) -> ToolbarCustomizationSuite {
        var result: [ToolbarSceneKind: ToolbarCustomizationProfile] = [:]
        for scene in ToolbarSceneKind.allCases {
            if let knownTools = allKnownTools[scene] {
                let base = profiles[scene] ?? .defaultProfile(for: knownTools)
                result[scene] = base.normalized(against: knownTools)
            } else if let existing = profiles[scene] {
                result[scene] = existing
            }
        }
        return ToolbarCustomizationSuite(profiles: result)
    }

    /// 就地恢复所有已知场景的默认配置。
    public mutating func restoreDefaults(
        against allKnownTools: [ToolbarSceneKind: [String]]
    ) {
        var result: [ToolbarSceneKind: ToolbarCustomizationProfile] = [:]
        for (scene, knownTools) in allKnownTools {
            result[scene] = .defaultProfile(for: knownTools)
        }
        profiles = result
    }

    // MARK: Codable

    /// 用场景 rawValue 作为 JSON 键，避免字典被编码成键值交错数组。
    private struct SceneKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            intValue = nil
        }

        init?(intValue: Int) {
            stringValue = String(intValue)
            self.intValue = intValue
        }

        init(_ scene: ToolbarSceneKind) {
            stringValue = scene.rawValue
            intValue = nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SceneKey.self)
        var decoded: [ToolbarSceneKind: ToolbarCustomizationProfile] = [:]
        for key in container.allKeys {
            guard let scene = ToolbarSceneKind(rawValue: key.stringValue) else {
                continue
            }
            decoded[scene] = try container.decode(
                ToolbarCustomizationProfile.self,
                forKey: key
            )
        }
        profiles = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: SceneKey.self)
        for (scene, profile) in profiles {
            try container.encode(profile, forKey: SceneKey(scene))
        }
    }
}
