//
//  SettingsNavigation.swift
//  AnShotUI
//
//  设置窗口的导航模型：8 大清晰分类页面清单（含语义色徽章与跨分类关键词检索）及全局主菜单。
//
import AppKit

/// 设置窗口的一页。
///
/// 侧边栏的每一项与这里的 case 一一对应；信息架构经梳理分为 8 大高内聚分类，
/// 将原先堆积在「通用」中的截图行为、长截图与工具栏自定义拆出为独立的「截图与标注」页。
enum SettingsPage: String, CaseIterable {

    case general
    case notifications
    case capture
    case shortcuts
    case save
    case pin
    case shelf
    case sync
    case recognition
    case translation
    case about

    @MainActor
    var title: String {
        switch self {
        case .general: return L("settings.page.general", fallback: "通用")
        case .notifications: return L("settings.page.notifications", fallback: "通知")
        case .capture: return L("settings.page.capture", fallback: "截图与标注")
        case .shortcuts: return L("settings.page.shortcuts", fallback: "快捷键")
        case .save: return L("settings.page.save", fallback: "保存与导出")
        case .pin: return L("settings.page.pin", fallback: "固定截图")
        case .shelf: return L("settings.page.shelf", fallback: "暂存坞")
        case .sync: return L("settings.page.sync", fallback: "多端同步")
        case .recognition: return L("settings.page.recognition", fallback: "文字识别")
        case .translation: return L("settings.page.translation", fallback: "翻译")
        case .about: return L("settings.page.about", fallback: "关于")
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape.fill"
        case .notifications: return "bell.badge.fill"
        case .capture: return "viewfinder"
        case .shortcuts: return "command"
        case .save: return "tray.and.arrow.down.fill"
        case .pin: return "pin.fill"
        case .shelf: return "menubar.dock.rectangle"
        case .sync: return "arrow.triangle.2.circlepath"
        case .recognition: return "text.viewfinder"
        case .translation: return "character.book.closed.fill"
        case .about: return "info.circle"
        }
    }

    /// 现代 macOS 分类语义色（用于侧边栏 22×22 徽章与页头 40×40 渐变徽章）。
    var badgeColor: NSColor {
        switch self {
        case .general:
            return NSColor(srgbRed: 0.24, green: 0.52, blue: 0.96, alpha: 1) // 经典系统蓝
        case .notifications:
            return NSColor(srgbRed: 0.94, green: 0.36, blue: 0.32, alpha: 1) // 通知珊瑚红
        case .capture:
            return NSColor(srgbRed: 0.36, green: 0.42, blue: 0.95, alpha: 1) // 活力靛蓝
        case .shortcuts:
            return NSColor(srgbRed: 0.58, green: 0.36, blue: 0.92, alpha: 1) // 优雅紫罗兰
        case .save:
            return NSColor(srgbRed: 0.16, green: 0.72, blue: 0.48, alpha: 1) // 翡翠绿
        case .pin:
            return NSColor(srgbRed: 0.95, green: 0.56, blue: 0.18, alpha: 1) // 琥珀橙
        case .shelf:
            return NSColor(srgbRed: 0.14, green: 0.62, blue: 0.94, alpha: 1) // 碧海天蓝
        case .sync:
            return NSColor(srgbRed: 0.12, green: 0.70, blue: 0.64, alpha: 1) // 翡翠青绿
        case .recognition:
            return NSColor(srgbRed: 0.12, green: 0.66, blue: 0.78, alpha: 1) // 清澈青碧
        case .translation:
            return NSColor(srgbRed: 0.92, green: 0.34, blue: 0.52, alpha: 1) // 珊瑚玫瑰
        case .about:
            return NSColor(srgbRed: 0.46, green: 0.50, blue: 0.58, alpha: 1) // 沉稳石板灰
        }
    }

