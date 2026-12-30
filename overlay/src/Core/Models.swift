import Cocoa
import Foundation

// MARK: - 数据模型

/// 单条下一步提示词建议
struct SuggestionItem: Codable, Equatable {
    let id: String
    let tag: String
    let prompt: String
    let reason: String?
}

/// 会话索引摘要
struct ConversationSummary: Codable, Equatable {
    let conversationId: String
    let title: String
    let client: String
    let status: String
    let updatedAt: Double
    let suggestionCount: Int
    /// 会话关联的工作区路径（向后兼容旧版 index.json）
    let cwd: String?
}

/// 索引文件结构
struct IndexFile: Codable {
    let latestConversationId: String?
    let conversations: [String: ConversationSummary]?
}

/// 单会话完整状态
struct ThreadState: Codable, Equatable {
    let conversationId: String
    let title: String?
    let client: String?
    let status: String
    let suggestions: [SuggestionItem]?
    let model: String?
    let updatedAt: Double?
    let durationMs: Double?
    let error: String?
    let skipReason: String?
    /// CLI 会话来源终端应用 Bundle ID（仅 client == "cli" 时记录）
    let sourceAppBundleId: String?
    /// CLI 会话来源终端应用展示名（如 iTerm / Terminal / Ghostty）
    let sourceAppName: String?
    /// CLI 会话绑定的 tmux pane ID（如 %0；非 tmux 环境为空）
    let tmuxPane: String?
    /// CLI 会话绑定的 tmux socket 路径（仅本机内部读写，不外泄）
    let tmuxSocket: String?
    /// 会话所属工作区目录路径（用于 IDE 多窗口按项目目录名精准抬升）
    let cwd: String?
    /// 会话所属 Antigravity 宿主数据目录（用于同步检测归档与删除状态）
    let appDataDir: String?
    /// 会话原始对话记录文件路径（作为删除判定的补充兜底凭证）
    let transcriptPath: String?
}

/// 宿主（Antigravity）侧会话存活与归档状态
enum HostConversationSyncState: Equatable {
    /// 活跃会话（或无可靠宿主目录时安全默认值）
    case active
    /// 已归档（仅在悬浮窗动态隐藏，取消归档后自动恢复）
    case archived
    /// 已删除（同步清理本地索引与建议缓存）
    case deleted
}

/// 单会话宿主元信息轻量缓存（基于 threads/<cid>.json 的 mtime 与文件大小，避免 0.9s 轮询重复解码 JSON）
struct CachedThreadHostMeta: Equatable {
    let stamp: OverlayFileStamp
    let sourceAppBundleId: String
    let appDataDir: String
    let transcriptPath: String
    let status: String
    /// 会话关联的工作区目录路径（供旧索引回退提取项目名称）
    let cwd: String
}

/// 单会话 annotations/<cid>.pbtxt 元信息缓存（同时缓存归档标记与 last_user_view_time，文件未变化时零读取）
struct CachedArchiveCheck: Equatable {
    let path: String
    let stamp: OverlayFileStamp
    let isArchived: Bool
    /// pbtxt 中 last_user_view_time 的秒级时间戳（无字段时为 0）
    let lastViewSeconds: Int64
    /// pbtxt 中 last_user_view_time 的纳秒时间戳（无字段时为 0）
    let lastViewNanos: Int64
}

