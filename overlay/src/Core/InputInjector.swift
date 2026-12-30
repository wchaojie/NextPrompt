import Cocoa
import ApplicationServices
import Foundation

// MARK: - 工具与系统交互

/// 负责剪贴板操作、辅助功能权限检测以及模拟 Cmd+V / Return 键盘事件
final class InputInjector {
    /// 单次跨进程 AX IPC 消息超时（秒），避免 Electron/Chromium 忙渲染时误超时，同时防止卡死探测线程
    private static let axMessagingTimeout: Float = 0.30
    /// 保护已开启 AXManualAccessibility 的 PID 集合的互斥锁
    private static let manualAccessibilityLock = NSLock()
    /// 已尝试开启 AXManualAccessibility 的进程 ID 集合，防止高频轮询重复写入触发 IPC 风暴
    private static var manualAccessibilityEnabledPids: Set<pid_t> = []

    /// 为指定 AX 节点配置统一的短消息超时（纯本地属性写入，不触发跨进程 IPC）
    /// - Parameter element: 目标 AXUIElement
    static func configureAXTimeout(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
    }

    /// 创建已配置短超时的应用级 AXUIElement，并按 PID 去重开启 Electron/Chromium 辅助功能树
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - enableManualAccessibility: 是否按需尝试开启 AXManualAccessibility
    /// - Returns: 配置完超时的应用级 AXUIElement
    private static func makeAppElement(pid: pid_t, enableManualAccessibility: Bool = false) -> AXUIElement {
        let axApp = AXUIElementCreateApplication(pid)
        configureAXTimeout(axApp)
        if enableManualAccessibility {
            let shouldEnable: Bool
            manualAccessibilityLock.lock()
            if manualAccessibilityEnabledPids.count > 64 {
                manualAccessibilityEnabledPids.removeAll()
            }
            shouldEnable = manualAccessibilityEnabledPids.insert(pid).inserted
            manualAccessibilityLock.unlock()

            if shouldEnable {
                let err = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                // 仅在进程暂时不可达时回退记录，允许后续重试；不支持该属性的原生应用不反复重试
                if err == .cannotComplete {
                    manualAccessibilityLock.lock()
                    manualAccessibilityEnabledPids.remove(pid)
                    manualAccessibilityLock.unlock()
                }
            }
        }
        return axApp
    }

    /// 检测当前进程是否已获得 macOS 辅助功能（Accessibility）权限
    /// - Parameter prompt: 是否触发系统权限弹窗引导
    /// - Returns: 已授权返回 true，否则返回 false
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [key: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    /// 打开系统设置中的「隐私与安全性 -> 辅助功能」页面
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 将文本写入系统剪贴板
    /// - Parameter text: 要复制的文本
    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// 构造与 Antigravity 原生复制对齐的富文本 NSPasteboardItem（同时写入 custom-data、html、plain-text 与同源令牌）
    /// - Parameter payload: 完整富文本剪贴板载荷
    /// - Returns: 可直接写入 `NSPasteboard` 的单个条目
    private static func makeRichPasteboardItem(from payload: RichPasteboardPayload) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(payload.webCustomData, forType: RichTextCodec.chromiumWebCustomDataType)
        item.setString(payload.htmlString, forType: .html)
        item.setString(payload.plainText, forType: .string)
        if let srcUrl = payload.sourceUrlData, !srcUrl.isEmpty {
            item.setData(srcUrl, forType: RichTextCodec.chromiumSourceUrlType)
        }
        if let rfhToken = payload.rfhTokenData, !rfhToken.isEmpty {
            item.setData(rfhToken, forType: RichTextCodec.chromiumRfhTokenType)
        }
        return item
    }

