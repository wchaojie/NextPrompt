import Cocoa
import Foundation

// MARK: - 悬浮窗主控制器

/// 管理悬浮窗的生命周期、数据文件轮询、前台应用显隐联动、拖拽落盘与提示词填充动作
final class OverlayController: NSObject, NSApplicationDelegate {
    let dataDir: URL
    let pluginRoot: URL
    let nodeBin: String

    var panel: NonActivatingPanel!
    var shadowCardView: RoundedShadowCardView!
    var clipContainer: NSView!
    var effectView: NSVisualEffectView!
    var surfaceTintView: OverviewSurfaceTintView!
    var borderOverlayView: RoundedBorderOverlayView!
    var rootContainer: NSView!
    /// 独立常驻的无边框像素小怪兽窗口与内容容器（与建议小窗口可同时显示）
    var petPanel: NonActivatingPanel!
    var petRootContainer: NSView!
    var currentCornerRadius: CGFloat = OverviewTheme.panelCornerRadius
    /// 透明窗口四周留给自定义双层圆角阴影自然衰减的安全外边距（避免边缘裁切出硬边）
    let shadowInset: CGFloat = 28

    var windowState: OverlayWindowState
    /// 当前在建议小窗口中展示的会话状态（可能为最新会话或用户翻看的历史会话）
    var currentThread: ThreadState?
    /// 最新一条会话状态（始终用于驱动常驻小怪兽颜色、状态气泡与新建议自动展开）
    var latestThread: ThreadState?
    /// 全量有效历史会话摘要（按最近更新时间降序排列，供 APP / CLI / IDE Tab 计数与筛选）
    var allHistorySummaries: [ConversationSummary] = []
    /// 当前选中的客户端筛选 Tab（有新对话更新时自动切至对应端最新一条）
    var activeClientTab: ClientFilterTab = .app
    /// 存在新更新待查看的客户端 Tab 集合（对应 Tab 胶囊展示珊瑚红提示圆点）
    var unreadTabs: Set<ClientFilterTab> = []
    /// 尚未被用户点击或操作的会话 ID 集合（在会话行时间后展示未操作圆点，点击会话或操作建议后清除）
    var unactedConversationIds: Set<String> = []
    /// 是否已完成首次会话状态基线采样（防止应用刚启动时给所有历史会话误亮未操作圆点）
    var hasObservedConversationBaseline: Bool = false
    /// 各会话最近一次观察到的摘要状态基线（用于区分新一轮建议就绪与无变化轮询）
    var lastObservedConversationStates: [String: (status: String, updatedAt: Int, suggestionCount: Int)] = [:]
    /// 各会话最近一次就绪建议内容指纹（用于在标题延迟写回仅刷新 updatedAt 时避免误复亮未操作圆点）
    var lastReadySuggestionsDigest: [String: String] = [:]
    /// 各端最新会话指纹基线（用于判断哪个端产生了新建议更新，首次启动仅建基线不误亮）
    var lastObservedTabKeys: [ClientFilterTab: String] = [:]
    /// 各端上一次观察到的最新会话 ID（用于区分新建议到达与归档/删除引起的次新回退）
    var lastObservedTabNewestIds: [ClientFilterTab: String] = [:]
    /// 上一次渲染的客户端筛选 Tab，用于判断何时播放 Tab 滑动与内容切换过渡动画
    var lastRenderedClientTab: ClientFilterTab? = nil
    /// 完整模式下常驻的 Tab 下方内容区容器，用于切换 Tab 时承载原生 CATransition 交叉淡入淡出
    var tabContentContainer: NSView? = nil
    /// 上一次构建内容区时采用的横/竖向布局标记（变化时重建 tabContentContainer 以切换约束）
    var lastBuiltHorizontalLayout: Bool? = nil
    /// 上一次构建内容区时采用的整体缩放比例（变化时重建 tabContentContainer 以更新边距约束）
    var lastBuiltScale: CGFloat? = nil
    /// 上一次构建内容区时是否显示了 Tab 切换栏（变化时重建 tabContentContainer 以更新顶部/左侧约束）
    var lastBuiltShowClientTabBar: Bool? = nil
    /// 上一次构建内容区时是否显示了竖向分区标题（变化时重建 tabContentContainer 以更新顶部/底部约束）
    var lastBuiltShowSectionHeaders: Bool? = nil
    /// 各客户端 Tab 竖向会话列表的最近滚动偏移量（重建界面时恢复，避免刷新回弹顶部）
    var verticalTitleScrollOffsets: [ClientFilterTab: CGFloat] = [:]
    /// 是否正在展示悬浮窗内嵌设置页
    var showingSettings: Bool = false
    /// 从横向布局切入竖向设置页前暂存的窗口原点（未手动拖动或改缩放时，返回横向布局可复原原位置）
    var preSettingsHorizontalOrigin: NSPoint? = nil
    /// 是否正在展示「提示词优化」临时视图
    var showingOptimize: Bool = false
    /// 最近一次提示词优化的内存态上下文与结果（含原文、候选档位与来源目标）
    var optimizeState: PromptOptimizeState = .idle
    /// 提示词优化异步请求代次，用于防止取消或再次触发后旧进程覆盖最新状态
    var optimizeGeneration: Int = 0
    /// 当前正在运行的提示词优化后台子进程引用（退出或重试时主动终止）
    var activeOptimizeProcess: Process? = nil
    /// 优化视图期间监测输入框发送清空的轻量定时器（填入后用户手动回车发送时自动切回建议页）
    var optimizeAutoExitMonitorTimer: Timer? = nil
    /// 标记本次优化视图是否已向目标输入框填入过候选或原文
    var optimizeDidFillInput: Bool = false
    /// 发起优化时命中的目标文本输入框 AX 句柄（用于选区精确重选与第三方通用输入框回填校验）
    var activeOptimizeInputElement: AXUIElement? = nil
    /// 竖向完整模式下默认直接展示的最近会话标题行数（与 config.json 的 overlayVisibleSessions 同步）
    var maxVisibleVerticalTitles: Int = 5
    /// 竖向完整模式下会话列表最多渲染的历史会话总数上限（与 config.json 的 overlayMaxSessions 同步）
    var maxTotalVerticalTitles: Int = 20
    /// 设置页背景不透明度滑块防抖保存定时器
    var settingsSaveTimer: Timer?
    /// 设置页背景不透明度百分比标签弱引用
    weak var settingsOpacityValueLabel: NSTextField?
    /// 设置页界面缩放百分比标签弱引用
    weak var settingsScaleValueLabel: NSTextField?
    /// 设置页界面缩放刻度滑块弱引用（用于拖动期间读取最新值及双击复位）
    weak var settingsScaleSlider: NSSlider?
    /// 上一次观察到的全局最新会话键（用于判断何时触发自动切换 Tab 并回到最新）
    var lastObservedGlobalLatestKey: String? = nil
    /// 上一次观察到的全局最新会话 ID（用于识别因归档/删除触发的静默回退）
    var lastObservedGlobalLatestId: String? = nil
    /// 单会话宿主目录与状态缓存（按 threads/<cid>.json mtime 失效，避免轮询重复解码）
    var threadHostMetaCache: [String: CachedThreadHostMeta] = [:]
    /// 单会话 annotations/<cid>.pbtxt 归档状态缓存（按 mtime + size 失效，文件未变时不重读）
    var pbtxtArchiveCache: [String: CachedArchiveCheck] = [:]
    /// 上一轮同步处于宿主归档隐藏态的会话 ID 集合（用于识别取消归档后的静默恢复）
    var lastArchivedConversationIds: Set<String> = []
    /// 上一次观察到的 Antigravity APP 聚焦窗口标题（仅在标题实际变化或同名会话切换时同步浮窗）
    var lastObservedAppWindowTitle: String? = nil
    /// 上一次观察到的 Antigravity APP 聚焦会话 ID（用于同名 fork 会话间按查看时间精准切换）
    var lastObservedAppFocusedCid: String? = nil
    /// 主动点击浮窗切换 APP 会话时的短暂同步抑制截止时间，避免 APP 尚未完成切换时旧标题把浮窗抢回
    var suppressAppTitleSyncUntil: Date = .distantPast
    /// 当前 Tab 下按最近更新时间降序排列的历史会话 ID 列表（索引 0 为该端最新会话）
    var recentConversationIds: [String] = []
    /// 当前手动选中的历史会话 ID；为 nil 时表示自动跟随最新会话
    var selectedConversationId: String? = nil
    var currentModel: String = "gemini-helium-low"
    /// 提示词优化是否注入当前会话轻量上下文（与 config.json 的 optimizeWithContext 双向同步）
    var optimizeWithContext: Bool = true
    /// 提示词优化独立模型（空串表示跟随 currentModel，与 config.json 的 optimizeModel 双向同步）
    var optimizeModel: String = ""
    /// 当前配置的界面语言（"auto" 或 8 语种代码，与 config.json 的 language 双向同步）
    var currentLanguage: String = "auto"
    /// 自动预测总开关（与 config.json 的 enabled 双向同步）
    var autoPredictEnabled: Bool = true
    /// 三端平等客户端开关（与 config.json 的 enableApp / enableCli / enableIde 双向同步，至少开启 1 项）
    var enableApp: Bool = true
    var enableCli: Bool = false
    var enableIde: Bool = false