/// 插件配置结构（仅读取悬浮窗关注字段）
struct PluginConfig: Codable {
    let language: String?
    let enabled: Bool?
    /// 三端平等开关：是否启用 Antigravity 桌面端（APP）
    let enableApp: Bool?
    /// 三端平等开关：是否启用 agy CLI 终端会话
    let enableCli: Bool?
    /// 三端平等开关：是否启用 Antigravity IDE 会话
    let enableIde: Bool?
    let overlayEnabled: Bool?
    let model: String?
    /// 提示词优化时是否结合当前会话轻量上下文
    let optimizeWithContext: Bool?
    /// 提示词优化独立模型（空串表示跟随预测模型）
    let optimizeModel: String?
    let quotaRefreshMinutes: Int?
    let overlayOpacity: Double?
    /// 悬浮窗整体缩放比例（0.8～1.2，步进 0.1，默认 1.0；内部按 +0.2 换算实际倍率）
    let overlayScale: Double?
    /// 是否启用悬浮窗实时磨砂玻璃效果（关闭后仅保留半透明底色）
    let overlayGlassEnabled: Bool?
    /// 是否跟随 Antigravity APP 聚焦窗口自动切换会话
    let overlaySyncFocusedConversation: Bool?
    /// 多 Tab 跨端预测加载中是否立即切换到目标 Tab（关闭时等待成功或失败后再切换）
    let overlaySwitchTabWhileGenerating: Bool?
    /// 竖向展开态是否显示各分区标题（会话列表 / 预测建议 / 模型配额，默认开启）
    let overlayShowSectionHeaders: Bool?
    /// 竖向会话列表默认可见行数（1..20，默认 5，超出滚动）
    let overlayVisibleSessions: Int?
    /// 竖向会话列表显示总数上限（1..20，默认 20，仅影响列表渲染）
    let overlayMaxSessions: Int?
    /// 是否在 Antigravity APP / IDE 输入框旁显示跟随的快捷优化小图标
    let overlayOptimizeAnchorEnabled: Bool?
    /// 自定义全局快捷键映射（键名 -> 规范快捷键字符串，空串表示禁用）
    let overlayShortcuts: [String: String]?
}

/// 悬浮窗顶部客户端筛选 Tab 枚举（与会话 client 字段及标题 Badge 配色保持一致）
enum ClientFilterTab: String, CaseIterable {
    case app = "desktop"
    case cli = "cli"
    case ide = "ide"

    /// Tab 显示文本
    var label: String {
        switch self {
        case .app: return "APP"
        case .cli: return "CLI"
        case .ide: return "IDE"
        }
    }

    /// 选中态实心胶囊背景色（与标题前 APP / CLI / IDE Badge 色板统一）
    var activeColor: NSColor {
        switch self {
        case .app:
            return NSColor(srgbRed: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0)
        case .cli:
            return NSColor(srgbRed: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0, alpha: 1.0)
        case .ide:
            return NSColor(srgbRed: 124.0 / 255.0, green: 58.0 / 255.0, blue: 237.0 / 255.0, alpha: 1.0)
        }
    }

    /// 根据会话 client 字段映射到对应 Tab（缺失或未知值默认归入 APP）
    /// - Parameter raw: 会话记录的 client 字段
    /// - Returns: 对应的筛选 Tab
    static func fromClient(_ raw: String?) -> ClientFilterTab {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cli": return .cli
        case "ide": return .ide
        default: return .app
        }
    }
}

/// 悬浮窗外观模式（跟随系统 / 明亮 / 暗黑）
enum OverlayAppearanceMode: String, CaseIterable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    /// 从持久化字符串安全解析（默认跟随系统）
    /// - Parameter raw: 配置中的原始字符串
    /// - Returns: 对应的外观模式枚举
    static func from(_ raw: String?) -> OverlayAppearanceMode {
        guard let raw = raw else { return .system }
        return OverlayAppearanceMode(rawValue: raw) ?? .system
    }

    /// 依次切换下一个模式：跟随系统 -> 明亮 -> 暗黑 -> 跟随系统
    var next: OverlayAppearanceMode {
        switch self {
        case .system: return .light
        case .light: return .dark
        case .dark: return .system
        }
    }

    /// 对应 SF Symbol 图标名
    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    /// 本地化展示名
    var displayName: String {
        switch self {
        case .system: return L("overlay.appearance.system")
        case .light: return L("overlay.appearance.light")
        case .dark: return L("overlay.appearance.dark")
        }
    }

    /// 工具栏精简悬停提示（动态跟随快捷键配置与当前语言）
    var tooltip: String {
        let sc = OverlayShortcutConfig.current.display(for: .cycleAppearanceMode)
        switch self {
        case .system: return ShortcutBinding.tooltip(L("overlay.appearance.tipSystem"), shortcut: sc)
        case .light: return ShortcutBinding.tooltip(L("overlay.appearance.tipLight"), shortcut: sc)
        case .dark: return ShortcutBinding.tooltip(L("overlay.appearance.tipDark"), shortcut: sc)
        }
    }

    /// 对应 NSAppearance 实例（system 返回 nil 以恢复跟随 macOS 系统外观）
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// 悬浮窗本地布局与偏好状态：展开窗口与最小化图标各自独立保存坐标，并向后兼容旧版 x/y 字段
struct OverlayWindowState: Codable {
    /// 展开态悬浮窗口独立坐标
    var expandedX: Double?
    var expandedY: Double?
    /// 最小化像素小怪兽独立坐标
    var collapsedX: Double?
    var collapsedY: Double?
    var collapsed: Bool
    var alwaysVisible: Bool
    var compactMode: Bool
    /// 当前选中的桌面像素宠物种（clawd/cat/dragon/whale；为空时默认 clawd）
    var mascotKind: String?
    /// 外观模式（system/light/dark；为空时默认 system 跟随系统）
    var appearanceMode: String?
    /// 像素宠物是否已吸附在悬浮窗卡片上沿
    var petDockedToTop: Bool
    /// 吸附状态下宠物水平中心相对于卡片真实左边缘的偏移量（pt）
    var petDockOffsetX: Double?
    /// 是否锁定悬浮窗位置（锁定后禁止拖动顶栏、用量栏与 Option+左键整窗拖动）
    var positionLocked: Bool
    /// 是否启用横向布局（左侧竖向 Tab、中间横排卡片、底部单行横向额度栏）
    var horizontalLayout: Bool