    @MainActor
    var subtitle: String {
        switch self {
        case .general:
            return L("settings.subtitle.general", fallback: "外观主题、界面语言、登录启动、系统权限与 AI 自动化")
        case .notifications:
            return L("settings.subtitle.notifications", fallback: "气泡轻提示外观、按场景通知开关与屏幕内操作提示")
        case .capture:
            return L("settings.subtitle.capture", fallback: "窗体阴影、防误关保护、滚动长截图与主工具栏按钮")
        case .shortcuts:
            return L("settings.subtitle.shortcuts", fallback: "全部全局快捷键（支持解绑与 F1–F20）及覆盖层速查")
        case .save:
            return L("settings.subtitle.save", fallback: "保存位置、多格式导出、无损压缩与剪贴板行为")
        case .pin:
            return L("settings.subtitle.pin", fallback: "固定截图保留上限、高对比边框与隐显快捷键")
        case .shelf:
            return L("settings.subtitle.shelf", fallback: "开关与直接粘贴、保留规则、一键整理与备份管理")
        case .sync:
            return L("settings.subtitle.sync", fallback: "同一 Wi-Fi 免部署直连，或通过自部署服务器跨网加密同步")
        case .recognition:
            return L("settings.subtitle.recognition", fallback: "呈现方式、识别引擎、默认语种、合并换行与二维码扫描")
        case .translation:
            return L("settings.subtitle.translation", fallback: "系统离线翻译、云端翻译模型与划词悬浮翻译")
        case .about:
            return L("settings.subtitle.about", fallback: "应用版本、自动更新、崩溃诊断日志与项目主页")
        }
    }

    /// 跨分类搜索关键词表（中英双语覆盖，支持输入任意功能名/术语即时定位）。
    var searchKeywords: [String] {
        switch self {
        case .general:
            return ["通用", "general", "外观", "深色", "浅色", "dark", "light", "主题", "theme", "语言", "language", "english", "中文", "权限", "permission", "tcc", "tccutil", "自愈", "屏幕录制", "辅助功能", "麦克风", "启动", "开机", "login", "mcp", "skill", "skills", "agent", "ai", "claude", "cursor", "codex", "antigravity", "自动化", "automation", "token", "令牌", "安全", "security", "隐私", "密码", "1password", "socket"]
        case .notifications:
            return ["通知", "notification", "notifications", "气泡", "轻提示", "提示", "toast", "胶囊", "位置", "顶部", "底部", "右上角", "右下角", "停留", "时长", "悬停", "静默", "免打扰", "预览", "警告", "错误", "覆盖层提示", "录屏提示框", "录屏范围框", "范围框"]
        case .capture:
            return ["截图", "标注", "capture", "annotation", "阴影", "shadow", "esc", "防误关", "工具栏", "toolbar", "槽位", "长截图", "滚动", "自动翻页", "autoscroll", "速度", "录屏", "recording"]
        case .shortcuts:
            return ["快捷键", "热键", "shortcut", "hotkey", "f1", "f12", "解绑", "清空", "窗体", "window", "截图", "录制", "长截图", "ocr", "翻译", "贴图", "暂存坞", "shelf", "速查"]
        case .save:
            return ["保存", "导出", "save", "export", "文件夹", "folder", "每次询问", "png", "jpeg", "jpg", "heic", "webp", "质量", "quality", "压缩", "oxipng", "无损", "剪贴板", "tiff", "pasteboard", "dpi"]
        case .pin:
            return ["固定", "贴图", "pin", "上限", "limit", "边框", "border", "穿透", "隐藏"]
        case .shelf:
            return ["暂存坞", "shelf", "dock", "剪贴板", "clipboard", "直接输入", "粘贴", "paste", "存储", "storage", "保留", "时长", "天数", "数量", "大小", "空间", "整理", "自检", "撤销", "自定义位置", "迁移", "导出", "导入", "清除", "置顶", "收藏", "分组", "黑名单", "刘海", "防误触", "主题", "显示位置", "形态", "底部", "托盘", "居中", "浮窗", "左侧", "右侧", "侧边", "抽屉", "placement", "drawer", "floating", "快捷键", "热键"]
        case .sync:
            return ["多端同步", "同步", "sync", "局域网", "lan", "wifi", "wi-fi", "免部署", "直连", "跨端", "安卓", "android", "ios", "iphone", "ipad", "手机", "自部署", "self-host", "一键部署", "脚本", "docker", "服务器", "server", "websocket", "二维码", "扫码", "配对", "加密", "e2ee", "快捷指令", "shortcuts", "自动化", "http", "剪贴板", "暂存坞", "deck"]
        case .recognition:
            return ["识别", "文字", "ocr", "vision", "百度", "openai", "claude", "二维码", "qrcode", "barcode", "语言", "原位", "静默复制", "文本卡片", "合并换行", "测试"]
        case .translation:
            return ["翻译", "translation", "apple", "系统", "云端", "划词", "悬浮", "目标语种", "语言"]
        case .about:
            return ["关于", "about", "版本", "version", "更新", "update", "崩溃", "crash", "日志", "github", "release"]
        }
    }

