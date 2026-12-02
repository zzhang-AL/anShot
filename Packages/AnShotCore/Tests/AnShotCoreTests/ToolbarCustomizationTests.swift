//
//  ToolbarCustomizationTests.swift
//  AnShotCoreTests
//
//  工具栏槽位规范化、默认值、容错解码与多场景持久化验证。
//

import Foundation
import Testing

@testable import AnShotCore

@Suite("工具栏深度自定义模型")
struct ToolbarCustomizationTests {

    private let allKnownTools = ["rectangle", "arrow", "text", "mosaic"]

    // MARK: - 默认配置

    @Test("默认配置按工具清单顺序全量显示，无隐藏、无覆盖")
    func defaultProfile() {
        let profile = ToolbarCustomizationProfile.defaultProfile(for: allKnownTools)
        #expect(profile.slots == allKnownTools.map { .tool($0) })
        #expect(profile.hiddenTools.isEmpty)
        #expect(profile.toolDefaults.isEmpty)
        #expect(profile.visibleToolIdentifiers == allKnownTools)
    }

    @Test("恢复默认会清除隐藏与属性覆盖")
    func restoreDefaults() {
        var profile = ToolbarCustomizationProfile(
            slots: [.tool("text"), .separator],
            hiddenTools: ["arrow"],
            toolDefaults: ["text": ToolbarToolDefaults(fontSize: 40)]
        )
        profile.restoreDefaults(against: allKnownTools)
        #expect(profile == .defaultProfile(for: allKnownTools))
    }

    // MARK: - 规范化