    /// 当前已启用的客户端 Tab 列表（固定按 APP / CLI / IDE 顺序排列，至少包含 1 项）
    var enabledClientTabs: [ClientFilterTab] {
        var tabs: [ClientFilterTab] = []
        if enableApp { tabs.append(.app) }
        if enableCli { tabs.append(.cli) }
        if enableIde { tabs.append(.ide) }
        return tabs.isEmpty ? [.app] : tabs
    }

    /// 是否展示客户端 Tab 切换条（开启的客户端数 >= 2 时才显示）
    var shouldShowClientTabBar: Bool {
        enabledClientTabs.count >= 2
    }

    /// 设置页快捷键列表当前应展示的动作键（开启客户端数 < 2 时隐藏全部 3 项 Tab 快捷键；否则仅展示已启用端）
    var visibleShortcutKeys: [ShortcutActionKey] {
        let showTabs = shouldShowClientTabBar
        return ShortcutActionKey.allCases.filter { key in
            switch key {
            case .tabApp: return showTabs && enableApp
            case .tabCli: return showTabs && enableCli
            case .tabIde: return showTabs && enableIde
            default: return true
            }
        }
    }

    /// 当前实际允许拦截的全局快捷键动作键集合（提示词优化总开关关闭时不拦截 optimizePrompt，避免吞掉前台按键）
    var activeHotkeyKeys: Set<ShortcutActionKey> {
        var keys = Set(visibleShortcutKeys)
        if !overlayOptimizeAnchorEnabled {
            keys.remove(.optimizePrompt)
        }
        return keys
    }