    /// 判断是否命中跨分类搜索查询词。
    ///
    /// 折叠进 `?` 渐进提示里的说明文字同样参与检索：
    /// 搜索索引绝不能因为「说明被收进气泡」而丢掉任何原本可命中的关键词。
    @MainActor
    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        if title.lowercased().contains(trimmed) || subtitle.lowercased().contains(trimmed) {
            return true
        }
        if searchKeywords.contains(where: { $0.contains(trimmed) }) {
            return true
        }
        return SettingsHelpCatalog.searchableText(for: self).contains(trimmed)
    }
}

// MARK: - `?` 渐进式帮助说明目录

/// 设置项的渐进式帮助说明（单源真相）。
///
/// 页面里只显示克制的「标题 + 控件」，原本铺满页面造成视觉焦虑的长段灰色副标题
/// 折叠进 15×15pt 的 `?` 气泡里；这里同时承担两个职责：
/// 1. 为 `SettingsHelpHintButton` 提供按 id 查询的说明正文；
/// 2. 让 `SettingsPage.matches(query:)` 仍能命中被折叠的全部关键词，
///    保证设置搜索的能力在视觉瘦身后**零丢失**。
enum SettingsHelpCatalog {

    /// 一条帮助说明。
    struct Entry: Equatable {
        /// 稳定 id（如 `capture.overlayHint`），供行组件按需取文。
        let id: String
        /// 归属分类页。
        let page: SettingsPage
        /// 气泡里的说明正文。
        let detail: String
    }

