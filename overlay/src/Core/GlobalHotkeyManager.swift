import ApplicationServices
import Cocoa
import Foundation

// MARK: - 悬浮窗全局快捷键定义与解析模型

/// 悬浮窗支持配置的 18 项全局快捷键动作键名（与 config.json 的 overlayShortcuts 一一对应）
enum ShortcutActionKey: String, CaseIterable {
    case fillSuggestion
    case sendSuggestion
    case optimizePrompt
    case toggleOptimizePrompt
    case tabApp
    case tabCli
    case tabIde
    case historyBack
    case historyForward
    case clearHistory
    case togglePause
    case regenerate
    case toggleCompactMode
    case toggleHorizontalLayout
    case cycleAppearanceMode
    case toggleAlwaysVisible
    case toggleSettings
    case toggleCollapsed

    /// 是否为「仅配置修饰键前缀、自动搭配数字 1/2/3」的动作
    var isModifiersOnly: Bool {
        self == .fillSuggestion || self == .sendSuggestion
    }

    /// 设置页展示的本地化动作名称
    var title: String {
        L("common.shortcut.\(rawValue)")
    }

    /// 默认规范快捷键字符串（默认统一仅拦截右侧 Command，避免干扰左侧系统快捷键）
    var defaultValue: String {
        switch self {
        case .fillSuggestion: return "rcmd"
        case .sendSuggestion: return "rcmd+ropt"
        case .optimizePrompt: return "rcmd+rcmd"
        case .toggleOptimizePrompt: return "rcmd+o"
        case .tabApp: return "rcmd+a"
        case .tabCli: return "rcmd+c"
        case .tabIde: return "rcmd+i"
        case .historyBack: return "rcmd+left"
        case .historyForward: return "rcmd+right"
        case .clearHistory: return "rcmd+backspace"
        case .togglePause: return "rcmd+p"
        case .regenerate: return "rcmd+r"
        case .toggleCompactMode: return "rcmd+m"
        case .toggleHorizontalLayout: return "rcmd+l"
        case .cycleAppearanceMode: return "rcmd+d"
        case .toggleAlwaysVisible: return "rcmd+t"
        case .toggleSettings: return "rcmd+comma"
        case .toggleCollapsed: return "rcmd+h"
        }
    }

    /// 对应客户端 Tab 枚举的快捷映射
    /// - Parameter tab: 客户端来源 Tab
    /// - Returns: 对应的快捷键动作键
    static func forClientTab(_ tab: ClientFilterTab) -> ShortcutActionKey {
        switch tab {
        case .app: return .tabApp
        case .cli: return .tabCli
        case .ide: return .tabIde
        }
    }
}

/// 支持区分左右侧的修饰键匹配模式（用于 Command 与 Option）
enum SideModifier: String, Equatable {
    case none
    case any
    case left
    case right

    /// 规范化配置字符串 token
    /// - Parameter base: 修饰键基名（"cmd" 或 "opt"）
    /// - Returns: 对应的配置 token；none 返回 nil
    func token(base: String) -> String? {
        switch self {
        case .none: return nil
        case .any: return base
        case .left: return "l\(base)"
        case .right: return "r\(base)"
        }
    }

    /// 界面显示文本（如 ⌘ / 左⌘ / 右⌘ 或 L⌘ / R⌘）
    /// - Parameter symbol: 修饰键符号（"⌘" 或 "⌥"）
    /// - Returns: 显示文案
    func display(symbol: String) -> String {
        switch self {
        case .none: return ""
        case .any: return symbol
        case .left: return "\(L("common.shortcutLeft"))\(symbol)"
        case .right: return "\(L("common.shortcutRight"))\(symbol)"
        }
    }

    /// 精确度权重（用于多条热键匹配时优先命中约束更严格的组合）
    var specificity: Int {
        switch self {
        case .none: return 0
        case .any: return 1
        case .left, .right: return 2
        }
    }
}

/// 单条快捷键的解析、匹配、格式化与录制结果模型
struct ShortcutBinding: Equatable {
    /// IOKit/hidsystem 设备级左右修饰键掩码
    static let leftCommandMask: UInt64 = 0x0000_0008
    static let rightCommandMask: UInt64 = 0x0000_0010
    static let leftOptionMask: UInt64 = 0x0000_0020
    static let rightOptionMask: UInt64 = 0x0000_0040

    /// HIToolbox 键码 -> 规范按键 token 映射表
    static let keyCodeToToken: [Int64: String] = [
        0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h",
        34: "i", 38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p",
        12: "q", 15: "r", 1: "s", 17: "t", 32: "u", 9: "v", 13: "w", 7: "x",
        16: "y", 6: "z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7",
        28: "8", 25: "9",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
        98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        123: "left", 124: "right", 126: "up", 125: "down",
        51: "backspace", 117: "delete", 36: "enter", 49: "space", 48: "tab",
        27: "minus", 24: "equal", 33: "bracketleft", 30: "bracketright", 42: "backslash",
        41: "semicolon", 39: "quote", 43: "comma", 47: "period", 44: "slash", 50: "grave",
    ]

    /// 规范按键 token -> HIToolbox 键码反向映射表
    static let keyTokenToCode: [String: Int64] = {
        var map: [String: Int64] = [:]
        for (code, token) in keyCodeToToken {
            map[token] = code
        }
        return map
    }()