    /// 首次无三端配置时按本机已安装应用推导默认单开端（与后端 config.mjs 规则完全一致）：
    /// 装了 Antigravity.app -> 仅开 APP；未装 APP 但装了 Antigravity IDE.app -> 仅开 IDE；两者均无 -> 仅开 CLI
    /// - Returns: 推导出的三端开关三元组
    static func detectDefaultClientSwitches() -> (app: Bool, cli: Bool, ide: Bool) {
        let fm = FileManager.default
        let homeApps = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications")
        let appCandidates = [
            "/Applications/Antigravity.app",
            homeApps.appendingPathComponent("Antigravity.app").path,
        ]
        if appCandidates.contains(where: { fm.fileExists(atPath: $0) }) {
            return (true, false, false)
        }
        let ideCandidates = [
            "/Applications/Antigravity IDE.app",
            homeApps.appendingPathComponent("Antigravity IDE.app").path,
        ]
        if ideCandidates.contains(where: { fm.fileExists(atPath: $0) }) {
            return (false, false, true)
        }
        return (false, true, false)
    }
    /// 悬浮窗外层底色不透明度（对应 config.json 的 overlayOpacity，范围 0.3～1.0，支持热更新）
    var overlayOpacity: CGFloat = 0.85
    /// 悬浮窗整体缩放比例（对应 config.json 的 overlayScale，范围 0.8～1.2，步进 0.1；内部 +0.2 换算实际倍率）
    var overlayScale: CGFloat = 1.0
    /// 是否启用 NSVisualEffectView 实时磨砂玻璃（对应 config.json 的 overlayGlassEnabled，支持热更新）
    var overlayGlassEnabled: Bool = true
    /// 是否跟随 Antigravity APP 聚焦窗口自动切换会话（对应 config.json 的 overlaySyncFocusedConversation）
    var overlaySyncFocusedConversation: Bool = true
    /// 多 Tab 跨端预测加载中是否立即切换 Tab（对应 config.json 的 overlaySwitchTabWhileGenerating，默认关闭）
    var overlaySwitchTabWhileGenerating: Bool = false
    /// 竖向展开态是否显示各分区标题（对应 config.json 的 overlayShowSectionHeaders，默认开启）
    var overlayShowSectionHeaders: Bool = true
    /// 是否在 Antigravity APP / IDE 聊天输入框旁显示跟随的优化小图标（对应 config.json 的 overlayOptimizeAnchorEnabled）
    var overlayOptimizeAnchorEnabled: Bool = true
    /// 输入框跟随优化小图标的独立悬浮面板与按钮引用
    var optimizeAnchorPanel: NonActivatingPanel? = nil
    var optimizeAnchorButton: OptimizeAnchorButtonView? = nil
    /// 前台为 Antigravity APP / IDE 期间用于校准跟随浮标位置的轻量定时器
    var optimizeAnchorTimer: Timer? = nil
    /// 最近一次实际提交探测的单调时钟，供定时校准避开刚处理过的事件。
    var lastAnchorProbeUptime: TimeInterval = 0
    /// 打字或光标变化期间的浮标重定位防抖定时器（避免连续输入时高频横跳）
    var optimizeAnchorDebounceTimer: Timer? = nil
    /// 监听目标应用窗口移动/缩放/焦点变更的 macOS AXObserver
    var optimizeAnchorObserver: AXObserver? = nil
    /// 当前 AXObserver 绑定的目标应用 PID
    var optimizeAnchorObservedPid: pid_t = 0
    /// 缓存的当前合法文本输入框节点引用、所属进程、Bundle ID 与来源类型（避免每次坐标校准都重扫整棵 AX 树）
    var cachedAnchorInputElement: AXUIElement? = nil
    var cachedAnchorInputPid: pid_t = 0
    var cachedAnchorInputStrict: Bool = false
    var cachedAnchorBundleId: String? = nil
    var cachedAnchorIsAntigravity: Bool = false
    /// 跟随浮标当前是否处于「选中部分文本」模式（同步驱动悬停提示区分选区与全文）
    var optimizeAnchorSelectionMode: Bool = false
    /// 上一次完整遍历 AX 树查找输入框的时间戳（用于节流重扫）
    var lastAnchorFullScanTime: Date = .distantPast
    /// 浮标追踪代次号（停止追踪或切换前台应用时自增，用于在途后台结果返回时丢弃过期数据）
    var anchorSyncGeneration: UInt64 = 0
    /// 连续全扫未命中合法输入框的次数（用于指数退避，减少无输入框场景下的后台 AX 树遍历 CPU）
    var anchorConsecutiveMissCount: Int = 0
    /// 缓存运行中的 Antigravity 桌面端 / IDE 主进程引用与上次未命中全量扫描时间（必须强引用，避免 temporary NSRunningApplication 被 autorelease 回收后在 2s 节流窗内误判未运行）
    var cachedAntigravityDesktopApp: NSRunningApplication? = nil
    var lastAntigravityDesktopLookupTime: Date = .distantPast
    var cachedAntigravityIdeApp: NSRunningApplication? = nil
    var lastAntigravityIdeLookupTime: Date = .distantPast
    /// 当前生效的全局快捷键配置（对应 config.json 的 overlayShortcuts，支持热更新与设置页录制）
    var overlayShortcuts: OverlayShortcutConfig = .defaults
    /// 设置页当前正在录制的快捷键动作键；非 nil 时临时暂停全局热键拦截
    var recordingShortcutKey: ShortcutActionKey? = nil
    /// 设置页快捷键录制期间的本地键盘监听句柄（无 CGEventTap 权限时兜底）
    var shortcutRecordMonitor: Any? = nil
    /// 设置页快捷键录制自动超时定时器（15 秒无操作自动退出录制，避免键盘长时被拦截）
    var shortcutRecordTimeoutTimer: Timer? = nil
    /// 设置页快捷键录制按钮映射（用于原地刷新状态而不重置滚动条）
    var shortcutRecorderButtons: [ShortcutActionKey: AnyObject] = [:]
    /// 设置页快捷键单项清除按钮映射
    var shortcutClearButtons: [ShortcutActionKey: HoverIconButton] = [:]
    /// 设置页「恢复默认」快捷键按钮弱引用
    weak var shortcutResetAllButton: NSButton?
    /// 设置页顶栏折叠按钮弱引用（修改隐藏快捷键时原地同步 Hover 提示）
    weak var settingsCollapseButton: HoverIconButton?
    /// 设置页顶栏轻提示标签弱引用（原地展示冲突/保存提示，避免重建滚动视图）
    weak var settingsToastLabel: NSTextField?
    /// 设置页顶栏轻提示自动消失定时器
    var settingsToastTimer: Timer? = nil
    var lastDataSignature: String = ""
    var lastConfigMtime: Date?
    var pollTimer: Timer?
    /// 仅在主线程替换整轮快照，保证观察到的版本与本轮读取顺序一致。
    var pollSnapshot: OverlayPollSnapshot?
    var lastMaintenanceTime = ProcessInfo.processInfo.systemUptime
    var lastTitleMinute = Int(Date().timeIntervalSince1970 / 60)
    /// 弱引用时间标签，切换页面时不持有已卸载的视图。
    let titleTimestamps = NSMapTable<NSTextField, NSNumber>.weakToStrongObjects()
    var usageRefreshTimer: Timer?
    var toastTimer: Timer?
    /// Option（⌥）+ 鼠标左键任意位置拖动悬浮窗的本地事件监听器
    var optionDragMonitor: Any?
    private var isOptionDraggingPanel: Bool = false
    private var optionDragStartScreenPoint: NSPoint = .zero
    private var optionDragStartWindowOrigin: NSPoint = .zero
    /// 主悬浮窗当前是否正在被鼠标拖动（拖动期间禁用自动出屏回弹）
    var isPanelBeingDragged: Bool = false
    /// 独立桌宠当前是否正在被鼠标拖动（拖动期间禁用自动出屏回弹）
    var isPetBeingDragged: Bool = false
    /// 本次拖动开始时主悬浮窗所处的边缘吸附滑轨集合（左/右/下/上）
    var activeDragSnapEdges: SnapEdgeSet = []
    /// 最新一次从 usage-monitor 获取的 Gemini 配额快照
    var usageQuota: UsageQuotaSnapshot? = nil
    /// 上一次渲染到底部时间列的重置倒计时键（用于在轮询时仅在跨分钟变化时就地刷新）
    var lastDisplayedResetKey: String = ""
    /// 配额自动刷新间隔（分钟，与 config.json 的 quotaRefreshMinutes 实时同步，范围 1..60）
    var quotaRefreshMinutes: Int = 3
    /// 是否正在后台刷新用量数据
    var isRefreshingUsage: Bool = false
    /// 底部用量栏子视图弱引用（Gemini / Claude 两行就地刷新文本、悬停热区与状态，避免重绘卡片列表）
    weak var usageRowContainer: HoverTooltipContainerView?
    weak var usageDotView: NSView?
    weak var usageSummaryLabel: NSTextField?
    weak var usageProgressSeparator: NSTextField?
    weak var usageProgressTrack: NSView?
    weak var usageProgressFill: NSView?
    var usageProgressFillWidth: NSLayoutConstraint?
    weak var claudeUsageRowContainer: HoverTooltipContainerView?
    weak var claudeUsageDotView: NSView?
    weak var claudeUsageSummaryLabel: NSTextField?
    weak var claudeUsageProgressSeparator: NSTextField?
    weak var claudeUsageProgressTrack: NSView?
    weak var claudeUsageProgressFill: NSView?
    var claudeUsageProgressFillWidth: NSLayoutConstraint?
    weak var claudeUsageTimeLabel: NSTextField?
    weak var usageTimeLabel: NSTextField?
    weak var usageRefreshButton: HoverIconButton?
    var termSignalSource: DispatchSourceSignal?
    var intSignalSource: DispatchSourceSignal?
    /// 全局快捷键管理器（右 Command + 1/2/3 填入，右 Command + 右 Option + 1/2/3 发送，右 Command + A/C/I/R/H/P/M/L/D/T/←/→/⌫ 工具控制）
    var hotkeyManager: GlobalHotkeyManager?
    var toastMessage: String?
    /// 当前轻提示归属的建议卡片 ID；为 nil 时作为全局提示展示
    var toastTargetItemId: String?
    var toastShowPermissionAction: Bool = false
    /// 已执行过点击填充、复制或发送操作的建议指纹集合（用于整张提示词卡片置灰反馈）
    var usedSuggestionKeys: Set<String> = []
    /// 已使用建议指纹的插入顺序队列（用于超出上限时按 FIFO 淘汰旧记录，控制常驻内存占用）
    var usedSuggestionOrder: [String] = []
    /// 允许保留的已使用建议指纹最大数量
    let maxUsedSuggestionHistory: Int = 256
    var isAntigravityActive: Bool = true
    /// Antigravity 主窗口当前是否在任意显示器的活跃 Space 上可见（未最小化、未隐藏、未切走）
    var isAntigravityVisibleOnScreen: Bool = true

