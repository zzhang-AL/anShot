//
//  OverlayWindow.swift
//  AnShotUI
//
//  冻结式覆盖层：每块显示器一个非激活 `NSPanel` + 一个 `OverlayView`（P3）、
//  以及其上的选区交互与装饰（P4）。
//
//  自 P0 性能改造起，`OverlayView` 的底图与交互绘制分居两层：
//  底图交给底层子视图的 `CALayer.contents`（硬件合成、零 CPU 重绘），
//  遮罩/选框/标注/HUD 画在它上方的透明交互画布里。详见 `OverlayBackdropLayer.swift`。
//
//  ── 窗口配置的依据 ────────────────────────────────────────────
//
//  1. `.nonactivatingPanel` **必须在 init 的 styleMask 中传入**。
//     事后修改 `styleMask` 不会完整更新激活行为——这是已知陷阱，
//     故本类型不提供修改 styleMask 的接口。
//
//  2. `level = .screenSaver`：需要盖住菜单栏（`.mainMenu`）与
//     全屏应用的窗口层级（`.fullScreen`）。`.screenSaver` 高于二者。
//
//  3. `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`：
//     - `.canJoinAllSpaces`：在所有桌面空间可见，切换 Space 不消失
//     - `.fullScreenAuxiliary`：**关键**——允许窗口浮在全屏应用之上
//     - `.stationary`：不随 Exposé 等空间变换移动
//
//  4. `canBecomeKey` 重写为 true：`.borderless` 窗口默认不能成为
//     key window，而 ESC 取消需要键盘事件。配合 `.nonactivatingPanel`，
//     成为 key window **不会**激活本应用。
//
//  ── 鼠标事件的依据 ────────────────────────────────────────────
//
//  直接重写 `NSView` 的鼠标方法，**不用** `NSEvent.addGlobalMonitorForEvents`。
//  NSEvent.h 原文明确：「your handler will not be called for events that are
//  sent to your own application」——全局监视器收不到发给自己的事件，
//  对覆盖层无效。而键盘事件还额外需要辅助功能权限。
//
//  ── 坐标约定（P4 关键）────────────────────────────────────────
//
//  视图使用左上原点（`isFlipped = true`），与 `AnShotCore` 的底图像素坐标同向。
//  因此「逻辑点 → 像素」是**纯缩放**，不含翻转；换算统一走
//  `CoordinateConversion`（`AnShotCore`，唯一跨边界通道）。
//
//  ── 视觉方向 ─────────────────────────────────────────────────
//
//  「清晰而克制」：选区框是全屏视觉焦点，装饰性控件不得抢走它。
//  - 边框是圆角双层描边（调色板/线宽/圆角统一在 `CaptureFrameStyle`），
//    不是 1 个 backing pixel 的 hairline
//  - 调整控件是四角圆角括号 + 四个中点胶囊，不是八个圆球形手柄
//  - 框选过程中不显示调整控件（那时用户在调范围，控件只是噪音）
//  - 强调色只用于悬停或正在操作的控件
//

import AppKit
import AnShotCapture
import AnShotCore
import CoreText

private let logger = AnShotLog.overlay
// MARK: - 覆盖层视图

/// 承载底图（硬件层）与遮罩/标注（交互画布），处理选区交互、接收键盘事件。
///
/// 使用**左上原点**（`isFlipped = true`）以与 `CaptureScope` 的区域坐标约定一致，
/// 使 P4 的选区换算是纯缩放而非「缩放 + 翻转」。
///
/// 视图本身声明 `wantsUpdateLayer`，只作为两层子视图的容器与状态持有者：
/// 屏上显示周期不再调用 `draw(_:)`；`draw(_:)` 仅服务离屏 / 缓存截图 /
/// 硬件层未挂载时的完整 CPU 回退（见 `OverlayBackdropLayer.swift`）。
/// 导出动作。
enum ExportAction {
    /// 拷贝到系统剪贴板。
    case copy
    /// 按当前默认格式保存文件。
    case save
    /// 按指定格式保存或临时强制弹出另存为面板（工具栏 `⌥+点击保存` 或右键快捷格式菜单）。
    case saveAs(format: ExportFormatOption?, forceAsk: Bool)
    /// 钉在屏幕上（固定截图）。
    case pin
}

final class OverlayView: NSView {

    /// 本视图所属显示器的标识，用于日志与坐标换算。
    let displayID: CGDirectDisplayID

    /// 底图像素 ÷ 显示器逻辑点。会话期间不变，由 `DisplayGeometry` 提供。
    let scaleFactor: CGFloat

    /// 会话底图。会话结束即随窗口释放，不进入任何缓存。
    ///
    /// 底图只写进底层硬件视图的 `CALayer.contents`（零 CPU 重绘）；
    /// 同时必须标记本视图脏区：
    /// 窗口创建后到绑定底图之间存在主 actor 挂起（等待并行抓取完成），
    /// 期间 AppKit 会先展示一次空画面；若此处不标记脏区，
    /// 绑定底图后交互层（选框/工具栏/放大镜）不会重绘，表现为残留旧内容。
    var backdrop: CGImage? {
        didSet {
            composedCache = nil
            lastLoupeSample = nil
            backdropView.image = backdrop
            syncBackdropLayerConfiguration()
            needsDisplay = true
        }
    }

    /// 底层硬件底图层。只持有 `layer.contents`，不参与绘制与事件。
    let backdropView: OverlayBackdropView

    /// 上层交互画布。遮罩、选框、标注与 HUD 的屏上绘制都发生在这里；
    /// 底图不在这层，所以拖拽/悬停重绘时不会重复光栅化整屏底图。
    let canvasView: OverlayCanvasView

    #if DEBUG
    /// 底图被 CPU 回退路径绘制的次数（离屏 `draw(_:)` / `cacheDisplay`）。
    ///
    /// 屏上交互期间的正常值为 0：底图由硬件层承担，交互层只重绘自己。
    /// 供单元测试实锤「拖拽不再整屏重画底图」。
    var backdropCPUFallbackDrawCountForTesting = 0

    /// 交互画布完成绘制的次数。测试用来确认屏上重绘确实走了画布路径。
    var canvasRenderCountForTesting = 0
    #endif

    /// 是否已经完成过一次整画布绘制。
    ///
    /// 只有整画布至少画过一次，局部脏矩形失效才是安全的；
    /// 否则首帧之前收到悬停变化会留下未绘制的空白区域。
    var hasRenderedFullCanvas = false

    /// 缓存截图（`cacheDisplay`）进行中的标志。
    ///
    /// AppKit 的缓存绘制使用 `NSBitmapGraphicsContext`，它的
    /// `isDrawingToScreen` 仍为 true，无法据此区分屏上与离屏；
    /// 而硬件底图层的 `contents` 又不会被缓存截图捕获。
    /// 因此缓存路径必须显式回退到「底图 + 交互层」的完整 CPU 合成，
    /// 才能保证诊断截图与改造前逐像素一致。
    var isRenderingCachedDisplay = false

    #if DEBUG
    /// 测试开关：把一次离屏绘制强制按「屏上重绘」语义处理。
    ///
    /// 单元测试拿不到真正的屏幕上下文，用它就能复现屏上路径并断言
    /// `backdropCPUFallbackDrawCountForTesting` 保持为 0。
    var simulatesOnscreenRedrawForTesting = false
    #endif

    /// 硬件底图是否已挂载并持有内容。
    var isHardwareBackdropActive: Bool {
        guard backdrop != nil, window != nil, backdropView.superview === self else { return false }
        return backdropView.hasHardwareContents
    }

    #if DEBUG
    /// 硬件底图状态（测试可观测别名）。
    var isHardwareBackdropActiveForTesting: Bool { isHardwareBackdropActive }

    /// 是否持有选区尺寸的像素合成缓存（测试可观测）。
    var hasComposedCacheForTesting: Bool { composedCache != nil }

    /// 硬件底图层与交互画布的宿主（测试直接检查图层内容与几何）。
    var backdropViewForTesting: OverlayBackdropView { backdropView }
    var canvasViewForTesting: OverlayCanvasView { canvasView }
    #endif

    /// 标注编辑器的权威状态（由 `OverlayController` 注入，视图只读）。
    ///
    /// 视图不自己保存编辑数据：已提交标注、草稿、历史都在编辑器里。
    /// 状态变化后由控制器刷新窗口，因此这里不需要订阅回调。
    weak var editorState: AnnotationEditorState?