    /// 全量帮助说明。新增折叠说明时只在这里加一条，搜索索引自动同步。
    static let entries: [Entry] = [
        // 通用
        Entry(id: "general.theme", page: .general, detail:
            "外观主题可跟随系统，也可固定为浅色或深色；切换后会立即应用到设置窗、历史记录、截图覆盖层与所有浮层，无需重启。"),
        Entry(id: "general.language", page: .general, detail:
            "当前版本提供完整简体中文界面；英文等多语言资源将在后续版本逐步补齐，暂时锁定中文以避免中英混排。"),
        Entry(id: "general.login", page: .general, detail:
            "登录 macOS 后自动在后台运行 anShot，菜单栏图标与全局快捷键随时可用；可随时在系统设置的登录项中移除。"),

        // 通知
        Entry(id: "notifications.enabled", page: .notifications, detail:
            "复制、保存、贴图或导出等操作完成后，在屏幕指定位置短暂浮现真毛玻璃气泡轻提示；不打断当前焦点，也不会写入历史记录。"),
        Entry(id: "notifications.position", page: .notifications, detail:
            "选择全局气泡轻提示在当前操作屏幕中的出现位置，支持屏幕底部居中、顶部居中、右上角或右下角。"),
        Entry(id: "notifications.duration", page: .notifications, detail:
            "调节气泡轻提示的自动消失节奏：简短适合高频静默工作流，较长更便于从容阅读提示或点击快捷按钮。"),
        Entry(id: "notifications.pauseOnHover", page: .notifications, detail:
            "鼠标指针移到气泡上方时自动暂停倒计时，移开后再继续淡出；关闭后气泡将严格按固定时长自动收起。"),
        Entry(id: "notifications.actionable", page: .notifications, detail:
            "即使关闭常规完成轻提示或静默了对应分类，包含「在访达中显示」「查看」「去授权」等快捷操作按钮的提示仍会保留。"),
        Entry(id: "notifications.warnings", page: .notifications, detail:
            "关闭全局气泡或静默某个场景后，失败报错与重要警告提醒依然会弹出，避免关键问题被悄无声息忽略。"),
        Entry(id: "notifications.cat.capture", page: .notifications, detail:
            "控制截图复制、文件保存、固定贴图、长截图、取色、文字识别与翻译的常规完成气泡。"),
        Entry(id: "notifications.cat.recording", page: .notifications, detail:
            "控制录屏状态提醒、演播室成片导出完成与工程清理相关的全局气泡。"),
        Entry(id: "notifications.cat.shelf", page: .notifications, detail:
            "控制灵动暂存坞开关、点击粘贴与多端同步状态反馈相关的全局气泡。"),
        Entry(id: "notifications.cat.updates", page: .notifications, detail:
            "控制发现新版本、历史失效记录清理与崩溃诊断复制等系统级提醒气泡。"),
        Entry(id: "capture.recordFrame", page: .notifications, detail:
            "录屏期间在屏幕中标出正在录制的区域边框，仅用于视觉提示，绝不会被录进最终成片。"),
        Entry(id: "capture.overlayHint", page: .notifications, detail:
            "在截图覆盖层左下角展示极简操作提示胶囊；被选区遮挡时自动隐藏，关闭后仍可随时按 ? 查看完整速查。"),
        Entry(id: "shelf.enabled", page: .shelf, detail:
            "在屏幕顶部居中开启轻量化灵动暂存坞，自动收录截图与剪贴板文本/链接/色值/文件（内置密码应用黑名单），支持点击直输、置顶、分组收藏与收起 15 秒自动释放缩略图缓存；关闭时零窗口零后台监听。"),
        Entry(id: "shelf.autoPaste", page: .shelf, detail:
            "开启后，单击暂存坞卡片会自动将内容直接输入到您当前的焦点输入框（无需再手动 ⌘V），同时将最近点击使用的内容排到最前；按住 ⌥ 单击可临时仅复制到剪贴板。此能力依赖系统辅助功能权限。"),
        Entry(id: "shelf.monitorClipboard", page: .shelf, detail:
            "开启后低功耗监测系统剪贴板变化并自动收录；关闭后暂存坞仅收录主动挂入的截图与手写便签，零剪贴板轮询。"),
        Entry(id: "shelf.theme", page: .shelf, detail:
            "在「液态玻璃」「暖意晾衣绳」「黑曜石工作室」三套暂存坞外观主题间切换。"),
        Entry(id: "shelf.retention", page: .shelf, detail:
            "超过保留时长、最大数量或最大占用空间的普通记录会自动淘汰，保持磁盘轻盈；置顶、收藏、已加入分组的条目及便签默认受保护不会被自动清理。"),
        Entry(id: "shelf.organize", page: .shelf, detail:
            "整理会按保留策略清理过期条目、移除源文件已丢失的失效记录、清理无用图片缓存并优化记录索引；置顶、收藏、已分组条目与便签受保护，且整理后 5 分钟内可一键撤回。"),
        Entry(id: "shelf.blacklist", page: .shelf, detail:
            "输入需要忽略的来源应用名关键词（逗号分隔，如 Adobe、微信），来自这些应用的复制内容将不收录进暂存坞；1Password、钥匙串等密码应用已内置屏蔽。"),
        Entry(id: "shelf.customStorage", page: .shelf, detail:
            "可将暂存坞索引与图片缓存存储到外置磁盘或云同步文件夹；选择新存储位置后现有数据会自动复制到新位置，原始数据保留供核对后手动删除。"),
        Entry(id: "sync.enabled", page: .sync, detail:
            "支持「局域网直连（免部署，Mac 本机即中心，同一 Wi-Fi 扫码即用）」与「自部署服务器（一行命令快速搭建，跨网可用）」双模式；全程端到端 AES-256-GCM 加密，关闭时零端口、零连接、零后台内存占用。"),
        Entry(id: "sync.passphrase", page: .sync, detail:
            "所有设备共用同一同步口令，在本地自动生成房间标识与端到端加密密钥（AES-256）；口令与密钥绝不上传至服务器。"),
        Entry(id: "sync.autoCopy", page: .sync, detail:
            "收到手机推送过来的文本或图片时，自动写入 Mac 系统剪贴板并防回环重复，实现手机复制、Mac 直接 ⌘V 粘贴。"),
        Entry(id: "sync.shortcuts", page: .sync, detail:
            "允许通过 iOS「快捷指令」或自定义 HTTP 自动化接口推送纯文本或图片；若追求全程端到端加密可关闭此开关，仅通过扫码客户端加密通道同步。"),
        Entry(id: "general.perm.screen", page: .general, detail:
            "截图、长截图与录屏需要的核心权限。首次请求后需要前往系统设置 → 隐私与安全性 → 屏幕录制重新勾选并重启应用。"),
        Entry(id: "general.perm.mic", page: .general, detail:
            "仅在录屏时勾选旁白收音才会使用；未询问时会触发系统授权弹窗，已经拒绝则需要到系统设置中手动开启。"),
        Entry(id: "general.perm.ax", page: .general, detail:
            "长截图自动翻页、划词翻译与窗口控件吸附依赖辅助功能权限；不授权时这些能力会自动降级，截图本身完全不受影响。"),
        Entry(id: "general.automation.enabled", page: .general, detail:
            "通过本机私有 Socket（同签名强校验）提供后台无感截图；关闭后立即停用监听并拒绝所有自动化调用，已接入的 MCP 客户端也会断开。"),
        Entry(id: "general.automation.token", page: .general, detail:
            "推荐开启：强制要求 MCP/CLI 在环境变量 ANSHOT_MCP_TOKEN 中提供有效密钥，彻底拦截本机未知脚本借壳调用；重置令牌会让旧令牌立即失效。"),
        Entry(id: "general.automation.privacy", page: .general, detail:
            "后台全屏截图会自动剔除 1Password、Bitwarden、KeePassXC、密码、钥匙串与系统设置等敏感窗口；单窗截图与控件树探测同样直接拦截。"),

        // 截图与标注
        Entry(id: "capture.shadow", page: .capture, detail:
            "窗体模式下合成柔和外阴影，让截图更接近真实悬浮观感；按住 ⌥ 单击可临时切换为无阴影。"),
        Entry(id: "capture.cancelGuard", page: .capture, detail:
            "画有标注后，首次按 Esc 或右键只会轻提示，1.8 秒内再次按下才真正退出，避免误丢已经画好的作品。"),
        Entry(id: "capture.longshot", page: .capture, detail:
            "长截图时自动平滑翻页并拼接；可按 Space 暂停或直接手动滚动无缝接管，缺少辅助功能权限时自动降级为手动。"),
        Entry(id: "capture.longshot.speed", page: .capture, detail:
            "自动翻页的滚动节奏。页面加载慢或动画较多时调低一档，可减少重复帧与拼接错位。"),
        Entry(id: "capture.toolbar", page: .capture, detail:
            "点击切换主工具栏中常驻显示的扩展与动作按钮；隐藏后对应快捷键仍然可用，随时可以重新打开。点击「可视化拖拽定制与预设…」可自由拖拽调整顺序、插删分割线并为单个工具预设初始颜色与粗细。"),

        // 保存与导出
        Entry(id: "save.folder", page: .save, detail:
            "选择固定文件夹后，截图会直接静默存入该目录；「每次询问」则会在保存时弹出选择位置的面板。"),
        Entry(id: "save.format", page: .save, detail:
            "默认保存格式；截图主栏右键「保存」也可临时按其他格式导出，不会改变这里的默认值。"),
        Entry(id: "save.quality", page: .save, detail:
            "JPEG / HEIC 等有损格式的压缩质量，仅在有损导出时生效；PNG 始终无损。"),
        Entry(id: "save.oxipng", page: .save, detail:
            "保存与复制 PNG 时先 0ms 即刻落盘，再在后台两阶段无损压缩（MIT oxipng），并完整保留 144 DPI 与 ICC 色彩配置。"),
        Entry(id: "save.tiff", page: .save, detail:
            "部分老应用只认 TIFF。开启后会按需额外提供 TIFF 表示；关闭后仅写入精压 PNG，可显著降低第三方剪贴板历史工具的内存占用。"),

        // 固定截图
        Entry(id: "pin.limit", page: .pin, detail:
            "同时保留的固定截图上限。每张贴图都保留完整位图（一张全屏约几十 MB），达到上限后新的钉住会被拒绝，而不是自动关闭早先的贴图。"),
        Entry(id: "pin.border", page: .pin, detail:
            "新建贴图默认绘制外深内浅双层高对比细边；可在贴图上按 B 键或右键单独切换。"),
        Entry(id: "pin.toggle", page: .pin, detail:
            "用一个全局热键收起或展开全部固定截图，适合临时查看桌面；未设置时可在右侧录制绑定。"),

        // 文字识别
        Entry(id: "recognition.provider", page: .recognition, detail:
            "选择本机 Apple Vision 或云端识别服务。云端服务需要 Endpoint、模型与 API Key，图片会离开本机。"),
        Entry(id: "recognition.language", page: .recognition, detail:
            "默认识别语言。自动检测适合中英混排文本；固定语言可以减少小语种误判。"),
        Entry(id: "recognition.barcode", page: .recognition, detail:
            "识别文字时同步扫描二维码与条形码，并在独立 OCR 浮窗顶部展示卡片，支持一键复制或打开链接。"),
        Entry(id: "recognition.inPlaceOverlay", page: .recognition, detail:
            "截图识别或翻译时优先在原图上按原始排版原位覆盖，支持直接拖拽划词复制与背景吸色原位译文；随时可一键切换为经典文本卡片。"),
        Entry(id: "recognition.silentCopy", page: .recognition, detail:
            "开启后，纯文本 OCR 识别完成即静默写入剪贴板并轻提示，不再弹出结果窗口；识别到二维码或执行框选翻译时仍正常展示卡片。"),
        Entry(id: "recognition.privacy", page: .recognition, detail:
            "本机识别不发起网络请求；云端识别会把当前选区截图上传到配置的服务商，密钥只保存在本机。"),

        // 翻译
        Entry(id: "translation.strategy", page: .translation, detail:
            "自动模式会优先使用首选云端服务，失败时回退本机翻译；也可固定使用系统离线翻译或某个云端服务。"),
        Entry(id: "translation.target", page: .translation, detail:
            "划词与 OCR 翻译的默认目标语言；可在结果窗中临时切换。"),
        Entry(id: "translation.floating", page: .translation, detail:
            "在任意应用中拖选或双击文本后浮现「翻译」胶囊；也可在快捷键页绑定划词翻译热键触发。需要辅助功能权限，全程不触碰剪贴板。"),
        Entry(id: "translation.cloud", page: .translation, detail:
            "自动模式中「云端优先」使用的服务；不会隐式尝试其他未选中的第三方。"),
        Entry(id: "translation.privacy", page: .translation, detail:
            "云端翻译只发送识别出的文字（不发图片），失败时不会回退本机；本机翻译不发起任何网络请求。"),

        // 关于
        Entry(id: "about.update", page: .about, detail:
            "启动后每天检查一次更新，手动检查始终可用；发现新版本会打开更新窗口展示发布说明。"),
        Entry(id: "about.crash", page: .about, detail:
            "崩溃报告用于定位问题，只读取系统诊断目录中的报告数量；不会上传任何内容。"),
        Entry(id: "about.links", page: .about, detail:
            "项目源码、问题反馈与历次发布说明都在 GitHub 上。"),
    ]