    /// 序列化编码键（包含旧版 x/y 仅用于兼容解码迁移）
    private enum CodingKeys: String, CodingKey {
        case expandedX, expandedY, collapsedX, collapsedY
        case collapsed, alwaysVisible, compactMode, mascotKind, appearanceMode
        case petDockedToTop, petDockOffsetX, positionLocked, horizontalLayout
        case x, y
    }

    /// 显式成员构造器
    /// - Parameters:
    ///   - expandedX: 展开窗口 X 坐标
    ///   - expandedY: 展开窗口 Y 坐标
    ///   - collapsedX: 最小化图标 X 坐标
    ///   - collapsedY: 最小化图标 Y 坐标
    ///   - collapsed: 是否处于最小化态
    ///   - alwaysVisible: 是否全局置顶常驻
    ///   - compactMode: 是否开启精简模式（仅显示 1 条候选）
    ///   - mascotKind: 桌面像素宠物种标识（默认为 nil 即 clawd）
    ///   - appearanceMode: 外观模式（默认为 nil 即跟随系统）
    ///   - petDockedToTop: 是否吸附在悬浮窗上沿（首次安装默认 true，老版本 JSON 缺省解码保持 false）
    ///   - petDockOffsetX: 吸附时的水平中心相对偏移（pt）
    ///   - positionLocked: 是否锁定悬浮窗位置（默认 false 允许拖动）
    ///   - horizontalLayout: 是否启用横向布局（默认 false 保持竖向布局）
    init(
        expandedX: Double? = nil,
        expandedY: Double? = nil,
        collapsedX: Double? = nil,
        collapsedY: Double? = nil,
        collapsed: Bool = false,
        alwaysVisible: Bool = true,
        compactMode: Bool = false,
        mascotKind: String? = nil,
        appearanceMode: String? = nil,
        petDockedToTop: Bool = true,
        petDockOffsetX: Double? = nil,
        positionLocked: Bool = false,
        horizontalLayout: Bool = false
    ) {
        self.expandedX = expandedX
        self.expandedY = expandedY
        self.collapsedX = collapsedX
        self.collapsedY = collapsedY
        self.collapsed = collapsed
        self.alwaysVisible = alwaysVisible
        self.compactMode = compactMode
        self.mascotKind = mascotKind
        self.appearanceMode = appearanceMode
        self.petDockedToTop = petDockedToTop
        self.petDockOffsetX = petDockOffsetX
        self.positionLocked = positionLocked
        self.horizontalLayout = horizontalLayout
    }