    /// 可不带修饰键单独绑定的功能键集合
    static let functionKeyTokens: Set<String> = [
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    /// 规范按键 token -> 界面展示符号
    static let keyTokenDisplay: [String: String] = [
        "left": "←", "right": "→", "up": "↑", "down": "↓",
        "backspace": "⌫", "delete": "⌦", "enter": "↩", "space": "Space", "tab": "⇥",
        "minus": "-", "equal": "=", "bracketleft": "[", "bracketright": "]", "backslash": "\\",
        "semicolon": ";", "quote": "'", "comma": ",", "period": ".", "slash": "/", "grave": "`",
    ]

    /// 支持配置为双击连按（如 rcmd+rcmd）的合法修饰键 token 集合
    static let allowedDoubleTapModifiers: Set<String> = [
        "ctrl", "shift", "cmd", "lcmd", "rcmd", "opt", "lopt", "ropt",
    ]

    /// IOKit/hidsystem 设备级左右 Shift 修饰键掩码
    static let leftShiftMask: UInt64 = 0x0000_0002
    static let rightShiftMask: UInt64 = 0x0000_0004

    let ctrl: Bool
    let shift: Bool
    let cmd: SideModifier
    let opt: SideModifier
    let keyToken: String?
    /// 若为双击单修饰键快捷键（如 rcmd+rcmd），保存对应的规范修饰键 token；普通组合键为 nil
    let doubleTapModifier: String?

    /// 初始化普通组合键或双击修饰键模型
    /// - Parameters:
    ///   - ctrl: 是否需要 Control
    ///   - shift: 是否需要 Shift
    ///   - cmd: Command 左右侧匹配模式
    ///   - opt: Option 左右侧匹配模式
    ///   - keyToken: 规范主键 token
    ///   - doubleTapModifier: 可选双击修饰键 token
    init(
        ctrl: Bool,
        shift: Bool,
        cmd: SideModifier,
        opt: SideModifier,
        keyToken: String?,
        doubleTapModifier: String? = nil
    ) {
        self.ctrl = ctrl
        self.shift = shift
        self.cmd = cmd
        self.opt = opt
        self.keyToken = keyToken
        self.doubleTapModifier = doubleTapModifier
    }

    /// 构造双击单个修饰键快捷键（如 rcmd+rcmd）
    /// - Parameter modifierToken: 规范修饰键 token
    /// - Returns: 合法时返回对应 ShortcutBinding，否则返回 nil
    static func doubleTap(_ modifierToken: String) -> ShortcutBinding? {
        let token = modifierToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedDoubleTapModifiers.contains(token) else { return nil }
        return ShortcutBinding(
            ctrl: false,
            shift: false,
            cmd: .none,
            opt: .none,
            keyToken: nil,
            doubleTapModifier: token
        )
    }

    /// 是否为双击单修饰键触发的快捷键（例如按两下右 Command）
    var isDoubleTap: Bool {
        doubleTapModifier != nil
    }

    /// 对应 macOS 虚拟键码（modifiersOnly 或双击修饰键为 nil）
    var keyCode: Int64? {
        keyToken.flatMap { Self.keyTokenToCode[$0] }
    }

    /// 是否有至少一个修饰键
    var hasAnyModifier: Bool {
        isDoubleTap || ctrl || shift || cmd != .none || opt != .none
    }

    /// 匹配精确度评分（值越高越优先匹配）
    var specificity: Int {
        if let mod = doubleTapModifier {
            switch mod {
            case "lcmd", "rcmd", "lopt", "ropt": return 2
            default: return 1
            }
        }
        return (ctrl ? 1 : 0) + (shift ? 1 : 0) + cmd.specificity + opt.specificity
    }

    /// 规范化存储字符串（组合键顺序：ctrl → shift → cmd → opt → key；双击修饰键为 mod+mod）
    var canonicalString: String {
        if let mod = doubleTapModifier {
            return "\(mod)+\(mod)"
        }
        var parts: [String] = []
        if ctrl { parts.append("ctrl") }
        if shift { parts.append("shift") }
        if let token = cmd.token(base: "cmd") { parts.append(token) }
        if let token = opt.token(base: "opt") { parts.append(token) }
        if let key = keyToken { parts.append(key) }
        return parts.joined(separator: "+")
    }

    /// 仅修饰键部分的规范字符串（用于与 1/2/3 建议快捷键做冲突判定）
    var modifierCanonicalString: String {
        if isDoubleTap { return "" }
        var parts: [String] = []
        if ctrl { parts.append("ctrl") }
        if shift { parts.append("shift") }
        if let token = cmd.token(base: "cmd") { parts.append(token) }
        if let token = opt.token(base: "opt") { parts.append(token) }
        return parts.joined(separator: "+")
    }

    /// 将单个规范修饰键 token 格式化为展示符号（如 rcmd -> 右⌘ / R⌘）
    /// - Parameter token: 规范修饰键 token
    /// - Returns: 本地化符号文案
    static func modifierDisplay(for token: String) -> String {
        switch token {
        case "ctrl": return "⌃"
        case "shift": return "⇧"
        case "cmd": return SideModifier.any.display(symbol: "⌘")
        case "lcmd": return SideModifier.left.display(symbol: "⌘")
        case "rcmd": return SideModifier.right.display(symbol: "⌘")
        case "opt": return SideModifier.any.display(symbol: "⌥")
        case "lopt": return SideModifier.left.display(symbol: "⌥")
        case "ropt": return SideModifier.right.display(symbol: "⌥")
        default: return token.uppercased()
        }
    }

    /// 面向用户的精简快捷键展示文案（组合键如 右⌘R，双击修饰键如 右⌘×2）
    var displayText: String {
        if let mod = doubleTapModifier {
            return "\(Self.modifierDisplay(for: mod))×2"
        }
        var result = ""
        if ctrl { result += "⌃" }
        if shift { result += "⇧" }
        result += cmd.display(symbol: "⌘")
        result += opt.display(symbol: "⌥")
        if let key = keyToken {
            result += Self.keyTokenDisplay[key] ?? key.uppercased()
        }
        return result
    }

    /// 解析规范或宽松格式的快捷键字符串
    /// - Parameters:
    ///   - raw: 原始字符串
    ///   - modifiersOnly: 是否仅允许修饰键（不接受主键）
    /// - Returns: 解析成功返回 ShortcutBinding，空串或非法返回 nil
    static func parse(_ raw: String, modifiersOnly: Bool = false) -> ShortcutBinding? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let tokens = trimmed.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !tokens.isEmpty, tokens.allSatisfy({ !$0.isEmpty }) else { return nil }

        // 支持同类单修饰键连按两次（如 rcmd+rcmd、lopt+lopt、cmd+cmd）；仅允许普通动作，不用于 1-3 修饰键前缀
        if !modifiersOnly && tokens.count == 2 && tokens[0] == tokens[1],
           allowedDoubleTapModifiers.contains(tokens[0]) {
            return ShortcutBinding.doubleTap(tokens[0])
        }

        var ctrl = false
        var shift = false
        var cmd: SideModifier = .none
        var opt: SideModifier = .none
        var mainKey: String? = nil

        for token in tokens {
            switch token {
            case "ctrl":
                ctrl = true
            case "shift":
                shift = true
            case "cmd":
                guard cmd == .none || cmd == .any else { return nil }
                cmd = .any
            case "lcmd":
                guard cmd == .none || cmd == .left else { return nil }
                cmd = .left
            case "rcmd":
                guard cmd == .none || cmd == .right else { return nil }
                cmd = .right
            case "opt":
                guard opt == .none || opt == .any else { return nil }
                opt = .any
            case "lopt":
                guard opt == .none || opt == .left else { return nil }
                opt = .left
            case "ropt":
                guard opt == .none || opt == .right else { return nil }
                opt = .right
            default:
                guard !modifiersOnly, mainKey == nil, keyTokenToCode[token] != nil else {
                    return nil
                }
                mainKey = token
            }
        }

        let binding = ShortcutBinding(ctrl: ctrl, shift: shift, cmd: cmd, opt: opt, keyToken: mainKey)
        if modifiersOnly {
            return binding.hasAnyModifier ? binding : nil
        }
        guard let key = mainKey else { return nil }
        if !binding.hasAnyModifier && !functionKeyTokens.contains(key) {
            return nil
        }
        return binding
    }