    /// 待渲染的标注 = 已提交 + 未提交草稿（正在重编辑的原静态文字暂时隐藏，防止叠印重影）。
    ///
    /// 草稿也参与渲染，用户才能看到正在拖拽的形状；
    /// 但它不进撤销历史（见 `AnnotationEditorState`）。
    var displayedAnnotations: [Annotation] {
        guard let editorState else { return [] }
        let editingID = editorState.textDraft?.annotationID
        var list = editorState.annotations.filter { $0.id != editingID }
        if let draft = editorState.draft {
            list.append(draft)
        }
        return list
    }

    /// 当前是否正在编辑文字（供 `OverlayWindow.performKeyEquivalent` 分流快捷键）。
    var isEditingText: Bool { editorState?.isEditingText == true }

    /// 当前是否正在内联编辑编号数字（供 `OverlayWindow.performKeyEquivalent` 放行输入框 `⌘A` 等快捷键）。
    var isEditingNumbering: Bool { numberingEditorField != nil }

    /// 是否正在选取录制目标（供 `OverlayWindow.performKeyEquivalent` 判别）。
    var isRecordingPickActive: Bool { recordingPick.isActive }

    /// 主动释放底图与合成缓存（用于进入长截图或会话结束时快速降低内存峰值）。
    ///
    /// 硬件底图层的 `contents` 必须显式清空：`CGImage` 被 Core Animation
    /// 上传成纹理后，仅置空 `backdrop` 并不足以让纹理随视图一起消失，
    /// 显存要等图层销毁才归还（5K 屏约 66 MB）。这里当场释放。
    func releaseBackdropMemory() {
        detectionSession?.cancelPendingControlLookup()
        backdrop = nil
        backdropView.releaseHardwareContents()
        composedCache = nil
        loupeView.isHidden = true
        lastLoupeSample = nil
    }

    /// 最近一次合成的选区图像及其输入。
    ///
    /// 合成需要读回像素（马赛克），代价远高于矢量绘制，
    /// 而光标悬停、手柄强调色这类装饰性重绘并不改变输入，
    /// 因此缓存最近一次结果，输入未变时直接复用。
    var composedCache: (selection: CGRect, annotations: [Annotation], image: CGImage)?

    /// 是否显示工具栏上的「录制 / 长截图 / OCR」三个抓屏动作。
    ///
    /// 默认 true（屏幕截图会话）。图片编辑时由控制器设为 false：
    /// 底图来自磁盘，这三个动作无从执行；工具栏因此收窄。
    var allowsCaptureActions = true {
        didSet {
            guard allowsCaptureActions != oldValue else { return }
            refreshToolbar()
        }
    }

    /// 遮罩不透明度。选区内不压暗，选区外压暗。
    var dimAlpha: CGFloat = 0.45 {
        didSet { needsDisplay = true }
    }

    /// 选区导出圆角（逻辑点，Apple G2 连续曲率）。
    ///
    /// - `0`（默认）：保持既有行为——预览使用 `CaptureFrameStyle` 的装饰圆角，
    ///   导出为严格直角，逐像素与改造前一致；
    /// - `> 0`：遮罩挖空、选框轮廓与最终导出统一使用该半径，导出图四角透明。
    ///
    /// 值会按 2pt 网格量化并夹在 `0...48`，同时写入独立偏好键记住上次选择。
    var exportCornerRadius: Double = 0 {
        didSet {
            let clamped = SelectionCornerRadiusPreference.clamped(exportCornerRadius)
            // 在自身 `didSet` 内再次赋值**不会**递归触发观察器，
            // 因此必须在同一次调用里用 `clamped` 落盘，不能 return 后指望下一轮。
            if clamped != exportCornerRadius {
                exportCornerRadius = clamped
            }
            guard clamped != oldValue else { return }
            SelectionCornerRadiusPreference.save(clamped, to: cornerRadiusDefaults)
            needsDisplay = true
        }
    }

    /// 导出圆角偏好的注入点（测试传入独立 suite，避免污染真实偏好）。
    let cornerRadiusDefaults: UserDefaults

    /// 光标是否悬停在尺寸胶囊右侧的圆角调节徽章上。
    var isHoveringCornerBadge = false {
        didSet {
            guard isHoveringCornerBadge != oldValue else { return }
            invalidateCornerBadgeEmphasis()
        }
    }

    /// 是否正在按压圆角调节徽章（提供即时高亮反馈）。
    var isDraggingCornerBadge = false {
        didSet {
            guard isDraggingCornerBadge != oldValue else { return }
            invalidateCornerBadgeEmphasis()
        }
    }

    /// 圆角徽章滚轮微调的触控板累积器（与画布调参同一套「攒够位移换一档」手感）。
    var cornerBadgeWheelAccumulator: CGFloat = 0

    /// 当前选区（视图坐标 = 显示器逻辑点，左上原点）。`nil` 表示尚未框选。
    var selectionRect: CGRect? {
        didSet {
            // 选区一变，已合成位图的几何立即失效：当场归还整幅选区大小的缓存，
            // 而不是等下一次绘制命中不同 key 时才惰性替换（那会把两份大位图同时留在内存里）。
            if selectionRect != oldValue {
                composedCache = nil
            }
            needsDisplay = true
            refreshToolbar()
        }
    }

    /// 自动识别会话（由控制器在会话开始时注入）。
    var detectionSession: DetectionSession?

    /// 最近一次识别命中的目标；无命中时为 nil。
    var currentDetectionTarget: DetectionTarget?

    /// 当前识别身份的生产访问口。
    ///
    /// 直达录制与历史来源需要它；它与诊断用的
    /// `detectionTargetForDiagnostics` 分开，后者被 `#if DEBUG` 包住，
    /// 生产代码若直接引用会让 Release 构建失败（实测）。
    var detectionTargetForIntent: DetectionTarget? { currentDetectionTarget }

    /// 候选态按下时捕获的候选快照（选区 + 识别身份）。
    ///
    /// 用途有二：单击时确认它；越过阈值却没拖够尺寸时把它放回去。
    /// 必须在转成 `.creating` **之前**留底——那一步会把 `selectionRect`
    /// 换成新矩形，候选就找不回来了。
    var pendingCandidate: (rect: CGRect, target: DetectionTarget?)?

    /// 本次手势是否真的改动了选区几何（新建 / 移动 / 缩放）。
    ///
    /// `mouseUp` 只有在几何变化后才该把识别身份清掉：在已确认选区内部
    /// 单纯单击（按下到松开没有位移）仍然是同一个窗口/应用，身份必须保留，
    /// 否则用户「单击确认后再选录制窗口」会发现目标已经丢了。
    var selectionGestureChangedGeometry = false

    /// 候选上的按下要移动多远才算「拖拽」而非「单击」（逻辑点）。
    ///
    /// 4pt 是手抖与真拖之间的分界：太小会把单击误判成框选，
    /// 太大则用户拖了一小段却什么都没发生。
    let pendingDragThreshold: CGFloat = 4

    /// 标注命中容差（逻辑点）。
    ///
    /// 取 `6pt`（略大于外扩 3pt 的选中虚线框）：既让刚画好的细边框/细线容易抓握拖动，
    /// 又不会大到吞掉空心框内部空白区的叠加绘制空间。
    static let annotationHitTolerance: CGFloat = 6

    /// 当前选区是否已被用户确认（而非自动识别给出的候选）。
    ///
    /// 权威在 `AnnotationEditorState`（会话级），这里只是取用：
    /// 多显示器时每屏一个视图，各存一份会让用户在 A 屏确认后
    /// B 屏仍冒出识别候选。
    ///
    /// 无编辑器时按已确认处理：那是诊断直接构造视图的情形，
    /// 不存在自动识别，也就不存在候选。
    var isSelectionConfirmed: Bool {
        editorState?.isSelectionConfirmed ?? true
    }

    /// 当前识别结果的描述，供界面提示。
    var detectionTitle: String?
    var detectionLayerName: String?

    /// 上一条已记录的识别结果，用于给日志去重。
    var lastDetectionDescription: String?
    /// 上一次发起控件探测的视图点与偏好（用于 3pt 移动死区，避免像素级慢移反复查 AX）。
    var lastDetectionProbePoint: CGPoint?
    var lastDetectionProbePreference: DetectionLayerPreference?

    /// 应用设置（用于读取防误关双按 Esc 开关与工具栏隐藏槽位）。
    weak var appSettings: AppSettings?

    /// 工具栏自定义配置存储（默认全局单例；测试可注入独立实例）。
    var toolbarCustomizationStore: ToolbarCustomizationStore = .shared {
        didSet {
            guard toolbarCustomizationStore !== oldValue else { return }
            refreshToolbar()
        }
    }

    /// 上一次在工具栏上观察到的编辑器工具（用于「首次切换到某工具」时应用用户预设默认属性）。
    var lastToolForDefaults: AnnotationTool?