    /// 兼容旧版 overlay-state.json（按旧版当时的 collapsed 状态自动迁移旧 x/y 到对应独立坐标）
    /// - Parameter decoder: JSON 解码器
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.collapsed = try container.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
        self.alwaysVisible = try container.decodeIfPresent(Bool.self, forKey: .alwaysVisible) ?? true
        self.compactMode = try container.decodeIfPresent(Bool.self, forKey: .compactMode) ?? false
        self.mascotKind = try container.decodeIfPresent(String.self, forKey: .mascotKind)
        self.appearanceMode = try container.decodeIfPresent(String.self, forKey: .appearanceMode)
        self.petDockedToTop = try container.decodeIfPresent(Bool.self, forKey: .petDockedToTop) ?? false
        self.petDockOffsetX = try container.decodeIfPresent(Double.self, forKey: .petDockOffsetX)
        self.positionLocked = try container.decodeIfPresent(Bool.self, forKey: .positionLocked) ?? false
        self.horizontalLayout = try container.decodeIfPresent(Bool.self, forKey: .horizontalLayout) ?? false

        var expX = try container.decodeIfPresent(Double.self, forKey: .expandedX)
        var expY = try container.decodeIfPresent(Double.self, forKey: .expandedY)
        var colX = try container.decodeIfPresent(Double.self, forKey: .collapsedX)
        var colY = try container.decodeIfPresent(Double.self, forKey: .collapsedY)

        // 若存在旧版共用坐标且新字段为空，按旧版当时的状态无损迁移到对应独立字段
        let legacyX = try container.decodeIfPresent(Double.self, forKey: .x)
        let legacyY = try container.decodeIfPresent(Double.self, forKey: .y)
        if self.collapsed {
            if colX == nil { colX = legacyX }
            if colY == nil { colY = legacyY }
        } else {
            if expX == nil { expX = legacyX }
            if expY == nil { expY = legacyY }
        }

        self.expandedX = expX
        self.expandedY = expY
        self.collapsedX = colX
        self.collapsedY = colY
    }

    /// 仅序列化拆分后的独立坐标与状态字段
    /// - Parameter encoder: JSON 编码器
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(expandedX, forKey: .expandedX)
        try container.encodeIfPresent(expandedY, forKey: .expandedY)
        try container.encodeIfPresent(collapsedX, forKey: .collapsedX)
        try container.encodeIfPresent(collapsedY, forKey: .collapsedY)
        try container.encode(collapsed, forKey: .collapsed)
        try container.encode(alwaysVisible, forKey: .alwaysVisible)
        try container.encode(compactMode, forKey: .compactMode)
        try container.encodeIfPresent(mascotKind, forKey: .mascotKind)
        try container.encodeIfPresent(appearanceMode, forKey: .appearanceMode)
        try container.encode(petDockedToTop, forKey: .petDockedToTop)
        try container.encodeIfPresent(petDockOffsetX, forKey: .petDockOffsetX)
        try container.encode(positionLocked, forKey: .positionLocked)
        try container.encode(horizontalLayout, forKey: .horizontalLayout)
    }
}

/// 提示词优化视图所处的运行阶段
enum PromptOptimizePhase: Equatable {
    case idle
    case loading
    case ready
    case error
}