    /// 从原生键盘事件构造录制结果（精确识别左右 Command 与左右 Option 设备掩码）
    /// - Parameters:
    ///   - keyCode: HIToolbox 虚拟键码
    ///   - rawFlags: CGEvent / NSEvent 的原始修饰键位掩码
    ///   - modifiersOnly: 是否为 1/2/3 数字建议修饰键录制（允许按修饰键+1/2/3 或修饰键+Enter）
    /// - Returns: 合法组合键对象；不满足条件返回 nil
    static func fromRecordedEvent(keyCode: Int64, rawFlags: UInt64, modifiersOnly: Bool) -> ShortcutBinding? {
        let cgFlags = CGEventFlags(rawValue: rawFlags)
        let ctrl = cgFlags.contains(.maskControl)
        let shift = cgFlags.contains(.maskShift)

        let hasRightCmd = (rawFlags & rightCommandMask) != 0
        let hasLeftCmd = (rawFlags & leftCommandMask) != 0
        let cmd: SideModifier
        if cgFlags.contains(.maskCommand) {
            if hasRightCmd && !hasLeftCmd {
                cmd = .right
            } else if hasLeftCmd && !hasRightCmd {
                cmd = .left
            } else {
                cmd = .any
            }
        } else {
            cmd = .none
        }

        let hasRightOpt = (rawFlags & rightOptionMask) != 0
        let hasLeftOpt = (rawFlags & leftOptionMask) != 0
        let opt: SideModifier
        if cgFlags.contains(.maskAlternate) {
            if hasRightOpt && !hasLeftOpt {
                opt = .right
            } else if hasLeftOpt && !hasRightOpt {
                opt = .left
            } else {
                opt = .any
            }
        } else {
            opt = .none
        }

        if modifiersOnly {
            // 录制数字建议修饰键时，允许按下任意修饰键 + 1/2/3 或 Enter（也可配合任意合法主键提取修饰键）
            guard ctrl || shift || cmd != .none || opt != .none else { return nil }
            guard keyTokenToCode[keyCodeToToken[keyCode] ?? ""] != nil else { return nil }
            return ShortcutBinding(ctrl: ctrl, shift: shift, cmd: cmd, opt: opt, keyToken: nil)
        }

        guard let token = keyCodeToToken[keyCode] else { return nil }
        let binding = ShortcutBinding(ctrl: ctrl, shift: shift, cmd: cmd, opt: opt, keyToken: token)
        if !binding.hasAnyModifier && !functionKeyTokens.contains(token) {
            return nil
        }
        return binding
    }