    /// 本会话已经应用过初始默认属性的工具标识（每个工具只应用一次，之后保留用户当次调整）。
    var appliedToolDefaultIdentifiers: Set<String> = []

    /// 独立窗体捕获模式（未框选态按 `Space` 切换，或由菜单栏「窗体截图」直达）。
    var isWindowPickerMode = false {
        didSet {
            guard isWindowPickerMode != oldValue else { return }
            if !isWindowPickerMode {
                windowPickerCandidates = []
                windowPickerIndex = 0
                lastWindowPickerPoint = nil
            }
            needsDisplay = true
            refreshToolbar()
        }
    }

    /// 窗体模式开关变化回调（供控制器同步多显示器窗口状态与最大化抑制开关）。
    var onWindowPickerModeChanged: ((Bool) -> Void)?

    /// 窗体模式下单击确认捕获某个窗口（参数：目标窗口、是否按住 `⌥` 反转阴影）。
    var onWindowPickerCommit: ((DetectionTarget, Bool) -> Void)?

    /// 光标下方按 Z-order 排序的窗口候选栈与当前穿透下标（供 `Tab`/`⇧Tab` 切换）。
    var windowPickerCandidates: [DetectionTarget] = []
    var windowPickerIndex: Int = 0
    var lastWindowPickerPoint: CGPoint?

    /// 等比缩放选区（按住 `Shift`）时记录的初始选区快照。
    var resizingInitialRect: CGRect?

    /// 在已有确认选区上从暗区拖拽重框前的原选区快照（若新框未达最小尺寸则恢复原选区而非清空）。
    var preCreatingSelectionRect: CGRect?

    /// 键盘方向键连续微调的事务合并防抖任务（400ms 内连按合并为单条撤销记录）。
    var nudgeCommitWorkItem: DispatchWorkItem?
    /// 键盘微调选区期间暂存的最新逻辑选区（待防抖结束统一提交一条历史）。
    var pendingSelectionNudgeRect: CGRect?

    /// 确认态下是否正按住空格键用于平移整个选区。
    var isSpaceKeyPressed = false

    /// 完整快捷键速查卡是否展开（按 `?` 或点击左下角微提示切换）。
    var isShortcutCheatSheetVisible = false {
        didSet {
            if isShortcutCheatSheetVisible != oldValue {
                needsDisplay = true
            }
        }
    }

    /// 复位空格平移状态（窗口失焦、切换焦点或重置选区时调用，防止漏收 keyUp 导致卡死）。
    func clearSpaceKeyState() {
        guard isSpaceKeyPressed else { return }
        isSpaceKeyPressed = false
        if let window {
            let mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            updateCursor(at: mousePoint)
        }
    }

    /// 绘图工具下按下瞬间命中的已有标注与起点（用于松手位移 < 3pt 时原地选中该标注）。
    var pendingDrawingHitAnnotationID: UUID?
    var pendingDrawingDownPoint: CGPoint?

    /// 双按 `Esc` 防误关的上次提醒时间戳。
    var lastCancelPromptTime: ContinuousClock.Instant?

    /// 滚轮微调参数的平滑累积器，避免触控板微滑连跳多档。
    var wheelDeltaAccumulator: CGFloat = 0

    /// 上一次滚轮换挡的时间戳（仅精确滚动分支使用）。
    ///
    /// 触控板一次轻扫会送来成串高频 delta：只靠累积阈值时，残余量会在
    /// 越过阈值后迅速再次攒满，表现为「滚一下跨过控件→窗口→全屏」。
    /// 80ms 的换挡冷却把连续事件收束成「一下一档」。
    var lastWheelStepInstant: ContinuousClock.Instant?

    /// 滚轮换挡的最小间隔。
    static let scrollStepCooldown: Duration = .milliseconds(80)

    /// 是否为触控板惯性滚动。
    ///
    /// 手指离开后系统仍会按衰减曲线继续投递事件；它们不再代表新的手部意图，
    /// 若照常响应就会让层级切换或参数调整「滑过头」。`momentumPhase` 非空
    ///（`.began` / `.changed` / `.ended`）即属于惯性阶段，必须在入口忽略。
    nonisolated static func shouldIgnoreScrollEvent(momentumPhase: NSEvent.Phase) -> Bool {
        !momentumPhase.isEmpty
    }

    /// 已有标注时在选区外暗区按下的起点（用于区分「轻点取消选中」与「拖拽重框」）。
    var lockedSelectionPressOrigin: CGPoint?

    /// 本次覆盖层会话是否已经提示过「已有标注，无法重框」。
    ///
    /// 单次会话最多一条：用户拖不动时需要一个解释，但连续拖拽时反复弹同一条
    /// 提示就成了噪音。
    var didShowLockedSelectionHint = false

    /// 编号标注双击就地编辑数字的轻量输入框。
    var numberingEditorField: NSTextField?
    var editingNumberingAnnotationID: UUID?

    /// 取消回调（无选区时按 ESC，或右键）。
    var onCancel: (() -> Void)?

    /// 识别结果所属显示器。
    ///
    /// 程序化更新选区时必须一并告知归属：`selectionDisplayID` 原本只由用户
    /// 手势设置，而识别的选区来自代码路径。缺了这一步，视图层的选区
    /// 永远同步不上（表现为「识别算对了但框没动」）。
    var onDetectedDisplayID: ((CGDirectDisplayID) -> Void)?

    /// 请求把合成结果交给会话层处理（拷贝到剪贴板 / 存盘）。
    ///
    /// 由视图负责合成、控制器负责收尾：合成的输入（底图、选区、标注）
    /// 都在视图手里，而「拷贝完就结束会话」属于会话决定。
    var onExport: ((CGImage, ExportAction) -> Void)?

    /// 请求以当前选区开始录制。参数为选区（逻辑点）；无选区时为 nil（表示整屏）。
    /// 请求录制。参数为当前选区（nil 表示无选区，语义是「录整屏」）
    /// 与**当前识别到的目标**（含 windowID/processID，供选择窗口/应用范围）。
    var onRecord: ((CGRect?, DetectionTarget?) -> Void)?

    /// 以当前选区开始滚动截图（长截图）。
    var onLongScreenshot: ((CGRect?) -> Void)?

    /// 识别当前选区里的文字（OCR）。
    var onRecognizeText: ((CGRect?) -> Void)?

    /// 录制目标选取过程中，鼠标下的候选目标；nil 表示指针不在有效目标上。
    var onRecordingPickHover: ((DetectionTarget?) -> Void)?
    /// 用户单击锁定了录制目标。
    var onRecordingPickCommit: ((DetectionTarget) -> Void)?
    /// 用户按 ESC 放弃了选取。
    var onRecordingPickCancel: (() -> Void)?

    /// 「直达动作」会话：录制 / 长截图 / OCR 由全局热键直接进入。
    ///
    /// 这类会话不显示标注工具栏：用户按热键的意图已经明确是「选完就执行」，
    /// 再摆一排需要二次点击的按钮只会把三步变成四步。选区确定后由控制器
    /// 直接触发对应动作；取消（ESC）则回到普通截图会话。
    var hidesToolbarForIntent = false {
        didSet {
            guard hidesToolbarForIntent != oldValue else { return }
            refreshToolbar()
        }
    }

    /// 直达动作模式在未框选阶段展示的顶部居中引导横幅文案（如直达长截图操作提示）。
    var intentBannerText: String? {
        didSet {
            guard intentBannerText != oldValue else { return }
            needsDisplay = true
        }
    }

    /// 为 `true` 时，未框选状态下按 `Enter`/`⌘C` 等不隐式回退成整屏普通截图（用于直达长截图防误触）。
    var preventsImplicitFullScreenExport = false

    /// 是否处于录制准备阶段（准备面板已弹出）。
    ///
    /// 准备阶段整个会话的输入都归面板：截图识别、框选、标注、工具快捷键一律暂停。
    ///
    /// **只拦「选取目标」是不够的：**面板里的「区域」范围与预览框是打开面板那一刻
    /// 的矩形，用户若还能拖动截图选区，两边会当场不一致；锁定目标后按回车又会把
    /// 整个截图会话导出掉。因此"准备中"是一个覆盖到开始/取消/会话结束的独立状态。
    var isRecordSetupActive = false {
        didSet {
            guard isRecordSetupActive != oldValue else { return }
            // 开始编辑中的文字先落定：面板一开就没法再碰输入框了，
            // 留在编辑器里的草稿会成为一个看得到却碰不着的东西。
            if isRecordSetupActive, editorState?.isEditingText == true {
                commitTextEditing()
            }
            if isRecordSetupActive {
                hoveredHandle = nil
                loupeView.isHidden = true
                lastLoupeSample = nil
                // 进入录屏准备态默认复位为标准箭头指针；只有主动进入「窗口 / 应用」目标选取时才切为十字准星。
                if !recordingPick.isActive {
                    NSCursor.arrow.set()
                }
            } else {
                recordSetupScopeKind = nil
            }
            // 工具栏是本视图的子视图，它自己就能接到鼠标事件——
            // 只在 `mouseDown` 里拦是拦不住的。
            refreshToolbar()
            needsDisplay = true
        }
    }

