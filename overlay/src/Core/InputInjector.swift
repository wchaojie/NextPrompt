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

    /// 通过 macOS 辅助功能树定位并聚焦指定桌面应用的提示词输入框（AXTextArea）
    /// 仅在确认焦点落在真实可编辑输入框时返回 true，防止盲发 Cmd+A 误选上方聊天记录
    /// - Parameter pid: 目标应用（如 Antigravity 桌面端）进程 ID
    /// - Returns: 是否成功定位并请求聚焦到输入框
    static func focusPromptInput(pid: pid_t) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else {
            return false
        }
        let axApp = AXUIElementCreateApplication(pid)
        // 解锁 Electron/Chromium 渲染进程的辅助功能树
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        // 快路径：当前焦点元素本身已是 AXTextArea 时直接复用，避免遍历整棵 DOM 树
        if let focusedEl = axElementAttribute(axApp, kAXFocusedUIElementAttribute),
           axStringAttribute(focusedEl, kAXRoleAttribute) == "AXTextArea" {
            return true
        }

        var windows = axElementsAttribute(axApp, kAXWindowsAttribute)
        if windows.isEmpty, let focusedWin = axElementAttribute(axApp, kAXFocusedWindowAttribute) {
            windows = [focusedWin]
        }
        if windows.isEmpty, let mainWin = axElementAttribute(axApp, kAXMainWindowAttribute) {
            windows = [mainWin]
        }
        guard !windows.isEmpty else {
            return false
        }

        let keywords = ["消息输入框", "message input", "prompt input", "how can i help", "chat input"]
        var visited = 0
        let maxVisited = 6000
        let maxDepth = 50
        var bestKeywordMatch: (element: AXUIElement, maxY: CGFloat)? = nil
        var bestBottomArea: (element: AXUIElement, maxY: CGFloat)? = nil

        /// 递归遍历 AX 节点查找提示词输入框，优先命中语义关键词，其次选窗口最底部宽文本框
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
                    let meta = [
                        axStringAttribute(el, kAXDescriptionAttribute),
                        axStringAttribute(el, kAXTitleAttribute),
                        axStringAttribute(el, kAXPlaceholderValueAttribute),
                    ].joined(separator: " ").lowercased()
                    if keywords.contains(where: { meta.contains($0) }) {
                        if bestKeywordMatch == nil || maxY > bestKeywordMatch!.maxY {
                            bestKeywordMatch = (el, maxY)
                        }
                    } else if width >= 180 {
                        if bestBottomArea == nil || maxY > bestBottomArea!.maxY {
                            bestBottomArea = (el, maxY)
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

        guard let target = bestKeywordMatch?.element ?? bestBottomArea?.element else {
            return false
        }

        let focusErr = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let pressErr = AXUIElementPerformAction(target, kAXPressAction as CFString)
        var focusedRef: CFTypeRef?
        let isFocused = (AXUIElementCopyAttributeValue(target, kAXFocusedAttribute as CFString, &focusedRef) == .success)
            && ((focusedRef as? Bool) == true)
        return isFocused || focusErr == .success || pressErr == .success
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

    /// 读取 AX 节点在 Quartz 屏幕坐标系下的矩形区域
    private static func axRectAttribute(_ element: AXUIElement) -> CGRect? {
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