    /// 构造带动态快捷键后缀的悬停提示文案（快捷键为空/禁用时自动省略括号）
    /// - Parameters:
    ///   - base: 基础提示文案
    ///   - shortcut: 当前快捷键显示文本（nil 或空串时省略）
    /// - Returns: 完整提示文案
    static func tooltip(_ base: String, shortcut: String?) -> String {
        I18n.shared.formatShortcutTooltip(base, shortcut: shortcut)
    }

    /// 校验实时 CGEventFlags 是否严格匹配本条快捷键的修饰键要求
    /// - Parameter flags: 系统按键事件的修饰键标志位
    /// - Returns: 完全匹配返回 true
    func matches(flags: CGEventFlags) -> Bool {
        if flags.contains(.maskControl) != ctrl { return false }
        if flags.contains(.maskShift) != shift { return false }

        let raw = flags.rawValue
        let hasCmdFlag = flags.contains(.maskCommand)
        let hasLeftCmd = (raw & Self.leftCommandMask) != 0
        let hasRightCmd = (raw & Self.rightCommandMask) != 0
        switch cmd {
        case .none:
            if hasCmdFlag { return false }
        case .any:
            if !hasCmdFlag { return false }
        case .left:
            if !hasCmdFlag || !hasLeftCmd || hasRightCmd { return false }
        case .right:
            if !hasCmdFlag || !hasRightCmd || hasLeftCmd { return false }
        }

        let hasOptFlag = flags.contains(.maskAlternate)
        let hasLeftOpt = (raw & Self.leftOptionMask) != 0
        let hasRightOpt = (raw & Self.rightOptionMask) != 0
        switch opt {
        case .none:
            if hasOptFlag { return false }
        case .any:
            if !hasOptFlag { return false }
        case .left:
            if !hasOptFlag || !hasLeftOpt || hasRightOpt { return false }
        case .right:
            if !hasOptFlag || !hasRightOpt || hasLeftOpt { return false }
        }

        return true
    }

    /// 校验一次完整的单修饰键双击事件是否命中本条双击规则（精确区分左/右，cmd/opt 兼容双侧）
    /// - Parameter token: 刚完成纯净双击的修饰键 token（如 "rcmd" / "lcmd" / "ropt"）
    /// - Returns: 匹配返回 true
    func matchesDoubleTap(token: String) -> Bool {
        guard let target = doubleTapModifier else { return false }
        if target == token { return true }
        if target == "cmd" && (token == "lcmd" || token == "rcmd") { return true }
        if target == "opt" && (token == "lopt" || token == "ropt") { return true }
        return false
    }

    /// 将当前组合键或双击键中的左/右 Command 切换为不限左右的任意 ⌘
    /// - Returns: 更新后的组合键
    func withAnyCommand() -> ShortcutBinding {
        if doubleTapModifier == "lcmd" || doubleTapModifier == "rcmd" {
            return ShortcutBinding.doubleTap("cmd") ?? self
        }
        guard cmd == .left || cmd == .right else { return self }
        return ShortcutBinding(ctrl: ctrl, shift: shift, cmd: .any, opt: opt, keyToken: keyToken)
    }
}

/// 全局快捷键配置集合（支持默认值回退、热更新比对、冲突检测与统一 Hover 文案生成）
struct OverlayShortcutConfig: Equatable {
    /// 各动作键对应的规范快捷键字符串（"" 表示禁用）
    var values: [ShortcutActionKey: String]

    /// 全部采用默认快捷键的配置实例
    static let defaults: OverlayShortcutConfig = {
        var map: [ShortcutActionKey: String] = [:]
        for key in ShortcutActionKey.allCases {
            map[key] = key.defaultValue
        }
        return OverlayShortcutConfig(values: map)
    }()

    /// 当前正在悬浮窗生效的全局快捷键配置（供各视图实时生成 Hover 提示）
    static var current: OverlayShortcutConfig = .defaults

    /// 从 config.json 解码的原始字典构建规范配置（缺失回退默认，非法回退默认，"" 保留禁用）
    /// - Parameter rawMap: 配置文件中的 overlayShortcuts 字典
    /// - Returns: 规范化后的快捷键配置
    static func from(rawMap: [String: String]?) -> OverlayShortcutConfig {
        guard let rawMap = rawMap else { return .defaults }
        var map: [ShortcutActionKey: String] = [:]
        for key in ShortcutActionKey.allCases {
            guard let raw = rawMap[key.rawValue] else {
                map[key] = key.defaultValue
                continue
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                map[key] = ""
            } else if let parsed = ShortcutBinding.parse(trimmed, modifiersOnly: key.isModifiersOnly) {
                map[key] = parsed.canonicalString
            } else {
                map[key] = key.defaultValue
            }
        }
        return OverlayShortcutConfig(values: map)
    }

    /// 读取指定动作的规范字符串（禁用返回 ""）
    /// - Parameter key: 动作键
    /// - Returns: 规范快捷键字符串
    func rawValue(for key: ShortcutActionKey) -> String {
        values[key] ?? key.defaultValue
    }

    /// 解析指定动作的 ShortcutBinding（禁用返回 nil）
    /// - Parameter key: 动作键
    /// - Returns: 解析结果或 nil
    func binding(for key: ShortcutActionKey) -> ShortcutBinding? {
        ShortcutBinding.parse(rawValue(for: key), modifiersOnly: key.isModifiersOnly)
    }