    /// 录制准备面板当前选中的范围类型（用于同步覆盖层视觉，避免「截图旧选框」与「全屏/窗口录制框」双框并存误导）。
    ///
    /// - `nil`：非录制准备阶段，正常绘制截图遮罩与选区手柄；
    /// - `.region`：保留选区外柔和压暗（突出当前录屏区域），隐藏不可拖拽的截图蓝框与手柄（只由 `RecordingRegionFrame` 承接唯一边框）；
    /// - `.display` / `.window` / `.application`：彻底隐藏旧截图选区的压暗挖空、蓝框、标注选中与识别徽章，保证屏幕通透无双框误导。
    var recordSetupScopeKind: RecordingScopeKind? {
        didSet {
            guard recordSetupScopeKind != oldValue else { return }
            needsDisplay = true
        }
    }

    /// 准备阶段按 ESC（且不在选取目标时）：取消整个准备。
    var onRecordSetupCancel: (() -> Void)?
    /// 准备阶段按回车：交由面板按其「可开始」状态决定，
    /// 视图不自行判断——可用性只有面板知道。
    var onRecordSetupConfirm: (() -> Void)?
    /// 准备阶段按修饰键+回车快捷直录（`⌥↩` 录制 GIF，`⇧↩` 演播室模式）。
    var onRecordSetupQuickStart: ((RecordingMode, Bool) -> Void)?
    /// 准备阶段（区域模式）用户拖动选区手柄或内部二次微调录制框时实时回调（局部坐标）。
    var onRecordSetupRegionChanged: ((CGRect) -> Void)?

    /// 正在进行的录制目标选取（窗口 / 应用）。
    ///
    /// 选取期间本视图的鼠标与键盘只服务于「选一个目标」：
    /// 不能改截图选区（用户正拿它当录制区域）、不能落到标注里、
    /// 也不能让回车把整个会话导出掉。状态与判定见 `RecordingTargetPick`。
    var recordingPick = RecordingTargetPick()
    /// 窗口录制选取时，光标下方按 Z-order 排列的叠放窗口栈（支持 Tab 穿透选择下层窗口）。
    var recordingPickWindowCandidates: [DetectionTarget] = []
    /// 窗口录制选取时的叠窗穿透索引。
    var recordingPickWindowIndex: Int = 0

    /// 选区变化回调（拖拽与调整过程中持续触发）。参数为逻辑点坐标。
    var onSelectionChanged: ((CGRect?) -> Void)?

    /// 选区确定回调（松开鼠标且尺寸有效）。参数为逻辑点坐标。
    var onSelectionCommitted: ((CGRect) -> Void)?

    /// 撤销 / 重做请求。
    ///
    /// 有回调时由控制器执行：撤销恢复的选区可能属于另一块显示器，
    /// 只有控制器知道每个历史快照的归属，视图自己调 `editorState.undo()`
    /// 就绕过了这次「把选区放回原屏」的机会。
    /// 没有回调时（诊断直接构造视图）退回直接驱动编辑器。
    var onUndoRequested: (() -> Void)?
    var onRedoRequested: (() -> Void)?

    // MARK: - 交互状态

    /// 鼠标交互状态。
    enum Interaction {
        case idle
        /// 候选选区上的按下：还没决定这次是「单击确认」还是「拖拽重框」。
        ///
        /// 按下瞬间无法区分两者，而后果相差很大（确认 vs 丢掉候选重画），
        /// 因此先进这个状态，由 `mouseDragged` 的位移阈值裁决。
        case pending(anchor: CGPoint)
        /// 已确认选区外暗区的按下（尚无标注）：单击只取消标注选中不闪烁，拖动超过阈值再重新框选。
        case pendingRecreate(anchor: CGPoint, previousSelection: CGRect)
        /// 从 `anchor` 开始新建选区。
        case creating(anchor: CGPoint)
        /// 拖动选区内部移动。`grabOffset` 是按下点相对选区原点的偏移，
        /// 保存它可避免选区在按下瞬间跳到光标位置。
        case moving(grabOffset: CGPoint)
        /// 拖动某个手柄缩放。
        case resizing(handle: SelectionHandle)
        /// 拖动选中的标注（指针工具）。
        ///
        /// 存的是上一次换算出的**底图像素**位置，而不是按下点：
        /// 移动量按相邻两次像素位置之差累积，拖动过程中视图缩放或
        /// 取整误差都不会把标注推偏。
        case movingAnnotation(lastPixel: PixelPoint)
        /// 拖动选中标注的几何控制手柄。
        case resizingAnnotation(handle: AnnotationControlHandle)
    }

    var interaction: Interaction = .idle {
        // 活动手柄需要重绘才能显示强调色；选区拖拽起止需即时隐显工具栏。
        didSet {
            needsDisplay = true
            refreshToolbar()
        }
    }

    /// 正在被拖动的手柄（无则为 nil）。
    var activeHandle: SelectionHandle? {
        if case .resizing(let handle) = interaction { return handle }
        return nil
    }

    /// 指针当前悬停的手柄。仅用于强调色，不参与命中判定。
    var hoveredHandle: SelectionHandle? {
        didSet {
            guard hoveredHandle != oldValue else { return }
            // 悬停只改变手柄自身的强调色：只失效新旧两个手柄附近的小块脏区，
            // 不重绘整屏遮罩。选区/边框/标注都不受悬停影响（见 `SelectionChromeRenderer`）。
            invalidateHandleEmphasis(from: oldValue, to: hoveredHandle)
        }
    }

    /// 指针是否悬停在选区尺寸胶囊平移把手上（用于高亮边框视觉反馈）。
    var isHoveringSizeLabel = false {
        didSet {
            guard isHoveringSizeLabel != oldValue else { return }
            invalidateSizeLabelEmphasis()
        }
    }

    /// 当前是否正通过尺寸胶囊平移选区（用于激活态主题色高亮）。
    var isDraggingSizeLabel = false {
        didSet {
            guard isDraggingSizeLabel != oldValue else { return }
            invalidateSizeLabelEmphasis()
        }
    }

    /// 是否正在新建选区（框选过程中不显示调整控件）。
    /// 是否正在进行选区手势。
    ///
    /// 撤销/重做会把模型里的选区同步回视图，而拖动过程中视图自己维护临时值；
    /// 外部同步必须跳过进行中的手势，否则会把用户正在拖的框拽回去。
    /// 当前是否有有效选区（供诊断判断状态，不参与业务逻辑）。
    var hasSelection: Bool { effectiveSelection != nil }

    var isInteracting: Bool {
        if case .idle = interaction { return false }
        return true
    }

    var isCreating: Bool {
        if case .creating = interaction { return true }
        return false
    }

    // MARK: - 装饰尺寸

    /// 选区装饰的尺寸与阈值（角括号、抓手、命中半径、标签、阈值）。
    let decoration = SelectionDecoration.standard

    /// 绘制次数。仅在底图为 nil 时用于诊断。
    var drawCount = 0

