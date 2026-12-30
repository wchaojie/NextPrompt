import Cocoa
import Foundation

// MARK: - 用户交互、历史切换、状态反馈与展开动画

extension OverlayController {
    /// 点击垃圾桶按钮或触发全局快捷键时，弹出二次确认气泡清空当前活跃分类的历史记录
    /// - Parameter sender: 触发事件的锚点视图或按钮
    @objc func handleClearHistory(_ sender: Any?) {
        handleClearTabHistory(tab: activeClientTab, anchor: sender as? NSView)
    }

    /// 针对指定客户端 Tab 弹出二次确认气泡以清空其历史建议记录；再次点击同一锚点可收起气泡
    /// - Parameters:
    ///   - tab: 目标客户端 Tab（支持直接清空未选中的 Tab 而不切走当前浏览视图）
    ///   - anchor: 确认气泡锚定视图（胶囊右侧删除按钮或胶囊本身）
    func handleClearTabHistory(tab: ClientFilterTab, anchor: NSView?) {
        let idsSnapshot = historyIds(for: tab)
        guard !idsSnapshot.isEmpty else { return }
        guard let anchor = anchor else {
            performClearHistory(targetTab: tab, idsToRemove: idsSnapshot)
            return
        }
        if ConfirmBubblePresenter.shared.isVisible(for: anchor) {
            ConfirmBubblePresenter.shared.hide()
            return
        }
        ConfirmBubblePresenter.shared.show(
            message: L("overlay.confirm.clearTab", ["tab": tab.label, "count": "\(idsSnapshot.count)"]),
            anchor: anchor,
            onConfirm: { [weak self] in
                self?.performClearHistory(targetTab: tab, idsToRemove: idsSnapshot)
            }
        )
    }

    /// 实际执行清空指定分类的历史建议索引与对应缓存文件，不影响其他分类及原始聊天记录
    /// - Parameters:
    ///   - targetTab: 发起确认时锁定的目标分类（避免确认期间切 Tab 造成跨端误删）
    ///   - idsToRemove: 发起确认时锁定的待删除会话 ID 列表
    func performClearHistory(targetTab: ClientFilterTab? = nil, idsToRemove: [String]? = nil) {
        let resolvedTab = targetTab ?? activeClientTab
        let tabLabel = resolvedTab.label
        let resolvedIds = idsToRemove ?? recentConversationIds
        guard !resolvedIds.isEmpty else { return }
        let removeSet = Set(resolvedIds)

        // 1. 仅从 index.json 中移除目标分类对应的条目，完整保留其他分类记录
        let indexURL = dataDir.appendingPathComponent("index.json")
        var remainingConversations: [String: Any] = [:]
        var nextLatestCid: String? = nil
        var nextLatestTime: Double = -1

        if let data = try? Data(contentsOf: indexURL),
           let rawObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let rawConvs = rawObj["conversations"] as? [String: Any] {
            for (cid, val) in rawConvs {
                if removeSet.contains(cid) {
                    continue
                }
                if let entry = val as? [String: Any] {
                    // 按最新时间选举新的全局 latestConversationId
                    let entryTab = ClientFilterTab.fromClient(entry["client"] as? String)
                    if entryTab == resolvedTab {
                        continue
                    }
                    remainingConversations[cid] = entry
                    let ts = (entry["updatedAt"] as? Double) ?? Double((entry["updatedAt"] as? Int) ?? 0)
                    if ts >= nextLatestTime {
                        nextLatestTime = ts
                        nextLatestCid = cid
                    }
                }
            }
            if let oldLatest = rawObj["latestConversationId"] as? String,
               remainingConversations[oldLatest] != nil {
                nextLatestCid = oldLatest
            }
        }

        let updatedIndexPayload: [String: Any] = [
            "latestConversationId": nextLatestCid ?? NSNull(),
            "conversations": remainingConversations,
        ]
        if let out = try? JSONSerialization.data(withJSONObject: updatedIndexPayload, options: [.prettyPrinted]) {
            let tmpURL = dataDir.appendingPathComponent(".index.overlay.\(ProcessInfo.processInfo.processIdentifier).tmp")
            do {
                try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
                try out.write(to: tmpURL, options: .atomic)
                if FileManager.default.fileExists(atPath: indexURL.path) {
                    _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: tmpURL)
                } else {
                    try FileManager.default.moveItem(at: tmpURL, to: indexURL)
                }
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                showToast(L("overlay.toast.clearTabFailed", ["tab": tabLabel]), showPermissionAction: false)
                return
            }
        }

        // 2. 仅清理本次目标分类对应的会话建议缓存文件
        let threadsDir = dataDir.appendingPathComponent("threads")
        for cid in resolvedIds where isSafeConversationId(cid) {
            let threadURL = threadsDir.appendingPathComponent("\(cid).json")
            try? FileManager.default.removeItem(at: threadURL)
        }