    /// 返回指定普通动作的 Hover 显示文案（禁用返回 nil）
    /// - Parameter key: 动作键
    /// - Returns: 如 "右⌘R"，禁用返回 nil
    func display(for key: ShortcutActionKey) -> String? {
        binding(for: key)?.displayText
    }

    /// 返回第 1/2/3 条建议对应的完整快捷键显示文案（如 "⌘1"、"右⌘右⌥1"；禁用返回 nil）
    /// - Parameters:
    ///   - key: fillSuggestion 或 sendSuggestion
    ///   - slot: 1 起始序号（1 / 2 / 3）
    /// - Returns: 带数字后缀的展示文案或 nil
    func slotDisplay(for key: ShortcutActionKey, slot: Int) -> String? {
        guard let prefix = display(for: key), !prefix.isEmpty else { return nil }
        return "\(prefix)\(slot)"
    }

    /// 返回设置页列表中单个快捷键按钮的展示文本（数字建议附带 "1-3"，禁用显示 "未设置"）
    /// - Parameter key: 动作键
    /// - Returns: 设置页胶囊文案
    func listDisplay(for key: ShortcutActionKey) -> String {
        guard let text = display(for: key), !text.isEmpty else {
            return L("common.shortcutUnset")
        }
        return key.isModifiersOnly ? "\(text)1-3" : text
    }

    /// 检测为 targetKey 设置 candidate 规范串时是否与其他动作冲突
    /// - Parameters:
    ///   - targetKey: 准备修改的目标动作
    ///   - candidate: 规范化后的候选快捷键字符串（"" 表示禁用，不冲突）
    /// - Returns: 冲突的已有动作键；无冲突返回 nil
    func findConflict(for targetKey: ShortcutActionKey, candidate: String) -> ShortcutActionKey? {
        guard !candidate.isEmpty else { return nil }
        if targetKey.isModifiersOnly {
            let otherKey: ShortcutActionKey = (targetKey == .fillSuggestion) ? .sendSuggestion : .fillSuggestion
            if rawValue(for: otherKey) == candidate {
                return otherKey
            }
            for key in ShortcutActionKey.allCases where !key.isModifiersOnly {
                if let b = binding(for: key),
                   let token = b.keyToken,
                   (token == "1" || token == "2" || token == "3"),
                   b.modifierCanonicalString == candidate {
                    return key
                }
            }
            return nil
        }

        for key in ShortcutActionKey.allCases where key != targetKey && !key.isModifiersOnly {
            if rawValue(for: key) == candidate {
                return key
            }
        }
        if let candidateBinding = ShortcutBinding.parse(candidate, modifiersOnly: false),
           let token = candidateBinding.keyToken,
           (token == "1" || token == "2" || token == "3") {
            let modPrefix = candidateBinding.modifierCanonicalString
            if rawValue(for: .fillSuggestion) == modPrefix {
                return .fillSuggestion
            }
            if rawValue(for: .sendSuggestion) == modPrefix {
                return .sendSuggestion
            }
        }
        return nil
    }

    /// 是否与全部默认快捷键完全一致
    var isAllDefault: Bool {
        self == .defaults
    }

    /// 导出可写入 config.json 的字典
    /// - Returns: [String: String] 映射
    func toDictionary() -> [String: String] {
        var dict: [String: String] = [:]
        for key in ShortcutActionKey.allCases {
            dict[key.rawValue] = rawValue(for: key)
        }
        return dict
    }

    /// 生成用于 UI 重建判断的紧凑指纹字符串
    var signature: String {
        ShortcutActionKey.allCases.map { "\($0.rawValue)=\(rawValue(for: $0))" }.joined(separator: ";")
    }
}

// MARK: - 基于 Quartz CGEventTap 的动态全局快捷键管理器

/// 基于 Quartz CGEventTap 的全局快捷键管理器
/// 支持动态加载与热更新自定义快捷键（精准区分左/右 Command 与 Option），并在快捷键录制期间临时挂起拦截
final class GlobalHotkeyManager {
    /// 全局热键触发的动作类型
    enum Action {
        /// 填入指定 0 起始下标建议（仅填入不自动发送）
        case fillSuggestion(Int)
        /// 填入并直接发送指定 0 起始下标建议
        case sendSuggestion(Int)
        /// 优化当前输入框中的提示词
        case optimizePrompt
        /// 开启或关闭提示词优化功能总开关
        case toggleOptimizePrompt
        /// 在优化视图中还原原始提示词草稿（上下文热键，仅优化视图激活时生效）
        case restoreOriginalPrompt
        /// 切换并显示指定客户端来源 Tab
        case selectClientTab(ClientFilterTab)
        /// 强制重新生成当前会话建议
        case regenerate
        /// 切换悬浮窗折叠与展开状态
        case toggleCollapsed
        /// 切换历史记录：上一条（更早）
        case historyBack
        /// 切换历史记录：下一条（更新）
        case historyForward
        /// 打开清空当前分类历史确认气泡
        case clearHistory
        /// 暂停或恢复后台自动预测
        case togglePause
        /// 切换精简模式（仅 1 条 / 展开 3 条）
        case toggleCompactMode
        /// 切换横/竖向布局（横向时左侧竖向 Tab + 横排卡片 + 底部单行额度）
        case toggleHorizontalLayout
        /// 循环切换外观模式（跟随系统 -> 明亮 -> 暗黑）
        case cycleAppearanceMode
        /// 切换全局置顶图钉
        case toggleAlwaysVisible
        /// 打开或关闭悬浮窗设置页
        case toggleSettings
    }