    init(
        frame: NSRect,
        displayID: CGDirectDisplayID,
        cornerRadiusDefaults: UserDefaults = .standard
    ) {
        self.displayID = displayID
        self.scaleFactor = DisplayGeometry.scaleFactor(for: displayID)
        self.cornerRadiusDefaults = cornerRadiusDefaults
        // 初始化阶段直接赋值（属性观察器在 init 中不触发），从偏好恢复上次圆角。
        self.exportCornerRadius = SelectionCornerRadiusPreference.load(from: cornerRadiusDefaults)
        // 两个子层必须在 `super.init` 之前构造：`needsDisplay` 的 Swift 覆写
        // 在 AppKit 初始化期间就可能被调用，那时画布必须已经可用。
        let subviewFrame = NSRect(origin: .zero, size: frame.size)
        self.backdropView = OverlayBackdropView(frame: subviewFrame)
        self.canvasView = OverlayCanvasView(frame: subviewFrame)
        super.init(frame: frame)

        // 父视图本身不承载绘制内容（`wantsUpdateLayer` 已在下方声明），
        // 只作为底图层与画布层的容器。置为 layer-backed 是为了让子层
        // 的硬件合成路径确定可预期。
        wantsLayer = true
        addSubview(backdropView)
        addSubview(canvasView)
        canvasView.host = self
        canvasView.needsDisplay = true
        syncBackdropLayerConfiguration()

        // 设置页修改工具栏排序/分割线/默认属性后，现场刷新工具栏几何与样式。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(toolbarCustomizationDidChange(_:)),
            name: ToolbarCustomizationStore.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// 工具栏自定义配置变更通知（仅响应当前注入的存储实例）。
    @objc func toolbarCustomizationDidChange(_ notification: Notification) {
        if let store = notification.object as? ToolbarCustomizationStore,
           store !== toolbarCustomizationStore {
            return
        }
        refreshToolbar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayView 仅支持代码创建")
    }

    /// 左上原点。与 `CaptureScope` 的区域坐标（左上原点、显示器逻辑点）保持一致。
    override var isFlipped: Bool { true }

    /// 表示本视图可以成为第一响应者，从而接收 ESC。
    override var acceptsFirstResponder: Bool { true }

    // MARK: - 选区控制

    /// 清空选区（会话开始或取消时调用）。
    ///
    /// - Parameter notifying: 是否回调 `onSelectionChanged(nil)`。控制器在
    ///   同步「选区只属于某一块屏」时会静默重置其它屏：那些屏上的框只是
    ///   过期渲染，不是用户清空了选区；若照常回调，控制器会把刚刚提交的
    ///   选区当成一次新的「清空」再提交回去，造成递归与误清空。
    func resetSelection(notifying: Bool = true) {
        clearSpaceKeyState()
        isShortcutCheatSheetVisible = false
        isHoveringSizeLabel = false
        isDraggingSizeLabel = false
        isHoveringCornerBadge = false
        isDraggingCornerBadge = false
        lastDetectionProbePoint = nil
        lastDetectionProbePreference = nil
        detectionSession?.clearControlHierarchy()
        selectionRect = nil
        customToolbarOrigin = nil
        lastSelectionForToolbarOrigin = nil
        interaction = .idle
        hoveredHandle = nil
        pendingCandidate = nil
        selectionGestureChangedGeometry = false
        currentDetectionTarget = nil
        // 识别语义胶囊的文案同样属于候选态：选区清空后必须一并清掉，
        // 否则下一次会话/图片编辑的首帧会带着上一张图的旧标题。
        detectionTitle = nil
        detectionLayerName = nil
        lockedSelectionPressOrigin = nil
        // 「已有标注无法重框」的提示按会话计次：选区重置意味着新会话开始。
        didShowLockedSelectionHint = false
        // 选区被清空后放大镜不再跟随，缓存样本即刻失效。
        lastLoupeSample = nil
        if notifying {
            onSelectionChanged?(nil)
        }
    }

    /// 以编程方式设置选区（诊断与后续阶段的程序化构造使用）。
    func setSelection(_ rect: CGRect?) {
        guard let rect else {
            resetSelection()
            return
        }
        selectionRect = SelectionGeometry.clamp(rect, to: bounds)
        onSelectionChanged?(effectiveSelection)
    }

    /// 选区的像素尺寸，用于显示与导出。
    var selectionPixelSize: PixelSize? {
        guard let selection = effectiveSelection else { return nil }
        return CoordinateConversion.pixelRect(fromLogical: selection, scaleFactor: scaleFactor).size
    }

    /// 只在尺寸有效时才返回的选区。
    ///
    /// 拖拽起始瞬间是一个零尺寸矩形，此时不应绘制装饰，
    /// 也不应作为有效选区上报。
    /// 不是 private：诊断扩展在另一文件读取（滚动截图入口验证）。
    var effectiveSelection: CGRect? {
        guard let rect = selectionRect, rect.width >= 1, rect.height >= 1 else { return nil }
        return rect
    }

    // MARK: - 手柄布局

    /// 命中测试（含角、中点手柄及整边带状缩放热区；严格与当前导出圆角曲率同源）。
    func handle(at point: CGPoint, in selection: CGRect) -> SelectionHandle? {
        let decorated = SelectionHandleLayout.decoratedRect(for: selection)
        let currentRadii = SelectionChromeRenderer.borderRadii(
            for: selection,
            viewBounds: bounds,
            displayID: displayID,
            exportCornerRadius: exportCornerRadius,
            isConfirmed: isSelectionConfirmed,
            isCreating: isCreating
        )
        return SelectionHandleLayout.hit(
            at: point,
            decoratedRect: decorated,
            radii: currentRadii,
            decoration: decoration,
            activeHandle: activeHandle
        )
    }

    // MARK: - 标注工具栏

    /// 跟随选区的标注工具栏。
    ///
    /// 工具栏只显示状态并向上抛回调，编辑数据全部在 `editorState` 里。
    /// 用户手动拖动工具栏后的自定义位置（选区变动或重置时恢复自动避让）。
    var customToolbarOrigin: CGPoint?
    var lastSelectionForToolbarOrigin: CGRect?

    /// 像素放大镜视图与最近采样缓存。
    ///
    /// 缓存只服务于「同一物理像素内的高频鼠标微移」这一加速场景；
    /// 一旦放大镜隐藏（确认选区、离开窗口、进入录制/文字编辑等），
    /// 必须同步清空，否则按 `C` 取色会拿到过期位置的色值。
    lazy var loupeView = OverlayLoupeView(frame: .zero)
    var lastLoupeSample: LoupeSample?

    /// 放大镜此刻是否真正可见：既未隐藏，也仍挂在本视图层级上。
    var isLoupeVisible: Bool {
        !loupeView.isHidden && loupeView.superview != nil
    }

    lazy var toolbar: AnnotationToolbarView = {
        let view = AnnotationToolbarView()
        view.isHidden = true
        view.onSelectTool = { [weak self] tool in
            guard let self else { return }
            self.editorState?.select(tool)
            if self.colorPicker.isPresented,
               self.editorState?.style.color(for: tool) == nil {
                self.dismissColorPanel()
            }
            if let window = self.window {
                let mousePoint = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                self.updateCursor(at: mousePoint)
                self.updateLoupe(at: mousePoint)
            }
        }
        view.onSelectColor = { [weak self] color in
            self?.applyToolbarColor(color)
        }
        view.onSelectLineWidth = { [weak self] width in
            self?.applyToolbarLineWidth(width)
        }
        view.onSelectFontSize = { [weak self] size in
            self?.applyToolbarFontSize(size)
        }
        view.onSelectMosaicMode = { [weak self] mode in
            self?.editorState?.selectMosaicMode(mode)
        }
        view.onSelectMosaicEffectMode = { [weak self] mode in
            self?.editorState?.selectMosaicEffectMode(mode)
        }
        view.onToggleSketchy = { [weak self] in
            self?.editorState?.toggleSketchy()
        }
        view.onToggleFill = { [weak self] in
            self?.editorState?.toggleShapeFilled()
        }
        view.onToggleTextBold = { [weak self] in
            self?.editorState?.toggleTextBold()
        }
        view.onToggleTextItalic = { [weak self] in
            self?.editorState?.toggleTextItalic()
        }
        view.onCycleTextFontFamily = { [weak self] in
            self?.editorState?.cycleTextFontFamily()
        }
        view.onSelectSpotlightDimOpacity = { [weak self] opacity in
            self?.editorState?.selectSpotlightDimOpacity(opacity)
        }
        view.onSelectSpotlightShape = { [weak self] shape in
            self?.editorState?.selectSpotlightShape(shape)
        }
        view.onToggleSpotlightBlurBackground = { [weak self] in
            self?.editorState?.toggleSpotlightBlurBackground()
        }
        view.onCancel = { [weak self] in
            self?.requestCancel(source: .toolbar)
        }
        view.onSelectMosaicBlockSize = { [weak self] size in
            guard let self else { return }
            self.editorState?.selectMosaicBlockSize(size, scaleFactor: self.backdropScale)
        }
        view.onSelectMosaicBrushDiameter = { [weak self] diameter in
            self?.editorState?.selectMosaicBrushDiameter(diameter)
        }
        view.onOpenColorPanel = { [weak self] in
            self?.toggleColorPanel()
        }
        view.onIntrinsicSizeChanged = { [weak self] in
            self?.refreshToolbar()
        }
        view.onSliderGestureBegan = { [weak self] in
            self?.editorState?.beginEditTransaction()
        }
        view.onSliderGestureEnded = { [weak self] in
            self?.editorState?.commitEditTransaction()
        }
        view.onDragMove = { [weak self] delta in
            self?.moveToolbar(by: delta)
        }
        view.onResetPosition = { [weak self] in
            self?.resetToolbarPosition()
        }
        view.onUndo = { [weak self] in
            guard let self else { return }
            if let handler = self.onUndoRequested {
                handler()
            } else {
                self.editorState?.undo()
            }
        }
        view.onRedo = { [weak self] in
            guard let self else { return }
            if let handler = self.onRedoRequested {
                handler()
            } else {
                self.editorState?.redo()
            }
        }
        view.onLongScreenshot = { [weak self] in
            self?.onLongScreenshot?(self?.effectiveSelection)
        }
        view.onRecognizeText = { [weak self] in
            self?.onRecognizeText?(self?.effectiveSelection)
        }
        view.onSelectNumberingRadius = { [weak self] radius in
            self?.editorState?.selectNumberingRadius(radius)
        }
        view.onSelectMagnifierZoom = { [weak self] zoom in
            self?.editorState?.selectMagnifierZoom(zoom)
        }
        view.onSelectCurvedArrowBend = { [weak self] bend in
            self?.editorState?.selectCurvedArrowBend(bend)
        }
        view.onSelectArrowHeadScale = { [weak self] scale in
            self?.editorState?.selectArrowHeadScale(scale)
        }
        // Pin 走与「拷贝/保存」同一条合成路径：钉住的必须是**用户当前所见**
        //（含标注），而不是原始底图。
        view.onPin = { [weak self] in
            self?.performExport(.pin)
        }
        view.onRecord = { [weak self] in
            guard let self else { return }
            // 录制不做导出：把当前选区与识别目标一起交出去，由上层换算成 CaptureScope。
            // 目标要在这里一并交出——准备面板要据此提供「窗口/应用」范围选项，
            // 而识别结果是随鼠标移动变化的，事后再查已经不是用户点按钮时的那一个。
            self.onRecord?(self.effectiveSelection, self.currentDetectionTarget)
        }
        view.onCopy = { [weak self] in
            self?.performExport(.copy)
        }
        view.onSave = { [weak self] in
            self?.performExport(.save)
        }
        view.onSaveAs = { [weak self] format, forceAsk in
            self?.performExport(.saveAs(format: format, forceAsk: forceAsk))
        }
        // 删除按钮与键盘上的 Delete 走同一个收口（`deleteSelected`）：
        // 它同时清掉选中、记一步历史并通知控制器刷新。
        view.onDeleteSelected = { [weak self] in
            self?.editorState?.deleteSelected()
        }
        return view
    }()

    /// 按当前选区重新摆放工具栏，并同步它显示的状态。
    ///
    /// 候选态、拖拽新建/移动/缩放选区及窗体选择模式全程隐藏工具栏；
    /// 仅当选区已确认且未在拖拽选区时展示。
    func refreshToolbar() {
        if isRecordSetupActive || hidesToolbarForIntent || isWindowPickerMode {
            toolbar.isHidden = true
            return
        }
        guard let editorState,
              editorState.isSelectionConfirmed,
              !isAdjustingSelectionRect,
              let selection = effectiveSelection,
              backdrop != nil else {
            toolbar.isHidden = true
            return
        }

        if toolbar.superview == nil {
            addSubview(toolbar)
        }

        // 工具栏自定义：槽位顺序、自由分割线与隐藏工具由存储驱动。
        // 默认配置就是 `primaryTools + secondaryTools` 的既有顺序，布局逐点不变。
        toolbar.customizationProfile = toolbarCustomizationStore.profile(for: .screenshot)

        // 首次切换到某个工具：应用用户为该工具设置的初始默认属性（颜色/线宽/字号/马赛克强度等）。
        // 每个工具每个会话只应用一次，之后用户在工具栏上的调整不会再被覆盖。
        if editorState.tool != lastToolForDefaults {
            lastToolForDefaults = editorState.tool
            applyToolDefaultsIfNeeded(for: editorState.tool, editor: editorState)
        }

        toolbar.tool = editorState.tool
        toolbar.showsToolSelection = editorState.isSelectionConfirmed
        toolbar.style = editorState.style
        toolbar.canUndo = editorState.canUndo
        toolbar.canRedo = editorState.canRedo
        toolbar.allowsCaptureActions = allowsCaptureActions
        toolbar.hasSelectedAnnotation = editorState.hasSelectedAnnotation
        toolbar.selectedAnnotationMatchesTool = editorState.selectedAnnotationMatchesTool
        toolbar.selectedAnnotationIsText = selectedAnnotationIsText
        toolbar.selectedAnnotationIsHighlight = selectedAnnotationIsHighlight
        toolbar.selectedAnnotationColor = editorState.selectedAnnotationColor
        toolbar.activeFontSizeForToolbar = editorState.isEditingText
            ? editorState.textDraft?.fontSize
            : editorState.selectedTextLogicalFontSize(scaleFactor: pixelsPerPoint)
        let capabilities = selectedAnnotationStyleCapabilities
        toolbar.selectedAnnotationSupportsColor = capabilities.color
        toolbar.selectedAnnotationSupportsLineWidth = capabilities.lineWidth
        toolbar.selectedAnnotationSupportsSketchy = editorState.selectedAnnotationSupportsSketchy
        toolbar.selectedAnnotationIsSketchy = editorState.selectedAnnotationIsSketchy
        toolbar.selectedAnnotationSupportsFill = editorState.selectedAnnotationSupportsFill
        toolbar.selectedAnnotationIsFilled = editorState.selectedAnnotationIsFilled
        toolbar.selectedAnnotationIsBold = editorState.selectedAnnotationIsBold
        toolbar.selectedAnnotationIsItalic = editorState.selectedAnnotationIsItalic
        toolbar.selectedAnnotationFontFamily = editorState.selectedAnnotationFontFamily
        toolbar.selectedAnnotationIsSpotlight = editorState.selectedAnnotationIsSpotlight
        toolbar.selectedAnnotationSpotlightDimOpacity = editorState.selectedAnnotationSpotlightDimOpacity
        toolbar.selectedAnnotationSpotlightShape = editorState.selectedAnnotationSpotlightShape
        toolbar.selectedAnnotationSpotlightBlurBackground = editorState.selectedAnnotationSpotlightBlurBackground
        toolbar.selectedAnnotationSupportsMosaicEffect = editorState.selectedAnnotationSupportsMosaicEffect
        toolbar.selectedAnnotationMosaicMode = editorState.selectedAnnotationMosaicMode
        toolbar.selectedAnnotationMosaicBlockSize = editorState.selectedAnnotationMosaicIntensity.map {
            AnnotationStyle.logicalMosaicBlockSize(forPixelIntensity: $0, scaleFactor: backdropScale)
        }
        toolbar.hiddenSlots = appSettings?.toolbarHiddenSlots ?? []
        toolbar.isHidden = false

        // 输入中的文字也要跟随面板设置：改字号/颜色/粗斜体后，
        // 输入控件里的字必须立刻变，否则「看到的」与「提交的」不一致。
        syncTextEditor()

        if lastSelectionForToolbarOrigin != selection {
            lastSelectionForToolbarOrigin = selection
            customToolbarOrigin = nil
        }

        let gap: CGFloat = 8
        let safeInsets = effectiveSafeAreaInsets
        let layoutBounds = toolbarLayoutBounds
        let initialSize = toolbar.toolbarSize
        // 按尺寸胶囊实际停靠方向精确预留避让高度：胶囊在上方时工具栏紧贴下方，互不重叠也不留白缝。
        let labelFrame = sizeLabelDragRect()
        let labelIsAbove = labelFrame.map { $0.maxY <= selection.minY } ?? true
        let labelIsBelow = labelFrame.map { $0.minY >= selection.maxY } ?? false
        let belowReserve: CGFloat = labelIsBelow ? (decoration.labelHeight + gap) : 0
        let aboveReserve: CGFloat = labelIsAbove ? (decoration.labelHeight + gap) : 0

        toolbar.panelPlacement = AnnotationToolbarLayout.preferredPanelPlacement(
            selection: selection,
            toolbarSize: initialSize,
            labelReserve: belowReserve,
            aboveLabelReserve: aboveReserve,
            viewBounds: layoutBounds,
            gap: gap,
            safeInsets: safeInsets
        )

        let size = toolbar.toolbarSize
        let origin: CGPoint
        if let customBarOrigin = customToolbarOrigin {
            // `customToolbarOrigin` 锚定主栏自身的左上角坐标，而非外接大矩形：
            // 这样无论上方二级气泡展开还是收起，主栏在屏幕上 100% 纹丝不动，零上下跳动。
            let proposedContainerOrigin = CGPoint(
                x: customBarOrigin.x,
                y: customBarOrigin.y - toolbar.barOriginY
            )
            origin = clampedToolbarOrigin(
                proposedContainerOrigin,
                size: size,
                gap: gap,
                safeInsets: safeInsets,
                in: layoutBounds
            )
            self.customToolbarOrigin = CGPoint(
                x: origin.x,
                y: origin.y + toolbar.barOriginY
            )
        } else {
            origin = AnnotationToolbarLayout.toolbarOrigin(
                selection: selection,
                toolbarSize: size,
                labelReserve: belowReserve,
                aboveLabelReserve: aboveReserve,
                viewBounds: layoutBounds,
                gap: gap,
                safeInsets: safeInsets
            )
        }
        toolbar.frame = CGRect(origin: origin, size: size)
    }

    /// 首次切换到某个工具时，把工具栏自定义里的初始默认属性合并进编辑器样式。
    ///
    /// - 每个工具标识在每个会话只处理一次（无论是否真的存在自定义默认值）：
    ///   用户后续在工具栏上的手动调整不应在下一次切回该工具时被静默覆盖；
    /// - 合并是**一次性赋值** `editorState.style`，不会逐个字段触发多轮通知；
    /// - 赋值引发的 `onChange → refreshToolbar` 重入由 `lastToolForDefaults` 提前更新挡住。
    func applyToolDefaultsIfNeeded(
        for tool: AnnotationTool,
        editor: AnnotationEditorState
    ) {
        let identifier = tool.rawValue
        guard !appliedToolDefaultIdentifiers.contains(identifier) else { return }
        appliedToolDefaultIdentifiers.insert(identifier)
        guard let defaults = toolbarCustomizationStore
            .profile(for: .screenshot)
            .defaults(for: identifier) else {
            return
        }
        editor.style = EditorStyleStore.mergedStyle(
            editor.style,
            applying: defaults,
            for: tool
        )
    }

    /// 当前是否正在拖拽新建、平移或缩放选区本身（此类手势期间须隐藏工具栏）。
    var isAdjustingSelectionRect: Bool {
        switch interaction {
        case .creating, .moving, .resizing:
            return true
        default:
            return false
        }
    }

    /// 工具栏布局与钳制所参考的可见视口范围。
    ///
    /// 全屏覆盖层下直接等于 `bounds`；在独立图片/长截图可滚动编辑窗口内等于当前滚到的可视区，
    /// 确保滚动查看超长图时工具栏始终停留在可见区域内。
    var toolbarLayoutBounds: CGRect {
        if let scrollView = enclosingScrollView {
            let visible = scrollView.documentVisibleRect.intersection(bounds)
            if !visible.isNull && visible.width > 0 && visible.height > 0 {
                return visible
            }
        }
        return bounds
    }

    /// 计算当前窗口与屏幕物理刘海/菜单栏相交时的安全边距。
    var effectiveSafeAreaInsets: NSEdgeInsets {
        guard let window, let screen = window.screen else { return NSEdgeInsetsZero }
        // 仅当窗口顶边贴近屏幕顶边（全屏覆盖层）时，才需避让硬件刘海区域。
        guard window.frame.maxY >= screen.frame.maxY - 2 else { return NSEdgeInsetsZero }
        return screen.safeAreaInsets
    }

    func clampedToolbarOrigin(
        _ origin: CGPoint,
        size: CGSize,
        gap: CGFloat,
        safeInsets: NSEdgeInsets,
        in container: CGRect
    ) -> CGPoint {
        let minX = container.minX + max(gap, safeInsets.left + gap)
        let maxX = max(minX, container.maxX - max(gap, safeInsets.right + gap) - size.width)
        let minY = container.minY + max(gap, safeInsets.top + gap)
        let maxY = max(minY, container.maxY - max(gap, safeInsets.bottom + gap) - size.height)
        return CGPoint(
            x: min(max(minX, origin.x), maxX),
            y: min(max(minY, origin.y), maxY)
        )
    }

    /// 用户按住工具栏握把或空白处拖移位置（记录主栏自身原点，折叠上方气泡不跳动）。
    func moveToolbar(by delta: CGSize) {
        guard !toolbar.isHidden else { return }
        let safeInsets = effectiveSafeAreaInsets
        let proposed = CGPoint(
            x: toolbar.frame.origin.x + delta.width,
            y: toolbar.frame.origin.y + delta.height
        )
        let clamped = clampedToolbarOrigin(
            proposed,
            size: toolbar.frame.size,
            gap: 8,
            safeInsets: safeInsets,
            in: toolbarLayoutBounds
        )
        customToolbarOrigin = CGPoint(x: clamped.x, y: clamped.y + toolbar.barOriginY)
        toolbar.frame.origin = clamped
    }

    /// 双击拖拽握把或工具栏空白处一键复位到选区默认停靠位置。
    func resetToolbarPosition() {
        customToolbarOrigin = nil
        refreshToolbar()
    }

    /// 选中的标注是否是文字（面板据此显示字号档位）。
    var selectedAnnotationIsText: Bool {
        guard let kind = editorState?.selectedAnnotation?.kind else { return false }
        if case .text = kind { return true }
        return false
    }

    /// 选中的标注是否是高亮荧光笔（面板据此切换半透明色板）。
    var selectedAnnotationIsHighlight: Bool {
        guard let kind = editorState?.selectedAnnotation?.kind else { return false }
        if case .highlight = kind { return true }
        return false
    }

    /// 选中的标注有哪些可改的样式槽。
    ///
    /// 面板只摆**真的会生效**的控件：高亮没有线宽，马赛克既没有颜色也没有线宽
    ///（它是像素处理，改样式无从体现）。否则用户会点到一个个「没反应」的滑块。
    var selectedAnnotationStyleCapabilities: (color: Bool, lineWidth: Bool) {
        guard let kind = editorState?.selectedAnnotation?.kind else {
            return (color: false, lineWidth: false)
        }
        switch kind {
        case .mosaic, .mosaicStroke, .spotlight:
            return (color: false, lineWidth: false)
        case .highlight, .text:
            // 高亮只有填充色；文字的颜色可改，粗细由字号表达。
            return (color: true, lineWidth: false)
        default:
            return (color: true, lineWidth: true)
        }
    }

    // MARK: - 选中标注的样式

    /// 工具栏取色。
    ///
    /// 绘制优先模式下，只要当前存在选中标注（无论指针或绘图工具），取色同时更新选中标注与默认样式。
    func applyToolbarColor(_ color: RGBAColor) {
        editorState?.selectColor(color)
    }

    /// 工具栏线宽（滑块）。语义同 `applyToolbarColor`。
    func applyToolbarLineWidth(_ width: Double) {
        editorState?.selectLineWidth(width)
    }

    /// 工具栏字号（文字工具或选中文字时）。语义同 `applyToolbarColor`。
    func applyToolbarFontSize(_ size: Double) {
        editorState?.selectFontSize(size, scaleFactor: backdropScale)
    }


    // MARK: - 编辑器与取色器宿主

    /// 文字输入控件（生命周期与输入法规则见 `OverlayTextEditor`）。
    ///
    /// 回调在首次使用时配置：`lazy` 让闭包能安全引用 `self`，不必把这段
    /// 配置塞进已经很长的 `init`。
    lazy var textEditorHost: OverlayTextEditor = {
        let host = OverlayTextEditor()
        host.onTextChange = { [weak self] text in
            self?.editorState?.updateTextDraft(text)
        }
        host.onMaxWidthChange = { [weak self] maxWidth in
            self?.editorState?.updateTextDraftMaxWidth(maxWidth)
        }
        // 贴边钳制后输入框会被推回选区内：把最终原点同步回草稿，
        // 回车提交时 CoreText 才会画在预览所在的位置，而不是在右/下边缘被裁掉。
        host.onOriginChange = { [weak self] origin in
            self?.editorState?.updateTextDraftOrigin(origin)
        }
        host.onCommit = { [weak self] in self?.commitTextEditing() }
        host.onCancel = { [weak self] in self?.cancelTextEditing() }
        return host
    }()

    /// 取色器面板的生命周期与摆放（见 `OverlayColorPickerPresenter`）。
    let colorPicker = OverlayColorPickerPresenter()

}

// MARK: - 覆盖层窗口

/// 铺满单块显示器的非激活面板。
final class OverlayWindow: NSPanel, NSWindowDelegate {

