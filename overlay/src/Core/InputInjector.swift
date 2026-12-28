import Cocoa
import ApplicationServices
import Foundation

// MARK: - 工具与系统交互

/// 负责剪贴板操作、辅助功能权限检测以及模拟 Cmd+V / Return 键盘事件
final class InputInjector {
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

    /// 读取当前提示词的来源渠道枚举
    enum PromptReadSource: Equatable {
        /// 通过 macOS 辅助功能树直接从提示词输入框读取
        case inputBox
        /// 降级读取当前前台焦点元素的选中文本
        case selectedText
        /// 确认焦点位于输入框但 AX 无文本时，静默全选复制兜底读取
        case clipboardFallback
        /// 通过 tmux capture-pane 从 CLI 终端当前输入行读取
        case tmuxInput
        /// 从终端窗口的选中文本（AX 选区或静默 Cmd+C）读取
        case terminalSelection
    }

    /// 读取当前输入框或选区提示词的结果
    struct PromptReadResult {
        let text: String
        let source: PromptReadSource
        let accessibilityGranted: Bool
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

    /// 单个 AX 节点作为提示词输入框候选的评估结果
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
    /// - Returns: 定位到的输入框 AXUIElement；未授权或未找到时返回 nil
    static func findPromptInputElement(pid: pid_t, strictChatOnly: Bool = false) -> AXUIElement? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }
        let axApp = AXUIElementCreateApplication(pid)
        // 解锁 Electron/Chromium 渲染进程的辅助功能树
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        // 快路径：仅当当前焦点元素确认为合法提示词输入框（而非代码编辑器/终端/SCM）时直接复用
        if let focusedEl = axElementAttribute(axApp, kAXFocusedUIElementAttribute),
           axStringAttribute(focusedEl, kAXRoleAttribute) == "AXTextArea" {
            let check = assessPromptInputElement(focusedEl)
            if check.allowed && (!strictChatOnly || check.hasSemanticMatch || check.inAgentContainer) {
                return focusedEl
            }
        }

        let windows = collectApplicationWindows(axApp)
        guard !windows.isEmpty else {
            return nil
        }

        var visited = 0
        let maxVisited = 10000
        let maxDepth = 65
        var bestKeywordMatch: (element: AXUIElement, maxY: CGFloat)? = nil
        var bestAgentArea: (element: AXUIElement, maxY: CGFloat)? = nil
        var bestBottomArea: (element: AXUIElement, maxY: CGFloat)? = nil

        /// 递归遍历 AX 节点查找提示词输入框：优先显式语义关键词，其次 Agent 面板内文本框，非严格模式兜底窗口底部宽文本框
        func walk(_ el: AXUIElement, _ depth: Int) {
            if depth > maxDepth || visited >= maxVisited { return }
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

            let children = axElementsAttribute(el, kAXChildrenAttribute)
            for child in children {
                walk(child, depth + 1)
                if visited >= maxVisited { return }
            }
        }

        for win in windows {
            walk(win, 0)
            if visited >= maxVisited { break }
        }