    /// 已编译的单条运行时匹配规则（按 keyCode 分桶并按精确度降序排序）
    private struct CompiledRule {
        let keyCode: Int64
        let binding: ShortcutBinding
        let action: Action
    }

    /// 已编译的双击修饰键规则（按精确度降序排序）
    private struct CompiledDoubleTapRule {
        let binding: ShortcutBinding
        let action: Action
    }

    /// 双击单修饰键状态机的防误触时间窗口（秒）
    private static let doubleTapMaxHoldSeconds: TimeInterval = 0.35
    private static let doubleTapMaxIntervalSeconds: TimeInterval = 0.38

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let onTrigger: (Action) -> Void
    private var currentConfig: OverlayShortcutConfig = .defaults
    private var enabledKeys: Set<ShortcutActionKey> = Set(ShortcutActionKey.allCases)
    /// 当前是否处于「提示词优化」临时视图（仅此时激活上下文热键如 右⌘Z 还原原文）
    private var isOptimizeViewActive: Bool = false
    private var rulesByKeyCode: [Int64: [CompiledRule]] = [:]
    private var doubleTapRules: [CompiledDoubleTapRule] = []

    // 单修饰键双击识别状态机（仅在主 RunLoop 事件回调中访问，无并发竞争）
    private var activeSingleMod: String? = nil
    private var activeModDownTime: TimeInterval = 0
    private var activeModDirtied: Bool = false
    private var lastCleanTapMod: String? = nil
    private var lastCleanTapUpTime: TimeInterval = 0

    /// 快捷键录制期间设为 true，临时放行全部按键避免误触发已绑定动作
    var isSuspended: Bool = false
    /// 快捷键录制回调：非 nil 时在事件流首层截获并吞掉 .keyDown，传回精确键码与设备级修饰键位掩码
    var onRecordKeyDown: ((Int64, UInt64) -> Void)?
    /// 快捷键录制期间检测到纯净双击修饰键时的回调，传回规范修饰键 token（如 "rcmd"）
    var onRecordDoubleTap: ((String) -> Void)?
    /// 是否在放行普通按键时触发轻量观察回调（仅 Antigravity 前台且启用跟随浮标时开启，切走零开销）
    var shouldNotifyPassthroughKeyDown: Bool = false
    /// 普通按键放行后的只读观察回调（用于驱动输入框跟随图标在按键瞬间即时跟手移动）
    var onPassthroughKeyDown: (() -> Void)?

    /// 当前 CGEventTap 是否已成功创建并启用
    var isRegistered: Bool {
        eventTap != nil
    }

    /// 初始化全局快捷键管理器
    /// - Parameters:
    ///   - shortcuts: 初始快捷键配置
    ///   - enabledKeys: 当前允许拦截的快捷键动作集合（隐藏的 Tab 快捷键不在集合中时直接放行给前台应用）
    ///   - onTrigger: 命中快捷键时的回调，传递解析后的热键动作
    init(
        shortcuts: OverlayShortcutConfig = .defaults,
        enabledKeys: Set<ShortcutActionKey> = Set(ShortcutActionKey.allCases),
        onTrigger: @escaping (Action) -> Void
    ) {
        self.onTrigger = onTrigger
        self.enabledKeys = enabledKeys
        updateShortcuts(shortcuts, enabledKeys: enabledKeys)
    }

    /// 析构时释放已创建的事件监听与 RunLoop 源
    deinit {
        unregisterAll()
    }

    /// 仅更新允许拦截的动作键集合并立即重建匹配规则（用于三端开关变更后立刻放行已隐藏的 Tab 快捷键）
    /// - Parameter enabledKeys: 最新允许拦截的动作键集合
    func updateEnabledKeys(_ enabledKeys: Set<ShortcutActionKey>) {
        guard enabledKeys != self.enabledKeys else { return }
        self.enabledKeys = enabledKeys
        rebuildRules()
    }

    /// 同步提示词优化视图是否处于激活态（仅激活态时拦截上下文热键 右⌘Z 还原原文，退出后立即放行）
    /// - Parameter active: 优化视图是否激活
    func setOptimizeViewActive(_ active: Bool) {
        guard active != self.isOptimizeViewActive else { return }
        self.isOptimizeViewActive = active
        rebuildRules()
    }

    /// 按最新快捷键配置（及可选启用键集合）重建运行时键码分桶表（在主线程调用，与主 RunLoop 事件回调无竞争）
    /// - Parameters:
    ///   - config: 最新快捷键配置
    ///   - enabledKeys: 可选的新允许拦截键集合；传 nil 时沿用当前集合
    func updateShortcuts(_ config: OverlayShortcutConfig, enabledKeys: Set<ShortcutActionKey>? = nil) {
        self.currentConfig = config
        if let keys = enabledKeys {
            self.enabledKeys = keys
        }
        rebuildRules()
    }

    /// 重置双击修饰键状态机（用于切换录制态或重建规则后避免残余半次轻按误触发）
    func resetDoubleTapState() {
        activeSingleMod = nil
        activeModDownTime = 0
        activeModDirtied = false
        lastCleanTapMod = nil
        lastCleanTapUpTime = 0
    }

