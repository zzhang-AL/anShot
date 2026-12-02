//
//  ToolbarCustomizationStore.swift
//  AnShotUI
//
//  多场景工具栏深度自定义的持久化与桥接层。
//
//  ── 职责 ────────────────────────────────────────────────────
//
//  AnShotCore 的 `ToolbarCustomizationSuite` 只定义**纯数据模型 + 规范化算法**：
//  它不知道用户偏好存在哪、什么时候通知界面刷新、如何与旧版
//  `AppSettings.toolbarHiddenSlots` 共存。本文件补齐这三件事：
//
//  - JSON 持久化：整套三场景配置作为一个 `Data` 写入独立 key，
//    坏数据回退默认值而不是让设置页崩溃；
//  - 变更通知：`didChangeNotification` 让覆盖层工具栏与设置页实时联动；
//  - 旧集合桥接：`legacyHiddenSlots(for:)` / `setLegacyHiddenSlots(_:for:)`
//    把旧版“按槽位显隐”的语义映射到 `hiddenTools`，旧设置读写路径无需改动；
//  - 工具默认属性：读取 `ToolbarToolDefaults` 并可直接应用到编辑器样式。
//
//  ── 为什么是单例 + 可注入 ───────────────────────────────────
//
//  设置页与每个覆盖层会话必须读到同一份配置，所以默认 `shared`；
//  单元测试需要独立 suite 与独立通知中心，否则测试之间会互相污染，
//  因此初始化器同时接受 `UserDefaults` 与 `NotificationCenter` 注入。
//

import AnShotCore
import Foundation

/// 工具栏自定义配置存储（多场景）。
@MainActor
final class ToolbarCustomizationStore {

    // MARK: - 单例与通知

    /// 全局共享实例（覆盖层与设置页都读它）。
    static let shared = ToolbarCustomizationStore()

    /// 任一场景配置变更后发送。
    ///
    /// `object` 为发生变更的存储实例；`userInfo[sceneKey]` 为场景 rawValue。
    /// 监听方应回到主线程刷新工具栏布局（本通知本就在主线程同步发送）。
    nonisolated static let didChangeNotification = Notification.Name("AnShotToolbarCustomizationDidChange")

    /// 通知 userInfo 中场景键（nonisolated：供任意线程的观察闭包读取）。
    nonisolated static let sceneUserInfoKey = "scene"

    // MARK: - 持久化键

    /// 整套配置的 JSON 数据键（与 `AppSettings.settings.*` 完全隔离）。
    private static let suiteDefaultsKey = "toolbar.customizationSuite.v1"

    /// 旧版 `AppSettings.toolbarHiddenSlots` 的 UserDefaults 键。
    ///
    /// 只读迁移：让已隐藏的动作槽位在首次启用新配置时继续生效；
    /// 写入仍由 `AppSettings` 负责，避免两套存储互相覆盖。
    private static let legacyHiddenSlotsKey = "settings.toolbarHiddenSlots"

    // MARK: - 状态

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter

    /// 内存中的权威配置；所有读取都在此基础上规范化。
    private(set) var suite: ToolbarCustomizationSuite

    // MARK: - 初始化