    @Test("规范化：去重、过滤未知、补新增、清理首尾与连续分割线")
    func normalization() {
        let profile = ToolbarCustomizationProfile(
            slots: [
                .separator,
                .tool("rectangle"),
                .tool("rectangle"),
                .separator,
                .separator,
                .tool("unknown"),
                .separator,
                .tool("text"),
                .separator,
            ],
            hiddenTools: ["unknown", "arrow"],
            toolDefaults: [
                "unknown": ToolbarToolDefaults(color: red),
                "rectangle": ToolbarToolDefaults(),
                "arrow": ToolbarToolDefaults(color: blueColor, lineWidth: 4),
            ]
        )

        let normalized = profile.normalized(against: allKnownTools)

        #expect(normalized.slots == [
            .tool("rectangle"),
            .separator,
            .tool("text"),
            .tool("arrow"),
            .tool("mosaic"),
        ])
        #expect(normalized.hiddenTools == ["arrow"])
        #expect(normalized.toolDefaults.keys.sorted() == ["arrow"])
        #expect(normalized.toolDefaults["arrow"]?.color == blueColor)
        #expect(normalized.toolDefaults["arrow"]?.lineWidth == 4)
        #expect(normalized.visibleToolIdentifiers == ["rectangle", "text", "mosaic"])
    }

    @Test("规范化是幂等的")
    func normalizationIsIdempotent() {
        let profiles = [
            ToolbarCustomizationProfile(),
            ToolbarCustomizationProfile(
                slots: [.separator, .tool("mosaic"), .tool("mosaic"), .separator]
            ),
            ToolbarCustomizationProfile(
                slots: [.tool("text"), .separator, .tool("bogus")],
                hiddenTools: ["text", "bogus"],
                toolDefaults: ["bogus": ToolbarToolDefaults(opacity: 0.5)]
            ),
            ToolbarCustomizationProfile(
                slots: [.tool("bogus")],
                hiddenTools: ["bogus"]
            ),
        ]

        for profile in profiles {
            let once = profile.normalized(against: allKnownTools)
            let twice = once.normalized(against: allKnownTools)
            #expect(once == twice, "规范化必须幂等：\(profile.slots)")
        }
    }

    @Test("空工具清单规范化后得到空配置")
    func normalizationWithEmptyKnownTools() {
        let profile = ToolbarCustomizationProfile(
            slots: [.tool("rectangle"), .separator],
            hiddenTools: ["rectangle"],
            toolDefaults: ["rectangle": ToolbarToolDefaults(lineWidth: 2)]
        )
        #expect(profile.normalized(against: []) == ToolbarCustomizationProfile())
    }

    @Test("隐藏集合与默认值查询")
    func queries() {
        let profile = ToolbarCustomizationProfile(
            slots: [.tool("rectangle"), .separator, .tool("text")],
            hiddenTools: ["text"],
            toolDefaults: ["text": ToolbarToolDefaults(fontSize: 28)]
        )
        #expect(profile.isHidden("text"))
        #expect(!profile.isHidden("rectangle"))
        #expect(profile.defaults(for: "text")?.fontSize == 28)
        #expect(profile.defaults(for: "rectangle") == nil)
        #expect(profile.visibleToolIdentifiers == ["rectangle"])
        #expect(ToolbarSlot.tool("rectangle").toolIdentifier == "rectangle")
        #expect(ToolbarSlot.separator.toolIdentifier == nil)
        #expect(ToolbarSlot.separator.isSeparator)
        #expect(!ToolbarSlot.tool("x").isSeparator)
    }

    // MARK: - Codable

    @Test("配置 JSON 往返完全相等")
    func profileJSONRoundTrip() throws {
        let original = ToolbarCustomizationProfile(
            slots: [.tool("rectangle"), .separator, .tool("text")],
            hiddenTools: ["mosaic"],
            toolDefaults: [
                "rectangle": ToolbarToolDefaults(
                    color: red,
                    fillColor: RGBAColor(r: 0.2, g: 0.4, b: 0.6, a: 1),
                    lineWidth: 3.5,
                    opacity: 0.8
                ),
            ]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ToolbarCustomizationProfile.self, from: data)
        #expect(decoded == original)
    }

    @Test("缺失字段的旧 JSON 可容错解码")
    func tolerantProfileDecoding() throws {
        let json = Data(#"""
        {"slots":[{"tool":"rectangle"},"separator"],"hiddenTools":["text"]}
        """#.utf8)
        let profile = try JSONDecoder().decode(ToolbarCustomizationProfile.self, from: json)
        #expect(profile.slots == [.tool("rectangle"), .separator])
        #expect(profile.hiddenTools == ["text"])
        #expect(profile.toolDefaults.isEmpty)

        let empty = try JSONDecoder().decode(
            ToolbarCustomizationProfile.self,
            from: Data("{}".utf8)
        )
        #expect(empty == ToolbarCustomizationProfile())
    }

    @Test("槽位兼容字符串简写、对象格式与 kind/id 草案格式")
    func tolerantSlotDecoding() throws {
        let arrayJSON = Data(#"["rectangle","separator","|","arrow"]"#.utf8)
        let decodedArray = try JSONDecoder().decode([ToolbarSlot].self, from: arrayJSON)
        #expect(decodedArray == [.tool("rectangle"), .separator, .separator, .tool("arrow")])

        let separatorObject = try JSONDecoder().decode(
            ToolbarSlot.self,
            from: Data(#"{"separator":{}}"#.utf8)
        )
        #expect(separatorObject == .separator)

        let kindID = try JSONDecoder().decode(
            ToolbarSlot.self,
            from: Data(#"{"kind":"tool","id":"pencil"}"#.utf8)
        )
        #expect(kindID == .tool("pencil"))

        // 编码后再解码保持稳定。
        let encoded = try JSONEncoder().encode(ToolbarSlot.tool("mosaic"))
        #expect(try JSONDecoder().decode(ToolbarSlot.self, from: encoded) == .tool("mosaic"))
        let encodedSeparator = try JSONEncoder().encode(ToolbarSlot.separator)
        #expect(try JSONDecoder().decode(ToolbarSlot.self, from: encodedSeparator) == .separator)
    }

    @Test("属性覆盖缺失字段按无覆盖解码")
    func tolerantDefaultsDecoding() throws {
        let defaults = try JSONDecoder().decode(
            ToolbarToolDefaults.self,
            from: Data(#"{"lineWidth":5}"#.utf8)
        )
        #expect(defaults.lineWidth == 5)
        #expect(defaults.color == nil)
        #expect(defaults.fontSize == nil)
        #expect(!defaults.isEmpty)

        #expect(ToolbarToolDefaults().isEmpty)
    }

    // MARK: - 多场景

    @Test("多场景集合 JSON 以场景名作键，往返相等")
    func suiteJSONRoundTrip() throws {
        let suite = ToolbarCustomizationSuite(profiles: [
            .screenshot: ToolbarCustomizationProfile(
                slots: [.tool("rectangle"), .separator, .tool("text")],
                hiddenTools: ["mosaic"]
            ),
            .recording: .defaultProfile(for: ["cursor", "highlight"]),
        ])

        let data = try JSONEncoder().encode(suite)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"screenshot\""))
        #expect(text.contains("\"recording\""))

        let decoded = try JSONDecoder().decode(ToolbarCustomizationSuite.self, from: data)
        #expect(decoded == suite)
    }

    @Test("多场景规范化：补齐缺失场景/工具，并保持幂等")
    func suiteNormalization() {
        let known: [ToolbarSceneKind: [String]] = [
            .screenshot: ["rectangle", "text"],
            .recording: ["cursor"],
            .pin: ["pin"],
        ]
        let suite = ToolbarCustomizationSuite(profiles: [
            .screenshot: ToolbarCustomizationProfile(
                slots: [.tool("rectangle"), .separator],
                hiddenTools: ["text"]
            ),
            .recording: ToolbarCustomizationProfile(slots: [.tool("cursor")]),
        ])

        let normalized = suite.normalized(against: known)
        #expect(normalized.profile(for: .screenshot)?.slots == [
            .tool("rectangle"),
            .tool("text"),
        ])
        #expect(normalized.profile(for: .screenshot)?.hiddenTools == ["text"])
        #expect(normalized.profile(for: .recording)?.slots == [.tool("cursor")])
        #expect(normalized.profile(for: .pin)?.slots == [.tool("pin")])

        let twice = normalized.normalized(against: known)
        #expect(twice == normalized)
    }

    @Test("多场景恢复默认与增删查改")
    func suiteEditingAndRestore() {
        let known: [ToolbarSceneKind: [String]] = [
            .screenshot: ["rectangle", "text"],
            .recording: ["cursor"],
        ]
        var suite = ToolbarCustomizationSuite()
        suite.setProfile(
            ToolbarCustomizationProfile(slots: [.tool("text")], hiddenTools: ["text"]),
            for: .screenshot
        )
        #expect(suite.profile(for: .screenshot)?.hiddenTools == ["text"])
        #expect(suite[.screenshot]?.slots == [.tool("text")])

        suite.restoreDefaults(against: known)
        #expect(suite.profile(for: .screenshot) == .defaultProfile(for: ["rectangle", "text"]))
        #expect(suite.profile(for: .recording) == .defaultProfile(for: ["cursor"]))
        #expect(suite.profile(for: .pin) == nil)

        suite.removeProfile(for: .recording)
        #expect(suite.profile(for: .recording) == nil)
    }

    @Test("多场景解码忽略未知场景键")
    func suiteIgnoresUnknownScenes() throws {
        let json = Data(#"""
        {"screenshot":{"slots":["rectangle"]},"futureScene":{"slots":["future"]}}
        """#.utf8)
        let suite = try JSONDecoder().decode(ToolbarCustomizationSuite.self, from: json)
        #expect(suite.profile(for: .screenshot)?.slots == [.tool("rectangle")])
        #expect(suite.profiles.count == 1)
    }
}