    /// 按当前配置与启用键集合重建键码分桶与双击修饰键匹配表，未启用的动作绝不编译进规则表，避免吞掉前台应用按键
    private func rebuildRules() {
        let config = currentConfig
        var bucket: [Int64: [CompiledRule]] = [:]
        var doubleTaps: [CompiledDoubleTapRule] = []

        /// 向分桶表中追加单条匹配规则
        func appendRule(keyCode: Int64, binding: ShortcutBinding, action: Action) {
            bucket[keyCode, default: []].append(CompiledRule(keyCode: keyCode, binding: binding, action: action))
        }

        // 数字建议填入与发送（1/2/3 对应键码 18/19/20）
        let slotCodes: [(Int, Int64)] = [(0, 18), (1, 19), (2, 20)]
        if enabledKeys.contains(.fillSuggestion), let fillBinding = config.binding(for: .fillSuggestion) {
            for (idx, code) in slotCodes {
                appendRule(keyCode: code, binding: fillBinding, action: .fillSuggestion(idx))
            }
        }
        if enabledKeys.contains(.sendSuggestion), let sendBinding = config.binding(for: .sendSuggestion) {
            for (idx, code) in slotCodes {
                appendRule(keyCode: code, binding: sendBinding, action: .sendSuggestion(idx))
            }
        }

        let singleActions: [(ShortcutActionKey, Action)] = [
            (.optimizePrompt, .optimizePrompt),
            (.toggleOptimizePrompt, .toggleOptimizePrompt),
            (.tabApp, .selectClientTab(.app)),
            (.tabCli, .selectClientTab(.cli)),
            (.tabIde, .selectClientTab(.ide)),
            (.historyBack, .historyBack),
            (.historyForward, .historyForward),
            (.clearHistory, .clearHistory),
            (.togglePause, .togglePause),
            (.regenerate, .regenerate),
            (.toggleCompactMode, .toggleCompactMode),
            (.toggleHorizontalLayout, .toggleHorizontalLayout),
            (.cycleAppearanceMode, .cycleAppearanceMode),
            (.toggleAlwaysVisible, .toggleAlwaysVisible),
            (.toggleSettings, .toggleSettings),
            (.toggleCollapsed, .toggleCollapsed),
        ]
        for (key, action) in singleActions {
            guard enabledKeys.contains(key), let binding = config.binding(for: key) else { continue }
            if binding.isDoubleTap {
                doubleTaps.append(CompiledDoubleTapRule(binding: binding, action: action))
            } else if let code = binding.keyCode {
                appendRule(keyCode: code, binding: binding, action: action)
            }
        }

        // 仅在提示词优化视图激活期间注册上下文热键：右⌘Z 还原原文（不与系统左 ⌘Z 冲突）
        if isOptimizeViewActive,
           let restoreBinding = ShortcutBinding.parse("rcmd+z"),
           let zCode = restoreBinding.keyCode {
            appendRule(keyCode: zCode, binding: restoreBinding, action: .restoreOriginalPrompt)
        }

        // 同一键码下按修饰键精确度降序排序，确保更具体的组合优先命中
        for (code, list) in bucket {
            bucket[code] = list.sorted { $0.binding.specificity > $1.binding.specificity }
        }
        self.rulesByKeyCode = bucket
        self.doubleTapRules = doubleTaps.sorted { $0.binding.specificity > $1.binding.specificity }
    }

    /// 创建并启用主动式 CGEventTap 监听 `.keyDown` 与 `.flagsChanged`（支持组合键与双击单修饰键）
    func registerAll() {
        unregisterAll()
        resetDoubleTapState()

        let mask = CGEventMask((1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue))
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: userInfo
        ) else {
            fputs("[next-prompt] CGEvent.tapCreate failed (check Accessibility / Input Monitoring permission)\n", stderr)
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
    }