/// 提示词优化视图的内存状态（仅保留最近一次优化会话，不做落盘历史）
struct PromptOptimizeState: Equatable {
    var phase: PromptOptimizePhase = .idle
    var originalText: String = ""
    var readSource: InputInjector.PromptReadSource = .inputBox
    var targetClient: ClientFilterTab = .app
    /// 来源是否为 Antigravity APP / IDE（第三方通用应用为 false，不注入会话上下文且不显示自动发送）
    var isAntigravityTarget: Bool = true
    /// 当前是否为「选中部分文本」局部优化模式
    var isSelectionOptimize: Bool = false
    /// 同输入框选区前文只读参考（截断 <=300 字符）
    var selectionContextBefore: String? = nil
    /// 同输入框选区后文只读参考（截断 <=300 字符）
    var selectionContextAfter: String? = nil
    /// 原选区自带的前导空白（局部纯文本替换时原样保留，防止吞掉英文/句中分隔空格）
    var selectionLeadingWhitespace: String = ""
    /// 原选区自带的尾随空白（局部纯文本替换时原样保留，防止吞掉英文/句中分隔空格）
    var selectionTrailingWhitespace: String = ""
    /// 原生纯文本选区在输入框中的 UTF-16 起始偏移（用于 AX 精确重选支持连续换档与还原原文）
    var selectionReplaceLocation: Int? = nil
    /// 上一次写入选区内容的 UTF-16 长度
    var selectionLastAppliedLength: Int = 0
    /// 选区是否已执行过至少一次回填替换
    var selectionHasAppliedOnce: Bool = false
    /// 富文本 / 含芯片选区优先走 ⌘Z 撤销换档，避免 AX range 偏移错位误伤芯片
    var preferUndoForSelectionReplace: Bool = false
    var targetAppPid: pid_t? = nil
    var targetAppBundleId: String? = nil
    var targetAppName: String? = nil
    var tmuxPane: String? = nil
    var tmuxSocket: String? = nil
    var tmuxLineCount: Int = 1
    /// 富文本输入框快照（含 Skill / @文件 等 Lexical 胶囊节点；非空时优先走原生富文本保真回填）
    var richSnapshot: LexicalRichSnapshot? = nil
    var conversationId: String? = nil
    var cwd: String? = nil
    var options: [SuggestionItem] = []
    var usedOptionIds: Set<String> = []
    var errorMessage: String? = nil
    var usedContext: Bool = false
    var modelUsed: String? = nil

    /// 当前优化上下文是否源自真实 CLI 终端通道（tmux 输入行或终端选区），防止第三方应用受当前 UI Tab 影响被误判为终端
    var isCliTerminalTarget: Bool {
        readSource == .tmuxInput || readSource == .terminalSelection
    }

    /// 当前优化上下文是否允许「填入并发送（自动按回车）」：
    /// Antigravity、CLI 终端及微信等白名单自绘应用全量优化（`.opaqueInputBox`）放行发送，局部选区与其他第三方通用输入框保持仅填入
    var allowAutoSend: Bool {
        !isSelectionOptimize && (isAntigravityTarget || isCliTerminalTarget || readSource == .opaqueInputBox)
    }

    /// 将局部纯文本选区的优化结果重新包裹原始前导与尾随空白，避免替换后吞掉相邻分隔空格
    /// - Parameter coreText: 去首尾空白后的核心文本
    /// - Returns: 恢复首尾空白后的实际写入文本
    func wrappingSelectionWhitespace(_ coreText: String) -> String {
        guard isSelectionOptimize, readSource != .richSelection else {
            return coreText
        }
        return "\(selectionLeadingWhitespace)\(coreText)\(selectionTrailingWhitespace)"
    }

    /// 序列化选区前后文参考为 JSON 字符串，供 `cli.mjs optimize --selection-context-json` 透传给模型
    /// - Returns: JSON 字符串；无前后文参考时返回 nil
    func selectionContextJsonString() -> String? {
        var obj: [String: String] = [:]
        if let before = selectionContextBefore?.trimmingCharacters(in: .whitespacesAndNewlines), !before.isEmpty {
            obj["before"] = before
        }
        if let after = selectionContextAfter?.trimmingCharacters(in: .whitespacesAndNewlines), !after.isEmpty {
            obj["after"] = after
        }
        guard !obj.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    /// 空闲初始状态实例
    static let idle = PromptOptimizeState()
}

/// CLI `next-prompt optimize` 子命令返回的标准 JSON 响应结构
struct OptimizeCliResponse: Codable {
    let status: String
    let code: String?
    let error: String?
    let original: String?
    let options: [SuggestionItem]?
    let modelUsed: String?
    let durationMs: Double?
    let usedContext: Bool?
}

/// CLI `next-prompt tmux-read` 子命令返回的标准 JSON 响应结构
struct TmuxReadCliResponse: Codable {
    let status: String
    let code: String?
    let error: String?
    let source: String?
    let text: String?
    let lineCount: Int?
    let pane: String?
    let socket: String?
    let currentCommand: String?
    let cwd: String?
    let conversationId: String?
}

/// CLI `next-prompt tmux-replace` 子命令返回的标准 JSON 响应结构
struct TmuxReplaceCliResponse: Codable {
    let status: String
    let code: String?
    let error: String?
    let action: String?
    let pane: String?
    let clearedLines: Int?
    let currentCommand: String?
}