    /// 悬浮窗当前是否应保持显示（开启图钉时全局常驻，否则跟随 Antigravity 主窗口可见性）
    var shouldShowOverlay: Bool {
        windowState.alwaysVisible || isAntigravityVisibleOnScreen
    }
    var lastAccessibilityTrusted: Bool = false
    /// Antigravity 全局插件目录中 Next Prompt 插件的安装状态
    var pluginInstallStatus: PluginInstallStatus = PluginInstaller.inspect()
    /// 是否正在执行内置离线插件包的一键安装或更新
    var isInstallingPlugin: Bool = false
    /// 本次启动是否已执行过插件自动版本检查与升级（每个进程周期仅自动触发一次，失败时静默降级为手动更新）
    var hasAttemptedAutoPluginUpdate: Bool = false
    /// 上一次观察到的状态变更键，用于判断最小化时是否弹出气泡或自动展开
    var lastObservedStatusKey: String? = nil
    /// 上一次应用到桌面独立小怪兽的动画状态键（避免 0.9s 轮询重建中断正在播放的动画）
    var lastPetAnimationKey: String? = nil
    /// 右键菜单手动预览的 Clawd 姿态名；为 nil 时跟随实时会话状态
    var manualPetPose: String? = nil
    /// 当前活跃的桌面独立小怪兽按钮、Clawd 像素视图与清空历史确认气泡锚点视图弱引用
    weak var activePetButton: DraggableHeaderView?
    weak var activePetView: ClawdSpriteView?
    weak var clearHistoryAnchor: NSView?
    /// 展开/最小化过渡动画序号，防止快速连点触发旧回调覆盖新状态
    var transitionGeneration: Int = 0
    /// 是否正处于展开窗三阶段尺寸切换过渡动画中（防止后台 0.9s 轮询调用 rebuildUI 中断动画或覆写目标位置）
    var isAnimatingExpandedResize: Bool = false
    /// 展开窗尺寸切换动画期间是否收到了被延后的常规数据刷新（淡入完成后按需补刷）
    var deferredRefreshAfterResizeAnimation: Bool = false
    /// 像素宠物吸附动画序号，防止拖拽打断吸附动画时旧回调把宠物拉回
    var petDockAnimationGeneration: Int = 0
    /// 标记展开建议小窗口是否已完成首次定位（后续内容高度变化仅微调高度）
    var hasPositionedExpandedPanel: Bool = false

    /// 展开态悬浮卡片基准尺寸（随 overlayScale 等比缩放；设置页与正常模式共享同一高度）
    var expandedWidth: CGFloat { OverlayScale.s(350) }
    var expandedHeight: CGFloat { OverlayScale.s(352) }
    var horizontalExpandedWidth: CGFloat { OverlayScale.s(1060) }
    var horizontalExpandedHeight: CGFloat { OverlayScale.s(118) }
    /// 竖向模式底部配额区高度（开启分区标题时含「模型配额」标题 14pt + 间距 4pt，关闭时收紧为 48pt）
    var usageFooterHeight: CGFloat { OverlayScale.s(overlayShowSectionHeaders ? 66 : 48) }
    var horizontalUsageFooterHeight: CGFloat { OverlayScale.s(30) }
    var compactUsageFooterHeight: CGFloat { OverlayScale.s(22) }
    /// 底部 Gemini 与 Claude 重置倒计时列的统一宽度（随缩放比例同步调整）
    var usageTimeSlotWidth: CGFloat { OverlayScale.s(40) }
    /// 当前展开态窗口视觉宽度（精简态与设置页统一采用竖向宽度，主界面与优化视图随横/竖向切换）
    var activeExpandedWidth: CGFloat {
        if windowState.compactMode || showingSettings {
            return expandedWidth
        }
        return windowState.horizontalLayout ? horizontalExpandedWidth : expandedWidth
    }
    /// 当前竖向完整模式下标题列表区域（含下方分隔横线及上下间距）的实际目标高度（设置页统一复用竖向高度）
    var verticalTitleAreaHeight: CGFloat {
        guard !windowState.compactMode && (!windowState.horizontalLayout || showingSettings) else {
            return 0
        }
        let total = recentConversationIds.count
        let isGenerating = currentThread?.status == "generating"
        let hasBannerToast = !(toastMessage ?? "").isEmpty
        // 标题列表下方的 1pt 分隔横线及上下各 6pt（缩放后）间距
        let dividerSpan = OverlayScale.s(6) * 2 + 1
        if total == 0 {
            // 无历史记录时仅在有动态提示、预测中或已暂停时占位 1 行
            return (hasBannerToast || isGenerating || !autoPredictEnabled)
                ? (OverlayScale.s(20) + dividerSpan)
                : 0
        }
        let maxTotal = max(1, maxTotalVerticalTitles)
        let cappedTotal = min(total, maxTotal)
        let effectiveVisible = max(1, min(maxVisibleVerticalTitles, maxTotal))
        let visibleRows = min(effectiveVisible, cappedTotal)
        let rowH = OverlayScale.s(20)
        let rowGap = OverlayScale.s(2)
        let height = CGFloat(visibleRows) * rowH + CGFloat(max(0, visibleRows - 1)) * rowGap
        return height + dividerSpan
    }
    /// 与竖向内容区共用逐项取整后的顶部留白，分隔线恒为 1 点。
    var verticalBodyTopInset: CGFloat {
        let header = OverlayScale.s(12) + OverlayScale.s(24) + 2 * OverlayScale.s(8) + 1
        let section = overlayShowSectionHeaders ? OverlayScale.s(14) + OverlayScale.s(4) : 0
        let tabs = shouldShowClientTabBar ? OverlayScale.s(24) + OverlayScale.s(8) : 0
        return header + section + tabs
    }

    /// 始终为三张完整卡片预留空间。逐项缩放会产生半点误差，低估高度会让系统反复撑开窗口并重建图形缓冲。
    var verticalPanelHeight: CGFloat {
        let section = overlayShowSectionHeaders ? OverlayScale.s(14) + OverlayScale.s(4) : 0
        let cards = 3 * SuggestionCardView.fixedHeight + 4 * OverlayScale.s(3) + 2
        let minimum = verticalBodyTopInset + section + cards + OverlayScale.s(9)
        let nominal = OverlayScale.s(324) + (overlayShowSectionHeaders ? OverlayScale.s(36) : 0)
            - (shouldShowClientTabBar ? 0 : OverlayScale.s(32))
        let footer = UsageQuotaLoader.isAvailable ? usageFooterHeight : 0
        return ceil(max(minimum, nominal) + verticalTitleAreaHeight + footer)
    }

    /// 当前展开态窗口视觉高度（设置页统一使用竖向高度；提示词优化视图按内容自适应；竖向隐藏 Tab 栏时同步收紧 32pt，横向保持等高）
    var activeExpandedHeight: CGFloat {
        if showingOptimize && !showingSettings {
            return optimizeExpandedHeight
        }
        if windowState.horizontalLayout && !showingSettings {
            return UsageQuotaLoader.isAvailable
                ? (horizontalExpandedHeight + horizontalUsageFooterHeight)
                : horizontalExpandedHeight
        }
        return verticalPanelHeight
    }
    var compactExpandedHeight: CGFloat {
        let base = SuggestionCardView.fixedHeight + OverlayScale.s(16)
        return UsageQuotaLoader.isAvailable ? (base + compactUsageFooterHeight) : base
    }
    /// 默认与 Antigravity 右侧 Overview 卡片右边缘对齐的窗口右内边距（pt）
    let overviewRightInset: CGFloat = 27
    /// 桌面独立 Clawd 像素画布尺寸（基准 72×64pt，随 overlayScale 等比缩放）
    var collapsedWidth: CGFloat { OverlayScale.s(72) }
    var collapsedHeight: CGFloat { OverlayScale.s(64) }

    /// 使用命令行解析的数据目录、插件根目录和 Node 路径初始化控制器
    /// - Parameters:
    ///   - dataDir: 插件持久数据目录 URL
    ///   - pluginRoot: 插件代码根目录 URL
    ///   - nodeBin: 稳定 Node 可执行路径
    init(dataDir: URL, pluginRoot: URL, nodeBin: String) {
        self.dataDir = dataDir
        self.pluginRoot = pluginRoot
        self.nodeBin = nodeBin
        self.windowState = OverlayController.loadWindowState(dataDir: dataDir)
        let detected = OverlayController.detectDefaultClientSwitches()
        self.enableApp = detected.app
        self.enableCli = detected.cli
        self.enableIde = detected.ide
        I18n.shared.configure(pluginRoot: pluginRoot, language: nil)
        super.init()
        self.activeClientTab = self.enabledClientTabs[0]
    }