    /// 用户点击系统关闭按钮（红叉）或通过 `performClose` 关窗时的回调。
    var onWindowWillClose: (() -> Void)?

    /// 显示器内逻辑点矩形 → AppKit 屏幕坐标矩形。
    ///
    /// 用**本窗口自身**的 frame 做基准：覆盖层窗口正好铺满一台显示器，
    /// 其 `origin` 就是该显示器在 AppKit 坐标下的原点，其高度就是该显示器的翻转量。
    ///
    /// 为什么不能放在 `OverlayView` 上：视图的 frame 是**窗口内**坐标，
    /// 不含窗口在屏幕上的原点，用它算出来的是屏幕上的错误位置。
    ///
    /// 也不能自己拿「主屏高度」做翻转——多显示器时每块屏的翻转量不同，
    /// 非主屏上的选区会被算到屏幕外（实测表现为控制条与准备面板贴到屏幕边角）。
    func appKitScreenRect(forLocalRect rect: CGRect) -> CGRect {
        CGRect(
            x: frame.origin.x + rect.minX,
            y: frame.origin.y + frame.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// 全局左上原点矩形 → AppKit 屏幕坐标矩形。
    ///
    /// 与 `appKitScreenRect(forLocalRect:)` 的分工：那个处理**本显示器内**的
    /// 矩形（翻转量取本屏高度），这个处理**跨屏**矩形——窗口可以横跨两块屏，
    /// 而 AppKit 全局坐标的原点只有主屏左下角一个，故翻转量取主屏高度。
    static func appKitScreenRect(forGlobalRect rect: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return rect }
        return CGRect(
            x: rect.minX,
            y: primary.frame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    let displayID: CGDirectDisplayID
    let overlayView: OverlayView
    /// 是否为全屏冻结覆盖层（区别于独立图片/窗体编辑窗口）。
    private let isFullScreenOverlay: Bool

    /// 图片编辑模式的窗口。
    ///
    /// 与截图覆盖层共用同一套 `OverlayView`（选区、标注、工具栏、导出），
    /// 区别只在窗口尺寸与层级：这里不是铺满一块屏，而是围着图片本身；
    /// 通过居中 `NSScrollView` 承载严格等比的 `OverlayView`，既避免小图被单边拉扁，
    /// 又让超长截图可以按 1:1 清晰度滚轮浏览与精准标注。
    private var scrollBoundsObserver: NSObjectProtocol?

    init(imageFrame: NSRect, canvasSize: CGSize? = nil, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        self.isFullScreenOverlay = false
        let effectiveCanvasSize = canvasSize ?? imageFrame.size
        self.overlayView = OverlayView(
            frame: NSRect(origin: .zero, size: effectiveCanvasSize),
            displayID: displayID
        )

        super.init(
            contentRect: imageFrame,
            // 图片编辑器需要可见的关闭按钮：它不像截图覆盖层那样按 ESC 就走，
            // 用户可能在这里停留很久。标题栏同时给出「这是一张图」的身份。
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = "编辑图片"
        isOpaque = true
        backgroundColor = AnShotTheme.previewCanvasBackground
        level = .floating
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        // 图片编辑器允许被外部录屏看到：用户可能正是在给教程录素材。
        sharingType = .readOnly
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isMovableByWindowBackground = false
        contentMinSize = CGSize(
            width: min(360, imageFrame.width),
            height: min(240, imageFrame.height)
        )
        collectionBehavior = [.fullScreenAuxiliary, .stationary]
        delegate = self

        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: imageFrame.size))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AnShotTheme.previewCanvasBackground
        scrollView.hasVerticalScroller = effectiveCanvasSize.height > imageFrame.height + 1
        scrollView.hasHorizontalScroller = effectiveCanvasSize.width > imageFrame.width + 1
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let clipView = CenteredClipView(frame: scrollView.bounds)
        clipView.drawsBackground = true
        clipView.backgroundColor = AnShotTheme.previewCanvasBackground
        clipView.postsBoundsChangedNotifications = true
        scrollView.contentView = clipView
        scrollView.documentView = overlayView
        // 初始定位到顶部，超长截图打开后从最上方开始阅读与标注。
        overlayView.scroll(.zero)

        scrollBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak overlayView] _ in
            MainActor.assumeIsolated {
                overlayView?.refreshToolbar()
            }
        }

        contentView = scrollView
    }

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        self.isFullScreenOverlay = true
        self.overlayView = OverlayView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            displayID: displayID
        )

