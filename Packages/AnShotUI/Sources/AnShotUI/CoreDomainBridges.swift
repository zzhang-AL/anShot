//
//  CoreDomainBridges.swift
//  AnShotUI
//
//  将下沉至 AnShotCore 的纯领域模型重新导出为 AnShotUI 兼容别名，
//  并补充仅属于 UI 层的本地化名称与 AppKit 前台应用探测扩展。
//

import AnShotCore
import AppKit
import Foundation

// MARK: - LAN 文件传输核心类型透传

public typealias LANSharedFileItem = AnShotCore.LANSharedFileItem
public typealias LANReceivedFileInfo = AnShotCore.LANReceivedFileInfo
public typealias LANByteRangeResult = AnShotCore.LANByteRangeResult
public typealias LANHTTPRangeParser = AnShotCore.LANHTTPRangeParser
public typealias LANFileTransferUtilities = AnShotCore.LANFileTransferUtilities
public typealias LANAuthRateLimiter = AnShotCore.LANAuthRateLimiter
public typealias LANStreamingZipWriter = AnShotCore.LANStreamingZipWriter

// MARK: - 剪贴板与暂存坞纯领域模型透传

public typealias ClipboardItemKind = AnShotCore.ClipboardItemKind
public typealias ShelfCollection = AnShotCore.ShelfCollection
public typealias ShelfRetentionPolicy = AnShotCore.ShelfRetentionPolicy
public typealias ShelfStorageStats = AnShotCore.ShelfStorageStats
public typealias ShelfOrganizeReport = AnShotCore.ShelfOrganizeReport
public typealias ShelfClipboardItem = AnShotCore.ShelfClipboardItem
public typealias ClipboardColorMatch = AnShotCore.ClipboardColorMatch
public typealias ClipboardColorParser = AnShotCore.ClipboardColorParser
public typealias ClipboardLinkMatch = AnShotCore.ClipboardLinkMatch
public typealias ClipboardTextClassifier = AnShotCore.ClipboardTextClassifier
public typealias ClipboardForegroundContext = AnShotCore.ClipboardForegroundContext
public typealias ClipboardBlacklistMatcher = AnShotCore.ClipboardBlacklistMatcher
public typealias ShelfImageFingerprint = AnShotCore.ShelfImageFingerprint

// MARK: - UI 层本地化与 AppKit 扩展

extension ClipboardItemKind {
    /// 顶栏筛选胶囊与卡片角标使用的本地化名称。
    @MainActor
    public var displayName: String {
        switch self {
        case .image: return L("shelf.kind.image", fallback: "图片")
        case .text: return L("shelf.kind.text", fallback: "文本")
        case .link: return L("shelf.kind.link", fallback: "链接")
        case .color: return L("shelf.kind.color", fallback: "色值")
        case .file: return L("shelf.kind.file", fallback: "文件")
        case .note: return L("shelf.kind.note", fallback: "便签")
        }
    }
}

extension ClipboardForegroundContext {
    /// 当前前台应用。窗口标题依赖辅助功能权限，默认留空；
    /// 调用方可通过 `foregroundProvider` 注入更完整的信息。
    @MainActor
    public static var current: ClipboardForegroundContext {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .empty }
        return ClipboardForegroundContext(
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )
    }
}