    /// - Parameters:
    ///   - defaults: 偏好存储；测试传入独立 suite，避免污染真实配置。
    ///   - notificationCenter: 通知中心；测试可传独立实例观察变更。
    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        var loaded = Self.loadSuite(from: defaults)
        let migrated = Self.migratingLegacyHiddenSlotsIfNeeded(
            into: loaded,
            defaults: defaults
        )
        loaded = migrated.suite
        self.suite = loaded
        if migrated.didMigrate {
            Self.persist(loaded, to: defaults)
        }
    }

    // MARK: - 场景配置读写（设置页标准入口）

    /// 读取某场景的配置。
    ///
    /// 返回**已规范化**的值：去重、剔除未知工具、补齐当前版本新增工具、
    /// 剔除首尾/连续分割线；旧隐藏集合桥接的动作槽位会保留在 `hiddenTools`。
    func profile(for scene: ToolbarSceneKind) -> ToolbarCustomizationProfile {
        let raw = suite.profile(for: scene)
            ?? ToolbarCustomizationProfile.defaultProfile(
                for: Self.knownToolIdentifiers(for: scene)
            )
        return normalizedProfile(raw, for: scene)
    }

    /// 写入某场景配置并立即持久化、发送变更通知。
    func updateProfile(
        _ profile: ToolbarCustomizationProfile,
        for scene: ToolbarSceneKind
    ) {
        var updated = suite
        updated.setProfile(normalizedProfile(profile, for: scene), for: scene)
        suite = updated
        Self.persist(updated, to: defaults)
        notificationCenter.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: [Self.sceneUserInfoKey: scene.rawValue]
        )
    }

    /// 恢复某场景的默认配置（默认顺序 + 无隐藏 + 无默认属性覆盖）。
    func resetToDefault(for scene: ToolbarSceneKind) {
        let known = Self.knownToolIdentifiers(for: scene)
        updateProfile(.defaultProfile(for: known), for: scene)
    }

    /// 恢复全部场景的默认配置（保留未知场景数据）。
    func resetAllToDefault() {
        let known: [ToolbarSceneKind: [String]] = Dictionary(
            uniqueKeysWithValues: ToolbarSceneKind.allCases.map {
                ($0, Self.knownToolIdentifiers(for: $0))
            }
        )
        var updated = suite
        updated.restoreDefaults(against: known)
        suite = updated
        Self.persist(updated, to: defaults)
        notificationCenter.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: nil
        )
    }

    // MARK: - 旧隐藏集合桥接

    /// 旧版 `toolbarHiddenSlots` 语义下当前隐藏的动作槽位。
    func legacyHiddenSlots(for scene: ToolbarSceneKind) -> Set<String> {
        profile(for: scene).hiddenTools.intersection(Self.bridgeableSlotIdentifiers)
    }

    /// 用旧版隐藏集合**替换**动作槽位的隐藏状态（工具自身隐藏不受影响）。
    ///
    /// 设置页从 `AppSettings.toolbarHiddenSlots` 迁移时调用一次即可；
    /// 之后旧接口继续写 `AppSettings`、新接口写本存储，两者通过
    /// `AnnotationToolbarLayout` 的隐藏并集同时生效。
    func setLegacyHiddenSlots(
        _ slots: Set<String>,
        for scene: ToolbarSceneKind
    ) {
        var updated = profile(for: scene)
        updated.hiddenTools.subtract(Self.bridgeableSlotIdentifiers)
        updated.hiddenTools.formUnion(slots.intersection(Self.bridgeableSlotIdentifiers))
        updateProfile(updated, for: scene)
    }

    /// 把旧集合**合并**进当前隐藏状态（只增不减，适合一次性迁移）。
    func mergeLegacyHiddenSlots(
        _ slots: Set<String>,
        for scene: ToolbarSceneKind
    ) {
        var updated = profile(for: scene)
        updated.hiddenTools.formUnion(slots.intersection(Self.bridgeableSlotIdentifiers))
        updateProfile(updated, for: scene)
    }

    // MARK: - 工具初始默认属性

    /// 读取某个工具的初始默认属性覆盖；没有配置时为 `nil`。
    func toolDefaults(
        for toolIdentifier: String,
        scene: ToolbarSceneKind = .screenshot
    ) -> ToolbarToolDefaults? {
        profile(for: scene).defaults(for: toolIdentifier)
    }

    /// 写入/清除某个工具的初始默认属性覆盖。
    ///
    /// 传 `nil` 或全空值等价于清除（规范化会剔除全空对象）。
    func setToolDefaults(
        _ defaults: ToolbarToolDefaults?,
        for toolIdentifier: String,
        scene: ToolbarSceneKind = .screenshot
    ) {
        var updated = profile(for: scene)
        if let defaults, !defaults.isEmpty {
            updated.toolDefaults[toolIdentifier] = defaults
        } else {
            updated.toolDefaults.removeValue(forKey: toolIdentifier)
        }
        updateProfile(updated, for: scene)
    }

    /// 直接把某工具的用户预设初始属性应用到编辑器当前样式。
    ///
    /// - Returns: 是否真的存在默认属性覆盖并完成应用。
    ///
    /// 覆盖层的“首次切换到某工具”路径调用它；应用是**一次性样式赋值**，
    /// 不会逐个字段触发多轮通知，也不会修改已选中的标注。
    @discardableResult
    func applyToolDefaults(
        for tool: AnnotationTool,
        to editor: AnnotationEditorState,
        scene: ToolbarSceneKind = .screenshot
    ) -> Bool {
        guard let defaults = profile(for: scene).defaults(for: tool.rawValue),
              !defaults.isEmpty else {
            return false
        }
        editor.style = EditorStyleStore.mergedStyle(
            editor.style,
            applying: defaults,
            for: tool
        )
        return true
    }

    // MARK: - 已知槽位清单

    /// 某场景可出现在主栏工具区的全部工具标识（有序，用于规范化补齐）。
    ///
    /// 三个场景目前共用同一套标注工具；未来录屏/贴图工具栏若引入专属工具，
    /// 只需在这里按场景分支即可，旧配置仍可无损解码。
    static func knownToolIdentifiers(for scene: ToolbarSceneKind) -> [String] {
        _ = scene
        return AnnotationToolbarLayout.defaultToolSlotIdentifiers
    }

    /// 可与 `hiddenTools` 互相映射的旧版动作槽位标识。
    static var bridgeableSlotIdentifiers: Set<String> {
        AnnotationToolbarLayout.actionSlotIdentifiers
    }

    // MARK: - 规范化

    /// 槽位/默认属性按工具清单规范化，动作槽位的隐藏标识原样保留。
    private func normalizedProfile(
        _ profile: ToolbarCustomizationProfile,
        for scene: ToolbarSceneKind
    ) -> ToolbarCustomizationProfile {
        let known = Self.knownToolIdentifiers(for: scene)
        let normalized = profile.normalized(against: known)
        var hidden = normalized.hiddenTools
        hidden.formUnion(profile.hiddenTools.intersection(Self.bridgeableSlotIdentifiers))
        return ToolbarCustomizationProfile(
            slots: normalized.slots,
            hiddenTools: hidden,
            toolDefaults: normalized.toolDefaults
        )
    }

    // MARK: - 持久化

    /// 读取整套配置；缺数据或 JSON 损坏时回退空配置（各场景读时再补默认值）。
    private static func loadSuite(from defaults: UserDefaults) -> ToolbarCustomizationSuite {
        guard let data = defaults.data(forKey: suiteDefaultsKey),
              let suite = try? JSONDecoder().decode(ToolbarCustomizationSuite.self, from: data) else {
            return ToolbarCustomizationSuite()
        }
        return suite
    }

    private static func persist(_ suite: ToolbarCustomizationSuite, to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(suite) else {
            // 编码失败保留旧数据：与 `EditorStyleStore.save` 同一策略，
            // 一份可读的旧配置比被抹成默认值更容易向用户解释。
            return
        }
        defaults.set(data, forKey: suiteDefaultsKey)
    }

    /// 首次启用新存储时，把旧版隐藏集合迁入截图场景。
    ///
    /// 只在截图场景**没有**任何配置时执行：一旦用户开始使用新配置，
    /// 旧 key 可能只是 `AppSettings` 的正常运行数据，不应反复合并覆盖。
    private static func migratingLegacyHiddenSlotsIfNeeded(
        into suite: ToolbarCustomizationSuite,
        defaults: UserDefaults
    ) -> (suite: ToolbarCustomizationSuite, didMigrate: Bool) {
        guard suite.profile(for: .screenshot) == nil else {
            return (suite, false)
        }
        let legacy = Set(defaults.stringArray(forKey: legacyHiddenSlotsKey) ?? [])
        let bridgeable = legacy.intersection(bridgeableSlotIdentifiers)
        guard !bridgeable.isEmpty else {
            return (suite, false)
        }
        var migrated = suite
        var profile = ToolbarCustomizationProfile.defaultProfile(
            for: knownToolIdentifiers(for: .screenshot)
        )
        profile.hiddenTools = bridgeable
        migrated.setProfile(profile, for: .screenshot)
        return (migrated, true)
    }
}