        // 3. 同步更新内存状态与全局基线；若当前仍停留在目标分类则切为空态
        allHistorySummaries.removeAll { removeSet.contains($0.conversationId) || ClientFilterTab.fromClient($0.client) == resolvedTab }
        for cid in resolvedIds {
            threadHostMetaCache.removeValue(forKey: cid)
            pbtxtArchiveCache.removeValue(forKey: cid)
            lastArchivedConversationIds.remove(cid)
            unactedConversationIds.remove(cid)
            lastObservedConversationStates.removeValue(forKey: cid)
            lastReadySuggestionsDigest.removeValue(forKey: cid)
        }
        lastObservedTabNewestIds.removeValue(forKey: resolvedTab)
        unreadTabs.remove(resolvedTab)
        if activeClientTab == resolvedTab {
            recentConversationIds = []
            selectedConversationId = nil
            currentThread = nil
        }
        let remainingLatest = nextLatestCid.flatMap { loadThreadState(conversationId: $0) }
            ?? allHistorySummaries.first.flatMap { loadThreadState(conversationId: $0.conversationId) }
        latestThread = remainingLatest
        let nextVisual = OverlayVisualStatus.resolve(from: remainingLatest)
        let nextCount = remainingLatest?.suggestions?.count ?? 0
        lastObservedGlobalLatestKey = "\(remainingLatest?.conversationId ?? "none")|\(remainingLatest?.status ?? "idle")|\(Int(remainingLatest?.updatedAt ?? 0))|\(nextCount)"
        lastObservedGlobalLatestId = remainingLatest?.conversationId
        lastObservedStatusKey = "\(remainingLatest?.conversationId ?? "none")|\(nextVisual.rawValue)|\(nextVisual == .ready ? Int(remainingLatest?.updatedAt ?? 0) : 0)|\(nextCount)"
        showToast(L("overlay.toast.clearTabDone", ["tab": tabLabel, "count": "\(resolvedIds.count)"]), showPermissionAction: false)
    }

    /// 点击某条会话标题右侧的删除按钮，弹出二次确认气泡
    /// - Parameter sender: 携带目标 conversationId（identifier）的删除按钮
    @objc func handleDeleteSingleHistoryTap(_ sender: NSButton) {
        guard let cid = sender.identifier?.rawValue, isSafeConversationId(cid) else {
            return
        }
        if ConfirmBubblePresenter.shared.isVisible(for: sender) {
            ConfirmBubblePresenter.shared.hide()
            return
        }
        let rawTitle = allHistorySummaries.first(where: { $0.conversationId == cid })?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shortTitle: String
        if rawTitle.isEmpty {
            shortTitle = L("overlay.confirm.thisConversation")
        } else if rawTitle.count > 12 {
            shortTitle = I18n.shared.usesCjkPunctuation ? "「\(rawTitle.prefix(12))…」" : "\"\(rawTitle.prefix(12))…\""
        } else {
            shortTitle = I18n.shared.usesCjkPunctuation ? "「\(rawTitle)」" : "\"\(rawTitle)\""
        }
        ConfirmBubblePresenter.shared.show(
            message: L("overlay.confirm.deleteOne", ["title": shortTitle]),
            anchor: sender,
            onConfirm: { [weak self] in
                self?.performDeleteSingleHistory(conversationId: cid)
            }
        )
    }

    /// 删除单条指定会话的历史建议索引与对应缓存文件，同步刷新基线避免误亮红点
    /// - Parameter conversationId: 待删除的会话 ID
    func performDeleteSingleHistory(conversationId: String) {
        guard isSafeConversationId(conversationId) else { return }

        let indexURL = dataDir.appendingPathComponent("index.json")
        var remainingConversations: [String: Any] = [:]
        var nextLatestCid: String? = nil
        var nextLatestTime: Double = -1

        if let data = try? Data(contentsOf: indexURL),
           let rawObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let rawConvs = rawObj["conversations"] as? [String: Any] {
            for (cid, val) in rawConvs {
                if cid == conversationId { continue }
                guard let entry = val as? [String: Any] else { continue }
                remainingConversations[cid] = entry
                let ts = (entry["updatedAt"] as? Double) ?? Double((entry["updatedAt"] as? Int) ?? 0)
                if ts >= nextLatestTime {
                    nextLatestTime = ts
                    nextLatestCid = cid
                }
            }
            if let oldLatest = rawObj["latestConversationId"] as? String,
               remainingConversations[oldLatest] != nil {
                nextLatestCid = oldLatest
            }
        }

        let updatedIndexPayload: [String: Any] = [
            "latestConversationId": nextLatestCid ?? NSNull(),
            "conversations": remainingConversations,
        ]
        if let out = try? JSONSerialization.data(withJSONObject: updatedIndexPayload, options: [.prettyPrinted]) {
            let tmpURL = dataDir.appendingPathComponent(".index.overlay.\(ProcessInfo.processInfo.processIdentifier).tmp")
            do {
                try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
                try out.write(to: tmpURL, options: .atomic)
                if FileManager.default.fileExists(atPath: indexURL.path) {
                    _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: tmpURL)
                } else {
                    try FileManager.default.moveItem(at: tmpURL, to: indexURL)
                }
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                showToast(L("overlay.toast.deleteOneFailed"), showPermissionAction: false)
                return
            }
        }

        let threadURL = dataDir.appendingPathComponent("threads").appendingPathComponent("\(conversationId).json")
        try? FileManager.default.removeItem(at: threadURL)

        let wasViewingDeleted = (currentThread?.conversationId == conversationId || selectedConversationId == conversationId)
        allHistorySummaries.removeAll { $0.conversationId == conversationId }
        threadHostMetaCache.removeValue(forKey: conversationId)
        pbtxtArchiveCache.removeValue(forKey: conversationId)
        lastArchivedConversationIds.remove(conversationId)
        unactedConversationIds.remove(conversationId)
        lastObservedConversationStates.removeValue(forKey: conversationId)
        lastReadySuggestionsDigest.removeValue(forKey: conversationId)
        recentConversationIds = historyIds(for: activeClientTab)
        if wasViewingDeleted {
            selectedConversationId = nil
            currentThread = recentConversationIds.first.flatMap { loadThreadState(conversationId: $0) }
        }

        // 重建各端指纹基线，防止删除最新一条后后续轮询误报新建议红点
        var refreshedTabKeys: [ClientFilterTab: String] = [:]
        var refreshedTabNewestIds: [ClientFilterTab: String] = [:]
        for tab in ClientFilterTab.allCases {
            if let newest = allHistorySummaries.first(where: { ClientFilterTab.fromClient($0.client) == tab }) {
                refreshedTabKeys[tab] = "\(newest.conversationId)|\(newest.status)|\(Int(newest.updatedAt))|\(newest.suggestionCount)"
                refreshedTabNewestIds[tab] = newest.conversationId
            } else {
                refreshedTabKeys[tab] = "none"
            }
        }
        lastObservedTabKeys = refreshedTabKeys
        lastObservedTabNewestIds = refreshedTabNewestIds

        let remainingLatest = nextLatestCid.flatMap { loadThreadState(conversationId: $0) }
            ?? allHistorySummaries.first.flatMap { loadThreadState(conversationId: $0.conversationId) }
        latestThread = remainingLatest
        let nextVisual = OverlayVisualStatus.resolve(from: remainingLatest)
        let nextCount = remainingLatest?.suggestions?.count ?? 0
        lastObservedGlobalLatestKey = "\(remainingLatest?.conversationId ?? "none")|\(remainingLatest?.status ?? "idle")|\(Int(remainingLatest?.updatedAt ?? 0))|\(nextCount)"
        lastObservedGlobalLatestId = remainingLatest?.conversationId
        lastObservedStatusKey = "\(remainingLatest?.conversationId ?? "none")|\(nextVisual.rawValue)|\(nextVisual == .ready ? Int(remainingLatest?.updatedAt ?? 0) : 0)|\(nextCount)"
        showToast(L("overlay.toast.deleteOneDone"), showPermissionAction: false)
    }

    /// 后退一步：切换到更早的一条历史会话记录
    @objc func handleHistoryBack() {
        navigateHistory(delta: 1)
    }

    /// 前进一步：切换到更新的一条历史会话记录（回到第 1 条时自动恢复跟随最新会话）
    @objc func handleHistoryForward() {
        navigateHistory(delta: -1)
    }

    /// 按步长在最近历史会话之间切换展示内容
    /// - Parameter delta: 索引偏移量（+1 查看更早历史，-1 查看更新历史）
    func navigateHistory(delta: Int) {
        ConfirmBubblePresenter.shared.hide()
        guard !recentConversationIds.isEmpty else { return }
        let targetIndex = currentHistoryIndex + delta
        guard targetIndex >= 0 && targetIndex < recentConversationIds.count else { return }

        // 切换历史会话时清掉旧会话的临时轻提示，确保立刻显示目标会话标题
        toastTimer?.invalidate()
        toastTimer = nil
        toastMessage = nil
        toastTargetItemId = nil
        toastShowPermissionAction = false

        let targetCid = recentConversationIds[targetIndex]
        unactedConversationIds.remove(targetCid)
        selectedConversationId = (targetIndex == 0) ? nil : targetCid
        lastDataSignature = ""
        refreshData(forceRender: true, preserveCurrentViewing: false)
    }

    /// 点击多条标题列表中的某一条会话：立即清除该会话的未操作圆点；APP 端切换并激活对应会话；IDE 端切换并聚焦 Antigravity IDE；CLI 端未选中切换、已选中聚焦来源终端
    /// - Parameter conversationId: 被点击的会话 ID
    func handleSelectHistoryConversation(_ conversationId: String) {
        ConfirmBubblePresenter.shared.hide()
        guard let targetIndex = recentConversationIds.firstIndex(of: conversationId) else {
            return
        }
        let wasAlreadySelected = (targetIndex == currentHistoryIndex)
        let clearedUnacted = (unactedConversationIds.remove(conversationId) != nil)
        let clearedTabUnread = (unreadTabs.remove(activeClientTab) != nil)
        let targetTitle = allHistorySummaries.first(where: { $0.conversationId == conversationId })?.title
        let isAppTab = (activeClientTab == .app)
        let isIdeTab = (activeClientTab == .ide)
        let isCliTab = (activeClientTab == .cli)

        if !wasAlreadySelected {
            toastTimer?.invalidate()
            toastTimer = nil
            toastMessage = nil
            toastTargetItemId = nil
            toastShowPermissionAction = false

            selectedConversationId = (targetIndex == 0) ? nil : conversationId
            if isAppTab {
                suppressAppTitleSyncUntil = Date().addingTimeInterval(1.2)
            }
            lastDataSignature = ""
            refreshData(forceRender: true, preserveCurrentViewing: false)
        } else if clearedUnacted || clearedTabUnread {
            lastDataSignature = ""
            refreshData(forceRender: true)
        }

        if isAppTab {
            suppressAppTitleSyncUntil = Date().addingTimeInterval(1.2)
            activateAntigravityConversation(conversationId: conversationId, title: targetTitle)
        } else if isIdeTab {
            performFocusAntigravity()
        } else if isCliTab && wasAlreadySelected {
            let cliBid = currentThread?.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cliName = currentThread?.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cliBid.isEmpty || !cliName.isEmpty {
                performFocusAntigravity()
            }
        }
    }

    /// 激活 Antigravity 桌面端并尝试通过辅助功能（AXLink 的 AXURL / conversationId）切换到指定会话
    /// - Parameters:
    ///   - conversationId: 目标会话 UUID
    ///   - title: 目标会话标题（AXURL 缺失时用于精确匹配兜底）
    private func activateAntigravityConversation(conversationId: String, title: String?) {
        let focusRes = focusAntigravityDesktop()
        guard focusRes.activated, let desktopPid = findRunningAntigravityApp()?.processIdentifier else {
            showToast(L("overlay.toast.desktopNotFound"), showPermissionAction: false)
            return
        }
        guard InputInjector.isAccessibilityTrusted(prompt: false) else {
            showToast(L("overlay.toast.focusedNeedAuth"), showPermissionAction: true)
            return
        }

        let targetCid = conversationId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let initialDelay: TimeInterval = focusRes.switchedFromOtherApp ? 0.14 : 0.02

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + initialDelay) { [weak self] in
            // 首次为 Electron 进程解锁 AXManualAccessibility 或跨桌面切换时，AX 树可能延迟就绪，最多重试 3 次
            var pressed = false
            for attempt in 0..<3 {
                if Self.pressConversationLinkInAntigravity(
                    pid: desktopPid,
                    conversationId: targetCid,
                    title: targetTitle
                ) {
                    pressed = true
                    break
                }
                if attempt < 2 {
                    Thread.sleep(forTimeInterval: attempt == 0 ? 0.12 : 0.22)
                }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if pressed {
                    // 仅在确实成功触发侧边栏切换后重置标题基线，避免切换失败时 1.2s 后被焦点轮询强行弹回原会话
                    self.lastObservedAppWindowTitle = nil
                    self.lastObservedAppFocusedCid = conversationId
                } else {
                    self.showToast(L("overlay.toast.focusedNotFoundInSidebar"), showPermissionAction: false)
                }
            }
        }
    }

    /// 收集指定应用的候选 AX 窗口列表（依次合并 FocusedWindow、MainWindow 与 Windows 并去重），
    /// 避免多桌面 / 全屏 Space 状态下 kAXWindowsAttribute 返回空数组导致漏检。
    /// - Parameter axApp: 目标应用的 AXUIElement
    /// - Returns: 去重后的窗口列表
    private static func collectApplicationWindows(_ axApp: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = []

        /// 向候选列表追加未重复的 AX 窗口引用
        func appendUnique(_ win: AXUIElement) {
            if !result.contains(where: { CFEqual($0, win) }) {
                result.append(win)
            }
        }

        for singleKey in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, singleKey, &ref) == .success,
               let raw = ref,
               CFGetTypeID(raw) == AXUIElementGetTypeID() {
                appendUnique(raw as! AXUIElement)
            }
        }

        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            for win in wins {
                appendUnique(win)
            }
        }
        return result
    }

    /// 在 Antigravity 主窗口 AX 树中查找并按下目标会话对应的 AXLink（优先匹配 AXURL 中 /c/<id>，兜底精确匹配标题）
    /// - Parameters:
    ///   - pid: Antigravity 主进程 PID
    ///   - conversationId: 小写规范化后的会话 UUID
    ///   - title: 会话纯标题
    /// - Returns: 成功找到并执行 AXPress 返回 true
    private static func pressConversationLinkInAntigravity(
        pid: pid_t,
        conversationId: String,
        title: String
    ) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        // 解锁 Electron/Chromium 渲染进程的辅助功能树，确保侧栏 AXLink 节点可见
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let wins = collectApplicationWindows(axApp)
        guard !wins.isEmpty else {
            return false
        }

        let urlSuffix = "/c/\(conversationId)"
        var exactUrlMatch: AXUIElement? = nil
        var exactTitleMatch: AXUIElement? = nil
        var visited = 0
        let maxNodes = 8000
        let maxDepth = 50

        /// 递归遍历 AX 树寻找匹配的会话链接节点
        func walk(_ element: AXUIElement, depth: Int) {
            if exactUrlMatch != nil || visited >= maxNodes || depth > maxDepth {
                return
            }
            visited += 1

            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
               (roleRef as? String) == "AXLink" {
                var urlRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRef) == .success,
                   let rawUrl = urlRef {
                    let urlStr: String
                    if let nsUrl = rawUrl as? URL {
                        urlStr = nsUrl.absoluteString.lowercased()
                    } else if let str = rawUrl as? String {
                        urlStr = str.lowercased()
                    } else {
                        urlStr = ""
                    }
                    if !urlStr.isEmpty && (urlStr.hasSuffix(urlSuffix)
                        || urlStr.contains("\(urlSuffix)?")
                        || urlStr.contains("\(urlSuffix)#")) {
                        exactUrlMatch = element
                        return
                    }
                }
                if exactTitleMatch == nil && !title.isEmpty {
                    for textKey in [kAXDescriptionAttribute as CFString, kAXTitleAttribute as CFString] {
                        var textRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(element, textKey, &textRef) == .success,
                           let text = (textRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           text == title {
                            exactTitleMatch = element
                            break
                        }
                    }
                }
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if exactUrlMatch != nil || visited >= maxNodes {
                        return
                    }
                    walk(child, depth: depth + 1)
                }
            }
        }

        for win in wins {
            walk(win, depth: 0)
            if exactUrlMatch != nil {
                break
            }
        }

        guard let targetLink = exactUrlMatch ?? exactTitleMatch else {
            return false
        }
        _ = AXUIElementPerformAction(targetLink, "AXScrollToVisible" as CFString)
        return AXUIElementPerformAction(targetLink, kAXPressAction as CFString) == .success
    }

    /// 通用跨屏聚焦辅助方法：取消隐藏、激活指定运行应用，并在有辅助功能权限时按可选窗口标题关键词优先恢复并抬升目标窗口
    /// - Parameters:
    ///   - target: 目标运行应用实例
    ///   - preferredWindowTitleToken: 可选优先匹配的窗口标题关键词（例如 IDE 项目的目录名）
    /// - Returns: switchedFromOtherApp 表示是否从其他应用切换过来
    private func activateRunningApp(_ target: NSRunningApplication, preferredWindowTitleToken: String? = nil) -> Bool {
        let wasAlreadyFrontmost = (NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier)
        if target.isHidden {
            target.unhide()
        }
        if #available(macOS 14.0, *) {
            target.activate()
        } else {
            target.activate(options: [.activateIgnoringOtherApps])
        }

        if InputInjector.isAccessibilityTrusted(prompt: false) {
            let axApp = AXUIElementCreateApplication(target.processIdentifier)
            let windows = Self.collectApplicationWindows(axApp)
            if !windows.isEmpty {
                let token = preferredWindowTitleToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                var exactTitleWin: AXUIElement? = nil
                var containsTitleWin: AXUIElement? = nil
                var visibleWin: AXUIElement? = nil
                var firstMinimized: AXUIElement? = nil
                for win in windows {
                    var minRef: CFTypeRef?
                    let isMinimized = (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success)
                        && ((minRef as? Bool) == true)
                    if !token.isEmpty {
                        var titleRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                           let rawTitle = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                           !rawTitle.isEmpty {
                            if rawTitle == token && exactTitleWin == nil {
                                exactTitleWin = win
                            } else if rawTitle.contains(token) && containsTitleWin == nil {
                                containsTitleWin = win
                            }
                        }
                    }
                    if isMinimized {
                        if firstMinimized == nil { firstMinimized = win }
                    } else if visibleWin == nil {
                        visibleWin = win
                    }
                }
                let targetWin = exactTitleWin ?? containsTitleWin ?? visibleWin ?? firstMinimized
                if let win = targetWin {
                    var minRef: CFTypeRef?
                    let isTargetMinimized = (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success)
                        && ((minRef as? Bool) == true)
                    if isTargetMinimized {
                        AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    }
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                }
            }
        }

        return !wasAlreadyFrontmost
    }

    /// 跨显示器将 Antigravity 桌面端拉到前台并聚焦（必要时取消隐藏或恢复唯一最小化窗口）
    /// - Returns: activated 表示是否找到并执行激活；switchedFromOtherApp 表示是否从其他应用切换过来
    @discardableResult
    func focusAntigravityDesktop() -> (activated: Bool, switchedFromOtherApp: Bool) {
        guard let target = findRunningAntigravityApp(forceRefresh: true) else {
            return (false, false)
        }
        isAntigravityActive = true
        let switched = activateRunningApp(target)
        return (true, switched)
    }

    /// 跨显示器将 Antigravity IDE 拉到前台并聚焦（多工作区窗口时按会话 cwd 目录名优先抬升对应窗口）
    /// - Parameter preferredCwd: 当前 IDE 会话记录的工作区路径
    /// - Returns: activated 表示是否找到并执行激活；switchedFromOtherApp 表示是否从其他应用切换过来
    @discardableResult
    func focusAntigravityIde(preferredCwd: String? = nil) -> (activated: Bool, switchedFromOtherApp: Bool) {
        guard let target = findRunningAntigravityIdeApp(forceRefresh: true) else {
            return (false, false)
        }
        let dirToken: String?
        if let rawCwd = preferredCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty {
            let last = URL(fileURLWithPath: rawCwd).lastPathComponent
            dirToken = (last.isEmpty || last == "/") ? nil : last
        } else {
            dirToken = nil
        }
        let switched = activateRunningApp(target, preferredWindowTitleToken: dirToken)
        return (true, switched)
    }

    /// 根据记录的来源终端 Bundle ID 或名称查找正在运行的终端应用
    /// - Parameters:
    ///   - bundleId: 来源终端 Bundle ID
    ///   - appName: 来源终端展示名（兜底精确匹配）
    /// - Returns: 匹配到的运行应用实例或 nil
    func findRunningTerminalApp(bundleId: String?, appName: String?) -> NSRunningApplication? {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != selfPid && $0.activationPolicy == .regular
        }
        if let bid = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if let exact = running.first(where: { ($0.bundleIdentifier ?? "").lowercased() == bid }) {
                return exact
            }
        }
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
            if let exact = running.first(where: { ($0.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name }) {
                return exact
            }
        }
        return nil
    }

    /// 响应全局快捷键（自定义修饰键 + 1/2/3 填入或直接发送），
    /// 等待所有物理修饰键均松开后执行粘贴，避免干扰后续 Cmd+A / Cmd+V
    /// - Parameters:
    ///   - index: 0 起始建议序号（0 / 1 / 2）
    ///   - autoSend: 是否在粘贴后自动发送回车
    func performFillByHotkey(index: Int, autoSend: Bool = false) {
        let isOptimizeMode = showingOptimize
        let sourceItems: [SuggestionItem]
        if isOptimizeMode {
            guard optimizeState.phase == .ready else { return }
            // 选区优化或第三方通用文本输入框下禁用「填入并发送」热键，防止误按回车发送或换行
            if autoSend && !optimizeState.allowAutoSend {
                return
            }
            sourceItems = optimizeState.options
        } else {
            // 当前会话正在预测新建议期间，禁止通过快捷键填入或发送旧建议
            guard currentThread?.status != "generating" else { return }
            sourceItems = currentThread?.suggestions ?? []
        }
        guard index >= 0, index < sourceItems.count else { return }
        let selected = sourceItems[index]

        // 双修饰键直接发送组合（如 rcmd+ropt+1）松手耗时更长，适度放宽等待上限，松开即立刻执行
        let deadline = Date().addingTimeInterval(autoSend ? 0.80 : 0.45)
        /// 轮询等待物理修饰键松开，避免目标应用将后续 Cmd+V 误识别为组合键
        func waitAndFill() {
            let flags = CGEventSource.flagsState(.hidSystemState)
            let activeModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            let holdingModifier = !flags.intersection(activeModifiers).isEmpty
            if holdingModifier && Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard self != nil else { return }
                    waitAndFill()
                }
                return
            }
            if isOptimizeMode {
                self.performApplyOptimizedPrompt(selected, autoSend: autoSend)
            } else {
                self.performFill(selected, autoSend: autoSend)
            }
        }
        waitAndFill()
    }

    /// 计算单条建议在所属会话轮次下的唯一指纹（包含会话 ID、轮次时间戳、条目 ID 与正文，新一轮重新生成自动复位）
    /// - Parameters:
    ///   - item: 目标建议条目
    ///   - thread: 所属会话状态
    /// - Returns: 唯一指纹字符串；缺少会话上下文时返回 nil
    func suggestionUsageKey(for item: SuggestionItem, in thread: ThreadState?) -> String? {
        guard let thread = thread else { return nil }
        return "\(thread.conversationId)|\(Int(thread.updatedAt ?? 0))|\(item.id)|\(item.prompt)"
    }

    /// 判断指定建议在当前会话轮次中是否已被点击填充、复制或发送
    /// - Parameters:
    ///   - item: 目标建议条目
    ///   - thread: 所属会话状态
    /// - Returns: 已被使用返回 true
    func isSuggestionUsed(_ item: SuggestionItem, in thread: ThreadState?) -> Bool {
        guard let key = suggestionUsageKey(for: item, in: thread) else { return false }
        return usedSuggestionKeys.contains(key)
    }

    /// 标记指定建议已使用并按 FIFO 控制缓存上限，返回是否为首次标记
    /// - Parameters:
    ///   - item: 目标建议条目
    ///   - thread: 所属会话状态
    /// - Returns: 本次新增标记返回 true，已存在返回 false
    @discardableResult
    func markSuggestionUsed(_ item: SuggestionItem, in thread: ThreadState?) -> Bool {
        guard let key = suggestionUsageKey(for: item, in: thread) else { return false }
        let inserted = usedSuggestionKeys.insert(key).inserted
        if inserted {
            usedSuggestionOrder.append(key)
            while usedSuggestionOrder.count > maxUsedSuggestionHistory {
                let evicted = usedSuggestionOrder.removeFirst()
                usedSuggestionKeys.remove(evicted)
            }
        }
        return inserted
    }

    /// 执行一键填充或填充并直接发送：先自动聚焦 Antigravity 桌面端，跨屏切换后短等焦点稳定再粘贴
    /// - Parameters:
    ///   - item: 目标建议条目
    ///   - autoSend: 是否自动发送回车
    func performFill(_ item: SuggestionItem, autoSend: Bool) {
        let trimmed = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let clearedUnread = (unreadTabs.remove(activeClientTab) != nil)
        let clearedUnacted = currentThread.map { unactedConversationIds.remove($0.conversationId) != nil } ?? false
        let markedUsed = markSuggestionUsed(item, in: currentThread)
        if clearedUnread || clearedUnacted || markedUsed {
            lastDataSignature = ""
            if markedUsed || clearedUnacted {
                rebuildUI()
            }
        }

        // 若未授权辅助功能，直接交由 InputInjector 降级复制到剪贴板，不强行切换焦点
        guard InputInjector.isAccessibilityTrusted(prompt: false) else {
            lastAccessibilityTrusted = false
            InputInjector.copyToPasteboard(trimmed)
            showToast(L("overlay.toast.copiedNeedAuth"), targetItemId: item.id, showPermissionAction: true)
            return
        }

        let isCliSession = (currentThread?.client?.lowercased() == "cli")
        let isIdeSession = (currentThread?.client?.lowercased() == "ide") || (activeClientTab == .ide && !isCliSession)
        /// 执行实际粘贴并按结果更新提示（发送后保持悬浮窗展开常驻，不自动折叠隐藏）
        let executePaste: () -> Void = { [weak self] in
            guard let self = self else { return }
            let res = InputInjector.fillPrompt(
                item.prompt,
                autoSend: autoSend,
                clearBeforePaste: !isCliSession
            )
            switch res {
            case .filled:
                self.showToast(L("overlay.toast.filled"), targetItemId: item.id, showPermissionAction: false)
            case .filledAndSent:
                self.showToast(L("overlay.toast.filledAndSent"), targetItemId: item.id, showPermissionAction: false)
            case .copiedFallback:
                self.lastAccessibilityTrusted = false
                self.showToast(L("overlay.toast.copiedNeedAuth"), targetItemId: item.id, showPermissionAction: true)
            case .empty:
                break
            }
        }

        // CLI 会话不抢回桌面端焦点，直接向当前活跃终端窗口粘贴/发送
        if isCliSession {
            executePaste()
            return
        }

        let targetPid: pid_t
        let switchedFromOtherApp: Bool
        if isIdeSession {
            let focusRes = focusAntigravityIde(preferredCwd: currentThread?.cwd)
            guard focusRes.activated, let idePid = findRunningAntigravityIdeApp()?.processIdentifier else {
                InputInjector.copyToPasteboard(trimmed)
                showToast(L("overlay.toast.copiedIdeNotFound"), targetItemId: item.id, showPermissionAction: false)
                return
            }
            targetPid = idePid
            switchedFromOtherApp = focusRes.switchedFromOtherApp
        } else {
            let focusRes = focusAntigravityDesktop()
            guard focusRes.activated, let desktopPid = findRunningAntigravityApp()?.processIdentifier else {
                InputInjector.copyToPasteboard(trimmed)
                showToast(L("overlay.toast.copiedDesktopNotFound"), targetItemId: item.id, showPermissionAction: false)
                return
            }
            targetPid = desktopPid
            switchedFromOtherApp = focusRes.switchedFromOtherApp
        }

        /// 在目标应用窗口激活后先确保焦点落入真实输入框，再清空并粘贴，避免 Cmd+A 误选上方聊天记录或 IDE 代码编辑区
        let focusInputAndPaste: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard InputInjector.focusPromptInput(pid: targetPid, strictChatOnly: isIdeSession) else {
                InputInjector.copyToPasteboard(trimmed)
                self.showToast(L("overlay.toast.copiedInputNotFound"), targetItemId: item.id, showPermissionAction: false)
                return
            }
            // 等待 Electron 渲染进程完成焦点切换后再派发 Cmd+A / Cmd+V
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: executePaste)
        }

        if switchedFromOtherApp {
            // 从其他屏幕的应用切回时留出 180ms，确保窗口激活稳定后再定位输入框
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: focusInputAndPaste)
        } else {
            focusInputAndPaste()
        }
    }

    /// 仅将建议文本复制到剪贴板并展示反馈，保持悬浮窗展开不自动收起
    /// - Parameter item: 目标建议条目
    func performCopy(_ item: SuggestionItem) {
        markSuggestionUsed(item, in: currentThread)
        unreadTabs.remove(activeClientTab)
        if let cid = currentThread?.conversationId {
            unactedConversationIds.remove(cid)
        }
        InputInjector.copyToPasteboard(item.prompt)
        showToast(L("overlay.toast.copied"), targetItemId: item.id, showPermissionAction: false)
    }

    /// 点击标题行时聚焦对应来源应用：桌面端聚焦 Antigravity，IDE 会话聚焦 Antigravity IDE，CLI 会话聚焦记录的来源终端
    func performFocusAntigravity() {
        let clientKind = currentThread?.client?.lowercased() ?? ""
        if clientKind == "cli" {
            let bid = currentThread?.sourceAppBundleId
            let name = currentThread?.sourceAppName
            let displayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? L("overlay.tip.sourceTerminal")
            guard let target = findRunningTerminalApp(bundleId: bid, appName: name) else {
                showToast(L("overlay.toast.terminalNotFound", ["name": displayName]), showPermissionAction: false)
                return
            }
            _ = activateRunningApp(target)
            showToast(L("overlay.toast.focusedTerminal", ["name": displayName]), showPermissionAction: false)
            return
        }
        if clientKind == "ide" || activeClientTab == .ide {
            let res = focusAntigravityIde(preferredCwd: currentThread?.cwd)
            if res.activated {
                showToast(L("overlay.toast.focusedIde"), showPermissionAction: false)
            } else {
                showToast(L("overlay.toast.ideNotFound"), showPermissionAction: false)
            }
            return
        }
        let res = focusAntigravityDesktop()
        if res.activated {
            showToast(L("overlay.toast.focusedDesktop"), showPermissionAction: false)
        } else {
            showToast(L("overlay.toast.desktopNotFound"), showPermissionAction: false)
        }
    }

    /// 构建桌面小怪兽右键菜单：关闭左侧默认勾选留白使左右边距严格对称，按需配置左侧图标，对勾徽章与快捷键键帽统一右对齐
    /// - Returns: 分组清晰的原生 NSMenu
    func buildPetContextMenu() -> NSMenu {
        let currentKind = MascotKind.from(windowState.mascotKind)
        let menu = NSMenu(title: L("overlay.menu.petTitle"))
        menu.showsStateColumn = false

        // 1. 切换桌宠子菜单（主项使用通用线性矢量桌宠图标，子项使用加大且规格统一的 24×20 迷你像素头像）
        let switchItem = NSMenuItem(title: L("overlay.menu.switchPet", ["name": currentKind.shortName]), action: nil, keyEquivalent: "")
        switchItem.image = PetMenuIconFactory.genericPetIcon()
        let switchSubmenu = NSMenu(title: L("overlay.menu.switchPetSub"))
        switchSubmenu.showsStateColumn = false
        let mascotIconSize = NSSize(width: 24.0, height: 20.0)
        for kind in MascotKind.allCases {
            switchSubmenu.addItem(makePetMenuRowItem(
                title: kind.displayName,
                icon: PetMenuIconFactory.mascotIcon(for: kind, size: mascotIconSize),
                isChecked: (kind == currentKind),
                shortcutKey: nil,
                action: #selector(handleSelectMascot(_:)),
                representedObject: kind.rawValue,
                iconSize: mascotIconSize,
                rowHeight: 28.0,
                minWidth: 170.0
            ))
        }
        switchItem.submenu = switchSubmenu
        menu.addItem(switchItem)
        menu.addItem(NSMenuItem.separator())

        // 2. 跟随实时状态开关（无左侧图标，右侧绿色圆形对勾徽章右对齐）
        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.followRealtime"),
            icon: nil,
            isChecked: (manualPetPose == nil),
            shortcutKey: nil,
            action: #selector(handleSelectPetPose(_:)),
            representedObject: nil
        ))
        menu.addItem(NSMenuItem.separator())

        // 3. 按当前桌宠过滤后的全量姿态预览分组（按需不加图标，子项绿色对勾徽章右对齐）
        var grouped: [String: [ClawdPoseEntry]] = [:]
        var groupOrder: [String] = []
        for entry in ClawdPoseCatalog.entries(for: currentKind) {
            if grouped[entry.group] == nil {
                grouped[entry.group] = []
                groupOrder.append(entry.group)
            }
            grouped[entry.group]?.append(entry)
        }

        for group in groupOrder {
            let groupItem = NSMenuItem(title: group, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: group)
            submenu.showsStateColumn = false
            for entry in grouped[group] ?? [] {
                submenu.addItem(makePetMenuRowItem(
                    title: entry.label,
                    icon: nil,
                    isChecked: (manualPetPose == entry.key),
                    shortcutKey: nil,
                    action: #selector(handleSelectPetPose(_:)),
                    representedObject: entry.key,
                    minWidth: 136.0
                ))
            }
            groupItem.submenu = submenu
            menu.addItem(groupItem)
        }

        // 4. 外观模式子菜单（跟随系统 / 明亮 / 暗黑，使用固定 16×16 居中模板图标对齐左侧列）
        menu.addItem(NSMenuItem.separator())
        let currentAppearance = OverlayAppearanceMode.from(windowState.appearanceMode)
        let appearanceItem = NSMenuItem(title: L("overlay.appearance.menuTitle"), action: nil, keyEquivalent: "")
        appearanceItem.image = PetMenuIconFactory.menuSymbolImage(currentAppearance.symbolName)
        let appearanceSubmenu = NSMenu(title: L("overlay.appearance.menuTitle"))
        appearanceSubmenu.showsStateColumn = false
        for mode in OverlayAppearanceMode.allCases {
            appearanceSubmenu.addItem(makePetMenuRowItem(
                title: mode.displayName,
                icon: PetMenuIconFactory.menuSymbolImage(mode.symbolName),
                isChecked: (mode == currentAppearance),
                shortcutKey: nil,
                action: #selector(handleSelectAppearanceMode(_:)),
                representedObject: mode.rawValue,
                minWidth: 146.0
            ))
        }
        appearanceItem.submenu = appearanceSubmenu
        menu.addItem(appearanceItem)

        // 4.5 界面语言子菜单（跟随系统 + 8 种母语选项，复用 I18n 词条与热切换逻辑）
        let activeLangSetting = I18n.shared.configuredLanguage
        let languageItem = NSMenuItem(title: L("overlay.settings.language"), action: nil, keyEquivalent: "")
        languageItem.image = PetMenuIconFactory.menuSymbolImage("globe")
        let languageSubmenu = NSMenu(title: L("overlay.settings.language"))
        languageSubmenu.showsStateColumn = false
        languageSubmenu.addItem(makePetMenuRowItem(
            title: I18n.shared.formatAutoLanguageLabel(),
            icon: nil,
            isChecked: (activeLangSetting == "auto"),
            shortcutKey: nil,
            action: #selector(handleSelectLanguage(_:)),
            representedObject: "auto",
            minWidth: 168.0
        ))
        languageSubmenu.addItem(NSMenuItem.separator())
        for code in I18n.supportedLocales {
            let nativeName = I18n.nativeNames[code] ?? code
            languageSubmenu.addItem(makePetMenuRowItem(
                title: nativeName,
                icon: nil,
                isChecked: (activeLangSetting == code),
                shortcutKey: nil,
                action: #selector(handleSelectLanguage(_:)),
                representedObject: code,
                minWidth: 168.0
            ))
        }
        languageItem.submenu = languageSubmenu
        menu.addItem(languageItem)

        // 5. 精简模式、横向布局与设置入口（左侧图标与右侧键帽左右对称 14pt，激活对勾右对齐）
        let compactIcon = PetMenuIconFactory.menuSymbolImage(
            windowState.compactMode ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
            fallback: windowState.compactMode ? "list.bullet" : "1.circle"
        )
        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.compactMode"),
            icon: compactIcon,
            isChecked: windowState.compactMode,
            shortcutKey: .toggleCompactMode,
            action: #selector(handleToggleCompactMode)
        ))

        let horizontalIcon = PetMenuIconFactory.menuSymbolImage(
            windowState.horizontalLayout ? "rectangle.split.1x2" : "rectangle.split.3x1",
            fallback: windowState.horizontalLayout ? "rectangle.stack" : "rectangle.split.2x1"
        )
        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.horizontalLayout"),
            icon: horizontalIcon,
            isChecked: windowState.horizontalLayout,
            shortcutKey: .toggleHorizontalLayout,
            action: #selector(handleToggleHorizontalLayout)
        ))

        let settingsIcon = PetMenuIconFactory.menuSymbolImage(showingSettings ? "gearshape.fill" : "gearshape")
        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.settings"),
            icon: settingsIcon,
            isChecked: showingSettings,
            shortcutKey: .toggleSettings,
            action: #selector(handleToggleSettings)
        ))

        // 6. 重启与退出悬浮窗及像素宠物（复用自定义行视图以保证左侧图标与上方完全对齐）
        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.restart"),
            icon: PetMenuIconFactory.menuSymbolImage("arrow.clockwise"),
            isChecked: false,
            shortcutKey: nil,
            action: #selector(handlePetRestartTap)
        ))

        menu.addItem(makePetMenuRowItem(
            title: L("overlay.menu.quit"),
            icon: PetMenuIconFactory.menuSymbolImage("power"),
            isChecked: false,
            shortcutKey: nil,
            action: #selector(handlePetQuitTap)
        ))

        return menu
    }

    /// 构造统一的像素桌宠右键菜单行（左侧图标 14pt 左对齐，右侧绿色对勾徽章/键帽 14pt 右对齐）
    /// - Parameters:
    ///   - title: 菜单项标题
    ///   - icon: 可选左侧图标（16×16 模板 SF Symbol 或迷你像素头像）
    ///   - isChecked: 是否在右侧展示绿色圆形对勾徽章
    ///   - shortcutKey: 可选关联全局快捷键动作键
    ///   - action: 点击后触发的控制器动作
    ///   - representedObject: 可选挂载到 NSMenuItem 的数据对象
    ///   - iconSize: 左侧图标槽尺寸（默认 16×16）
    ///   - rowHeight: 菜单行高度（默认 22pt）
    ///   - minWidth: 菜单行最小宽度（pt）
    /// - Returns: 配置好自定义视图的 NSMenuItem（统一保持 state = .off，防止触发 AppKit 左侧状态列留白）
    private func makePetMenuRowItem(
        title: String,
        icon: NSImage?,
        isChecked: Bool,
        shortcutKey: ShortcutActionKey?,
        action: Selector,
        representedObject: Any? = nil,
        iconSize: NSSize = NSSize(width: 16.0, height: 16.0),
        rowHeight: CGFloat = PetShortcutMenuItemView.defaultRowHeight,
        minWidth: CGFloat = 180.0
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = representedObject
        // 勾选态完全由右侧绿色圆形对勾徽章呈现，此处保持 .off 避免 AppKit 强制为原生子菜单项留出左侧状态列
        item.state = .off
        item.view = PetShortcutMenuItemView(
            title: title,
            icon: icon,
            isChecked: isChecked,
            shortcutBinding: shortcutKey.flatMap { overlayShortcuts.binding(for: $0) },
            iconSize: iconSize,
            rowHeight: rowHeight,
            minWidth: minWidth
        )
        return item
    }

    /// 响应像素宠物右键菜单「重启」：先保存未落盘状态，再以相同参数启动磁盘上的最新可执行文件并退出当前进程
    @objc func handlePetRestartTap() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        StatusBubblePresenter.shared.hide(animated: false)

        // 确保待保存的不透明度与当前窗口状态在新进程启动前已落盘
        if settingsSaveTimer != nil {
            settingsSaveTimer?.invalidate()
            settingsSaveTimer = nil
            updateConfigValues(["overlayOpacity": Double(overlayOpacity)])
        }
        saveWindowState()

        let executableURL = Bundle.main.executableURL
            ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0) }
        guard let targetURL = executableURL,
              FileManager.default.isExecutableFile(atPath: targetURL.path) else {
            showToast(L("overlay.toast.restartNoBinary"), showPermissionAction: false)
            return
        }

        let appArgs = [
            "--data-dir", dataDir.path,
            "--plugin-root", pluginRoot.path,
            "--node-bin", nodeBin,
        ]
        let bundleURL = Bundle.main.bundleURL
        let openURL = URL(fileURLWithPath: "/usr/bin/open")
        let useLaunchServices = bundleURL.pathExtension.lowercased() == "app"
            && FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("Contents/Info.plist").path)
            && FileManager.default.isExecutableFile(atPath: openURL.path)

        let proc = Process()
        if useLaunchServices {
            // 通过 LaunchServices 独立重启 .app，摆脱上游宿主（如 IDE/终端）遗留的 TCC Responsible Process 绑定
            proc.executableURL = openURL
            proc.arguments = ["-g", "-n", "-a", bundleURL.path, "--args"] + appArgs
        } else {
            proc.executableURL = targetURL
            proc.arguments = appArgs
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            // 释放全局快捷键并退出旧实例；新进程会在 writePidFile() 中写入新 PID，旧进程仅清理自身 PID 文件
            hotkeyManager?.unregisterAll()
            NSApp.terminate(nil)
        } catch {
            showToast(L("overlay.toast.restartFailed", ["error": error.localizedDescription]), showPermissionAction: false)
        }
    }

    /// 响应像素宠物右键菜单「退出」：等菜单关闭后在宠物上方弹出确认气泡，确认后写入 overlayEnabled = false 并退出
    @objc func handlePetQuitTap() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let anchor = self.activePetButton, anchor.window?.isVisible == true else {
                self.performCloseOverlay()
                return
            }
            ConfirmBubblePresenter.shared.show(
                message: L("overlay.confirm.quit"),
                anchor: anchor,
                topInset: anchor.tooltipTopInsetProvider?() ?? OverlayScale.s(30.0),
                onConfirm: { [weak self] in
                    self?.performCloseOverlay()
                }
            )
        }
    }

    /// 响应右键菜单切换桌宠物种，持久化保存并自动清理不兼容的手动预览姿态
    /// - Parameter sender: 被点击的物种菜单项
    @objc func handleSelectMascot(_ sender: NSMenuItem) {
        guard let rawKind = sender.representedObject as? String,
              let nextKind = MascotKind(rawValue: rawKind) else {
            return
        }
        windowState.mascotKind = nextKind.rawValue
        if let preview = manualPetPose, !ClawdPoseCatalog.supports(poseKey: preview, for: nextKind) {
            manualPetPose = nil
        }
        saveWindowState()
        lastDataSignature = ""
        rebuildUI()
    }

    /// 响应顶部胶囊 Tab 切换（APP / CLI / IDE），自动展示所选端最新一条会话
    /// - Parameter tab: 目标客户端 Tab
    func handleSelectClientTab(_ tab: ClientFilterTab) {
        guard enabledClientTabs.contains(tab) else { return }
        ConfirmBubblePresenter.shared.hide()
        let exitedOptimize = showingOptimize
        if showingOptimize {
            setShowingOptimize(false)
        }
        let clearedUnread = (unreadTabs.remove(tab) != nil)
        if activeClientTab == tab && selectedConversationId == nil && !exitedOptimize {
            if clearedUnread {
                lastDataSignature = ""
                refreshData(forceRender: true)
            }
            return
        }
        activeClientTab = tab
        selectedConversationId = nil
        lastDataSignature = ""
        refreshData(forceRender: true, preserveCurrentViewing: false, animatedResize: exitedOptimize)
    }

    /// 响应右键菜单切换或清除手动预览姿态
    /// - Parameter sender: 被点击的菜单项
    @objc func handleSelectPetPose(_ sender: NSMenuItem) {
        if let poseKey = sender.representedObject as? String, !poseKey.isEmpty {
            manualPetPose = poseKey
        } else {
            manualPetPose = nil
        }
        rebuildPetUI()
    }

    /// 响应右键菜单切换界面语言（跟随系统或 8 种内置语种）
    /// - Parameter sender: 被点击的语言菜单项
    @objc func handleSelectLanguage(_ sender: NSMenuItem) {
        guard let rawLang = sender.representedObject as? String, !rawLang.isEmpty else {
            return
        }
        applySelectedLanguage(rawLang)
    }

    /// 统一应用用户选择的界面语言：热切换 I18n、落盘 config.json 并实时重绘悬浮窗、桌宠与用量栏
    /// - Parameter rawLang: "auto" 或 8 种标准语言代码
    func applySelectedLanguage(_ rawLang: String) {
        I18n.shared.setLanguage(rawLang)
        currentLanguage = I18n.shared.configuredLanguage
        updateConfigValues(["language": currentLanguage])
        lastDataSignature = ""
        lastDisplayedResetKey = ""
        rebuildUI()
        applyUsageFooterState()
    }

    /// 在顶部常驻状态提示栏展示临时反馈文案，超时后恢复常驻状态提示（可选延迟到外层过渡动画一起重建界面）
    /// - Parameters:
    ///   - message: 提示文案
    ///   - targetItemId: 保留兼容参数（统一展示在顶部常驻提示栏）
    ///   - showPermissionAction: 是否附带「去授权」按钮
    ///   - renderImmediately: 是否立即同步重建 UI（false 用于合并到紧随其后的尺寸过渡动画，避免打断动画）
    func showToast(
        _ message: String,
        targetItemId: String? = nil,
        showPermissionAction: Bool,
        renderImmediately: Bool = true
    ) {
        toastTimer?.invalidate()
        toastMessage = message
        toastTargetItemId = targetItemId
        toastShowPermissionAction = showPermissionAction
        lastDataSignature = ""
        if renderImmediately {
            rebuildUI()
        }

        let duration: TimeInterval = showPermissionAction ? 5.0 : 2.2
        toastTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.toastMessage = nil
            self.toastTargetItemId = nil
            self.toastShowPermissionAction = false
            self.lastDataSignature = ""
            self.rebuildUI()
        }
    }

    /// 触发系统辅助功能权限引导并打开系统设置，同时在 Finder 中定位当前运行的悬浮窗应用便于勾选
    @objc func handleOpenAccessibilityGuide() {
        _ = InputInjector.isAccessibilityTrusted(prompt: true)
        InputInjector.openAccessibilitySettings()
        let appBundleURL = Bundle.main.bundleURL
        if FileManager.default.fileExists(atPath: appBundleURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([appBundleURL])
        }
        showToast(L("overlay.toast.accessibilityGuide"), showPermissionAction: false)
    }

    /// 应用启动完成后执行一次后台插件版本检查：仅当非软链接且已安装版本低于内置版本时自动原子更新
    func autoUpdatePluginOnLaunchIfNeeded() {
        guard !hasAttemptedAutoPluginUpdate else { return }
        hasAttemptedAutoPluginUpdate = true
        guard pluginInstallStatus.needsUpdate, !isInstallingPlugin else { return }
        performPluginInstallOrUpdate(isUpdate: true, isAutomatic: true)
    }

    /// 异步将 .app 内置离线插件包一键安装到 Antigravity 全局插件目录（~/.gemini/config/plugins/next-prompt）
    @objc func handleInstallPluginTap() {
        performPluginInstallOrUpdate(isUpdate: false, isAutomatic: false)
    }

    /// 异步将 .app 内置离线插件包一键更新/覆盖同步到 Antigravity 全局插件目录
    @objc func handleUpdatePluginTap() {
        performPluginInstallOrUpdate(isUpdate: true, isAutomatic: false)
    }

    /// 统一执行内置离线插件包的后台原子安装或更新，避免启动自动更新与手动点击并发写同一目录
    /// - Parameters:
    ///   - isUpdate: true 表示更新已有插件，false 表示首次安装
    ///   - isAutomatic: true 表示启动时自动触发（失败静默降级保留手动更新按钮，不弹打扰性报错）
    private func performPluginInstallOrUpdate(isUpdate: Bool, isAutomatic: Bool) {
        guard !isInstallingPlugin else { return }
        if !isAutomatic {
            ConfirmBubblePresenter.shared.hide()
        }
        isInstallingPlugin = true
        lastDataSignature = ""
        refreshData(forceRender: true)

        let targetDataDir = dataDir
        let preferredNode = nodeBin
        DispatchQueue.global(qos: isAutomatic ? .utility : .userInitiated).async { [weak self] in
            let result = PluginInstaller.installEmbeddedPlugin(
                preferredNodeBin: preferredNode,
                dataDir: targetDataDir
            )
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isInstallingPlugin = false
                self.pluginInstallStatus = PluginInstaller.inspect()
                self.lastDataSignature = ""
                self.refreshData(forceRender: true)

                switch result {
                case .success(let info):
                    if let firstWarn = info.warnings.first {
                        let toastKey: String
                        if isUpdate {
                            toastKey = isAutomatic ? "overlay.toast.pluginAutoUpdatedWarn" : "overlay.toast.pluginUpdatedWarn"
                        } else {
                            toastKey = "overlay.toast.pluginInstalledWarn"
                        }
                        self.showToast(L(toastKey, ["ver": info.version, "warn": firstWarn]), showPermissionAction: false)
                        if self.showingSettings {
                            self.showSettingsInlineToast(L("overlay.toast.pluginInstalledInlineWarn", ["warn": firstWarn]), isWarning: true)
                        }
                    } else if isUpdate {
                        let toastKey = isAutomatic ? "overlay.toast.pluginAutoUpdated" : "overlay.toast.pluginUpdated"
                        self.showToast(L(toastKey, ["ver": info.version]), showPermissionAction: false)
                        if self.showingSettings {
                            self.showSettingsInlineToast(L("overlay.toast.pluginUpdatedInline", ["ver": info.version]), isWarning: false)
                        }
                    } else {
                        self.showToast(L("overlay.toast.pluginInstalled", ["ver": info.version]), showPermissionAction: false)
                        if self.showingSettings {
                            self.showSettingsInlineToast(L("overlay.toast.pluginInstalledInline", ["ver": info.version]), isWarning: false)
                        }
                    }
                case .failure(let err):
                    // 启动自动更新失败时静默降级，保留设置页手动更新按钮供用户重试并查看错误
                    guard !isAutomatic else { return }
                    let msg = err.localizedDescription
                    self.showToast(msg, showPermissionAction: false)
                    if self.showingSettings {
                        self.showSettingsInlineToast(msg, isWarning: true)
                    }
                }
            }
        }
    }

    /// 异步调用插件后台脚本强制重新生成当前会话建议
    @objc func handleRegenerateTap() {
        triggerRegenerate(conversationId: currentThread?.conversationId ?? "")
    }

    /// 点击失败会话标题行右侧的刷新按钮，在后台强制重新生成该行对应会话的建议（不抢切当前正在查看的会话）
    /// - Parameter sender: 携带目标 conversationId 的按钮
    @objc func handleRegenerateHistoryTap(_ sender: NSButton) {
        let cid = sender.identifier?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetCid = cid.isEmpty ? (currentThread?.conversationId ?? "") : cid
        guard !targetCid.isEmpty else {
            showToast(L("overlay.toast.noRegenerateTarget"), showPermissionAction: false)
            return
        }
        triggerRegenerate(conversationId: targetCid)
    }

    /// 对指定会话 ID 派生后台脚本强制重新预测下一步建议
    /// - Parameter cid: 目标会话 UUID
    private func triggerRegenerate(conversationId cid: String) {
        ConfirmBubblePresenter.shared.hide()
        let cliScript = pluginRoot.appendingPathComponent("src").appendingPathComponent("cli.mjs")
        let fallbackHookScript = pluginRoot.appendingPathComponent("src").appendingPathComponent("hook.mjs")
        let targetScript = FileManager.default.fileExists(atPath: cliScript.path) ? cliScript : fallbackHookScript
        guard FileManager.default.fileExists(atPath: targetScript.path) else {
            showToast(L("overlay.toast.workerNotFound"), showPermissionAction: false)
            return
        }
        guard !cid.isEmpty else {
            showToast(L("overlay.toast.noRegenerateTarget"), showPermissionAction: false)
            return
        }

        unactedConversationIds.remove(cid)
        // 先在界面上给出即时反馈
        showToast(L("overlay.toast.regenerateTriggered"), showPermissionAction: false)

        DispatchQueue.global(qos: .utility).async { [nodeBin, targetScript, dataDir, cid] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodeBin)
            proc.arguments = [targetScript.path, "suggest", cid, "--force", "--data-dir", dataDir.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.showToast(L("overlay.toast.regenerateFailed"), showPermissionAction: false)
                }
            }
        }
    }

    /// 一键暂停或恢复后台自动预测，并原子写回 config.json 与右侧辅助栏保持同步
    @objc func handleTogglePause() {
        ConfirmBubblePresenter.shared.hide()
        autoPredictEnabled.toggle()
        updateConfigFlag(key: "enabled", value: autoPredictEnabled)
        showToast(
            autoPredictEnabled ? L("overlay.toast.autoResumed") : L("overlay.toast.autoPaused"),
            showPermissionAction: false
        )
    }

    /// 切换精简模式（仅显示 1 条卡片）与完整模式（完整工具栏 + 最多 3 条）并持久化，附带平滑缩放淡入淡出过渡动画
    @objc func handleToggleCompactMode() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        if showingSettings {
            stopShortcutRecording()
            showingSettings = false
            preSettingsHorizontalOrigin = nil
        }
        if showingOptimize {
            setShowingOptimize(false)
        }
        windowState.compactMode.toggle()
        saveWindowState()
        lastDataSignature = ""
        let targetHeight = windowState.compactMode ? compactExpandedHeight : activeExpandedHeight
        animateExpandedResize(to: NSSize(
            width: activeExpandedWidth + shadowInset * 2,
            height: targetHeight + shadowInset * 2
        ))
    }

    /// 切换横向布局（左侧竖向 Tab + 横排卡片 + 底部单行双池额度）与竖向布局并持久化
    /// 若当前处于精简模式或设置页，自动退出对应视图以立即呈现目标主界面布局
    @objc func handleToggleHorizontalLayout() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        if showingSettings {
            stopShortcutRecording()
            showingSettings = false
            preSettingsHorizontalOrigin = nil
        }
        windowState.horizontalLayout.toggle()
        if windowState.compactMode {
            windowState.compactMode = false
        }
        saveWindowState()
        lastDataSignature = ""
        animateExpandedResize(to: NSSize(
            width: activeExpandedWidth + shadowInset * 2,
            height: activeExpandedHeight + shadowInset * 2
        ))
    }

    /// 锚定右下角（或显式目标原点）执行展开悬浮窗尺寸切换的三阶段淡出-无约束缩放-重建淡入动画（已吸附宠物同步跟随）
    /// - Parameters:
    ///   - targetSize: 目标窗口总尺寸（含四周透明阴影边距）
    ///   - targetOrigin: 可选显式目标原点（用于从竖向设置页返回横向布局时复原进入前坐标；为 nil 时默认锚定右下角）
    func animateExpandedResize(to targetSize: NSSize, targetOrigin: NSPoint? = nil) {
        transitionGeneration += 1
        let gen = transitionGeneration

        // 不可见、已折叠或系统开启「减少动态效果」时直接无动画切换，确保内容透明度归位
        guard !windowState.collapsed,
              shouldShowOverlay,
              panel.isVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            isAnimatingExpandedResize = false
            deferredRefreshAfterResizeAnimation = false
            if let explicitOrigin = targetOrigin {
                let clamped = clampFrameToVisibleScreen(
                    NSRect(origin: explicitOrigin, size: targetSize),
                    topClearance: dockedPetTopClearance
                )
                panel.setFrame(clamped, display: false, animate: false)
            }
            rootContainer.alphaValue = 1.0
            rebuildUI()
            return
        }

        isAnimatingExpandedResize = true
        deferredRefreshAfterResizeAnimation = false

        let currentFrame = panel.frame
        var nextFrame = currentFrame
        let oldRight = nextFrame.maxX
        let oldBottom = nextFrame.minY
        nextFrame.size = targetSize
        if let explicitOrigin = targetOrigin {
            nextFrame.origin = explicitOrigin
        } else {
            nextFrame.origin.x = oldRight - targetSize.width
            nextFrame.origin.y = oldBottom
        }
        let targetFrame = clampFrameToVisibleScreen(nextFrame, topClearance: dockedPetTopClearance)
        let frameDidChange = abs(currentFrame.origin.x - targetFrame.origin.x) >= 0.5
            || abs(currentFrame.origin.y - targetFrame.origin.y) >= 0.5
            || abs(currentFrame.width - targetFrame.width) >= 0.5
            || abs(currentFrame.height - targetFrame.height) >= 0.5

        /// 重建目标视图并以柔和淡入呈现，保证布局已在最终窗口尺寸下一次性落位
        let rebuildAndFadeIn: (Bool) -> Void = { [weak self] shouldRaisePet in
            guard let self = self, self.transitionGeneration == gen else { return }
            self.rebuildPetUI()
            self.rebuildExpandedWindowUI(resizeFrame: false)
            // 已按最新内存状态渲染完新视图，同步当前数据签名并清空阶段一/二积压的常规刷新标记，避免动画后下一次轮询重复重建
            self.lastDataSignature = self.currentRenderedDataSignature()
            self.deferredRefreshAfterResizeAnimation = false
            self.rootContainer.alphaValue = 0.0

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.11
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                self.rootContainer.animator().alphaValue = 1.0
            }, completionHandler: { [weak self] in
                guard let self = self, self.transitionGeneration == gen else { return }
                self.isAnimatingExpandedResize = false
                self.rootContainer.alphaValue = 1.0
                self.rootContainer.layoutSubtreeIfNeeded()
                self.shadowCardView.needsLayout = true
                self.borderOverlayView.needsDisplay = true
                if shouldRaisePet && self.shouldShowOverlay {
                    self.petPanel.orderFrontRegardless()
                }
                if self.deferredRefreshAfterResizeAnimation {
                    self.deferredRefreshAfterResizeAnimation = false
                    self.refreshData(forceRender: true)
                }
            })
        }

        rootContainer.wantsLayer = true
        // 阶段一：快速淡出旧布局，避免宽高变化瞬间文字被挤压闪烁
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.07
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            ctx.allowsImplicitAnimation = true
            rootContainer.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self = self, self.transitionGeneration == gen else { return }
            guard frameDidChange else {
                rebuildAndFadeIn(false)
                return
            }

            // 阶段二：先清空旧内容子视图解除 Auto Layout 最小尺寸约束，防止短窗变高窗时提前硬跳，再平滑过渡窗口尺寸与吸附桌宠
            self.clearGeminiUsageRefs()
            self.clearClaudeUsageRefs()
            for sub in self.rootContainer.subviews {
                sub.removeFromSuperview()
            }
            self.tabContentContainer = nil

            let dockedTargetOrigin: NSPoint? = self.windowState.petDockedToTop
                ? self.computeDockedPetOrigin(for: targetFrame)
                : nil
            if let docked = dockedTargetOrigin {
                self.windowState.collapsedX = Double(docked.x)
                self.windowState.collapsedY = Double(docked.y)
                self.saveWindowState()
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                self.panel.animator().setFrame(targetFrame, display: true)
                if let docked = dockedTargetOrigin {
                    let petFrame = NSRect(origin: docked, size: self.petPanel.frame.size)
                    self.petPanel.animator().setFrame(petFrame, display: true)
                }
            }, completionHandler: { [weak self] in
                guard let self = self, self.transitionGeneration == gen else { return }
                self.panel.setFrame(targetFrame, display: false, animate: false)
                rebuildAndFadeIn(dockedTargetOrigin != nil)
            })
        })
    }

    /// 手动刷新底部 Gemini 用量信息
    @objc func handleRefreshUsage() {
        refreshUsageQuota()
    }

    /// 异步拉取 usage-monitor 配额并在就地刷新底部用量栏（避免重绘整张卡片）
    func refreshUsageQuota() {
        guard UsageQuotaLoader.isAvailable, !isRefreshingUsage else { return }
        isRefreshingUsage = true
        applyUsageFooterState()

        UsageQuotaLoader.fetch(nodeBin: nodeBin) { [weak self] snapshot in
            guard let self = self else { return }
            self.isRefreshingUsage = false
            if let snapshot = snapshot {
                self.usageQuota = snapshot
            }
            self.applyUsageFooterState()
        }
    }

    /// 根据剩余百分比返回适配当前明暗主题的状态颜色（>=50% 绿 / 20–49% 橙 / <20% 红）
    /// - Parameters:
    ///   - pct: 剩余百分比（0..100）
    ///   - isDark: 是否为深色外观
    /// - Returns: 对应状态色
    private func quotaLevelColor(pct: Int, isDark: Bool) -> NSColor {
        if pct < 20 {
            return isDark
                ? NSColor(srgbRed: 248.0 / 255.0, green: 113.0 / 255.0, blue: 113.0 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0, alpha: 1.0)
        }
        if pct < 50 {
            return isDark
                ? NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0)
        }
        return isDark
            ? NSColor(srgbRed: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 5.0 / 255.0, green: 150.0 / 255.0, blue: 105.0 / 255.0, alpha: 1.0)
    }

    /// 渲染底部单行配额（状态圆点、5h / Week 着色百分比与周配额进度条）
    /// - Parameters:
    ///   - labelName: 缺省/不可用时展示的池名称（如 Gemini / Claude）
    ///   - h5Pct: 5 小时剩余百分比
    ///   - weeklyPct: 周配额剩余百分比
    ///   - hasSnapshot: 是否已有可用配额快照
    ///   - dot: 状态圆点视图
    ///   - label: 百分比文案视图
    ///   - sep: 进度条前分隔符
    ///   - track: 进度条底槽
    ///   - fill: 进度条填充视图
    ///   - fillWidth: 进度条宽度约束
    ///   - isDark: 是否深色外观
    ///   - secondary: 次级文字颜色
    ///   - baseFont: 基础字体
    ///   - pctFont: 百分比加粗字体
    ///   - trackWidth: 进度条总宽（pt）
    private func renderQuotaRow(
        labelName: String,
        h5Pct: Int?,
        weeklyPct: Int?,
        hasSnapshot: Bool,
        dot: NSView?,
        label: NSTextField?,
        sep: NSTextField?,
        track: NSView?,
        fill: NSView?,
        fillWidth: NSLayoutConstraint?,
        isDark: Bool,
        secondary: NSColor,
        baseFont: NSFont,
        pctFont: NSFont,
        trackWidth: CGFloat
    ) {
        guard let label = label, let dot = dot else { return }

        track?.layer?.backgroundColor = (isDark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
            : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.10)
        ).cgColor

        guard hasSnapshot else {
            label.stringValue = isRefreshingUsage ? L("overlay.quota.loading") : L("overlay.quota.unavailable")
            label.textColor = secondary
            dot.layer?.backgroundColor = secondary.withAlphaComponent(0.45).cgColor
            fillWidth?.constant = 0
            sep?.isHidden = true
            track?.isHidden = true
            return
        }

        let result = NSMutableAttributedString()
        var segments: [(prefix: String, pct: Int)] = []
        if let h5 = h5Pct {
            segments.append(("5h ", h5))
        }
        if let wk = weeklyPct {
            segments.append(("Week ", wk))
        }
        if segments.isEmpty {
            result.append(NSAttributedString(
                string: L("overlay.quota.noData"),
                attributes: [.font: baseFont, .foregroundColor: secondary]
            ))
        } else {
            for (idx, seg) in segments.enumerated() {
                if idx > 0 {
                    result.append(NSAttributedString(
                        string: " · ",
                        attributes: [.font: baseFont, .foregroundColor: secondary.withAlphaComponent(0.65)]
                    ))
                }
                result.append(NSAttributedString(
                    string: seg.prefix,
                    attributes: [.font: baseFont, .foregroundColor: secondary]
                ))
                // 使用与等宽数字完全同宽的 Figure Space（U+2007）前置补齐，确保 1/2/3 位百分比与分隔点、进度条严格对齐
                let pctDigits = String(seg.pct)
                let figurePad = String(repeating: "\u{2007}", count: max(0, 3 - pctDigits.count))
                result.append(NSAttributedString(
                    string: "\(figurePad)\(pctDigits)%",
                    attributes: [
                        .font: pctFont,
                        .foregroundColor: quotaLevelColor(pct: seg.pct, isDark: isDark),
                    ]
                ))
            }
        }
        label.attributedStringValue = result

        // 指示圆点与进度条均跟随本周剩余百分比变化（缺省时回退 5h 百分比）
        let barPct = weeklyPct ?? h5Pct
        if let pct = barPct {
            let clamped = max(0, min(100, pct))
            let levelColor = quotaLevelColor(pct: clamped, isDark: isDark)
            dot.layer?.backgroundColor = levelColor.cgColor
            fill?.layer?.backgroundColor = levelColor.cgColor
            fillWidth?.constant = trackWidth * CGFloat(clamped) / 100.0
            sep?.isHidden = false
            track?.isHidden = false
        } else {
            dot.layer?.backgroundColor = secondary.withAlphaComponent(0.45).cgColor
            fillWidth?.constant = 0
            sep?.isHidden = true
            track?.isHidden = true
        }
        _ = labelName
    }

    /// 将当前 Gemini 与 Claude 用量快照及刷新状态同步到底部双行状态栏视图
    func applyUsageFooterState() {
        guard let label = usageSummaryLabel,
              let timeLabel = usageTimeLabel,
              let refreshBtn = usageRefreshButton else {
            return
        }

        let isDark = OverviewTheme.isDark(label.effectiveAppearance)
        let secondary = OverviewTheme.secondaryText(label.effectiveAppearance)
        let baseFont = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .medium)
        let pctFont = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .semibold)
        let trackWidth: CGFloat = OverlayScale.s(46)

        renderQuotaRow(
            labelName: "Gemini",
            h5Pct: usageQuota?.gemini5hPct,
            weeklyPct: usageQuota?.geminiWeeklyPct,
            hasSnapshot: usageQuota != nil,
            dot: usageDotView,
            label: usageSummaryLabel,
            sep: usageProgressSeparator,
            track: usageProgressTrack,
            fill: usageProgressFill,
            fillWidth: usageProgressFillWidth,
            isDark: isDark,
            secondary: secondary,
            baseFont: baseFont,
            pctFont: pctFont,
            trackWidth: trackWidth
        )
        renderQuotaRow(
            labelName: "Claude",
            h5Pct: usageQuota?.claude5hPct,
            weeklyPct: usageQuota?.claudeWeeklyPct,
            hasSnapshot: usageQuota != nil,
            dot: claudeUsageDotView,
            label: claudeUsageSummaryLabel,
            sep: claudeUsageProgressSeparator,
            track: claudeUsageProgressTrack,
            fill: claudeUsageProgressFill,
            fillWidth: claudeUsageProgressFillWidth,
            isDark: isDark,
            secondary: secondary,
            baseFont: baseFont,
            pctFont: pctFont,
            trackWidth: trackWidth
        )

        let now = Date()
        let geminiReset = usageQuota?.geminiResetDisplay(now: now)
        let claudeReset = usageQuota?.claudeResetDisplay(now: now)
        let hasSnapshot = (usageQuota != nil)
        let geminiFull = (usageQuota?.gemini5hPct ?? 0) >= 100 && (usageQuota?.geminiWeeklyPct ?? 0) >= 100
        let claudeFull = (usageQuota?.claude5hPct ?? 0) >= 100 && (usageQuota?.claudeWeeklyPct ?? 0) >= 100
        applyResetLabel(
            timeLabel,
            tooltipContainer: usageRowContainer,
            display: geminiReset,
            hasSnapshot: hasSnapshot,
            isFullQuota: geminiFull,
            isDark: isDark,
            secondary: secondary
        )
        if let claudeTime = claudeUsageTimeLabel {
            applyResetLabel(
                claudeTime,
                tooltipContainer: claudeUsageRowContainer,
                display: claudeReset,
                hasSnapshot: hasSnapshot,
                isFullQuota: claudeFull,
                isDark: isDark,
                secondary: secondary
            )
        }
        lastDisplayedResetKey = "\(geminiReset?.cacheKey ?? "")||\(claudeReset?.cacheKey ?? "")"
        refreshBtn.isInteractive = !isRefreshingUsage
        refreshBtn.isSpinning = isRefreshingUsage
    }

    /// 同步单个配额行的重置倒计时短文本、整行悬停完整说明与颜色（无重置时间戳时按快照状态显示占位符）
    /// - Parameters:
    ///   - label: 目标时间文本标签
    ///   - tooltipContainer: 承载整行悬停提示的容器视图
    ///   - display: 计算后的重置展示数据
    ///   - hasSnapshot: 是否已有可用配额快照（无快照时保持留空）
    ///   - isFullQuota: 当前池 5h 与周配额是否均处于满额（100%）
    ///   - isDark: 是否深色外观
    ///   - secondary: 次级中性色
    private func applyResetLabel(
        _ label: NSTextField,
        tooltipContainer: HoverTooltipContainerView?,
        display: QuotaResetDisplay?,
        hasSnapshot: Bool,
        isFullQuota: Bool,
        isDark: Bool,
        secondary: NSColor
    ) {
        if let resetDisplay = display {
            label.stringValue = resetDisplay.shortText
            tooltipContainer?.tooltipText = resetDisplay.tooltipText
            label.textColor = resetDisplay.isWeeklyExhausted
                ? quotaLevelColor(pct: 0, isDark: isDark)
                : secondary.withAlphaComponent(0.68)
        } else if hasSnapshot {
            label.stringValue = "--"
            tooltipContainer?.tooltipText = isFullQuota ? L("overlay.quota.fullNoCountdown") : L("overlay.quota.noCountdown")
            label.textColor = secondary.withAlphaComponent(0.55)
        } else {
            label.stringValue = ""
            tooltipContainer?.tooltipText = ""
            label.textColor = secondary.withAlphaComponent(0.68)
        }
    }

    /// 工具栏循环切换外观模式：跟随系统 -> 明亮 -> 暗黑 -> 跟随系统
    @objc func handleCycleAppearanceMode() {
        ConfirmBubblePresenter.shared.hide()
        let next = OverlayAppearanceMode.from(windowState.appearanceMode).next
        windowState.appearanceMode = next.rawValue
        saveWindowState()
        applyAppearanceMode(rebuild: true)
    }

    /// 右键菜单直接选择指定外观模式并持久化
    /// - Parameter sender: 被点击的菜单项
    @objc func handleSelectAppearanceMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = OverlayAppearanceMode(rawValue: raw) else {
            return
        }
        windowState.appearanceMode = mode.rawValue
        saveWindowState()
        applyAppearanceMode(rebuild: true)
    }

    /// 切换悬浮窗位置锁定（锁定后禁止拖动顶栏、用量区与 Option+左键整窗拖动）
    @objc func handleTogglePositionLock() {
        ConfirmBubblePresenter.shared.hide()
        windowState.positionLocked.toggle()
        saveWindowState()
        lastDataSignature = ""
        rebuildUI()
        showToast(
            windowState.positionLocked ? L("overlay.toast.posLocked") : L("overlay.toast.posUnlocked"),
            showPermissionAction: false
        )
    }

    /// 切换「仅在 Antigravity 前台显示」与「全局置顶常驻」
    @objc func handleToggleAlwaysVisible() {
        ConfirmBubblePresenter.shared.hide()
        windowState.alwaysVisible.toggle()
        // 取消置顶之前的可见性缓存可能已过期，先校准再决定是否展示。
        if !windowState.alwaysVisible {
            isAntigravityVisibleOnScreen = checkIsAntigravityVisibleOnScreen()
        }
        saveWindowState()
        lastDataSignature = ""
        rebuildUI()
        updateVisibilityForFrontmostApp()
    }

    /// 折叠为最小化小怪兽
    @objc func handleCollapseTap() {
        toggleCollapsed()
    }

    /// 切换展开与最小化状态（带平滑过渡动画）
    func toggleCollapsed() {
        setCollapsed(!windowState.collapsed, animated: true)
    }

    /// 以平滑浮起/下沉淡入淡出动画控制独立建议小窗口的显示与隐藏（常驻小怪兽始终保留在自己位置）
    /// - Parameters:
    ///   - targetCollapsed: true 表示隐藏建议小窗口，false 表示显示建议小窗口
    ///   - animated: 是否播放过渡动画
    func setCollapsed(_ targetCollapsed: Bool, animated: Bool) {
        if targetCollapsed {
            stopShortcutRecording()
        }
        FloatingTooltipPresenter.shared.hide()
        ConfirmBubblePresenter.shared.hide()

        if !animated {
            isAnimatingExpandedResize = false
            deferredRefreshAfterResizeAnimation = false
            transitionGeneration += 1
            windowState.collapsed = targetCollapsed
            saveWindowState()
            lastDataSignature = ""
            panel.alphaValue = 1.0
            rebuildUI()
            return
        }

        isAnimatingExpandedResize = false
        deferredRefreshAfterResizeAnimation = false
        transitionGeneration += 1
        let gen = transitionGeneration

        if !targetCollapsed {
            // 显示建议小窗口：先在独立保存位置略微偏下 10pt 透明落位，再 0.24s easeOut 向上浮起淡入
            windowState.collapsed = false
            saveWindowState()
            lastDataSignature = ""
            rebuildPetUI()
            rebuildExpandedWindowUI()

            let finalFrame = panel.frame
            let startFrame = NSRect(
                x: finalFrame.origin.x,
                y: finalFrame.origin.y - 10,
                width: finalFrame.width,
                height: finalFrame.height
            )
            panel.setFrame(startFrame, display: true, animate: false)
            panel.alphaValue = 0
            if shouldShowOverlay {
                panel.orderFrontRegardless()
                if windowState.petDockedToTop {
                    syncDockedPetPosition(animated: false, persist: false)
                }
            }

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(finalFrame, display: true)
                panel.animator().alphaValue = 1.0
            }
            return
        }

        // 隐藏建议小窗口：0.18s easeIn 轻沉淡出后隐藏，并还原展开锚点（常驻小怪兽不受影响）
        let anchorFrame = panel.frame
        let sinkFrame = NSRect(
            x: anchorFrame.origin.x,
            y: anchorFrame.origin.y - 8,
            width: anchorFrame.width,
            height: anchorFrame.height
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(sinkFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.transitionGeneration == gen else { return }
            self.windowState.collapsed = true
            self.saveWindowState()
            self.lastDataSignature = ""
            self.panel.orderOut(nil)
            self.panel.setFrame(anchorFrame, display: false, animate: false)
            self.panel.alphaValue = 1.0
            self.rebuildPetUI()
        })
    }

    /// 点击关闭按钮时弹出二次确认气泡，防止误关悬浮窗；再次点击关闭按钮可收起气泡
    /// - Parameter sender: 触发事件的关闭按钮
    @objc func handleCloseTap(_ sender: Any?) {
        stopShortcutRecording()
        guard let anchor = sender as? NSView else {
            performCloseOverlay()
            return
        }
        if ConfirmBubblePresenter.shared.isVisible(for: anchor) {
            ConfirmBubblePresenter.shared.hide()
            return
        }
        ConfirmBubblePresenter.shared.show(
            message: L("overlay.confirm.quit"),
            anchor: anchor,
            onConfirm: { [weak self] in
                self?.performCloseOverlay()
            }
        )
    }

    /// 实际执行关闭悬浮窗并同步更新 config.json 中的 overlayEnabled = false，防止下一轮 Hook 自动拉起
    func performCloseOverlay() {
        updateConfigFlag(key: "overlayEnabled", value: false)
        NSApp.terminate(nil)
    }

    /// 原子更新 config.json 中的单个布尔开关字段（保留其他所有配置项并同步 mtime）
    /// - Parameters:
    ///   - key: 配置字段名（如 enabled、overlayEnabled）
    ///   - value: 布尔开关值
    func updateConfigFlag(key: String, value: Bool) {
        updateConfigValues([key: value])
    }
}