        if let hit = bestKeywordMatch?.element {
            return hit
        }
        if let agentHit = bestAgentArea?.element {
            return agentHit
        }
        return strictChatOnly ? nil : bestBottomArea?.element
    }

    /// 校验已缓存的提示词输入框 AXUIElement 当前是否仍存活、有效且满足聊天输入过滤规则
    /// - Parameters:
    ///   - element: 已缓存的 AXUIElement
    ///   - strictChatOnly: 是否启用 IDE 严格模式
    /// - Returns: 有效且存在合法屏幕矩形时返回该 Quartz 矩形，否则返回 nil
    static func cachedPromptInputRect(_ element: AXUIElement, strictChatOnly: Bool) -> CGRect? {
        guard isAccessibilityTrusted(prompt: false) else {
            return nil
        }
        guard axStringAttribute(element, kAXRoleAttribute) == "AXTextArea" else {
            return nil
        }
        guard let rect = axRectAttribute(element), rect.width >= 120, rect.height >= 20 else {
            return nil
        }
        let check = assessPromptInputElement(element)
        guard check.allowed && (!strictChatOnly || check.hasSemanticMatch || check.inAgentContainer) else {
            return nil
        }
        return rect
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

    /// 检查提示词输入框中当前是否包含非空用户输入内容（纯只读 AX 查询，自动忽略零宽占位符）
    /// - Parameter element: 目标提示词输入框 AXTextArea
    /// - Returns: 包含非空可见文本时返回 true，空框返回 false
    static func hasPromptText(in element: AXUIElement) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else {
            return false
        }
        let direct = axStringAttribute(element, kAXValueAttribute)
        if !trimmingInvisibleAndWhitespace(direct).isEmpty {
            return true
        }
        return findLastNonEmptyStaticText(in: element) != nil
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

    /// 请求将焦点设置到指定的 AXUIElement
    /// - Parameter target: 目标可编辑元素
    /// - Returns: 是否成功聚焦
    private static func focusElement(_ target: AXUIElement) -> Bool {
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

    /// 读取单个 AX 文本框的纯文本内容：优先取 kAXValueAttribute，为空时递归聚合子 AXStaticText 节点
    /// - Parameter element: 目标 AXTextArea 节点
    /// - Returns: 提取到的文本内容（可能为空串）
    private static func readElementText(_ element: AXUIElement) -> String {
        let direct = axStringAttribute(element, kAXValueAttribute)
        if !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return direct
        }

        // Chromium contenteditable 富文本输入框常将内容放在子 AXStaticText / AXGroup 节点中
        var lines: [String] = []
        var visited = 0
        let maxVisited = 600
        let maxDepth = 16

        /// 递归收集子节点中的静态文本片段，保留块级容器的段落换行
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
                return axStringAttribute(node, kAXValueAttribute)
            }

            var inlineParts: [String] = []
            for child in children {
                let childRole = axStringAttribute(child, kAXRoleAttribute)
                let piece = collect(child, depth + 1)
                if piece.isEmpty { continue }
                if childRole == "AXGroup" || childRole == "AXParagraph" || childRole == "AXListItem" {
                    if !inlineParts.isEmpty {
                        lines.append(inlineParts.joined())
                        inlineParts.removeAll()
                    }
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

        let tail = collect(element, 0)
        if !tail.isEmpty {
            lines.append(tail)
        }
        return lines.joined(separator: "\n")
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
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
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

    /// 按三级策略读取当前输入框提示词或选中文本：
    /// 1) AXTextArea 直读（kAXValueAttribute + 子文本聚合）；
    /// 2) 降级读取当前选中文本（kAXSelectedTextAttribute；IDE 严格模式下忽略代码编辑器/终端选区）；
    /// 3) 确认焦点位于真实聊天输入框但 AX 无文本时，静默 Cmd+A / Cmd+C 兜底读取并立即恢复原剪贴板。
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - allowClipboardFallback: 是否允许在确认聚焦到输入框后执行剪贴板兜底（目标应用须处于前台）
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
                completion(PromptReadResult(text: "", source: .inputBox, accessibilityGranted: false))
            }
            return
        }

        // 1. 优先尝试读取目标应用的提示词输入框文本
        let inputEl = findPromptInputElement(pid: pid, strictChatOnly: strictChatOnly)
        if let el = inputEl {
            let text = readElementText(el)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DispatchQueue.main.async {
                    completion(PromptReadResult(text: text, source: .inputBox, accessibilityGranted: true))
                }
                return
            }
        }

        // 2. 其次尝试读取当前焦点元素的选中文本（IDE 模式下排除代码编辑器/终端选区，避免回填误改源码）
        let selected = readSelectedText(pid: pid, excludeCodeEditors: strictChatOnly)
        if !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DispatchQueue.main.async {
                completion(PromptReadResult(text: selected, source: .selectedText, accessibilityGranted: true))
            }
            return
        }

        // 3. 确认已定位且聚焦真实输入框时，使用静默 Cmd+A + Cmd+C 兜底读取并恢复原剪贴板
        guard allowClipboardFallback, let el = inputEl, focusElement(el) else {
            DispatchQueue.main.async {
                completion(PromptReadResult(text: "", source: .inputBox, accessibilityGranted: true))
            }
            return
        }

        let pb = NSPasteboard.general
        let previousText = pb.string(forType: .string)
        let sentinel = "__AGY_NEXT_PROMPT_READ_SENTINEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let sentinelChangeCount = pb.changeCount

        // 先等焦点稳定后派发 Cmd+A，再派发 Cmd+C 读取内容
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            postKeyCombo(keyCode: 0, flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                postKeyCombo(keyCode: 8, flags: .maskCommand)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    let copied: String
                    if pb.changeCount != sentinelChangeCount,
                       let currentStr = pb.string(forType: .string),
                       currentStr != sentinel {
                        copied = currentStr
                    } else {
                        copied = ""
                    }
                    // 派发右方向键（124）取消全选高亮，避免用户误敲字母覆盖草稿
                    if !copied.isEmpty {
                        postKeyCombo(keyCode: 124, flags: [])
                    }
                    // 立即恢复原剪贴板内容
                    pb.clearContents()
                    if let restore = previousText {
                        pb.setString(restore, forType: .string)
                    }
                    completion(PromptReadResult(text: copied, source: .clipboardFallback, accessibilityGranted: true))
                }
            }
        }
    }

    /// 读取单个 AXElement 属性值
    private static func axElementAttribute(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let unwrapped = value,
              CFGetTypeID(unwrapped) == AXUIElementGetTypeID() else {
            return nil
        }
        return (unwrapped as! AXUIElement)
    }

    /// 读取 AXElement 数组属性值
    private static func axElementsAttribute(_ element: AXUIElement, _ key: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let list = value as? [AXUIElement] else {
            return []
        }
        return list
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

    /// 向当前前台活跃窗口的输入框执行「一键填充」或「填充并直接发送」
    /// 若未授辅助功能权限，自动降级为仅复制到剪贴板并返回 `.copiedFallback`
    /// - Parameters:
    ///   - text: 要填入的提示词文本
    ///   - autoSend: 是否在粘贴后自动发送回车
    ///   - clearBeforePaste: 粘贴前是否先全选清空当前输入框内容（桌面端开启；CLI 终端建议关闭以避免全选终端缓冲区）
    /// - Returns: 执行结果状态
    static func fillPrompt(_ text: String, autoSend: Bool, clearBeforePaste: Bool = false) -> FillResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }

        guard isAccessibilityTrusted(prompt: false) else {
            copyToPasteboard(trimmed)
            return .copiedFallback
        }

        let pb = NSPasteboard.general
        let previousText = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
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
                // 等待输入框完成粘贴内容吸收后，再派发 Return（虚拟键码 36）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    postKeyCombo(keyCode: 36, flags: [])
                }
            }
        }

        if pasteDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + pasteDelay, execute: runPaste)
        } else {
            runPaste()
        }

        // 若原剪贴板含纯文本且期间未被用户修改，则在粘贴完成后尽量恢复原剪贴板
        if let restoreText = previousText, restoreText != trimmed {
            let restoreDelay: TimeInterval = pasteDelay + (autoSend ? 0.42 : 0.30)
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                if pb.changeCount == expectedChangeCount {
                    pb.clearContents()
                    pb.setString(restoreText, forType: .string)
                }
            }
        }

        return autoSend ? .filledAndSent : .filled
    }

    /// 通过 CoreGraphics 派发一次完整的按键按下与抬起事件
    /// - Parameters:
    ///   - keyCode: macOS 虚拟键码
    ///   - flags: 修饰键标志位（如 .maskCommand）
    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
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