    /// 应用启动完成：预加载配置、写入 PID 文件、构建悬浮窗、监听前台应用与数据变化
    /// - Parameter notification: 系统启动通知
    func applicationDidFinishLaunching(_ notification: Notification) {
        writePidFile()
        setupSignalHandlers()
        lastAccessibilityTrusted = InputInjector.isAccessibilityTrusted(prompt: false)
        pluginInstallStatus = PluginInstaller.inspect()
        // 在构建窗口前先加载 config.json，避免冷启动时先按 100% 创建再闪切到用户缩放比
        checkConfigForShutdown()
        currentCornerRadius = OverlayScale.s(OverviewTheme.panelCornerRadius)
        applyAppearanceMode(rebuild: false)
        setupPanel()
        setupPetPanel()
        setupOptimizeAnchor()
        observeFrontmostApplication()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        setupGlobalHotkeys()
        setupOptionDragMonitor()
        refreshData(forceRender: true)
        updateVisibilityForFrontmostApp()
        syncOptimizeAnchorVisibility(forceRescan: true)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
            self?.tickPoll()
        }
        if let timer = pollTimer {
            RunLoop.main.add(timer, forMode: .common)
        }

        // 若本机已安装 usage-monitor，启动时先启动定时刷新
        if UsageQuotaLoader.isAvailable {
            refreshUsageQuota()
            rescheduleUsageTimer()
        }