    /// 按 id 取说明正文；未登记的 id 返回 `nil`。
    static func detail(for id: String) -> String? {
        entries.first(where: { $0.id == id })?.detail
    }

    /// 某个分类页下全部帮助说明的拼接文本（供搜索索引使用）。
    static func searchableText(for page: SettingsPage) -> String {
        entries
            .filter { $0.page == page }
            .map(\.detail)
            .joined(separator: "\n")
            .lowercased()
    }
}

// MARK: - 应用级标准主菜单

/// 应用级标准主菜单（含「编辑」「窗口」菜单）。
@MainActor
enum SettingsMainMenu {

    /// 安装全局常驻主菜单。
    static func install() {
        NSApp.mainMenu = make()
    }

    /// 移除主菜单（仅保留用于测试或显式清理场景）。
    static func remove() {
        NSApp.mainMenu = nil
    }

    static func make() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem(title: "anShot", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "anShot")
        appMenu.addItem(
            withTitle: "关于 anShot",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 anShot",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 anShot",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        return mainMenu
    }
}

// MARK: - 前台激活策略协调器

@MainActor
enum ForegroundPolicyCoordinator {

    private static var activeTokens: Set<String> = []

    static var activeCount: Int { activeTokens.count }

    static func acquire(_ token: String) {
        activeTokens.insert(token)
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    static func release(_ token: String) {
        activeTokens.remove(token)
        if activeTokens.isEmpty, NSApp.activationPolicy() == .regular {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    #if DEBUG
    static func resetForTesting() {
        activeTokens.removeAll()
        if NSApp.activationPolicy() == .regular {
            NSApp.setActivationPolicy(.accessory)
        }
    }
    #endif
}