        super.init(
            contentRect: screen.frame,
            // `.nonactivatingPanel` 必须在此传入，事后修改无效。
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // 不透明背景 + 黑色：窗口显示瞬间若视图尚未绘制，看到的是黑屏而非桌面透出。
        isOpaque = true
        backgroundColor = .black
        // 注意顺序：`isFloatingPanel = true` 内部会把 `level` 重置为 `.floating`（3），
        // 必须在它**之后**再设置 `level = .screenSaver`（1000），才能真正压过顶部菜单栏（.mainMenu = 24）
        // 与全屏应用窗口，确保顶部框选虚线可见且顶部状态栏区域可接收鼠标吸附事件。
        isFloatingPanel = true
        level = .screenSaver
        becomesKeyOnlyIfNeeded = false
        hasShadow = false
        // 本应用激活策略为 .accessory，失焦是常态，不可因此隐藏覆盖层。
        hidesOnDeactivate = false
        // 生命周期由 OverlayController 显式管理。
        isReleasedWhenClosed = false
        // 不使用系统出现/消失动画，避免可见的淡入延迟。
        animationBehavior = .none
        // 不参与其它录屏 / 屏幕共享的窗口捕获。
        //
        // 本应用自己的截图与录制走 SCStream / SCScreenshotManager 的显示器采集，
        // 不受 `sharingType` 影响（导出拿到的仍是覆盖层之下的桌面）；
        // 但外部录屏、会议共享走窗口级捕获时会把整个截图界面录进去。
        // 覆盖层铺满全屏、层级又高于菜单栏，一旦入镜整段视频都会被挡住，
        // 因此明确声明「不可被共享」。
        sharingType = .none
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isMovable = false
        isMovableByWindowBackground = false
        minSize = screen.frame.size
        maxSize = screen.frame.size

        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        contentView = overlayView
    }