    /// 将富文本 Lexical 剪贴板载荷（含 HTML 与可读纯文本）写入系统剪贴板
    /// - Parameter payload: 重建后的完整富文本剪贴板载荷
    static func copyRichToPasteboard(_ payload: RichPasteboardPayload) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([makeRichPasteboardItem(from: payload)])
    }

    /// 读取当前提示词的来源渠道枚举
    enum PromptReadSource: Equatable {
        /// 通过 macOS 辅助功能树直接从 Antigravity 提示词输入框读取全部文本
        case inputBox
        /// 通过剪贴板快照捕获的 Antigravity 富文本输入框（含 Skill / @文件 等胶囊节点）
        case richInputBox
        /// 从 Antigravity 富文本输入框的局部选区捕获（含 Skill / @文件 等胶囊节点）
        case richSelection
        /// 从任意第三方合法文本输入框读取全部文本
        case genericInputBox
        /// 从无 AX 节点的自绘应用（如微信 4.x）经无损剪贴板快捷键降级读取的全部文本
        case opaqueInputBox
        /// 读取当前合法文本输入框中的局部选中文本
        case selectedText
        /// 确认焦点位于输入框但 AX 无文本时，静默全选复制兜底读取
        case clipboardFallback
        /// 通过 tmux capture-pane 从 CLI 终端当前输入行读取
        case tmuxInput
        /// 从终端窗口的选中文本（AX 选区或静默 Cmd+C）读取
        case terminalSelection

        /// 当前读取来源是否属于局部选区模式
        var isSelection: Bool {
            switch self {
            case .selectedText, .richSelection, .terminalSelection:
                return true
            default:
                return false
            }
        }
    }

    /// 读取失败原因细分（用于原地给出明确轻提示）
    enum PromptReadFailureReason: Equatable {
        case none
        case noPermission
        case noFocusedInput
        case excludedControl
        case emptyText
    }

    /// 通用文本输入框评估状态
    enum GenericInputStatus: Equatable {
        /// 合法的可编辑文本输入框
        case allowed
        /// 明确排除的敏感或非文本控件（密码、数字、日期、搜索框、浏览器地址栏、代码编辑区等）
        case excluded
        /// 非文本输入控件（按钮、静态文本、桌面等）
        case notTextInput
    }

    /// 通用聚焦文本输入框查询结果
    struct GenericInputLookup {
        let element: AXUIElement?
        let status: GenericInputStatus
        let isRichTextContainer: Bool
        let isSingleLine: Bool
    }

    /// 选区信息与同框只读前后文
    struct SelectionReadInfo {
        let selectedText: String
        let range: CFRange?
        let beforeContext: String?
        let afterContext: String?
        /// 选区是否确实仅为输入框中全部文本的一部分（若已覆盖整框全文则为 false）
        let isPartialSelection: Bool
    }

    /// 读取当前输入框或选区提示词的结果
    struct PromptReadResult {
        let text: String
        let source: PromptReadSource
        let accessibilityGranted: Bool
        let richSnapshot: LexicalRichSnapshot?
        let failureReason: PromptReadFailureReason
        let selectionContextBefore: String?
        let selectionContextAfter: String?
        let selectionRange: CFRange?
        let targetElement: AXUIElement?
        let isRichTextContainer: Bool

        /// 构造读取结果（默认不含富文本快照与选区前后文，兼容所有纯文本读取路径）
        /// - Parameters:
        ///   - text: 读取到的草稿文本（富文本模式下为含 `[[CHIP_N]]` 占位符的文本）
        ///   - source: 来源渠道
        ///   - accessibilityGranted: 是否具备辅助功能权限
        ///   - richSnapshot: 可选 Lexical 富文本快照
        ///   - failureReason: 读取失败细分原因
        ///   - selectionContextBefore: 同框选区前文只读参考
        ///   - selectionContextAfter: 同框选区后文只读参考
        ///   - selectionRange: 原生 AX 选区 UTF-16 范围
        ///   - targetElement: 命中的真实输入框元素
        ///   - isRichTextContainer: 是否属于富文本/含芯片容器
        init(
            text: String,
            source: PromptReadSource,
            accessibilityGranted: Bool,
            richSnapshot: LexicalRichSnapshot? = nil,
            failureReason: PromptReadFailureReason = .none,
            selectionContextBefore: String? = nil,
            selectionContextAfter: String? = nil,
            selectionRange: CFRange? = nil,
            targetElement: AXUIElement? = nil,
            isRichTextContainer: Bool = false
        ) {
            self.text = text
            self.source = source
            self.accessibilityGranted = accessibilityGranted
            self.richSnapshot = richSnapshot
            self.failureReason = failureReason
            self.selectionContextBefore = selectionContextBefore
            self.selectionContextAfter = selectionContextAfter
            self.selectionRange = selectionRange
            self.targetElement = targetElement
            self.isRichTextContainer = isRichTextContainer
        }
    }

    /// 显式命中聊天提示词输入框的正向语义关键词
    private static let promptSemanticKeywords: [String] = [
        "消息输入框",
        "message input",
        "prompt input",
        "how can i help",
        "chat input",
        "ask anything",
        "ask agent",
        "发送消息",
        "输入消息",
    ]

    /// 显式标识聊天输入框的 DOM class / identifier 特征
    private static let chatInputClassTokens: [String] = [
        "interactive-input-editor",
        "chat-input",
        "prompt-input",
        "message-input",
    ]

    /// 代码编辑器、集成终端、查找替换框与源码管理框的自身 DOM class 排除集合
    private static let excludedInputClassTokens: Set<String> = [
        "native-edit-context",
        "inputarea",
        "xterm-helper-textarea",
        "ime-text-area",
    ]

    /// 代码编辑器、终端、查找框与源码管理框的祖先容器 DOM class 排除集合
    private static let excludedAncestorClassTokens: Set<String> = [
        "monaco-editor",
        "monaco-diff-editor",
        "overflow-guard",
        "editor-instance",
        "xterm",
        "terminal-outer-container",
        "scm-editor",
        "find-widget",
    ]

    /// 代码编辑器、终端、查找框与源码管理框的描述文案排除关键词
    private static let excludedDescriptionKeywords: [String] = [
        "现在无法访问编辑器",
        "the editor is not accessible",
        "屏幕阅读器优化模式",
        "screen reader optimized mode",
        "editor content",
        "源代码管理",
        "source control",
        "commit message",
        "终端",
        "terminal",
    ]

    /// 明确属于系统启动器 / 全局搜索面板的应用 Bundle ID（排除优化浮标与热键）
    private static let excludedLauncherBundleIds: Set<String> = [
        "com.apple.spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.alfred",
        "com.runningwithcrayons.alfred-3",
        "com.runningwithcrayons.alfred-4",
        "com.runningwithcrayons.alfred-5",
        "at.obdev.launchbar",
    ]

    /// 不向 macOS Accessibility 暴露内部文本输入框的自绘应用 Bundle ID 白名单（如微信 4.x 桌面端）
    /// 仅在主动触发提示词优化且目标应用正位于前台、AX 未发现焦点控件时启用无损剪贴板降级读写
    private static let opaqueClipboardFallbackBundleIds: Set<String> = [
        "com.tencent.xinwechat",
    ]

    /// 判断指定应用 Bundle ID 是否属于允许快捷键无损剪贴板降级的自绘应用白名单
    /// - Parameter bundleId: 目标应用 Bundle ID（大小写不敏感）
    /// - Returns: 命中白名单且不在启动器排除列表中返回 true
    static func supportsOpaqueClipboardFallback(bundleId: String?) -> Bool {
        let normalized = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !excludedLauncherBundleIds.contains(normalized) else {
            return false
        }
        return opaqueClipboardFallbackBundleIds.contains(normalized)
    }

    /// 常见浏览器 Bundle ID 集合（用于更精准识别地址栏与搜索栏）
    private static let browserBundleIds: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "com.microsoft.edgemac",
        "company.thebrowser.browser",
        "org.mozilla.firefox",
        "com.brave.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "org.chromium.chromium",
    ]

    /// 明确的非文本输入控件 AXRole 排除集合
    private static let excludedNonTextRoles: Set<String> = [
        "AXSecureTextField",
        "AXIncrementor",
        "AXDateField",
        "AXTimeField",
        "AXSlider",
        "AXColorWell",
        "AXStepper",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
    ]

    /// 明确的密码、敏感凭证或验证码输入控件语义特征词
    private static let passwordSensitiveKeywords: [String] = [
        "password",
        "passcode",
        "passwd",
        "密码",
        "口令",
        "one-time code",
        "verification code",
        "验证码",
        "pin code",
        "security code",
        "cvv",
        "cvc",
        "secret key",
        "private key",
    ]

    /// 浏览器地址栏与搜索框明确语义短语（均按小写匹配；独立单词 `search` 通过词边界正则单独判定，避免误杀 `research`）
    private static let searchOrAddressKeywords: [String] = [
        "address and search bar",
        "地址和搜索栏",
        "smart search field",
        "智能搜索栏",
        "search or enter website",
        "搜索或输入网站",
        "omnibox",
        "urlbar",
        "locationbar",
        "address bar",
        "地址栏",
        "searchbox",
        "search field",
        "search input",
        "search bar",
        "搜索框",
        "搜索栏",
        "查找",
    ]

    /// 独立英文单词 `search` 的词边界正则（精确匹配 search / search-input / search_box，不误伤 research）
    private static let standaloneSearchWordRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "(?<![a-z])search(?![a-z])", options: [.caseInsensitive])
    }()

    /// 检查文本是否命中独立搜索关键词 `search`（排除 research 等包含子串的普通英文词）
    /// - Parameter text: 待检测元数据文本
    /// - Returns: 命中独立词 `search` 返回 true
    private static func containsStandaloneSearchWord(_ text: String) -> Bool {
        guard let regex = standaloneSearchWordRegex, !text.isEmpty else {
            return false
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// 纯数字、日期、时间、数值或颜色输入控件的 DOM class / identifier 特征词
    private static let numericOrDateClassTokens: [String] = [
        "input-number",
        "number-input",
        "numeric-input",
        "datepicker",
        "date-picker",
        "timepicker",
        "time-picker",
        "color-picker",
        "otp-input",
        "pin-input",
        "password-input",
    ]

    /// 扩展代码编辑器 DOM class / 祖先排除集合（覆盖 Monaco、CodeMirror、Ace 等）
    private static let genericCodeEditorClassTokens: Set<String> = [
        "monaco-editor",
        "monaco-diff-editor",
        "overflow-guard",
        "editor-instance",
        "cm-editor",
        "cm-content",
        "ace_editor",
        "ace_text-input",
        "xterm",
        "terminal-outer-container",
        "scm-editor",
        "find-widget",
    ]

    /// 判断字符串是否仅由常见密码掩码圆点字符组成（用于兜底识别自定义密码框）
    /// - Parameter value: 控件的 AXValue 文本
    /// - Returns: 非空且全部为掩码字符返回 true
    private static func isMaskedPasswordValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let maskChars = CharacterSet(charactersIn: "•●*∗▪")
        return trimmed.unicodeScalars.allSatisfy { maskChars.contains($0) }
    }

    /// 评估任意 macOS 应用中的 AX 节点是否为合法可编辑文本输入框：
    /// 放行原生单/多行文本框与网页富文本输入框；精准排除密码、数字/日期/滑块、搜索框、浏览器地址栏与代码编辑区
    /// - Parameters:
    ///   - element: 待评估的 AXUIElement
    ///   - bundleId: 所属应用 Bundle ID（可选）
    ///   - detectRichTokens: 是否深度扫描子节点检测富文本芯片（缓存热路径校验传 false 降低 CPU 占用）
    /// - Returns: (状态, 是否富文本容器, 是否单行框)
    static func assessGenericTextInput(
        _ element: AXUIElement,
        bundleId: String? = nil,
        detectRichTokens: Bool = true
    ) -> (status: GenericInputStatus, isRichTextContainer: Bool, isSingleLine: Bool) {
        configureAXTimeout(element)
        let normalizedBid = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if excludedLauncherBundleIds.contains(normalizedBid) {
            return (.excluded, false, true)
        }

        // 1. 最先仅读取 role 与 subrole，让绝大多数非输入节点在 1-2 次 IPC 内直接短路退出
        let role = axStringAttribute(element, kAXRoleAttribute)
        let subrole = axStringAttribute(element, kAXSubroleAttribute)
        if excludedNonTextRoles.contains(role) || subrole == "AXSecureTextField" || subrole == "AXSearchField" || subrole == "AXIncrementor" {
            return (.excluded, false, true)
        }

        let isStandardTextRole = (role == "AXTextArea" || role == "AXTextField" || role == "AXComboBox")
        guard isStandardTextRole || role == "AXGroup" || role == "AXWebArea" else {
            return (.notTextInput, false, false)
        }

        // 2. 确认是否属于可编辑候选文本输入控件；对普通 AXWebArea / 不可编辑 AXGroup 避免读取全部元数据与子节点
        let isEditableFlag = axBoolAttribute(element, "AXEditable") ?? false
        let isValueSettable = axIsAttributeSettable(element, kAXValueAttribute)
        let isSelectedTextSettable = axIsAttributeSettable(element, kAXSelectedTextAttribute)
        var selfClasses: [String]? = nil
        var hasEditableGroup = false
        if role == "AXGroup" || role == "AXWebArea" {
            if isEditableFlag || isSelectedTextSettable {
                hasEditableGroup = true
            } else if role == "AXGroup" {
                let classes = axDomClassList(element)
                selfClasses = classes
                hasEditableGroup = classes.contains(where: { $0.contains("contenteditable") || $0.contains("prosemirror") || $0.contains("ql-editor") })
            }
            if !hasEditableGroup {
                return (.notTextInput, false, false)
            }
        }

        // 禁用或只读静态文本框直接排除
        if axBoolAttribute(element, kAXEnabledAttribute) == false {
            return (.notTextInput, false, false)
        }
        if axBoolAttribute(element, "AXReadOnly") == true {
            return (.notTextInput, false, false)
        }
        if role == "AXTextField" && !isValueSettable && !isSelectedTextSettable && !isEditableFlag {
            // 部分原生只读标签也暴露为 AXTextField，要求至少 AXValue 或 AXSelectedText 可写
            return (.notTextInput, false, true)
        }

        // 3. 命中候选文本控件后，再按需读取语义元数据与 class 列表
        let roleDesc = axStringAttribute(element, kAXRoleDescriptionAttribute).lowercased()
        if roleDesc.contains("secure") || roleDesc.contains("password") || roleDesc.contains("密码") {
            return (.excluded, false, true)
        }
        if roleDesc.contains("search") || roleDesc.contains("搜索") {
            return (.excluded, false, true)
        }
        if roleDesc.contains("number") || roleDesc.contains("numeric") || roleDesc.contains("stepper")
            || roleDesc.contains("date") || roleDesc.contains("time") || roleDesc.contains("slider")
            || roleDesc.contains("color") || roleDesc.contains("日期") || roleDesc.contains("时间") || roleDesc.contains("数字") {
            return (.excluded, false, true)
        }

        let isSingleLine = (role == "AXTextField" || role == "AXComboBox")
        // 仅对单行候选框限量检查 AXIncrementor 子节点（Chromium <input type="number">），避免枚举多行或富文本容器全部子节点
        if isSingleLine {
            let directChildren = axElementsAttribute(element, kAXChildrenAttribute)
            if directChildren.prefix(8).contains(where: { axStringAttribute($0, kAXRoleAttribute) == "AXIncrementor" }) {
                return (.excluded, false, true)
            }
            if axHasAttribute(element, kAXMinValueAttribute) && axHasAttribute(element, kAXMaxValueAttribute) {
                return (.excluded, false, true)
            }
        }

        let domId = axStringAttribute(element, "AXDOMIdentifier").lowercased()
        let axId = axStringAttribute(element, kAXIdentifierAttribute).lowercased()
        let desc = axStringAttribute(element, kAXDescriptionAttribute).lowercased()
        let title = axStringAttribute(element, kAXTitleAttribute).lowercased()
        let placeholder = axStringAttribute(element, kAXPlaceholderValueAttribute).lowercased()
        let helpText = axStringAttribute(element, kAXHelpAttribute).lowercased()
        let resolvedClasses = selfClasses ?? axDomClassList(element)

        // 4. 检查密码掩码值与密码/搜索/地址栏/数字控件语义元数据
        let directVal = axStringAttribute(element, kAXValueAttribute)
        if isMaskedPasswordValue(directVal) {
            return (.excluded, false, true)
        }

        let combinedMeta = [domId, axId, desc, title, placeholder, helpText].joined(separator: " ")
        if passwordSensitiveKeywords.contains(where: { combinedMeta.contains($0) }) {
            return (.excluded, false, true)
        }

        // 仅对单行文本框应用严格搜索栏/地址栏/数字控件语义过滤（避免误伤多行聊天框中包含“搜索”提示词）
        let isBrowser = browserBundleIds.contains(normalizedBid)
        if isSingleLine {
            if searchOrAddressKeywords.contains(where: { combinedMeta.contains($0) })
                || containsStandaloneSearchWord(combinedMeta) {
                return (.excluded, false, true)
            }
            if isBrowser {
                let idMeta = "\(domId) \(axId) \(desc) \(roleDesc)"
                if idMeta.contains("url") || idMeta.contains("address") || idMeta.contains("location") || idMeta.contains("地址") {
                    return (.excluded, false, true)
                }
            }
            if numericOrDateClassTokens.contains(where: { tok in resolvedClasses.contains(where: { $0.contains(tok) }) || combinedMeta.contains(tok) }) {
                return (.excluded, false, true)
            }
            // HTML input type=number / date / tel / email 等若暴露在 domId / roleDesc / axId
            if axId.contains("number") || axId.contains("numeric") || axId.contains("date") || axId.contains("time") {
                return (.excluded, false, true)
            }
        } else {
            // 多行框仍排除明确的查找替换与密码框
            if resolvedClasses.contains(where: { $0.contains("find") || $0.contains("search") }) && (domId.contains("find") || desc.contains("查找") || desc.contains("find")) {
                return (.excluded, false, false)
            }
        }

        // 5. 排除代码编辑区（Xcode SourceEditor、Monaco、CodeMirror、Ace、SCM 提交框、集成终端等）
        if normalizedBid == "com.apple.dt.xcode" {
            if roleDesc.contains("source") || axId.contains("source editor") || desc.contains("source editor") || desc.contains("editor") {
                return (.excluded, false, false)
            }
        }
        if normalizedBid.hasPrefix("com.jetbrains.") || normalizedBid == "dev.zed.zed" || normalizedBid.hasPrefix("com.sublimetext.") {
            // JetBrains / Zed / Sublime 主代码编辑器通常为大尺寸 AXTextArea 且无聊天语义
            if role == "AXTextArea" && !promptSemanticKeywords.contains(where: { combinedMeta.contains($0) }) {
                return (.excluded, false, false)
            }
        }

        // 复查聊天语义与代码编辑器特征（自身 + 向上最多 10 层祖先）
        let hasSelfChatSemantic = promptSemanticKeywords.contains(where: { combinedMeta.contains($0) })
            || chatInputClassTokens.contains(where: { tok in resolvedClasses.contains(where: { $0.contains(tok) }) || combinedMeta.contains(tok) })
        let hasExcludedSelfClass = resolvedClasses.contains(where: { excludedInputClassTokens.contains($0) || genericCodeEditorClassTokens.contains($0) })
        let hasExcludedSelfDesc = excludedDescriptionKeywords.contains(where: { combinedMeta.contains($0) })

        var hasChatAncestor = false
        var hasExcludedAncestor = false
        var cursor: AXUIElement? = axElementAttribute(element, kAXParentAttribute)
        var hops = 0
        while let parent = cursor, hops < 10 {
            hops += 1
            let pRole = axStringAttribute(parent, kAXRoleAttribute)
            let pSubrole = axStringAttribute(parent, kAXSubroleAttribute)
            if excludedNonTextRoles.contains(pRole) || pSubrole == "AXSearchField" || pSubrole == "AXSecureTextField" {
                return (.excluded, false, isSingleLine)
            }
            let pClasses = axDomClassList(parent)
            let pDesc = axStringAttribute(parent, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let pId = axStringAttribute(parent, "AXDOMIdentifier").lowercased()
            if chatInputClassTokens.contains(where: { tok in pClasses.contains(where: { $0.contains(tok) }) || pId.contains(tok) }) {
                hasChatAncestor = true
            }
            if pClasses.contains(where: { genericCodeEditorClassTokens.contains($0) })
                || pDesc.contains("源代码管理")
                || pDesc.contains("source control")
                || pDesc.contains("终端")
                || pDesc.contains("terminal") {
                hasExcludedAncestor = true
            }
            cursor = axElementAttribute(parent, kAXParentAttribute)
        }

        let hasChatSemantic = hasSelfChatSemantic || hasChatAncestor
        if (hasExcludedSelfClass || hasExcludedSelfDesc || hasExcludedAncestor) && !hasChatSemantic {
            return (.excluded, false, isSingleLine)
        }

        let isRichText = hasEditableGroup
            || (!resolvedClasses.isEmpty && role == "AXTextArea")
            || isEditableFlag
            || (detectRichTokens && hasPotentialRichTokens(in: element))
        return (.allowed, isRichText, isSingleLine)
    }

    /// 查找任意前台应用当前聚焦的合法文本输入框（自动解锁 Chromium/Electron 辅助功能树，并支持从子 AXStaticText 向上爬升）
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - bundleId: 目标应用 Bundle ID
    ///   - shouldCancel: 可选取消谓词（前台应用切换或探测代次过期时立即中断爬升）
    /// - Returns: 聚焦输入框查询结果（区分合法、明确排除、未聚焦文本框）
    static func findFocusedGenericTextInput(
        pid: pid_t,
        bundleId: String? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) -> GenericInputLookup {
        guard isAccessibilityTrusted(prompt: false), shouldCancel?() != true else {
            return GenericInputLookup(element: nil, status: .notTextInput, isRichTextContainer: false, isSingleLine: false)
        }
        let axApp = makeAppElement(pid: pid, enableManualAccessibility: true)

        guard let focused = axElementAttribute(axApp, kAXFocusedUIElementAttribute) else {
            return GenericInputLookup(element: nil, status: .notTextInput, isRichTextContainer: false, isSingleLine: false)
        }

        // 先评估当前焦点元素本身；若焦点落在富文本内部 AXStaticText/AXGroup 子节点，向上爬升最多 4 层寻找真实输入容器
        var candidate: AXUIElement? = focused
        // 固定遍历预算，防止辅助功能树中出现自引用或某个分支未推进节点。
        ancestorSearch: for depth in 0...4 {
            guard let current = candidate else { break }
            if shouldCancel?() == true {
                return GenericInputLookup(element: nil, status: .notTextInput, isRichTextContainer: false, isSingleLine: false)
            }
            let assessment = assessGenericTextInput(current, bundleId: bundleId)
            switch assessment.status {
            case .allowed:
                return GenericInputLookup(
                    element: current,
                    status: .allowed,
                    isRichTextContainer: assessment.isRichTextContainer,
                    isSingleLine: assessment.isSingleLine
                )
            case .excluded:
                return GenericInputLookup(element: nil, status: .excluded, isRichTextContainer: false, isSingleLine: assessment.isSingleLine)
            case .notTextInput:
                let role = axStringAttribute(current, kAXRoleAttribute)
                if depth == 4 || role == "AXWindow" || role == "AXApplication" || role == "AXScrollArea" || role == "AXWebArea" {
                    // 必须退出外层遍历，普通 break 只会退出当前 switch。
                    break ancestorSearch
                }
                candidate = axElementAttribute(current, kAXParentAttribute)
            }
        }
        return GenericInputLookup(
            element: nil,
            status: .notTextInput,
            isRichTextContainer: false,
            isSingleLine: false
        )
    }

    /// 校验已缓存的通用文本输入框 AXUIElement 当前是否仍存活、有效、具有合法屏幕矩形且处于聚焦状态
    /// （热路径仅复核关键状态与角色/子角色，避免高频重复执行 10 层祖先遍历与属性全量读取）
    /// - Parameters:
    ///   - element: 已缓存的 AXUIElement
    ///   - bundleId: 所属应用 Bundle ID
    /// - Returns: 有效时返回该输入框的 Quartz 屏幕矩形，否则返回 nil
    static func cachedGenericTextInputRect(_ element: AXUIElement, bundleId: String? = nil) -> CGRect? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }
        configureAXTimeout(element)
        guard axBoolAttribute(element, kAXFocusedAttribute) != false else {
            return nil
        }
        guard let rect = axRectAttribute(element), rect.width >= 48, rect.height >= 16 else {
            return nil
        }
        let role = axStringAttribute(element, kAXRoleAttribute)
        let subrole = axStringAttribute(element, kAXSubroleAttribute)
        if excludedNonTextRoles.contains(role) || subrole == "AXSecureTextField" || subrole == "AXSearchField" || subrole == "AXIncrementor" {
            return nil
        }
        if axBoolAttribute(element, kAXEnabledAttribute) == false || axBoolAttribute(element, "AXReadOnly") == true {
            return nil
        }
        return rect
    }

    /// 校验单个 AX 节点作为提示词输入框候选的评估结果
    private struct PromptCandidateAssessment {
        /// 是否允许作为提示词输入框候选（排除代码编辑区/终端/SCM/搜索框）
        let allowed: Bool
        /// 是否直接命中聊天提示词语义关键词或专属聊天输入容器 class
        let hasSemanticMatch: Bool
        /// 是否位于 IDE Agent 聊天面板容器（如 AXGroup[desc="Agent"]）内
        let inAgentContainer: Bool
    }

    /// 评估指定 AX 节点是否为有效的聊天提示词输入框（精准排除 Monaco 代码编辑器、SCM 提交框、查找框与集成终端）
    /// - Parameter element: 待评估的 AXUIElement
    /// - Returns: 包含是否放行、是否命中语义关键词及是否位于 Agent 容器内的评估结果
    private static func assessPromptInputElement(_ element: AXUIElement) -> PromptCandidateAssessment {
        let subrole = axStringAttribute(element, kAXSubroleAttribute)
        if subrole == "AXSearchField" {
            return PromptCandidateAssessment(allowed: false, hasSemanticMatch: false, inAgentContainer: false)
        }

        let selfMeta = [
            axStringAttribute(element, kAXDescriptionAttribute),
            axStringAttribute(element, kAXTitleAttribute),
            axStringAttribute(element, kAXPlaceholderValueAttribute),
            axStringAttribute(element, "AXDOMIdentifier"),
        ].joined(separator: " ").lowercased()
        let selfClasses = axDomClassList(element)

        let hasSelfSemantic = promptSemanticKeywords.contains(where: { selfMeta.contains($0) })
            || chatInputClassTokens.contains(where: { token in selfClasses.contains(where: { $0.contains(token) }) || selfMeta.contains(token) })

        var hasChatContainerAncestor = false
        var inAgentContainer = false
        var hasExcludedAncestor = false

        // 向上遍历最多 10 层祖先节点，区分 Monaco 代码区 / SCM / 终端 与 Agent 聊天面板容器
        var cursor: AXUIElement? = axElementAttribute(element, kAXParentAttribute)
        var hops = 0
        while let parent = cursor, hops < 10 {
            hops += 1
            let pClasses = axDomClassList(parent)
            let pDesc = axStringAttribute(parent, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let pTitle = axStringAttribute(parent, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let pId = axStringAttribute(parent, "AXDOMIdentifier").lowercased()

            if chatInputClassTokens.contains(where: { token in pClasses.contains(where: { $0.contains(token) }) || pId.contains(token) }) {
                hasChatContainerAncestor = true
            }
            if pDesc == "agent" || pTitle == "agent" || pDesc.contains("antigravity") || pDesc.contains("chat") {
                inAgentContainer = true
            }
            if pClasses.contains(where: { excludedAncestorClassTokens.contains($0) })
                || pDesc.contains("源代码管理")
                || pDesc.contains("source control")
                || pDesc.contains("终端")
                || pDesc.contains("terminal") {
                hasExcludedAncestor = true
            }
            cursor = axElementAttribute(parent, kAXParentAttribute)
        }

        let hasSemanticMatch = hasSelfSemantic || hasChatContainerAncestor
        let hasExcludedSelfClass = selfClasses.contains(where: { excludedInputClassTokens.contains($0) })
        let hasExcludedSelfDesc = excludedDescriptionKeywords.contains(where: { selfMeta.contains($0) })

        // 若命中代码编辑器 / 终端 / SCM 特征且未明确归属聊天输入框容器，直接排除防止误读或误覆盖源码
        if (hasExcludedSelfClass || hasExcludedSelfDesc || hasExcludedAncestor) && !hasSemanticMatch {
            return PromptCandidateAssessment(allowed: false, hasSemanticMatch: false, inAgentContainer: false)
        }

        return PromptCandidateAssessment(
            allowed: true,
            hasSemanticMatch: hasSemanticMatch,
            inAgentContainer: inAgentContainer
        )
    }

    /// 收集指定应用的候选 AX 窗口列表（合并 FocusedWindow、MainWindow 与 Windows 并去重）
    /// - Parameter axApp: 目标应用的 AXUIElement
    /// - Returns: 去重后的窗口数组
    private static func collectApplicationWindows(_ axApp: AXUIElement) -> [AXUIElement] {
        var windows: [AXUIElement] = []
        /// 去重追加窗口引用
        func appendUnique(_ win: AXUIElement) {
            if !windows.contains(where: { CFEqual($0, win) }) {
                windows.append(win)
            }
        }
        if let focusedWin = axElementAttribute(axApp, kAXFocusedWindowAttribute) {
            appendUnique(focusedWin)
        }
        if let mainWin = axElementAttribute(axApp, kAXMainWindowAttribute) {
            appendUnique(mainWin)
        }
        for win in axElementsAttribute(axApp, kAXWindowsAttribute) {
            appendUnique(win)
        }
        return windows
    }

    /// 通过 macOS 辅助功能树查找指定桌面应用的提示词输入框（AXTextArea）
    /// 自动排除 Monaco 代码编辑器、SCM 提交框、查找框与集成终端；IDE 严格模式下仅接受带聊天语义或位于 Agent 面板内的输入框
    /// - Parameters:
    ///   - pid: 目标应用（如 Antigravity 桌面端或 IDE）进程 ID
    ///   - strictChatOnly: 是否启用 IDE 严格模式（true 时绝不回退到无语义的普通底部文本框，防止误读/误覆盖代码区）
    ///   - maxVisited: 最大遍历 AX 节点数（默认 10000，覆盖侧边栏与长对话）
    ///   - shouldCancel: 可选取消谓词（前台应用切换或探测代次过期时立即中断扫描）
    /// - Returns: 定位到的输入框 AXUIElement；未授权、已取消或未找到时返回 nil
    static func findPromptInputElement(
        pid: pid_t,
        strictChatOnly: Bool = false,
        maxVisited: Int = 10000,
        shouldCancel: (() -> Bool)? = nil
    ) -> AXUIElement? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }
        if shouldCancel?() == true {
            return nil
        }
        let axApp = makeAppElement(pid: pid, enableManualAccessibility: true)

        // 快路径：仅当当前焦点元素确认为合法提示词输入框（而非代码编辑器/终端/SCM）时直接复用
        if let focusedEl = axElementAttribute(axApp, kAXFocusedUIElementAttribute),
           axStringAttribute(focusedEl, kAXRoleAttribute) == "AXTextArea" {
            let check = assessPromptInputElement(focusedEl)
            if check.allowed && (!strictChatOnly || check.hasSemanticMatch || check.inAgentContainer) {
                return focusedEl
            }
        }
        if shouldCancel?() == true {
            return nil
        }

        let windows = collectApplicationWindows(axApp)
        guard !windows.isEmpty else {
            return nil
        }

        var visited = 0
        let maxDepth = 65
        let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXScrollBar", "AXSeparator", "AXProgressIndicator", "AXBusyIndicator"]
        var bestKeywordMatch: (element: AXUIElement, maxY: CGFloat)? = nil
        var bestAgentArea: (element: AXUIElement, maxY: CGFloat)? = nil
        var bestBottomArea: (element: AXUIElement, maxY: CGFloat)? = nil

        /// 递归遍历 AX 节点查找提示词输入框：优先显式语义关键词，其次 Agent 面板内文本框，非严格模式兜底窗口底部宽文本框
        func walk(_ el: AXUIElement, _ depth: Int) {
            if depth > maxDepth || visited >= maxVisited || shouldCancel?() == true { return }
            visited += 1

            let role = axStringAttribute(el, kAXRoleAttribute)
            if role == "AXTextArea" {
                let rect = axRectAttribute(el)
                let width = rect?.width ?? 0
                let height = rect?.height ?? 0
                let maxY = rect?.maxY ?? -.greatestFiniteMagnitude
                if width >= 120 && height >= 20 {
                    let check = assessPromptInputElement(el)
                    if check.allowed {
                        if check.hasSemanticMatch {
                            if bestKeywordMatch == nil || maxY > bestKeywordMatch!.maxY {
                                bestKeywordMatch = (el, maxY)
                            }
                        } else if check.inAgentContainer {
                            if bestAgentArea == nil || maxY > bestAgentArea!.maxY {
                                bestAgentArea = (el, maxY)
                            }
                        } else if !strictChatOnly && width >= 180 {
                            if bestBottomArea == nil || maxY > bestBottomArea!.maxY {
                                bestBottomArea = (el, maxY)
                            }
                        }
                    }
                }
            }

            if leafRoles.contains(role) {
                return
            }
            let children = axElementsAttribute(el, kAXChildrenAttribute)
            for child in children {
                walk(child, depth + 1)
                if visited >= maxVisited || shouldCancel?() == true { return }
            }
        }

        for win in windows {
            walk(win, 0)
            if visited >= maxVisited || shouldCancel?() == true { break }
        }

        if shouldCancel?() == true {
            return nil
        }

        if let hit = bestKeywordMatch?.element {
            return hit
        }
        if let agentHit = bestAgentArea?.element {
            return agentHit
        }
        return strictChatOnly ? nil : bestBottomArea?.element
    }

    /// 缓存输入框快路径校验结果（区分有效命中、瞬时超时与确已失效，避免单次 Chromium 抖动导致浮标误隐藏）
    enum CachedRectCheck {
        /// 节点仍存活且返回有效矩形
        case hit(CGRect)
        /// 单次 AX IPC 瞬时超时（.cannotComplete），保留现有缓存与浮标显隐
        case transientTimeout
        /// 节点已销毁、角色变更或矩形非法，需要触发重新定位
        case invalid
    }

    /// 轻量校验已缓存的提示词输入框 AXUIElement（热路径仅校验角色、禁用态与矩形，避免重复 10 层祖先扫描）
    /// - Parameters:
    ///   - element: 已缓存的 AXUIElement
    ///   - strictChatOnly: 保留签名兼容（合法性在入缓存前已由 assessPromptInputElement 完成校验）
    /// - Returns: 命中矩形、瞬时超时或确已失效
    static func cachedPromptInputRectStatus(_ element: AXUIElement, strictChatOnly: Bool) -> CachedRectCheck {
        guard isAccessibilityTrusted(prompt: false) else {
            return .invalid
        }
        configureAXTimeout(element)
        var roleRef: CFTypeRef?
        let roleErr = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        if roleErr == .cannotComplete {
            return .transientTimeout
        }
        guard roleErr == .success, (roleRef as? String) == "AXTextArea" else {
            return .invalid
        }
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        if posErr == .cannotComplete {
            return .transientTimeout
        }
        let sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        if sizeErr == .cannotComplete {
            return .transientTimeout
        }
        guard posErr == .success, sizeErr == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return .invalid
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID(),
              AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width >= 120, size.height >= 20 else {
            return .invalid
        }
        if axBoolAttribute(element, kAXEnabledAttribute) == false || axBoolAttribute(element, "AXReadOnly") == true {
            return .invalid
        }
        return .hit(CGRect(origin: point, size: size))
    }

    /// 校验已缓存的提示词输入框 AXUIElement 当前是否仍存活且具有有效屏幕矩形
    /// - Parameters:
    ///   - element: 已缓存的 AXUIElement
    ///   - strictChatOnly: 是否启用 IDE 严格模式
    /// - Returns: 有效且存在合法屏幕矩形时返回该 Quartz 矩形，否则返回 nil
    static func cachedPromptInputRect(_ element: AXUIElement, strictChatOnly: Bool) -> CGRect? {
        if case .hit(let rect) = cachedPromptInputRectStatus(element, strictChatOnly: strictChatOnly) {
            return rect
        }
        return nil
    }

    /// 校验候选字符/光标矩形是否合理落于输入框内部（过滤 Chromium 空框退化值或整框宽矩形）
    /// - Parameters:
    ///   - rect: 待校验的 Quartz 坐标矩形
    ///   - containerRect: 所属输入框的 Quartz 坐标矩形
    ///   - allowZeroWidth: 是否允许零宽光标细线（AXBoundsForTextMarkerRange 光标位置 width == 0）
    /// - Returns: 是有效字符/末行坐标时返回 true
    private static func isValidTextEndRect(
        _ rect: CGRect,
        inside containerRect: CGRect,
        allowZeroWidth: Bool = false
    ) -> Bool {
        let minWidth: CGFloat = allowZeroWidth ? 0.0 : 0.5
        guard rect.width >= minWidth,
              rect.height >= 6.0,
              rect.width <= containerRect.width * 0.92,
              rect.height <= containerRect.height + 16.0 else {
            return false
        }
        return rect.minX >= containerRect.minX - 6.0
            && rect.maxX <= containerRect.maxX + 6.0
            && rect.minY >= containerRect.minY - 12.0
            && rect.maxY <= containerRect.maxY + 12.0
    }

    /// 对单个 AX 元素查询指定 UTF-16 字符范围的 Quartz 屏幕矩形
    /// - Parameters:
    ///   - element: 目标 AXUIElement（AXTextArea 或 AXStaticText）
    ///   - location: 起始字符索引
    ///   - length: 字符长度
    /// - Returns: 对应的屏幕矩形或 nil
    private static func axBoundsForRange(_ element: AXUIElement, location: Int, length: Int) -> CGRect? {
        guard location >= 0, length > 0 else { return nil }
        var cfRange = CFRange(location: location, length: length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeVal,
            &boundsRef
        ) == .success, let bv = boundsRef else {
            return nil
        }
        var rect = CGRect.zero
        guard AXValueGetValue(bv as! AXValue, .cgRect, &rect) else {
            return nil
        }
        return rect
    }

    /// 递归查找输入框内最后一个包含非空文本的 AXStaticText 子节点
    /// - Parameter root: 输入框根节点
    /// - Returns: 最后一个非空静态文本节点及其文本内容
    private static func findLastNonEmptyStaticText(in root: AXUIElement) -> (element: AXUIElement, text: String)? {
        var lastMatch: (element: AXUIElement, text: String)? = nil
        var visited = 0
        let maxVisited = 600
        let maxDepth = 16

        /// 深度优先按文档顺序遍历，持续更新最后遇到的非空 AXStaticText
        func walk(_ node: AXUIElement, _ depth: Int) {
            if depth > maxDepth || visited >= maxVisited { return }
            visited += 1
            if axStringAttribute(node, kAXRoleAttribute) == "AXStaticText" {
                let raw = axStringAttribute(node, kAXValueAttribute)
                let text = raw.isEmpty ? axStringAttribute(node, kAXTitleAttribute) : raw
                if !trimmingInvisibleAndWhitespace(text).isEmpty {
                    lastMatch = (node, text)
                }
            }
            for child in axElementsAttribute(node, kAXChildrenAttribute) {
                walk(child, depth + 1)
                if visited >= maxVisited { return }
            }
        }

        walk(root, 0)
        return lastMatch
    }

    /// 去除字符串中的首尾空白与富文本编辑器（Lexical）偶发残留的零宽不可见字符
    /// - Parameter text: 原始文本
    /// - Returns: 去除空白与零宽字符后的文本
    private static func trimmingInvisibleAndWhitespace(_ text: String) -> String {
        let invisible = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}")
        return text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(invisible))
    }

    /// 标识富文本/contenteditable 输入框采用 DOM 子树承载正文内容的直接子节点角色（排除原生滚动条等装饰节点）
    private static let structuredTextChildRoles: Set<String> = [
        "AXGroup",
        "AXParagraph",
        "AXList",
        "AXListItem",
        "AXHeading",
        "AXStaticText",
        "AXWebArea",
    ]

    /// 结构化富文本子树中即使不含普通 AXStaticText 也代表真实可见内容的内嵌节点角色（如芯片、图标、链接）
    private static let richInlineContentRoles: Set<String> = [
        "AXImage",
        "AXButton",
        "AXLink",
        "AXMenuButton",
    ]

    /// 结构化富文本子树中标识内嵌胶囊芯片的 DOM class 特征词
    private static let richInlineClassTokens: [String] = [
        "mention",
        "chip",
        "pill",
        "badge",
    ]

    /// 判断输入框直接子节点是否包含 DOM 内容结构节点（区分 Chromium/WebKit contenteditable 与原生/原子文本框）
    /// - Parameter directChildren: 输入框的直接子节点数组
    /// - Returns: 存在内容结构子节点返回 true
    private static func hasStructuredTextChildren(_ directChildren: [AXUIElement]) -> Bool {
        directChildren.contains { structuredTextChildRoles.contains(axStringAttribute($0, kAXRoleAttribute)) }
    }

    /// 检查结构化富文本子节点树中是否存在任意非空可见文本或内嵌芯片节点（不读取可能滞后的外层 AXValue）
    /// - Parameter directChildren: 输入框的直接子节点数组
    /// - Returns: 子树包含真实用户输入内容时返回 true，仅剩空段落容器时返回 false
    private static func hasStructuredSubtreeContent(in directChildren: [AXUIElement]) -> Bool {
        var visited = 0
        let maxVisited = 600
        let maxDepth = 16

        /// 深度优先遍历子节点树，命中首个非空静态文本或芯片节点即短路返回
        func walk(_ node: AXUIElement, _ depth: Int) -> Bool {
            if depth > maxDepth || visited >= maxVisited { return false }
            visited += 1
            let role = axStringAttribute(node, kAXRoleAttribute)
            if role == "AXStaticText" {
                let raw = axStringAttribute(node, kAXValueAttribute)
                let text = raw.isEmpty ? axStringAttribute(node, kAXTitleAttribute) : raw
                if !trimmingInvisibleAndWhitespace(text).isEmpty {
                    return true
                }
            } else if richInlineContentRoles.contains(role) {
                return true
            } else if depth >= 2 {
                let classes = axDomClassList(node)
                if classes.contains(where: { cls in
                    !cls.contains("[") && !cls.contains(":")
                        && richInlineClassTokens.contains(where: { cls.contains($0) })
                }) {
                    return true
                }
            }
            for child in axElementsAttribute(node, kAXChildrenAttribute) {
                if walk(child, depth + 1) { return true }
                if visited >= maxVisited { return false }
            }
            return false
        }

        for child in directChildren {
            if walk(child, 1) { return true }
            if visited >= maxVisited { break }
        }
        return false
    }

    /// 检查提示词输入框中当前是否包含非空用户输入内容（纯只读 AX 查询，自动忽略零宽占位符）
    /// 对 Chromium/WebKit contenteditable 等结构化子树容器优先以实时子节点树为准，避免退格后外层 AXValue 滞留旧值导致误判
    /// - Parameter element: 目标提示词输入框 AXTextArea
    /// - Returns: 包含非空可见文本或内嵌芯片时返回 true，空框返回 false
    static func hasPromptText(in element: AXUIElement) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else {
            return false
        }
        let directChildren = axElementsAttribute(element, kAXChildrenAttribute)
        if hasStructuredTextChildren(directChildren) {
            return hasStructuredSubtreeContent(in: directChildren)
        }
        let direct = axStringAttribute(element, kAXValueAttribute)
        return !trimmingInvisibleAndWhitespace(direct).isEmpty
    }

    /// 读取提示词输入框中「最后一行末尾字符」在 Quartz 坐标系下的屏幕矩形（纯只读 AX 查询）：
    /// 实机适配 Chromium/Electron contenteditable，依次尝试：
    /// 1) 末级 AXStaticText 子节点末字 AXBoundsForRange（最准，单/多行与句中编辑均锚定文末）；
    /// 2) 末级 AXStaticText 单行节点自身边界；
    /// 3) 外层 AXTextArea 的 AXBoundsForRange（兼容原生文本框）；
    /// 4) 光标位于文末时的 AXBoundsForTextMarkerRange(AXSelectedTextMarkerRange)（支持零宽光标线）。
    /// - Parameters:
    ///   - element: 已定位到的提示词输入框 AXTextArea
    ///   - containerRect: 该输入框当前的 Quartz 屏幕矩形
    /// - Returns: 最后一行末尾字符的 Quartz 矩形；无内容或无法精确测得时返回 nil
    static func promptTextEndRect(for element: AXUIElement, containerRect: CGRect) -> CGRect? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }

        // 1. 优先针对 Chromium contenteditable（Lexical/ProseMirror）定位最后一个非空 AXStaticText 子节点
        if let lastTextNode = findLastNonEmptyStaticText(in: element) {
            let subNs = lastTextNode.text as NSString
            var subIdx = subNs.length - 1
            while subIdx >= 0 {
                let ch = subNs.character(at: subIdx)
                if ch != 10 && ch != 13 && ch != 0x200B && ch != 0x200C && ch != 0x200D && ch != 0xFEFF {
                    break
                }
                subIdx -= 1
            }
            if subIdx >= 0,
               let subCharRect = axBoundsForRange(lastTextNode.element, location: subIdx, length: 1),
               isValidTextEndRect(subCharRect, inside: containerRect) {
                return subCharRect
            }
            // 若单字符查询不可用且该静态文本节点为未占满整行的单行片段，使用其自身边界
            if let nodeRect = axRectAttribute(lastTextNode.element),
               nodeRect.height <= 42.0,
               isValidTextEndRect(nodeRect, inside: containerRect) {
                return nodeRect
            }
        }

        // 2. 尝试对外层输入框自身查询最后一个非换行字符的 AXBoundsForRange（兼容非 Chromium 原生文本框）
        let fullText = readElementText(element)
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let nsText = fullText as NSString
        var lastCharIndex = nsText.length - 1
        while lastCharIndex >= 0 {
            let ch = nsText.character(at: lastCharIndex)
            if ch != 10 && ch != 13 {
                break
            }
            lastCharIndex -= 1
        }
        if lastCharIndex >= 0,
           let directRect = axBoundsForRange(element, location: lastCharIndex, length: 1),
           isValidTextEndRect(directRect, inside: containerRect) {
            return directRect
        }

        // 3. 若光标当前正位于文末，读取 AXSelectedTextMarkerRange 的精确光标细线边界（允许 width == 0）
        var selRangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selRangeRef) == .success,
           let rv = selRangeRef {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(rv as! AXValue, .cfRange, &cfRange),
               cfRange.length == 0,
               cfRange.location >= lastCharIndex {
                var markerRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRef) == .success,
                   let mv = markerRef {
                    var boundsRef: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        element,
                        "AXBoundsForTextMarkerRange" as CFString,
                        mv,
                        &boundsRef
                    ) == .success, let bv = boundsRef {
                        var rect = CGRect.zero
                        if AXValueGetValue(bv as! AXValue, .cgRect, &rect),
                           isValidTextEndRect(rect, inside: containerRect, allowZeroWidth: true) {
                            return rect
                        }
                    }
                }
            }
        }

        return nil
    }

    /// 截取选区前文末尾最多 maxChars 个字符作为只读语境参考
    /// - Parameters:
    ///   - fullText: 整框完整文本
    ///   - location: 选区起始 UTF-16 索引
    ///   - maxChars: 最大字符数（默认 300）
    /// - Returns: 截断后的前文字符串；为空返回 nil
    private static func extractBeforeContext(from fullText: String, location: Int, maxChars: Int = 300) -> String? {
        let ns = fullText as NSString
        guard location > 0, location <= ns.length else { return nil }
        let start = max(0, location - maxChars)
        let slice = ns.substring(with: NSRange(location: start, length: location - start))
        let trimmed = trimmingInvisibleAndWhitespace(slice)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 截取选区后文开头最多 maxChars 个字符作为只读语境参考
    /// - Parameters:
    ///   - fullText: 整框完整文本
    ///   - endLocation: 选区结束 UTF-16 索引
    ///   - maxChars: 最大字符数（默认 300）
    /// - Returns: 截断后的后文字符串；为空返回 nil
    private static func extractAfterContext(from fullText: String, endLocation: Int, maxChars: Int = 300) -> String? {
        let ns = fullText as NSString
        guard endLocation >= 0, endLocation < ns.length else { return nil }
        let length = min(maxChars, ns.length - endLocation)
        let slice = ns.substring(with: NSRange(location: endLocation, length: length))
        let trimmed = trimmingInvisibleAndWhitespace(slice)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 读取指定输入框的当前选中文本、UTF-16 选区范围及同框只读前后文
    /// - Parameter element: 目标文本输入框 AXUIElement
    /// - Returns: 若存在非空选区返回 `SelectionReadInfo`，否则返回 nil
    static func readSelectionInfo(in element: AXUIElement) -> SelectionReadInfo? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }
        let selectedRaw = axStringAttribute(element, kAXSelectedTextAttribute)
        let selectedTrimmed = trimmingInvisibleAndWhitespace(selectedRaw)
        guard !selectedTrimmed.isEmpty else {
            return nil
        }

        var cfRange: CFRange? = nil
        var selRangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selRangeRef) == .success,
           let rv = selRangeRef {
            var parsed = CFRange(location: 0, length: 0)
            if AXValueGetValue(rv as! AXValue, .cfRange, &parsed), parsed.location >= 0, parsed.length > 0 {
                cfRange = parsed
            }
        }

        let fullText = readElementText(element)
        let fullTrimmed = trimmingInvisibleAndWhitespace(fullText)
        var beforeCtx: String? = nil
        var afterCtx: String? = nil
        var isPartial = true

        if !fullTrimmed.isEmpty {
            let nsFull = fullText as NSString
            if let r = cfRange, r.location + r.length <= nsFull.length {
                beforeCtx = extractBeforeContext(from: fullText, location: r.location)
                afterCtx = extractAfterContext(from: fullText, endLocation: r.location + r.length)
                isPartial = (beforeCtx != nil || afterCtx != nil)
            } else if selectedTrimmed == fullTrimmed {
                // 选区已经覆盖整框全部有效文本，视为全量优化而非局部选区
                isPartial = false
            } else if let foundRange = fullText.range(of: selectedRaw) {
                let nsRange = NSRange(foundRange, in: fullText)
                beforeCtx = extractBeforeContext(from: fullText, location: nsRange.location)
                afterCtx = extractAfterContext(from: fullText, endLocation: nsRange.location + nsRange.length)
                isPartial = (beforeCtx != nil || afterCtx != nil)
            }
        }

        return SelectionReadInfo(
            selectedText: selectedRaw,
            range: cfRange,
            beforeContext: beforeCtx,
            afterContext: afterCtx,
            isPartialSelection: isPartial
        )
    }

    /// 检查输入框当前是否存在非空局部选区（纯只读 AX 查询，用于跟随浮标切换选区模式提示与定位）
    /// - Parameter element: 目标文本输入框 AXUIElement
    /// - Returns: 存在非空局部选区时返回 true
    static func hasPartialSelection(in element: AXUIElement) -> Bool {
        if let info = readSelectionInfo(in: element) {
            return info.isPartialSelection
        }
        return false
    }

    /// 检查输入框当前是否存在任意非空选区（含 `AXSelectedTextRange.length > 0` 判定，用于区分是否该走仅 ⌘C 抓取）
    /// - Parameter element: 目标文本输入框 AXUIElement
    /// - Returns: 存在非空选区返回 true
    static func hasNonEmptySelection(in element: AXUIElement) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else { return false }
        let selected = axStringAttribute(element, kAXSelectedTextAttribute)
        if !trimmingInvisibleAndWhitespace(selected).isEmpty {
            return true
        }
        var selRangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selRangeRef) == .success,
           let rv = selRangeRef {
            var parsed = CFRange(location: 0, length: 0)
            if AXValueGetValue(rv as! AXValue, .cfRange, &parsed), parsed.length > 0 {
                return true
            }
        }
        return false
    }

    /// 读取输入框中「当前选区末尾」在 Quartz 坐标系下的屏幕矩形（用于选区优化时将跟随浮标锚定在选区末尾右上方）
    /// - Parameters:
    ///   - element: 目标文本输入框 AXUIElement
    ///   - containerRect: 输入框的 Quartz 屏幕矩形
    /// - Returns: 选区末尾字符或选区末沿的 Quartz 矩形；无选区或无法测得时返回 nil
    static func selectionEndRect(for element: AXUIElement, containerRect: CGRect) -> CGRect? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }

        // 1. 优先尝试 AXSelectedTextRange 末尾单字符的精确坐标
        var selRangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selRangeRef) == .success,
           let rv = selRangeRef {
            var parsed = CFRange(location: 0, length: 0)
            if AXValueGetValue(rv as! AXValue, .cfRange, &parsed), parsed.location >= 0, parsed.length > 0 {
                let endCharLoc = parsed.location + parsed.length - 1
                if let charRect = axBoundsForRange(element, location: endCharLoc, length: 1),
                   isValidTextEndRect(charRect, inside: containerRect) {
                    return charRect
                }
            }
        }

        // 2. 针对 Chromium/WebKit contenteditable，尝试 AXSelectedTextMarkerRange 的整体选区矩形
        var markerRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRef) == .success,
           let mv = markerRef {
            var boundsRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                "AXBoundsForTextMarkerRange" as CFString,
                mv,
                &boundsRef
            ) == .success, let bv = boundsRef {
                var rect = CGRect.zero
                if AXValueGetValue(bv as! AXValue, .cgRect, &rect),
                   rect.width >= 2.0,
                   rect.height >= 6.0,
                   rect.minX >= containerRect.minX - 8.0,
                   rect.maxX <= containerRect.maxX + 8.0,
                   rect.minY >= containerRect.minY - 12.0,
                   rect.maxY <= containerRect.maxY + 12.0 {
                    // 取选区矩形的右上角/右沿作为锚点参考（高度收束到单行高度以内避免多行选区偏移过大）
                    let clampedHeight = min(rect.height, 26.0)
                    return CGRect(
                        x: max(containerRect.minX, rect.maxX - 4.0),
                        y: rect.maxY - clampedHeight,
                        width: 4.0,
                        height: clampedHeight
                    )
                }
            }
        }

        return nil
    }

    /// 通过 AX 精确重新选中输入框中指定 UTF-16 范围，并读回验证实际选区是否生效（用于选区连续换档与还原原文）
    /// - Parameters:
    ///   - element: 目标文本输入框 AXUIElement
    ///   - location: 起始 UTF-16 索引
    ///   - length: 待重选的 UTF-16 字符长度
    /// - Returns: 设置成功且读回验证完全一致返回 true，否则返回 false
    static func reselectRange(in element: AXUIElement, location: Int, length: Int) -> Bool {
        guard isAccessibilityTrusted(prompt: false), location >= 0, length > 0 else {
            return false
        }
        let currentVal = axStringAttribute(element, kAXValueAttribute)
        let nsLen = (currentVal as NSString).length
        guard nsLen >= location + length else {
            return false
        }
        var targetRange = CFRange(location: location, length: length)
        guard let rangeVal = AXValueCreate(.cfRange, &targetRange) else {
            return false
        }
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeVal) == .success else {
            return false
        }
        // 立刻读回确认目标应用真实采纳了新选区，避免静默忽略导致粘贴追加
        var verifyRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &verifyRef) == .success,
              let vv = verifyRef else {
            return false
        }
        var actual = CFRange(location: 0, length: 0)
        guard AXValueGetValue(vv as! AXValue, .cfRange, &actual) else {
            return false
        }
        return actual.location == location && actual.length == length
    }

    /// 请求将焦点设置到指定的 AXUIElement
    /// - Parameter target: 目标可编辑元素
    /// - Returns: 是否成功聚焦
    static func focusElement(_ target: AXUIElement) -> Bool {
        let focusErr = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let pressErr = AXUIElementPerformAction(target, kAXPressAction as CFString)
        var focusedRef: CFTypeRef?
        let isFocused = (AXUIElementCopyAttributeValue(target, kAXFocusedAttribute as CFString, &focusedRef) == .success)
            && ((focusedRef as? Bool) == true)
        return isFocused || focusErr == .success || pressErr == .success
    }

    /// 通过 macOS 辅助功能树定位并聚焦指定桌面应用的提示词输入框（AXTextArea）
    /// 仅在确认焦点落在真实可编辑聊天输入框时返回 true，防止盲发 Cmd+A 误选聊天记录或 IDE 代码编辑区
    /// - Parameters:
    ///   - pid: 目标应用（如 Antigravity 桌面端或 IDE）进程 ID
    ///   - strictChatOnly: 是否启用 IDE 严格模式（默认 false）
    /// - Returns: 是否成功定位并请求聚焦到输入框
    static func focusPromptInput(pid: pid_t, strictChatOnly: Bool = false) -> Bool {
        guard let target = findPromptInputElement(pid: pid, strictChatOnly: strictChatOnly) else {
            return false
        }
        return focusElement(target)
    }

    /// 从结构化富文本子节点树中聚合实时纯文本（保留块级段落换行，不读取可能滞后的外层 AXValue）
    /// - Parameter directChildren: 输入框的直接子节点数组
    /// - Returns: 聚合后的实时纯文本（空框返回空串）
    private static func collectStructuredText(from directChildren: [AXUIElement]) -> String {
        var lines: [String] = []
        var visited = 0
        let maxVisited = 600
        let maxDepth = 16

        /// 递归收集节点内部文本片段，块级节点按段落换行切分，行内片段保持同段拼接
        func collect(_ node: AXUIElement, _ depth: Int) -> String {
            if depth > maxDepth || visited >= maxVisited { return "" }
            visited += 1

            let role = axStringAttribute(node, kAXRoleAttribute)
            if role == "AXStaticText" {
                let val = axStringAttribute(node, kAXValueAttribute)
                if !val.isEmpty { return val }
                return axStringAttribute(node, kAXTitleAttribute)
            }

            let children = axElementsAttribute(node, kAXChildrenAttribute)
            if children.isEmpty {
                if structuredTextChildRoles.contains(role) {
                    return ""
                }
                return axStringAttribute(node, kAXValueAttribute)
            }

            var inlineParts: [String] = []
            for child in children {
                let childRole = axStringAttribute(child, kAXRoleAttribute)
                let isBlockBoundary = (childRole == "AXParagraph" || childRole == "AXList" || childRole == "AXListItem" || childRole == "AXHeading")
                if isBlockBoundary && !inlineParts.isEmpty {
                    lines.append(inlineParts.joined())
                    inlineParts.removeAll()
                }
                let piece = collect(child, depth + 1)
                if piece.isEmpty { continue }
                if isBlockBoundary {
                    lines.append(piece)
                } else {
                    inlineParts.append(piece)
                }
            }
            if !inlineParts.isEmpty {
                return inlineParts.joined()
            }
            return ""
        }

        var rootInlineParts: [String] = []
        for child in directChildren {
            let childRole = axStringAttribute(child, kAXRoleAttribute)
            let isRootBlock = (childRole == "AXGroup" || childRole == "AXParagraph" || childRole == "AXList" || childRole == "AXListItem" || childRole == "AXHeading")
            if isRootBlock && !rootInlineParts.isEmpty {
                lines.append(rootInlineParts.joined())
                rootInlineParts.removeAll()
            }
            let piece = collect(child, 1)
            if piece.isEmpty { continue }
            if isRootBlock {
                lines.append(piece)
            } else {
                rootInlineParts.append(piece)
            }
        }
        if !rootInlineParts.isEmpty {
            lines.append(rootInlineParts.joined())
        }
        return lines.joined(separator: "\n")
    }

    /// 读取单个 AX 文本框的纯文本内容：结构化富文本容器优先聚合实时子节点树（避免 Chromium 退格后外层 AXValue 滞后），
    /// 原生与原子文本框直接读取 kAXValueAttribute
    /// - Parameter element: 目标 AXTextArea 节点
    /// - Returns: 提取到的文本内容（可能为空串）
    private static func readElementText(_ element: AXUIElement) -> String {
        let directChildren = axElementsAttribute(element, kAXChildrenAttribute)
        if hasStructuredTextChildren(directChildren) {
            return collectStructuredText(from: directChildren)
        }
        return axStringAttribute(element, kAXValueAttribute)
    }

    /// 读取指定进程当前焦点元素的选中文本（kAXSelectedTextAttribute）
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - excludeCodeEditors: 为 true 时若当前焦点属于代码编辑器/终端/SCM，直接拒绝读取选区防止误改源码
    /// - Returns: 选中文本（未选中、被排除或不支持时返回空串）
    static func readSelectedText(pid: pid_t, excludeCodeEditors: Bool = false) -> String {
        guard isAccessibilityTrusted(prompt: false) else {
            return ""
        }
        let axApp = makeAppElement(pid: pid, enableManualAccessibility: true)
        guard let focused = axElementAttribute(axApp, kAXFocusedUIElementAttribute) else {
            return ""
        }
        if excludeCodeEditors {
            let check = assessPromptInputElement(focused)
            if !check.allowed {
                return ""
            }
        }
        return axStringAttribute(focused, kAXSelectedTextAttribute)
    }

    /// 备份系统剪贴板当前所有条目的原始二进制数据，用于在静默读取选区后无损还原（兼容文本、图片等）
    /// - Parameter pasteboard: 目标剪贴板实例
    /// - Returns: 每个剪贴板条目的类型到原始数据映射数组
    private static func snapshotPasteboardItems(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
            return []
        }
        return items.compactMap { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict.isEmpty ? nil : dict
        }
    }

    /// 将此前备份的剪贴板原始条目完整还原至系统剪贴板
    /// - Parameters:
    ///   - snapshot: 备份数据数组
    ///   - pasteboard: 目标剪贴板实例
    private static func restorePasteboardItems(
        _ snapshot: [[NSPasteboard.PasteboardType: Data]],
        to pasteboard: NSPasteboard
    ) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        var restored: [NSPasteboardItem] = []
        for entry in snapshot {
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            restored.append(item)
        }
        pasteboard.writeObjects(restored)
    }

    /// 安全读取终端应用当前选中文本：优先使用 AX 选区直读，不支持 AXSelectedText 的终端（如 Orca/Ghostty/Alacritty）
    /// 可在前台状态下通过静默 Cmd+C 读取并无损还原剪贴板（绝不发送 Cmd+A 或 Ctrl+C）
    /// - Parameters:
    ///   - pid: 终端进程 ID
    ///   - allowSilentCopyFallback: 是否允许在终端处于前台时执行静默 Cmd+C 兜底
    ///   - completion: 主线程回调读取结果
    static func readTerminalSelectedText(
        pid: pid_t,
        allowSilentCopyFallback: Bool = true,
        completion: @escaping (PromptReadResult) -> Void
    ) {
        guard isAccessibilityTrusted(prompt: false) else {
            DispatchQueue.main.async {
                completion(PromptReadResult(text: "", source: .terminalSelection, accessibilityGranted: false))
            }
            return
        }

        // 1. 优先尝试无侵入 AXSelectedText 直读（Terminal.app / iTerm2 等原生支持）
        let axSelected = readSelectedText(pid: pid, excludeCodeEditors: false)
        if !axSelected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DispatchQueue.main.async {
                completion(PromptReadResult(text: axSelected, source: .terminalSelection, accessibilityGranted: true))
            }
            return
        }

        // 2. 仅当目标终端已在前台且允许兜底时执行静默 Cmd+C（不发 Cmd+A，避免全选整个终端滚动缓冲）
        guard allowSilentCopyFallback,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            DispatchQueue.main.async {
                completion(PromptReadResult(text: "", source: .terminalSelection, accessibilityGranted: true))
            }
            return
        }

        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        let sentinel = "__AGY_NEXT_PROMPT_TERM_SEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let sentinelChangeCount = pb.changeCount

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            postKeyCombo(keyCode: 8, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                let copied: String
                if pb.changeCount != sentinelChangeCount,
                   let currentStr = pb.string(forType: .string),
                   currentStr != sentinel {
                    copied = currentStr
                } else {
                    copied = ""
                }
                restorePasteboardItems(backup, to: pb)
                completion(PromptReadResult(text: copied, source: .terminalSelection, accessibilityGranted: true))
            }
        }
    }

    /// 检测提示词输入框 AX 子树中是否可能包含内嵌富文本胶囊芯片（如 Skill `/grill-me`、`@文件` 引用或图标）
    /// 纯文本 Lexical 段落仅含 `AXTextArea -> AXGroup(p) -> AXStaticText`；一旦出现图标、按钮、链接、mention class 或段落内嵌套容器即命中
    /// - Parameter element: 目标提示词输入框 AXUIElement
    /// - Returns: 疑似含富文本芯片返回 true
    static func hasPotentialRichTokens(in element: AXUIElement) -> Bool {
        let directVal = axStringAttribute(element, kAXValueAttribute)
        if directVal.contains("\u{FFFC}") {
            return true
        }
        let richRoles: Set<String> = ["AXImage", "AXButton", "AXLink", "AXMenuButton", "AXUnknown"]
        let richClassTokens = ["mention", "chip", "pill", "badge", "slash", "context-scope"]
        var visited = 0
        let maxVisited = 260
        let maxDepth = 10

        /// 深度优先扫描输入框子树寻找非纯文本芯片特征
        /// - Parameters:
        ///   - node: 当前 AX 节点
        ///   - depth: 当前相对输入框根节点的深度
        /// - Returns: 命中富文本芯片特征返回 true
        func scan(_ node: AXUIElement, _ depth: Int) -> Bool {
            if depth > maxDepth || visited >= maxVisited {
                return false
            }
            visited += 1
            if depth >= 1 {
                let role = axStringAttribute(node, kAXRoleAttribute)
                if richRoles.contains(role) {
                    return true
                }
                if axStringAttribute(node, kAXSubroleAttribute) == "AXCodeStyleGroup" {
                    return true
                }
                let classes = axDomClassList(node)
                if classes.contains(where: { cls in richClassTokens.contains(where: { cls.contains($0) }) }) {
                    return true
                }
                // 段落容器（depth == 1）内部除纯文字 AXStaticText 外的其他子节点（如胶囊 span / inline-flex 容器）
                if depth >= 2 && role != "AXStaticText" {
                    return true
                }
            }
            for child in axElementsAttribute(node, kAXChildrenAttribute) {
                if scan(child, depth + 1) {
                    return true
                }
            }
            return false
        }

        return scan(element, 0)
    }

    /// 静默执行 Cmd+A + Cmd+C 读取已聚焦输入框的富文本快照与纯文本，并在结束后无损恢复系统剪贴板与取消选区高亮
    /// - Parameters:
    ///   - element: 已确认聚焦的目标输入框
    ///   - completion: 主线程回调（返回可能解析到的富文本快照与剪贴板纯文本）
    private static func silentCopyInputSnapshot(
        element: AXUIElement,
        completion: @escaping (_ richSnapshot: LexicalRichSnapshot?, _ plainText: String) -> Void
    ) {
        guard focusElement(element) else {
            DispatchQueue.main.async {
                completion(nil, "")
            }
            return
        }
        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        let sentinel = "__AGY_NEXT_PROMPT_READ_SENTINEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let sentinelChangeCount = pb.changeCount

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            postKeyCombo(keyCode: 0, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                postKeyCombo(keyCode: 8, flags: .maskCommand)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                    var richSnap: LexicalRichSnapshot? = nil
                    var copiedPlain = ""
                    if pb.changeCount != sentinelChangeCount {
                        richSnap = RichTextCodec.extractLexicalSnapshot(from: pb)
                        if let currentStr = pb.string(forType: .string), currentStr != sentinel {
                            copiedPlain = currentStr
                        }
                    }
                    // 派发右方向键（124）取消全选高亮，避免用户误敲字符覆盖原草稿或芯片
                    if richSnap != nil || !copiedPlain.isEmpty {
                        postKeyCombo(keyCode: 124, flags: [])
                    }
                    restorePasteboardItems(backup, to: pb)
                    completion(richSnap, copiedPlain)
                }
            }
        }
    }

    /// 静默执行 Cmd+C（不发送 Cmd+A、不取消选区高亮）读取当前选区的富文本快照与纯文本，结束后无损恢复系统剪贴板
    /// - Parameter completion: 主线程回调（返回可能解析到的富文本快照与剪贴板纯文本）
    private static func silentCopyCurrentSelection(
        completion: @escaping (_ richSnapshot: LexicalRichSnapshot?, _ plainText: String) -> Void
    ) {
        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        let sentinel = "__AGY_NEXT_PROMPT_SEL_SENTINEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let sentinelChangeCount = pb.changeCount

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            postKeyCombo(keyCode: 8, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                var richSnap: LexicalRichSnapshot? = nil
                var copiedPlain = ""
                if pb.changeCount != sentinelChangeCount {
                    richSnap = RichTextCodec.extractLexicalSnapshot(from: pb)
                    if let currentStr = pb.string(forType: .string), currentStr != sentinel {
                        copiedPlain = currentStr
                    }
                }
                restorePasteboardItems(backup, to: pb)
                completion(richSnap, copiedPlain)
            }
        }
    }

    /// 对已定位的合法文本输入框执行「选区优先，再读整框」多级读取策略：
    /// 1) 若存在非空局部选区：优先只读该选区（附带同框前后文只读参考；含芯片时静默 ⌘C 捕获 `.richSelection` 而不破坏选区）；
    /// 2) 若无选区且检测到 Antigravity 富文本芯片：静默 `⌘A + ⌘C` 捕获整框 `.richInputBox`；
    /// 3) AX 直读整框全部文本（`.inputBox` 或 `.genericInputBox`）；
    /// 4) AX 均为空且允许无损剪贴板兜底时：先静默 ⌘C 探测隐藏选区，无选区再静默 `⌘A + ⌘C` 读取全文并全类型还原剪贴板。
    /// - Parameters:
    ///   - element: 已确认合法的目标输入框 AXUIElement
    ///   - isAntigravityTarget: 是否为 Antigravity APP / IDE 输入框
    ///   - isRichContainerHint: 评估阶段判定的富文本容器标记
    ///   - allowClipboardFallback: 是否允许在确认聚焦后执行无损剪贴板抓取/兜底
    ///   - completion: 主线程回调读取结果
    private static func readPromptFromInputElement(
        _ element: AXUIElement,
        isAntigravityTarget: Bool,
        isRichContainerHint: Bool,
        allowClipboardFallback: Bool,
        completion: @escaping (PromptReadResult) -> Void
    ) {
        let hasRichChips = isAntigravityTarget && hasPotentialRichTokens(in: element)
        let isRichContainer = isRichContainerHint || hasRichChips

        // 1. 选区优先：检查 AX 是否存在非空局部选区
        if let selInfo = readSelectionInfo(in: element), selInfo.isPartialSelection {
            if hasRichChips && allowClipboardFallback {
                // Antigravity 富文本输入框存在局部选区：仅静默 ⌘C（绝不发 ⌘A），保留选区并捕获选区内可能包含的芯片
                silentCopyCurrentSelection { richSnap, copiedPlain in
                    if let snap = richSnap {
                        completion(PromptReadResult(
                            text: snap.tokenizedDraft,
                            source: .richSelection,
                            accessibilityGranted: true,
                            richSnapshot: snap,
                            selectionContextBefore: selInfo.beforeContext,
                            selectionContextAfter: selInfo.afterContext,
                            selectionRange: selInfo.range,
                            targetElement: element,
                            isRichTextContainer: true
                        ))
                    } else {
                        let resolved = copiedPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? selInfo.selectedText
                            : copiedPlain
                        completion(PromptReadResult(
                            text: resolved,
                            source: .selectedText,
                            accessibilityGranted: true,
                            selectionContextBefore: selInfo.beforeContext,
                            selectionContextAfter: selInfo.afterContext,
                            selectionRange: selInfo.range,
                            targetElement: element,
                            isRichTextContainer: true
                        ))
                    }
                }
                return
            }

            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: selInfo.selectedText,
                    source: .selectedText,
                    accessibilityGranted: true,
                    selectionContextBefore: selInfo.beforeContext,
                    selectionContextAfter: selInfo.afterContext,
                    selectionRange: selInfo.range,
                    targetElement: element,
                    isRichTextContainer: isRichContainer
                ))
            }
            return
        }

        // 2. 若 AX 未暴露选区文字但检测到存在非空选区范围（如只选中了芯片或富文本片段），仅静默 ⌘C 读取选区
        if allowClipboardFallback && hasNonEmptySelection(in: element) && hasRichChips {
            silentCopyCurrentSelection { richSnap, copiedPlain in
                if let snap = richSnap {
                    completion(PromptReadResult(
                        text: snap.tokenizedDraft,
                        source: .richSelection,
                        accessibilityGranted: true,
                        richSnapshot: snap,
                        targetElement: element,
                        isRichTextContainer: true
                    ))
                    return
                }
                if !copiedPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    completion(PromptReadResult(
                        text: copiedPlain,
                        source: .selectedText,
                        accessibilityGranted: true,
                        targetElement: element,
                        isRichTextContainer: true
                    ))
                    return
                }
                // 静默选区未命中有效内容时回退整框读取
                silentCopyInputSnapshot(element: element) { fullSnap, fullPlain in
                    if let snap = fullSnap {
                        completion(PromptReadResult(
                            text: snap.tokenizedDraft,
                            source: .richInputBox,
                            accessibilityGranted: true,
                            richSnapshot: snap,
                            targetElement: element,
                            isRichTextContainer: true
                        ))
                    } else {
                        let empty = fullPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        completion(PromptReadResult(
                            text: fullPlain,
                            source: isAntigravityTarget ? .clipboardFallback : .genericInputBox,
                            accessibilityGranted: true,
                            failureReason: empty ? .emptyText : .none,
                            targetElement: element,
                            isRichTextContainer: isRichContainer
                        ))
                    }
                }
            }
            return
        }

        // 3. 无选区时：Antigravity 富文本输入框检测到芯片则优先抓整框 Lexical 快照
        if hasRichChips && allowClipboardFallback {
            silentCopyInputSnapshot(element: element) { richSnap, copiedPlain in
                if let snap = richSnap {
                    completion(PromptReadResult(
                        text: snap.tokenizedDraft,
                        source: .richInputBox,
                        accessibilityGranted: true,
                        richSnapshot: snap,
                        targetElement: element,
                        isRichTextContainer: true
                    ))
                    return
                }
                let direct = readElementText(element)
                let chosen = !copiedPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? copiedPlain : direct
                let empty = chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                completion(PromptReadResult(
                    text: chosen,
                    source: .inputBox,
                    accessibilityGranted: true,
                    failureReason: empty ? .emptyText : .none,
                    targetElement: element,
                    isRichTextContainer: true
                ))
            }
            return
        }

        // 4. AX 直读整框全部纯文本
        let fullText = readElementText(element)
        if !trimmingInvisibleAndWhitespace(fullText).isEmpty {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: fullText,
                    source: isAntigravityTarget ? .inputBox : .genericInputBox,
                    accessibilityGranted: true,
                    targetElement: element,
                    isRichTextContainer: isRichContainer
                ))
            }
            return
        }

        // 5. AX 读不到选区也读不到全文时（常见于部分 Web 富文本/Electron 编辑器），允许无损剪贴板兜底：
        // 先静默 ⌘C 探测是否有未暴露给 AX 的选区；若无选区再静默 ⌘A+⌘C 读全文，全程无损还原原剪贴板
        guard allowClipboardFallback else {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: isAntigravityTarget ? .inputBox : .genericInputBox,
                    accessibilityGranted: true,
                    failureReason: .emptyText,
                    targetElement: element,
                    isRichTextContainer: isRichContainer
                ))
            }
            return
        }

        silentCopyCurrentSelection { richSnap, copiedSel in
            if let snap = richSnap {
                completion(PromptReadResult(
                    text: snap.tokenizedDraft,
                    source: .richSelection,
                    accessibilityGranted: true,
                    richSnapshot: snap,
                    targetElement: element,
                    isRichTextContainer: true
                ))
                return
            }
            if !copiedSel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                completion(PromptReadResult(
                    text: copiedSel,
                    source: .selectedText,
                    accessibilityGranted: true,
                    targetElement: element,
                    isRichTextContainer: true
                ))
                return
            }
            silentCopyInputSnapshot(element: element) { fullSnap, copiedPlain in
                if let snap = fullSnap {
                    completion(PromptReadResult(
                        text: snap.tokenizedDraft,
                        source: .richInputBox,
                        accessibilityGranted: true,
                        richSnapshot: snap,
                        targetElement: element,
                        isRichTextContainer: true
                    ))
                } else {
                    let empty = copiedPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    completion(PromptReadResult(
                        text: copiedPlain,
                        source: isAntigravityTarget ? .clipboardFallback : .genericInputBox,
                        accessibilityGranted: true,
                        failureReason: empty ? .emptyText : .none,
                        targetElement: element,
                        isRichTextContainer: isRichContainer
                    ))
                }
            }
        }
    }

    /// 为无 AX 输入框节点的白名单自绘应用（如微信 4.x）执行快捷键无损剪贴板降级读取：
    /// 1) 确认目标进程正位于前台，单次全类型备份系统剪贴板；
    /// 2) 先派发仅 ⌘C 探测局部选区（不破坏选区高亮）；
    /// 3) 未命中选区时再派发 ⌘A + ⌘C 读取当前输入框全文，命中后派发右方向键取消全选高亮；
    /// 4) 无论是否读到内容均无损还原原系统剪贴板（保留图片、HTML、文件引用与纯文本）。
    /// - Parameters:
    ///   - pid: 目标自绘应用进程 ID
    ///   - completion: 主线程回调读取结果（选区返回 `.selectedText`，全文返回 `.opaqueInputBox`，空则返回 `.emptyText`）
    private static func silentReadOpaqueAppInput(
        pid: pid_t,
        completion: @escaping (PromptReadResult) -> Void
    ) {
        guard isAccessibilityTrusted(prompt: false) else {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .opaqueInputBox,
                    accessibilityGranted: false,
                    failureReason: .noPermission
                ))
            }
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .opaqueInputBox,
                    accessibilityGranted: true,
                    failureReason: .noFocusedInput
                ))
            }
            return
        }

        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        let selSentinel = "__AGY_NEXT_PROMPT_OPAQUE_SEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(selSentinel, forType: .string)
        let selChangeCount = pb.changeCount

        // 阶段 1：先仅派发 ⌘C 探测是否存在局部选区，避免直接 ⌘A 破坏选区高亮
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                restorePasteboardItems(backup, to: pb)
                completion(PromptReadResult(
                    text: "",
                    source: .opaqueInputBox,
                    accessibilityGranted: true,
                    failureReason: .noFocusedInput
                ))
                return
            }
            postKeyCombo(keyCode: 8, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                var copiedSelection = ""
                if pb.changeCount != selChangeCount,
                   let currentStr = pb.string(forType: .string),
                   currentStr != selSentinel {
                    copiedSelection = currentStr
                }
                if !copiedSelection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    restorePasteboardItems(backup, to: pb)
                    completion(PromptReadResult(
                        text: copiedSelection,
                        source: .selectedText,
                        accessibilityGranted: true,
                        isRichTextContainer: false
                    ))
                    return
                }

                // 阶段 2：无选区时复用同一份原剪贴板备份，派发 ⌘A + ⌘C 读取当前聚焦输入框全部文本
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    restorePasteboardItems(backup, to: pb)
                    completion(PromptReadResult(
                        text: "",
                        source: .opaqueInputBox,
                        accessibilityGranted: true,
                        failureReason: .noFocusedInput
                    ))
                    return
                }
                let allSentinel = "__AGY_NEXT_PROMPT_OPAQUE_ALL_\(UUID().uuidString)__"
                pb.clearContents()
                pb.setString(allSentinel, forType: .string)
                let allChangeCount = pb.changeCount

                postKeyCombo(keyCode: 0, flags: .maskCommand)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                        restorePasteboardItems(backup, to: pb)
                        completion(PromptReadResult(
                            text: "",
                            source: .opaqueInputBox,
                            accessibilityGranted: true,
                            failureReason: .noFocusedInput
                        ))
                        return
                    }
                    postKeyCombo(keyCode: 8, flags: .maskCommand)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                        var copiedAll = ""
                        if pb.changeCount != allChangeCount,
                           let currentStr = pb.string(forType: .string),
                           currentStr != allSentinel {
                            copiedAll = currentStr
                        }
                        let isEmpty = copiedAll.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if !isEmpty && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                            // 派发右方向键（124）收起全选高亮，避免优化加载期间误敲按键覆盖草稿
                            postKeyCombo(keyCode: 124, flags: [])
                        }
                        restorePasteboardItems(backup, to: pb)
                        completion(PromptReadResult(
                            text: copiedAll,
                            source: .opaqueInputBox,
                            accessibilityGranted: true,
                            failureReason: isEmpty ? .emptyText : .none,
                            isRichTextContainer: false
                        ))
                    }
                }
            }
        }
    }

    /// 读取任意第三方应用当前聚焦的合法文本输入框内容（严格排除密码、数字、搜索框、地址栏与代码编辑区；选区优先）
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - bundleId: 目标应用 Bundle ID
    ///   - allowClipboardFallback: 当确认焦点位于合法文本框但 AX 读不到内容时是否启用无损剪贴板探测兜底
    ///   - completion: 主线程回调读取结果（含精准失败原因）
    static func readFromFocusedGenericInput(
        pid: pid_t,
        bundleId: String? = nil,
        allowClipboardFallback: Bool = true,
        completion: @escaping (PromptReadResult) -> Void
    ) {
        guard isAccessibilityTrusted(prompt: false) else {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .genericInputBox,
                    accessibilityGranted: false,
                    failureReason: .noPermission
                ))
            }
            return
        }

        let lookup = findFocusedGenericTextInput(pid: pid, bundleId: bundleId)
        switch lookup.status {
        case .excluded:
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .genericInputBox,
                    accessibilityGranted: true,
                    failureReason: .excludedControl
                ))
            }
            return
        case .notTextInput:
            if allowClipboardFallback && supportsOpaqueClipboardFallback(bundleId: bundleId) {
                silentReadOpaqueAppInput(pid: pid, completion: completion)
                return
            }
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .genericInputBox,
                    accessibilityGranted: true,
                    failureReason: .noFocusedInput
                ))
            }
            return
        case .allowed:
            guard let el = lookup.element else {
                DispatchQueue.main.async {
                    completion(PromptReadResult(
                        text: "",
                        source: .genericInputBox,
                        accessibilityGranted: true,
                        failureReason: .noFocusedInput
                    ))
                }
                return
            }
            readPromptFromInputElement(
                el,
                isAntigravityTarget: false,
                isRichContainerHint: lookup.isRichTextContainer,
                allowClipboardFallback: allowClipboardFallback,
                completion: completion
            )
        }
    }

    /// 按「选区优先，再读整框」策略读取 Antigravity APP / IDE 输入框提示词或局部选区：
    /// 优先定位聊天输入框并检测局部选区（保留 Lexical 芯片快照与同框前后文参考）；无选区时读取整框。
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - allowClipboardFallback: 是否允许在确认聚焦到输入框后执行剪贴板富文本抓取与兜底（目标应用须处于前台）
    ///   - strictChatOnly: 是否启用 IDE 严格模式（排除代码编辑器/SCM/终端，防误读或误覆盖源码）
    ///   - completion: 在主线程回调读取结果
    static func readCurrentPrompt(
        pid: pid_t,
        allowClipboardFallback: Bool = true,
        strictChatOnly: Bool = false,
        completion: @escaping (PromptReadResult) -> Void
    ) {
        guard isAccessibilityTrusted(prompt: false) else {
            DispatchQueue.main.async {
                completion(PromptReadResult(
                    text: "",
                    source: .inputBox,
                    accessibilityGranted: false,
                    failureReason: .noPermission
                ))
            }
            return
        }

        if let inputEl = findPromptInputElement(pid: pid, strictChatOnly: strictChatOnly) {
            readPromptFromInputElement(
                inputEl,
                isAntigravityTarget: true,
                isRichContainerHint: true,
                allowClipboardFallback: allowClipboardFallback,
                completion: completion
            )
            return
        }

        // 未找到聊天输入框时，检查焦点是否落在排除控件（如 IDE 代码编辑区/SCM/查找框）
        let axApp = makeAppElement(pid: pid, enableManualAccessibility: false)
        if let focused = axElementAttribute(axApp, kAXFocusedUIElementAttribute) {
            let check = assessPromptInputElement(focused)
            if !check.allowed {
                DispatchQueue.main.async {
                    completion(PromptReadResult(
                        text: "",
                        source: .inputBox,
                        accessibilityGranted: true,
                        failureReason: .excludedControl
                    ))
                }
                return
            }
        }

        DispatchQueue.main.async {
            completion(PromptReadResult(
                text: "",
                source: .inputBox,
                accessibilityGranted: true,
                failureReason: .noFocusedInput
            ))
        }
    }

    /// 读取单个 AXElement 属性值
    private static func axElementAttribute(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        configureAXTimeout(element)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let unwrapped = value,
              CFGetTypeID(unwrapped) == AXUIElementGetTypeID() else {
            return nil
        }
        let child = (unwrapped as! AXUIElement)
        configureAXTimeout(child)
        return child
    }

    /// 读取 AXElement 数组属性值
    private static func axElementsAttribute(_ element: AXUIElement, _ key: String) -> [AXUIElement] {
        configureAXTimeout(element)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let list = value as? [AXUIElement] else {
            return []
        }
        // 为返回的子节点统一配置短超时，确保后续递归遍历不会退回系统默认长超时
        for child in list {
            configureAXTimeout(child)
        }
        return list
    }

    /// 读取 AX 布尔属性值（不存在或非布尔值时返回 nil）
    /// - Parameters:
    ///   - element: 目标 AXUIElement
    ///   - key: 属性名
    /// - Returns: 布尔值或 nil
    private static func axBoolAttribute(_ element: AXUIElement, _ key: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let unwrapped = value else {
            return nil
        }
        if let b = unwrapped as? Bool {
            return b
        }
        if let n = unwrapped as? NSNumber {
            return n.boolValue
        }
        return nil
    }

    /// 检查 AX 节点是否存在指定属性
    /// - Parameters:
    ///   - element: 目标 AXUIElement
    ///   - key: 属性名
    /// - Returns: 存在返回 true
    private static func axHasAttribute(_ element: AXUIElement, _ key: String) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success && value != nil
    }

    /// 检查 AX 节点的指定属性是否可写
    /// - Parameters:
    ///   - element: 目标 AXUIElement
    ///   - key: 属性名
    /// - Returns: 可写返回 true
    private static func axIsAttributeSettable(_ element: AXUIElement, _ key: String) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, key as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    /// 读取 AX 字符串属性值（不存在时返回空串）
    private static func axStringAttribute(_ element: AXUIElement, _ key: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let str = value as? String else {
            return ""
        }
        return str
    }

    /// 读取 Electron/Chromium AX 节点的 DOM class 列表（统一转为小写）
    /// - Parameter element: 目标 AXUIElement
    /// - Returns: 小写 class 名数组；属性不存在时返回空数组
    private static func axDomClassList(_ element: AXUIElement) -> [String] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &value) == .success,
              let list = value as? [String] else {
            return []
        }
        return list.map { $0.lowercased() }
    }

    /// 读取 AX 节点在 Quartz 屏幕坐标系下的矩形区域
    static func axRectAttribute(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    /// 向当前前台活跃窗口的输入框执行「一键填充」或「填充并直接发送」（全类型无损备份并恢复系统剪贴板）
    /// 若未授辅助功能权限，自动降级为仅复制到剪贴板并返回 `.copiedFallback`
    /// - Parameters:
    ///   - text: 要填入的提示词文本
    ///   - autoSend: 是否在粘贴后自动发送回车
    ///   - clearBeforePaste: 粘贴前是否先全选清空当前输入框内容（桌面端/通用框全量模式开启；选区与 CLI 终端关闭）
    ///   - preserveEdgeWhitespace: 是否保留首尾空白（局部选区替换时设为 true，避免吞掉相邻单词分隔空格）
    /// - Returns: 执行结果状态
    static func fillPrompt(
        _ text: String,
        autoSend: Bool,
        clearBeforePaste: Bool = false,
        preserveEdgeWhitespace: Bool = false
    ) -> FillResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }
        let payloadText = preserveEdgeWhitespace ? text : trimmed

        guard isAccessibilityTrusted(prompt: false) else {
            copyToPasteboard(payloadText)
            return .copiedFallback
        }

        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        pb.clearContents()
        pb.setString(payloadText, forType: .string)
        let expectedChangeCount = pb.changeCount

        let pasteDelay: TimeInterval = clearBeforePaste ? 0.03 : 0.0
        if clearBeforePaste {
            // 派发 Command + A（macOS 虚拟键码 0 对应 'A'），利用后续粘贴直接覆盖已有内容，避免空框 Delete 响铃
            postKeyCombo(keyCode: 0, flags: .maskCommand)
        }

        /// 执行粘贴（并在需要时追加发送回车）
        let runPaste: () -> Void = {
            // 派发 Command + V（macOS 虚拟键码 9 对应 'V'）
            postKeyCombo(keyCode: 9, flags: .maskCommand)

            if autoSend {
                // 等待输入框完成粘贴内容吸收后再派发干净的 Return（虚拟键码 36），避免超长文本粘贴抢跑
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    postKeyCombo(keyCode: 36, flags: [])
                }
            }
        }

        if pasteDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + pasteDelay, execute: runPaste)
        } else {
            runPaste()
        }

        // 若粘贴期间剪贴板未被用户外部修改，则全类型无损还原原剪贴板（保留图片、HTML 与纯文本）
        let restoreDelay: TimeInterval = pasteDelay + (autoSend ? 0.46 : 0.30)
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            if pb.changeCount == expectedChangeCount {
                restorePasteboardItems(backup, to: pb)
            }
        }

        return autoSend ? .filledAndSent : .filled
    }

    /// 向前台应用派发一次系统撤销（Command+Z，用于富文本选区回填后的无损还原原文）
    /// - Returns: 已派发返回 true；未授辅助功能权限返回 false
    @discardableResult
    static func performUndoKeystroke() -> Bool {
        guard isAccessibilityTrusted(prompt: false) else {
            return false
        }
        // macOS 虚拟键码 6 对应 'Z'
        postKeyCombo(keyCode: 6, flags: .maskCommand)
        return true
    }

    /// 在富文本/不支持 AX 范围重选的选区模式中执行「先 ⌘Z 撤销上次粘贴，确认选区已恢复后再安全覆盖粘贴」：
    /// 若撤销后目标编辑器未自动恢复选区高亮，尝试按原文长度通过 AX 重选；仍无法确认安全选区时绝不盲贴，改为降级复制保护原文本。
    /// - Parameters:
    ///   - element: 目标输入框 AXUIElement（可选，用于撤销后检测选区是否恢复）
    ///   - originalPlainText: 撤销后预期恢复的原始纯文本片段（用于必要时尝试 AX 向左重选）
    ///   - pasteAction: 选区确认安全后的实际粘贴闭包
    ///   - fallbackCopyAction: 撤销后选区丢失时降级复制的闭包
    static func performUndoThenReplaceSelection(
        element: AXUIElement?,
        originalPlainText: String,
        pasteAction: @escaping () -> Void,
        fallbackCopyAction: @escaping () -> Void
    ) {
        guard isAccessibilityTrusted(prompt: false) else {
            fallbackCopyAction()
            return
        }
        // 1. 派发 Command+Z 撤销上一次粘贴替换
        postKeyCombo(keyCode: 6, flags: .maskCommand)

        // 2. 等待编辑器完成撤销，校验选区是否恢复后再决定粘贴或降级复制
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard let el = element else {
                // 无可用 AX 句柄时，仍允许直接覆盖（典型于黑盒或终端场景）
                pasteAction()
                return
            }
            if hasNonEmptySelection(in: el) {
                pasteAction()
                return
            }
            // 若编辑器撤销后光标折叠在原文末尾，尝试按原文 UTF-16 长度通过 AX 向左重选刚恢复的原文片段
            var selRangeRef: CFTypeRef?
            let origLen = (originalPlainText as NSString).length
            if origLen > 0,
               AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &selRangeRef) == .success,
               let rv = selRangeRef {
                var caret = CFRange(location: 0, length: 0)
                if AXValueGetValue(rv as! AXValue, .cfRange, &caret),
                   caret.length == 0,
                   caret.location >= origLen {
                    let candidateStart = caret.location - origLen
                    let fullVal = axStringAttribute(el, kAXValueAttribute) as NSString
                    if candidateStart + origLen <= fullVal.length,
                       fullVal.substring(with: NSRange(location: candidateStart, length: origLen)) == originalPlainText,
                       reselectRange(in: el, location: candidateStart, length: origLen) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: pasteAction)
                        return
                    }
                }
            }
            // 无法安全重选时绝不盲贴造成文字重复拼接，保持已撤销回的原文并将新档复制到剪贴板
            fallbackCopyAction()
        }
    }

    /// 向当前前台活跃窗口的 Antigravity 输入框写入原生 Lexical 富文本（完整保留 Skill / @文件 等胶囊节点），粘贴完成后无损恢复原剪贴板
    /// - Parameters:
    ///   - payload: 包含 `web-custom-data`、`public.html`、`plainText` 与同源令牌的完整载荷
    ///   - autoSend: 是否在粘贴完成后自动发送回车
    ///   - clearBeforePaste: 粘贴前是否先彻底清空当前输入框（含开头 `contenteditable="false"` 胶囊节点）
    /// - Returns: 执行结果状态
    static func fillRichPrompt(
        _ payload: RichPasteboardPayload,
        autoSend: Bool,
        clearBeforePaste: Bool = true
    ) -> FillResult {
        guard !payload.webCustomData.isEmpty else {
            return .empty
        }
        guard isAccessibilityTrusted(prompt: false) else {
            copyRichToPasteboard(payload)
            return .copiedFallback
        }

        let pb = NSPasteboard.general
        let backup = snapshotPasteboardItems(pb)
        pb.clearContents()
        pb.writeObjects([makeRichPasteboardItem(from: payload)])
        let expectedChangeCount = pb.changeCount

        /// 执行富文本粘贴并在需要时追加发送回车
        let runPaste: () -> Void = {
            postKeyCombo(keyCode: 9, flags: .maskCommand)
            if autoSend {
                // Lexical 反序列化并挂载胶囊组件比纯文本略慢，留出 160ms 确保芯片完成挂载再发送
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    postKeyCombo(keyCode: 36, flags: [])
                }
            }
        }

        let pasteDelay: TimeInterval
        if clearBeforePaste {
            // 两段清空：先 Cmd+A -> Backspace 清空文本与选中节点，再补一次 Cmd+A -> Backspace 兜底清掉开头未随首次全选删除的胶囊，最后粘贴
            pasteDelay = 0.15
            postKeyCombo(keyCode: 0, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                postKeyCombo(keyCode: 51, flags: [])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    postKeyCombo(keyCode: 0, flags: .maskCommand)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                        postKeyCombo(keyCode: 51, flags: [])
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: runPaste)
                    }
                }
            }
        } else {
            pasteDelay = 0.0
            runPaste()
        }

        let restoreDelay: TimeInterval = pasteDelay + (autoSend ? 0.52 : 0.36)
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            if pb.changeCount == expectedChangeCount {
                restorePasteboardItems(backup, to: pb)
            }
        }

        return autoSend ? .filledAndSent : .filled
    }

    /// 通过 CoreGraphics 派发一次完整的按键按下与抬起事件（使用 privateState 隔离物理按键残留修饰键）
    /// - Parameters:
    ///   - keyCode: macOS 虚拟键码
    ///   - flags: 修饰键标志位（如 .maskCommand）
    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .privateState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        source.localEventsSuppressionInterval = 0.0
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    /// 填充动作的执行结果枚举
    enum FillResult {
        case empty
        case filled
        case filledAndSent
        case copiedFallback
    }
}