    /// 停止并销毁当前 CGEventTap 与 RunLoop 源
    func unregisterAll() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
            self.eventTap = nil
            self.runLoopSource = nil
        }
    }

    /// 从 CGEventFlags 中解析当前唯一被按下的单修饰键 token（忽略 CapsLock；同时按下多个或左右双键时返回 nil）
    /// - Parameter flags: 系统事件修饰键掩码
    /// - Returns: 唯一单修饰键规范 token（如 "rcmd" / "lcmd" / "ropt" / "ctrl" / "shift"），否则返回 nil
    static func singleActiveModifierToken(flags: CGEventFlags) -> String? {
        let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let active = flags.intersection(relevant)
        guard !active.isEmpty else { return nil }

        let hasCmd = active.contains(.maskCommand)
        let hasOpt = active.contains(.maskAlternate)
        let hasCtrl = active.contains(.maskControl)
        let hasShift = active.contains(.maskShift)
        let activeCategories = (hasCmd ? 1 : 0) + (hasOpt ? 1 : 0) + (hasCtrl ? 1 : 0) + (hasShift ? 1 : 0)
        guard activeCategories == 1 else { return nil }

        let raw = flags.rawValue
        if hasCmd {
            let hasLeft = (raw & ShortcutBinding.leftCommandMask) != 0
            let hasRight = (raw & ShortcutBinding.rightCommandMask) != 0
            if hasLeft && hasRight { return nil }
            if hasRight { return "rcmd" }
            if hasLeft { return "lcmd" }
            return "cmd"
        }
        if hasOpt {
            let hasLeft = (raw & ShortcutBinding.leftOptionMask) != 0
            let hasRight = (raw & ShortcutBinding.rightOptionMask) != 0
            if hasLeft && hasRight { return nil }
            if hasRight { return "ropt" }
            if hasLeft { return "lopt" }
            return "opt"
        }
        if hasShift {
            let hasLeft = (raw & ShortcutBinding.leftShiftMask) != 0
            let hasRight = (raw & ShortcutBinding.rightShiftMask) != 0
            if hasLeft && hasRight { return nil }
            return "shift"
        }
        return "ctrl"
    }

    /// 当有任意普通按键按下时污染当前修饰键会话并清空上一次轻按记录，防止组合键（如 右⌘+M）误触发双击
    private func markModifierSequenceDirtied() {
        if activeSingleMod != nil {
            activeModDirtied = true
        }
        lastCleanTapMod = nil
        lastCleanTapUpTime = 0
    }

    /// 推进单修饰键双击识别状态机：仅当同一修饰键在时间窗口内完成两次无其他按键干扰的纯净按下并松开时返回该 token
    /// - Parameters:
    ///   - flags: 当前修饰键掩码
    ///   - now: 当前单调递增时间戳（ProcessInfo.systemUptime）
    /// - Returns: 刚完成纯净双击的修饰键 token，未完成返回 nil
    private func processFlagsChanged(flags: CGEventFlags, now: TimeInterval) -> String? {
        let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let activeMods = flags.intersection(relevant)

        if activeMods.isEmpty {
            guard let active = activeSingleMod else {
                activeModDirtied = false
                return nil
            }
            let holdDuration = now - activeModDownTime
            let wasClean = !activeModDirtied && holdDuration <= Self.doubleTapMaxHoldSeconds
            activeSingleMod = nil
            activeModDirtied = false

            guard wasClean else {
                lastCleanTapMod = nil
                lastCleanTapUpTime = 0
                return nil
            }

            if let prevMod = lastCleanTapMod,
               prevMod == active,
               (activeModDownTime - lastCleanTapUpTime) <= Self.doubleTapMaxIntervalSeconds {
                // 命中后立即清零，避免连续按三下重复触发两次
                lastCleanTapMod = nil
                lastCleanTapUpTime = 0
                return active
            }

            lastCleanTapMod = active
            lastCleanTapUpTime = now
            return nil
        }

        let single = Self.singleActiveModifierToken(flags: flags)
        if activeSingleMod == nil {
            if let single = single {
                activeSingleMod = single
                activeModDownTime = now
                activeModDirtied = false
            } else {
                activeModDirtied = true
                lastCleanTapMod = nil
                lastCleanTapUpTime = 0
            }
        } else if single != activeSingleMod {
            // 按住期间叠加或切换了其他修饰键（如 右⌘+右⌥），视为脏序列
            activeModDirtied = true
            lastCleanTapMod = nil
            lastCleanTapUpTime = 0
        }
        return nil
    }

    /// Quartz 事件回调：按当前动态快捷键配置匹配组合键与单修饰键双击；未绑定或录制挂起期间原样放行
    /// - Parameters:
    ///   - proxy: CGEventTap 代理句柄
    ///   - type: 事件类型
    ///   - event: 系统按键事件
    ///   - userInfo: 传入的 GlobalHotkeyManager 非托管指针
    /// - Returns: 返回 nil 表示吞掉该按键；返回原事件表示放行
    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo = userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = manager.eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // 处理修饰键按下/松开事件（始终原样放行事件本身，绝不吞掉 .flagsChanged 以免卡住系统修饰键状态）
        if type == .flagsChanged {
            let now = ProcessInfo.processInfo.systemUptime
            if let recordDoubleTap = manager.onRecordDoubleTap {
                if let tappedMod = manager.processFlagsChanged(flags: event.flags, now: now) {
                    DispatchQueue.main.async {
                        recordDoubleTap(tappedMod)
                    }
                }
                return Unmanaged.passUnretained(event)
            }
            guard !manager.isSuspended, !manager.doubleTapRules.isEmpty else {
                return Unmanaged.passUnretained(event)
            }
            if let tappedMod = manager.processFlagsChanged(flags: event.flags, now: now),
               let matched = manager.doubleTapRules.first(where: { $0.binding.matchesDoubleTap(token: tappedMod) }) {
                let matchedAction = matched.action
                DispatchQueue.main.async {
                    manager.onTrigger(matchedAction)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        // 任何普通按键按下都应立即污染当前修饰键状态，防止组合键松开后误触发双击修饰键
        manager.markModifierSequenceDirtied()

        // 快捷键录制模式：吞掉按下事件并转交主线程解析，防止穿透到背后的 Antigravity 或触发系统热键
        if let recordHandler = manager.onRecordKeyDown {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return nil
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let rawFlags = event.flags.rawValue
            DispatchQueue.main.async {
                recordHandler(keyCode, rawFlags)
            }
            return nil
        }

        guard !manager.isSuspended else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard let candidates = manager.rulesByKeyCode[keyCode], !candidates.isEmpty else {
            if manager.shouldNotifyPassthroughKeyDown, let observer = manager.onPassthroughKeyDown {
                DispatchQueue.main.async {
                    observer()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        guard let matched = candidates.first(where: { $0.binding.matches(flags: flags) }) else {
            if manager.shouldNotifyPassthroughKeyDown, let observer = manager.onPassthroughKeyDown {
                DispatchQueue.main.async {
                    observer()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // 吞掉长按自动重复事件，避免连续触发粘贴/发送或反复切 Tab
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return nil
        }

        let matchedAction = matched.action
        DispatchQueue.main.async {
            manager.onTrigger(matchedAction)
        }
        return nil
    }
}