    /// 全屏冻结覆盖层原样保持 `screen.frame`，杜绝 macOS 避让菜单栏把窗口向下推 24–37pt 造成的画面跳动。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if isFullScreenOverlay {
            return frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    /// `.borderless` 窗口默认不能成为 key window；重写以接收 ESC。
    ///
    /// 配合 `.nonactivatingPanel`，成为 key window 不会激活本应用，
    /// 因此前台应用的标题栏应保持活跃外观（P3 验收判据之一）。
    override var canBecomeKey: Bool { true }

    /// 覆盖层不需要成为 main window。
    override var canBecomeMain: Bool { false }

    /// 显示但**不**抢焦点。
    func presentWithoutActivating() {
        orderFrontRegardless()
    }

    /// 非文字编辑态下优先响应覆盖层画布级快捷键，避免被常驻 Edit 主菜单吞掉 ⌘A / ⌘C / ⌘Z。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !overlayView.isEditingText,
           !overlayView.isEditingNumbering,
           !overlayView.isRecordSetupActive,
           !overlayView.isRecordingPickActive,
           event.modifierFlags.contains(.command),
           let command = OverlayKeyCommand.parse(event) {
            overlayView.performCommand(command)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func windowWillClose(_ notification: Notification) {
        overlayView.clearSpaceKeyState()
        if let observer = scrollBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
            scrollBoundsObserver = nil
        }
        onWindowWillClose?()
    }

    func windowDidResignKey(_ notification: Notification) {
        overlayView.clearSpaceKeyState()
    }

    func windowDidResize(_ notification: Notification) {
        overlayView.refreshToolbar()
    }
}

/// 当文档视图尺寸小于滚动视口时自动居中的 `NSClipView`（用于独立图片编辑窗口展示小图不拉伸）。
private final class CenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return constrained }
        let docFrame = documentView.frame
        if constrained.width > docFrame.width {
            constrained.origin.x = -((constrained.width - docFrame.width) / 2).rounded()
        }
        if constrained.height > docFrame.height {
            constrained.origin.y = -((constrained.height - docFrame.height) / 2).rounded()
        }
        return constrained
    }
}

// MARK: - 顶部对齐的输入框

/// 让文字从框顶开始排版的 `NSTextFieldCell`。
///
/// 系统默认把单行文字在框内垂直居中、并留出内边距；
/// 那样输入框里的字与 CoreText 按「左上角 + 基线」定位出来的字对不上，
/// 用户会看到「输入时一个位置、提交后另一个位置」。
/// 覆写绘制/编辑矩形让文字贴着框顶，输入预览与最终渲染才一致。
final class TopAlignedTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var result = rect
        // 水平方向**不留**内边距：输入预览必须与提交后的渲染落点一致，
        // 留边会让用户在输入时看到的字比实际提交后的位置偏移几个点。
        // 垂直方向贴合框顶，使 frame.origin 就是文字的左上角。
        result.size.height = cellSize(forBounds: rect).height
        return result
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect {
        drawingRect(forBounds: rect)
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(
            withFrame: drawingRect(forBounds: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            event: event
        )
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: drawingRect(forBounds: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }
}