        // 启动时静默检查一次已安装插件版本，落后于当前 .app 内置版本时自动原子升级
        autoUpdatePluginOnLaunchIfNeeded()
    }

    /// 按当前 quotaRefreshMinutes 重建配额自动刷新定时器
    func rescheduleUsageTimer() {
        usageRefreshTimer?.invalidate()
        usageRefreshTimer = nil
        guard UsageQuotaLoader.isAvailable else { return }
        let interval = TimeInterval(max(1, min(60, quotaRefreshMinutes)) * 60)
        usageRefreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshUsageQuota()
        }
        if let timer = usageRefreshTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// 将 windowState.appearanceMode 应用到全局 NSApp 与双悬浮面板
    /// - Parameter rebuild: 是否在应用后同步强制重绘卡片与底栏
    func applyAppearanceMode(rebuild: Bool) {
        let mode = OverlayAppearanceMode.from(windowState.appearanceMode)
        NSApp.appearance = mode.nsAppearance
        panel?.appearance = mode.nsAppearance
        effectView?.appearance = mode.nsAppearance
        petPanel?.appearance = mode.nsAppearance
        optimizeAnchorPanel?.appearance = mode.nsAppearance
        optimizeAnchorButton?.refreshVisualStyle()
        effectView?.needsDisplay = true
        surfaceTintView?.needsDisplay = true
        borderOverlayView?.needsDisplay = true
        shadowCardView?.updateShadowStyle()
        shadowCardView?.needsDisplay = true
        if rebuild {
            lastDataSignature = ""
            rebuildUI()
            applyUsageFooterState()
        }
    }

    /// 退出前清理 PID 文件与定时器
    /// - Parameter notification: 系统退出通知
    func applicationWillTerminate(_ notification: Notification) {
        teardownOptimizeAnchor()
        setShowingOptimize(false)
        stopShortcutRecording()
        if let monitor = optionDragMonitor {
            NSEvent.removeMonitor(monitor)
            optionDragMonitor = nil
        }
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        hotkeyManager?.unregisterAll()
        pollTimer?.invalidate()
        usageRefreshTimer?.invalidate()
        toastTimer?.invalidate()
        if settingsSaveTimer != nil {
            settingsSaveTimer?.invalidate()
            settingsSaveTimer = nil
            updateConfigValues(["overlayOpacity": Double(overlayOpacity)])
        }
        cleanupPidFileIfOwned()
    }

    /// 注册本地鼠标事件监听：按住 Option（⌥）+ 左键可在完整版悬浮窗任意位置拖动（精简版改为直接拖动底部用量区域），且不误触内部按钮
    func setupOptionDragMonitor() {
        if let old = optionDragMonitor {
            NSEvent.removeMonitor(old)
            optionDragMonitor = nil
        }
        optionDragMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self = self, let targetPanel = self.panel else {
                return event
            }
            switch event.type {
            case .leftMouseDown:
                guard event.window === targetPanel,
                      !self.windowState.collapsed,
                      !self.windowState.compactMode,
                      !self.windowState.positionLocked else {
                    return event
                }
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                // 仅当按住单独的 Option（⌥）键时拦截并启动整窗拖动，避免干扰 Cmd+Option 等组合键
                guard mods == .option else {
                    return event
                }
                FloatingTooltipPresenter.shared.hide()
                ConfirmBubblePresenter.shared.hide()
                self.isOptionDraggingPanel = true
                self.optionDragStartScreenPoint = NSEvent.mouseLocation
                self.optionDragStartWindowOrigin = targetPanel.frame.origin
                self.beginPanelEdgeDrag()
                return nil

            case .leftMouseDragged:
                guard self.isOptionDraggingPanel else {
                    return event
                }
                let current = NSEvent.mouseLocation
                let dx = current.x - self.optionDragStartScreenPoint.x
                let dy = current.y - self.optionDragStartScreenPoint.y
                let proposed = NSPoint(
                    x: self.optionDragStartWindowOrigin.x + dx,
                    y: self.optionDragStartWindowOrigin.y + dy
                )
                let nextOrigin = self.filterPanelDragOrigin(
                    proposed: proposed,
                    startOrigin: self.optionDragStartWindowOrigin,
                    dx: dx,
                    dy: dy
                )
                targetPanel.setFrameOrigin(nextOrigin)
                // 已吸附的像素宠物同步逐帧跟随悬浮窗移动
                self.syncDockedPetPosition(animated: false, persist: false)
                return nil

            case .leftMouseUp:
                guard self.isOptionDraggingPanel else {
                    return event
                }
                self.isOptionDraggingPanel = false
                self.persistExpandedOrigin()
                return nil

            default:
                return event
            }
        }
    }

    /// 按当前 overlayShortcuts 配置及可见快捷键集合注册全局快捷键监听器（未启用/隐藏的 Tab 快捷键直接放行）
    func setupGlobalHotkeys() {
        let manager = GlobalHotkeyManager(
            shortcuts: overlayShortcuts,
            enabledKeys: activeHotkeyKeys
        ) { [weak self] action in
            guard let self = self else { return }
            switch action {
            case .fillSuggestion(let index):
                self.performFillByHotkey(index: index, autoSend: false)
            case .sendSuggestion(let index):
                self.performFillByHotkey(index: index, autoSend: true)
            case .optimizePrompt:
                self.handleOptimizePromptByHotkey()
            case .toggleOptimizePrompt:
                self.handleToggleOptimizeEnabled()
            case .restoreOriginalPrompt:
                if self.showingOptimize {
                    self.handleRestoreOriginalPromptTap()
                }
            case .selectClientTab(let tab):
                guard self.shouldShowClientTabBar, self.enabledClientTabs.contains(tab) else { return }
                self.handleSelectClientTab(tab)
                if self.windowState.collapsed {
                    self.setCollapsed(false, animated: true)
                }
            case .regenerate:
                if self.showingOptimize {
                    self.handleReoptimizeTap()
                } else {
                    self.handleRegenerateTap()
                }
            case .toggleCollapsed:
                self.toggleCollapsed()
            case .historyBack:
                self.handleHistoryBack()
            case .historyForward:
                self.handleHistoryForward()
            case .clearHistory:
                // 空分类或悬浮窗不可见时不强行展开面板，避免静默改变折叠状态
                guard !self.recentConversationIds.isEmpty, self.shouldShowOverlay else { return }
                if self.windowState.collapsed {
                    self.setCollapsed(false, animated: false)
                }
                if let anchor = self.clearHistoryAnchor {
                    self.handleClearHistory(anchor)
                }
            case .togglePause:
                self.handleTogglePause()
            case .toggleCompactMode:
                self.handleToggleCompactMode()
            case .toggleHorizontalLayout:
                self.handleToggleHorizontalLayout()
            case .cycleAppearanceMode:
                self.handleCycleAppearanceMode()
            case .toggleAlwaysVisible:
                self.handleToggleAlwaysVisible()
            case .toggleSettings:
                self.handleToggleSettings()
            }
        }
        manager.onPassthroughKeyDown = { [weak self] in
            self?.scheduleImmediateAnchorSync()
        }
        manager.registerAll()
        self.hotkeyManager = manager
    }

    /// 注册 SIGTERM 与 SIGINT 信号处理，强引用信号源并在收到信号时清理 PID 后立即退出
    func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.hotkeyManager?.unregisterAll()
            self?.cleanupPidFileIfOwned()
            exit(0)
        }
        termSource.resume()
        self.termSignalSource = termSource

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.hotkeyManager?.unregisterAll()
            self?.cleanupPidFileIfOwned()
            exit(0)
        }
        intSource.resume()
        self.intSignalSource = intSource
    }

    /// 初始化无边框毛玻璃悬浮面板并定位到上次记忆坐标（或主屏右下偏中默认位）
    func setupPanel() {
        let initialHeight = windowState.compactMode ? compactExpandedHeight : activeExpandedHeight
        let initialCardSize = NSSize(width: activeExpandedWidth, height: initialHeight)
        let initialWindowRect = NSRect(
            x: 0,
            y: 0,
            width: initialCardSize.width + shadowInset * 2,
            height: initialCardSize.height + shadowInset * 2
        )
        panel = NonActivatingPanel(contentRect: initialWindowRect)

        // 最外层纯透明画布，留出四周 shadowInset 透明边距承载柔和圆角阴影
        let outerCanvas = NSView(frame: initialWindowRect)
        outerCanvas.wantsLayer = true
        outerCanvas.layer?.backgroundColor = NSColor.clear.cgColor
        outerCanvas.autoresizingMask = [.width, .height]

        shadowCardView = RoundedShadowCardView(frame: .zero)
        shadowCardView.cornerRadius = currentCornerRadius
        shadowCardView.updateShadowStyle()
        shadowCardView.translatesAutoresizingMaskIntoConstraints = false
        outerCanvas.addSubview(shadowCardView)

        // 连续圆角裁剪容器，承载毛玻璃背景、内容视图与抗锯齿描边
        clipContainer = NSView(frame: .zero)
        clipContainer.wantsLayer = true
        clipContainer.layer?.backgroundColor = NSColor.clear.cgColor
        clipContainer.layer?.cornerRadius = currentCornerRadius
        clipContainer.layer?.cornerCurve = .continuous
        clipContainer.layer?.masksToBounds = true
        clipContainer.translatesAutoresizingMaskIntoConstraints = false
        shadowCardView.addSubview(clipContainer)

        // 磨砂玻璃底层视图（.underWindowBackground + behindWindow + active + 9-slice maskImage，降低切 Space 闪灰）
        effectView = NSVisualEffectView(frame: .zero)
        effectView.material = .underWindowBackground
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = Self.makeRoundedMaskImage(cornerRadius: currentCornerRadius)
        effectView.appearance = OverlayAppearanceMode.from(windowState.appearanceMode).nsAppearance
        effectView.isHidden = !overlayGlassEnabled
        effectView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(effectView)

        surfaceTintView = OverviewSurfaceTintView(frame: .zero)
        surfaceTintView.surfaceOpacity = overlayOpacity
        surfaceTintView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(surfaceTintView)

        rootContainer = NSView(frame: .zero)
        rootContainer.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(rootContainer)

        borderOverlayView = RoundedBorderOverlayView(frame: .zero)
        borderOverlayView.cornerRadius = currentCornerRadius
        borderOverlayView.translatesAutoresizingMaskIntoConstraints = false
        shadowCardView.addSubview(borderOverlayView)

        NSLayoutConstraint.activate([
            shadowCardView.topAnchor.constraint(equalTo: outerCanvas.topAnchor, constant: shadowInset),
            shadowCardView.bottomAnchor.constraint(equalTo: outerCanvas.bottomAnchor, constant: -shadowInset),
            shadowCardView.leadingAnchor.constraint(equalTo: outerCanvas.leadingAnchor, constant: shadowInset),
            shadowCardView.trailingAnchor.constraint(equalTo: outerCanvas.trailingAnchor, constant: -shadowInset),

            clipContainer.topAnchor.constraint(equalTo: shadowCardView.topAnchor),
            clipContainer.bottomAnchor.constraint(equalTo: shadowCardView.bottomAnchor),
            clipContainer.leadingAnchor.constraint(equalTo: shadowCardView.leadingAnchor),
            clipContainer.trailingAnchor.constraint(equalTo: shadowCardView.trailingAnchor),

            effectView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),
            effectView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),

            surfaceTintView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            surfaceTintView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),
            surfaceTintView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            surfaceTintView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),

            rootContainer.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            rootContainer.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),
            rootContainer.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            rootContainer.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),

            borderOverlayView.topAnchor.constraint(equalTo: shadowCardView.topAnchor),
            borderOverlayView.bottomAnchor.constraint(equalTo: shadowCardView.bottomAnchor),
            borderOverlayView.leadingAnchor.constraint(equalTo: shadowCardView.leadingAnchor),
            borderOverlayView.trailingAnchor.constraint(equalTo: shadowCardView.trailingAnchor),
        ])

        panel.contentView = outerCanvas
        applySavedOrDefaultExpandedPosition(size: initialWindowRect.size)
    }

    /// 初始化独立常驻的无边框像素小怪兽窗口，并定位到小怪兽自己独立保存的坐标
    func setupPetPanel() {
        let petWindowSize = NSSize(
            width: collapsedWidth + shadowInset * 2,
            height: collapsedHeight + shadowInset * 2
        )
        let petRect = NSRect(origin: .zero, size: petWindowSize)
        petPanel = NonActivatingPanel(contentRect: petRect)
        // 高于建议悬浮窗（.floating），且低于确认气泡/状态气泡/右键菜单（.popUpMenu），保证宠物始终不被卡片遮挡
        petPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)

        let outerCanvas = NSView(frame: petRect)
        outerCanvas.wantsLayer = true
        outerCanvas.layer?.backgroundColor = NSColor.clear.cgColor
        outerCanvas.autoresizingMask = [.width, .height]

        petRootContainer = NSView(frame: .zero)
        petRootContainer.translatesAutoresizingMaskIntoConstraints = false
        outerCanvas.addSubview(petRootContainer)

        NSLayoutConstraint.activate([
            petRootContainer.topAnchor.constraint(equalTo: outerCanvas.topAnchor, constant: shadowInset),
            petRootContainer.bottomAnchor.constraint(equalTo: outerCanvas.bottomAnchor, constant: -shadowInset),
            petRootContainer.leadingAnchor.constraint(equalTo: outerCanvas.leadingAnchor, constant: shadowInset),
            petRootContainer.trailingAnchor.constraint(equalTo: outerCanvas.trailingAnchor, constant: -shadowInset),
        ])

        petPanel.contentView = outerCanvas
        let origin = savedOrDefaultOrigin(for: petWindowSize, collapsed: true)
        let clamped = clampFrameToVisibleScreen(NSRect(origin: origin, size: petWindowSize))
        petPanel.setFrame(clamped, display: false)
        if windowState.petDockedToTop && !windowState.collapsed {
            syncDockedPetPosition(animated: false, persist: false)
        }
    }

    /// 生成用于 NSVisualEffectView 的 9-slice 可拉伸圆角遮罩图
    /// - Parameter cornerRadius: 圆角半径（pt）
    /// - Returns: 带 capInsets 的圆角遮罩 NSImage
    private static func makeRoundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let r = max(0, cornerRadius)
        let edge = r * 2 + 1
        let size = NSSize(width: edge, height: edge)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        return image
    }

    /// 同步更新连续圆角裁剪、自定义圆角阴影路径与抗锯齿描边圆角
    /// - Parameter radius: 目标圆角半径
    func applyCornerRadius(_ radius: CGFloat) {
        if currentCornerRadius != radius {
            currentCornerRadius = radius
            shadowCardView.cornerRadius = radius
            clipContainer.layer?.cornerRadius = radius
            effectView?.maskImage = Self.makeRoundedMaskImage(cornerRadius: radius)
            borderOverlayView.cornerRadius = radius
        }
    }

    /// 同步更新桌宠独立窗口尺寸并刷新像素精灵倍率（按底部中心锚定，避免放大后悬浮离地）
    func syncPetPanelScale() {
        guard petPanel != nil else { return }
        let targetSize = NSSize(
            width: collapsedWidth + shadowInset * 2,
            height: collapsedHeight + shadowInset * 2
        )
        if abs(petPanel.frame.width - targetSize.width) > 0.5 || abs(petPanel.frame.height - targetSize.height) > 0.5 {
            var nextFrame = petPanel.frame
            let oldMidX = nextFrame.midX
            let oldBottom = nextFrame.minY
            nextFrame.size = targetSize
            nextFrame.origin.x = oldMidX - targetSize.width / 2.0
            nextFrame.origin.y = oldBottom
            let clamped = clampFrameToVisibleScreen(nextFrame)
            petPanel.setFrame(clamped, display: true, animate: false)
        }
        activePetView?.pixelSize = 2.5 * OverlayScale.effective
        activePetView?.needsDisplay = true
    }

    /// 监听系统应用切换、Space 切换、隐藏/显示与退出通知，跟随 Antigravity 主窗口在任意显示器的可见性
    func observeFrontmostApplication() {
        isAntigravityActive = checkIsAntigravityFrontmost(NSWorkspace.shared.frontmostApplication)
        isAntigravityVisibleOnScreen = checkIsAntigravityVisibleOnScreen()
        let nc = NSWorkspace.shared.notificationCenter
        let observedNotifications: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ]
        for name in observedNotifications {
            nc.addObserver(
                self,
                selector: #selector(handleActiveAppChanged(_:)),
                name: name,
                object: nil
            )
        }
    }

    /// 已知常用独立终端 Bundle ID（全部小写），聚焦时自动切换至 CLI 标签并支持终端提示词优化
    static let knownTerminalBundleIds: Set<String> = [
        "com.googlecode.iterm2",
        "com.apple.terminal",
        "com.mitchellh.ghostty",
        "com.github.wez.wezterm",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "co.zeit.hyper",
        "org.tabby",
    ]

    /// 响应系统前台应用、Space 或应用可见性变更事件（激活目标应用时按方案 A 自动切换端标签）
    /// - Parameter notification: 工作区通知
    @objc func handleActiveAppChanged(_ notification: Notification) {
        if notification.name == NSWorkspace.didActivateApplicationNotification {
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                ?? NSWorkspace.shared.frontmostApplication
            isAntigravityActive = checkIsAntigravityFrontmost(app)
            autoSwitchClientTabIfNeeded(for: app)
            if isAntigravityActive {
                syncFocusedAppConversationIfNeeded(force: true)
            }
        }
        // 全局常驻（alwaysVisible）且切 Space 时不强制重排窗口，避免切桌面打断 WindowServer 合成
        let isSpaceChange = (notification.name == NSWorkspace.activeSpaceDidChangeNotification)
        let shouldForce = !(isSpaceChange && windowState.alwaysVisible)
        refreshAntigravityVisibility(force: shouldForce)
        syncOptimizeAnchorVisibility(forceRescan: isSpaceChange || notification.name == NSWorkspace.didActivateApplicationNotification)
    }

    /// 根据当前聚焦应用自动切换 APP / CLI / IDE 标签（方案 A：目标分类为空时不切换；终端优先定位对应最近 CLI 会话）
    /// - Parameter app: 当前激活的前台应用
    func autoSwitchClientTabIfNeeded(for app: NSRunningApplication?) {
        // 优化视图或设置页打开期间禁止因前台应用切换触发强制重绘，防止「填入」激活目标应用时闪断当前操作
        guard !showingOptimize, !showingSettings else { return }
        guard let app = app,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular,
              let bid = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !bid.isEmpty else {
            return
        }

        let targetTab: ClientFilterTab
        var preferredCid: String? = nil

        if bid == "com.google.antigravity" {
            targetTab = .app
        } else if bid == "com.google.antigravity-ide" {
            targetTab = .ide
        } else {
            guard enableCli else { return }
            let cliIds = historyIds(for: .cli)
            // 优先匹配已记录在该终端 sourceAppBundleId 下的最新一条 CLI 会话（兼容 VS Code/Cursor 内置终端及多终端）
            let matchedCliCid = cliIds.first { cid in
                guard let thread = loadThreadState(conversationId: cid) else { return false }
                let sourceBid = thread.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                return !sourceBid.isEmpty && sourceBid == bid
            }
            if let matched = matchedCliCid {
                targetTab = .cli
                preferredCid = matched
            } else if Self.knownTerminalBundleIds.contains(bid) {
                targetTab = .cli
            } else {
                // 无关应用保持当前标签不变
                return
            }
        }

        // 未启用的客户端禁止自动切换
        guard enabledClientTabs.contains(targetTab) else { return }

        let targetIds = historyIds(for: targetTab)
        // 方案 A：目标分类暂无记录时跳过，避免切换到 0/0 空态
        guard !targetIds.isEmpty else { return }

        // 已处于目标客户端 Tab 且未命中更精确的终端会话时，保留当前正在查看的历史会话不重置回第 1 条
        if activeClientTab == targetTab {
            if let cid = preferredCid, targetIds.contains(cid) {
                let targetSelectedId: String? = (cid == targetIds.first) ? nil : cid
                if currentThread?.conversationId == cid && selectedConversationId == targetSelectedId {
                    if unreadTabs.remove(targetTab) != nil {
                        lastDataSignature = ""
                        refreshData(forceRender: true)
                    }
                    return
                }
                ConfirmBubblePresenter.shared.hide()
                unreadTabs.remove(targetTab)
                selectedConversationId = targetSelectedId
                lastDataSignature = ""
                refreshData(forceRender: true, preserveCurrentViewing: false)
                return
            }
            if unreadTabs.remove(targetTab) != nil {
                lastDataSignature = ""
                refreshData(forceRender: true)
            }
            return
        }

        let targetSelectedId: String?
        if let cid = preferredCid, targetIds.contains(cid), cid != targetIds.first {
            targetSelectedId = cid
        } else {
            targetSelectedId = nil
        }

        ConfirmBubblePresenter.shared.hide()
        unreadTabs.remove(targetTab)
        activeClientTab = targetTab
        selectedConversationId = targetSelectedId
        lastDataSignature = ""
        refreshData(forceRender: true, preserveCurrentViewing: false)
    }

    /// 判断当前已启用的目标客户端是否在任意显示器的活跃 Space 上可见（取消全局置顶图钉时驱动自动显隐）：
    /// - 开启 APP 时检测 Antigravity 桌面端窗口；
    /// - 开启 IDE 时同步检测 Antigravity IDE 窗口；
    /// - 仅开启 CLI（未开 APP/IDE）时保底保持可见，避免纯 CLI 用户取消图钉后悬浮窗消失；
    /// - 多端同时开启 CLI 时，前台处于已知终端或已记录来源终端也保持可见。
    /// - Returns: 可见返回 true，否则返回 false
    func checkIsAntigravityVisibleOnScreen() -> Bool {
        if enableApp && findAntigravityDesktopWindowFrame() != nil {
            return true
        }
        if enableIde && findAntigravityIdeWindowFrame() != nil {
            return true
        }
        if enableCli {
            if !enableApp && !enableIde {
                return true
            }
            if isFrontmostKnownOrTrackedTerminal() {
                return true
            }
        }
        return false
    }

    /// 判断指定应用是否为已知终端或曾记录过 CLI 会话的来源终端（兼容 Orca / VS Code / Ghostty 等）
    /// - Parameter app: 待判断的运行应用
    /// - Returns: 命中终端返回 true
    func isKnownOrTrackedTerminalApp(_ app: NSRunningApplication?) -> Bool {
        guard let app = app,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bid = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !bid.isEmpty else {
            return false
        }
        // Antigravity APP 与 IDE 各自有独立入口，不归为纯 CLI 终端
        if bid == "com.google.antigravity" || bid == "com.google.antigravity-ide" {
            return false
        }
        if Self.knownTerminalBundleIds.contains(bid) {
            return true
        }
        for cid in historyIds(for: .cli).prefix(10) {
            if let sourceBid = threadHostMetaCache[cid]?.sourceAppBundleId,
               !sourceBid.isEmpty,
               sourceBid == bid {
                return true
            }
        }
        return false
    }

    /// 判断当前前台应用是否为已知终端或曾记录过 CLI 会话的来源终端
    /// - Returns: 命中终端返回 true
    func isFrontmostKnownOrTrackedTerminal() -> Bool {
        return isKnownOrTrackedTerminalApp(NSWorkspace.shared.frontmostApplication)
    }

    /// 复核 Antigravity 主窗口屏幕可见性，仅在状态变化或强制要求时同步窗口显隐（避免反复闪烁）
    /// - Parameter force: 是否强制执行一次显隐同步
    func refreshAntigravityVisibility(force: Bool = false) {
        // 全局置顶时显隐与宿主窗口无关，无需轮询 WindowServer 的完整窗口列表。
        guard !windowState.alwaysVisible else {
            if force { updateVisibilityForFrontmostApp() }
            return
        }
        let nextVisible = checkIsAntigravityVisibleOnScreen()
        let changed = (nextVisible != isAntigravityVisibleOnScreen)
        isAntigravityVisibleOnScreen = nextVisible
        if force || changed {
            updateVisibilityForFrontmostApp()
        }
    }

    /// 精确判断给定运行应用是否为 Antigravity 桌面端主进程（排除 IDE、Helper 与悬浮窗自身）
    /// - Parameter app: 待判断的运行应用
    /// - Returns: 是 Antigravity 桌面端主进程返回 true
    func isAntigravityDesktopApp(_ app: NSRunningApplication) -> Bool {
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return false
        }
        guard app.activationPolicy == .regular else {
            return false
        }
        let bid = (app.bundleIdentifier ?? "").lowercased()
        if bid == "com.google.antigravity" {
            return true
        }
        if !bid.isEmpty {
            return false
        }
        let name = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "antigravity"
    }

    /// 查找运行中的 Antigravity 桌面端主应用（缓存有效进程引用，默认未命中时 2s 节流避免高频触发 LaunchServices XPC）
    /// - Parameter forceRefresh: 用户主动点击/热键激活时传 true 绕过未命中节流
    /// - Returns: 匹配到的运行应用实例，未运行时返回 nil
    func findRunningAntigravityApp(forceRefresh: Bool = false) -> NSRunningApplication? {
        if let cached = cachedAntigravityDesktopApp, !cached.isTerminated {
            return cached
        }
        cachedAntigravityDesktopApp = nil
        let now = Date()
        if !forceRefresh {
            guard now.timeIntervalSince(lastAntigravityDesktopLookupTime) >= 2.0 else {
                return nil
            }
        }
        lastAntigravityDesktopLookupTime = now
        let found = NSWorkspace.shared.runningApplications.first(where: { isAntigravityDesktopApp($0) })
        cachedAntigravityDesktopApp = found
        return found
    }

    /// 精确判断给定运行应用是否为 Antigravity IDE 主进程（排除桌面端、Helper 与悬浮窗自身）
    /// - Parameter app: 待判断的运行应用
    /// - Returns: 是 Antigravity IDE 主进程返回 true
    func isAntigravityIdeApp(_ app: NSRunningApplication) -> Bool {
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return false
        }
        guard app.activationPolicy == .regular else {
            return false
        }
        let bid = (app.bundleIdentifier ?? "").lowercased()
        if bid == "com.google.antigravity-ide" {
            return true
        }
        if !bid.isEmpty {
            return false
        }
        let name = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "antigravity ide"
    }

    /// 查找运行中的 Antigravity IDE 主应用（缓存有效进程引用，默认未命中时 2s 节流避免高频触发 LaunchServices XPC）
    /// - Parameter forceRefresh: 用户主动点击/热键激活时传 true 绕过未命中节流
    /// - Returns: 匹配到的运行应用实例，未运行时返回 nil
    func findRunningAntigravityIdeApp(forceRefresh: Bool = false) -> NSRunningApplication? {
        if let cached = cachedAntigravityIdeApp, !cached.isTerminated {
            return cached
        }
        cachedAntigravityIdeApp = nil
        let now = Date()
        if !forceRefresh {
            guard now.timeIntervalSince(lastAntigravityIdeLookupTime) >= 2.0 else {
                return nil
            }
        }
        lastAntigravityIdeLookupTime = now
        let found = NSWorkspace.shared.runningApplications.first(where: { isAntigravityIdeApp($0) })
        cachedAntigravityIdeApp = found
        return found
    }

    /// 判断目标运行应用是否属于 Antigravity 桌面端或悬浮窗自身
    /// - Parameter app: 当前前台运行应用
    /// - Returns: 是 Antigravity 桌面端或本悬浮窗自身返回 true
    func checkIsAntigravityFrontmost(_ app: NSRunningApplication?) -> Bool {
        guard let app = app else { return false }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        return isAntigravityDesktopApp(app)
    }

    /// 根据 Antigravity 主窗口可见性与图钉常驻设置同步小怪兽与建议小窗口的显隐（已可见时不重复 orderFront 避免闪灰）
    func updateVisibilityForFrontmostApp() {
        let shouldShow = shouldShowOverlay
        if shouldShow {
            if !windowState.collapsed {
                if !panel.isVisible {
                    panel.orderFrontRegardless()
                }
                if windowState.petDockedToTop {
                    syncDockedPetPosition(animated: false, persist: false)
                }
            } else if panel.isVisible {
                panel.orderOut(nil)
            }
            if !petPanel.isVisible {
                petPanel.orderFrontRegardless()
            }
        } else {
            stopShortcutRecording()
            FloatingTooltipPresenter.shared.hide()
            StatusBubblePresenter.shared.hide(animated: false)
            ConfirmBubblePresenter.shared.hide()
            petPanel.orderOut(nil)
            panel.orderOut(nil)
        }
    }
}
