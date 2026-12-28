import Cocoa
import Foundation

// MARK: - 数据轮询与历史索引管理

extension OverlayController {
    /// 定时轮询：检查配置开关、权限状态变化及建议文件更新
    func tickPoll() {
        checkConfigForShutdown()
        refreshAntigravityVisibility()
        ensurePanelsOnVisibleScreen(animated: true)

        let trusted = InputInjector.isAccessibilityTrusted(prompt: false)
        let permissionChanged = (trusted != lastAccessibilityTrusted)
        if permissionChanged {
            lastAccessibilityTrusted = trusted
            if trusted {
                if hotkeyManager?.isRegistered != true {
                    hotkeyManager?.registerAll()
                }
                showToast(L("overlay.toast.accessibilityGranted"), showPermissionAction: false)
            }
        }
        let nextPluginStatus = PluginInstaller.inspect()
        let pluginStatusChanged = (nextPluginStatus != pluginInstallStatus)
        if pluginStatusChanged {
            pluginInstallStatus = nextPluginStatus
        }
        refreshData(forceRender: permissionChanged || pluginStatusChanged)
        syncFocusedAppConversationIfNeeded()

        // 按分钟就地刷新底部配额重置倒计时与悬停提示（仅在文案变化时更新视图）
        if let quota = usageQuota {
            let now = Date()
            let gKey = quota.geminiResetDisplay(now: now)?.cacheKey ?? ""
            let cKey = quota.claudeResetDisplay(now: now)?.cacheKey ?? ""
            let nextKey = "\(gKey)||\(cKey)"
            if nextKey != lastDisplayedResetKey {
                applyUsageFooterState()
            }
        }
    }

    /// 检查数据目录存活、PID 归属与 config.json 中 overlayEnabled 状态；目录消失、已被新实例接管或被关闭时优雅退出
    func checkConfigForShutdown() {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: dataDir.path, isDirectory: &isDir) || !isDir.boolValue {
            NSApp.terminate(nil)
            return
        }
        let pidURL = dataDir.appendingPathComponent("overlay.pid")
        if let pidText = try? String(contentsOf: pidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let recordedPid = Int32(pidText),
           recordedPid > 1,
           recordedPid != ProcessInfo.processInfo.processIdentifier {
            NSApp.terminate(nil)
            return
        }

        let cfgURL = dataDir.appendingPathComponent("config.json")
        guard let attrs = try? fm.attributesOfItem(atPath: cfgURL.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return
        }
        if let prev = lastConfigMtime, prev == mtime {
            return
        }
        lastConfigMtime = mtime
        guard let data = try? Data(contentsOf: cfgURL),
              let cfg = try? JSONDecoder().decode(PluginConfig.self, from: data) else {
            return
        }
        let isUiReady = (panel != nil && petPanel != nil)
        let nextLang = I18n.normalizeLanguageSetting(cfg.language) ?? "auto"
        let localeChanged = I18n.shared.setLanguage(nextLang)
        currentLanguage = I18n.shared.configuredLanguage
        if localeChanged {
            lastDataSignature = ""
            lastDisplayedResetKey = ""
            if isUiReady {
                rebuildUI()
                applyUsageFooterState()
            }
        }
        if let model = cfg.model, !model.isEmpty {
            currentModel = model
        }
        if let rawMinutes = cfg.quotaRefreshMinutes {
            let clamped = max(1, min(60, rawMinutes))
            if clamped != quotaRefreshMinutes {
                quotaRefreshMinutes = clamped
                if isUiReady {
                    rescheduleUsageTimer()
                    applyUsageFooterState()
                }
            }
        }
        if let rawOpacity = cfg.overlayOpacity {
            let clamped = max(0.3, min(1.0, CGFloat(rawOpacity)))
            if abs(clamped - overlayOpacity) > 0.001 {
                overlayOpacity = clamped
                surfaceTintView?.surfaceOpacity = clamped
            }
        }
        if let rawScale = cfg.overlayScale {
            let snapped = CGFloat(OverlayScale.normalized(rawScale))
            if abs(snapped - overlayScale) > 0.001 {
                overlayScale = snapped
                OverlayScale.current = snapped
                if isUiReady {
                    applyOverlayScale(Double(snapped), persist: false)
                }
            }
        }
        if let glass = cfg.overlayGlassEnabled, glass != overlayGlassEnabled {
            overlayGlassEnabled = glass
            effectView?.isHidden = !glass
        }
        if let syncConv = cfg.overlaySyncFocusedConversation, syncConv != overlaySyncFocusedConversation {
            overlaySyncFocusedConversation = syncConv
            if syncConv {
                lastObservedAppWindowTitle = nil
            }
        }
        let nextShortcuts = OverlayShortcutConfig.from(rawMap: cfg.overlayShortcuts)
        if nextShortcuts != overlayShortcuts {
            overlayShortcuts = nextShortcuts
            OverlayShortcutConfig.current = nextShortcuts
            hotkeyManager?.updateShortcuts(nextShortcuts)
            lastDataSignature = ""
            if isUiReady {
                if showingSettings {
                    // 非录制状态下同步刷新设置页中展示的快捷键徽章
                    if recordingShortcutKey == nil {
                        buildSettingsUI()
                    }
                } else {
                    rebuildUI()
                }
            }
        }
        if let enabled = cfg.enabled, enabled != autoPredictEnabled {
            autoPredictEnabled = enabled
            lastDataSignature = ""
            if isUiReady {
                rebuildUI()
            }
        }
        if cfg.overlayEnabled == false {
            NSApp.terminate(nil)
        }
    }

    /// 读取当前 Antigravity 桌面端主窗口标题（优先通过 AX 获取聚焦窗口标题，回退到 CGWindowList）
    /// - Returns: 非空窗口标题字符串；未找到或无权限读取时返回 nil
    private func readAntigravityFocusedWindowTitle() -> String? {
        guard let desktopApp = findRunningAntigravityApp() else {
            return nil
        }
        let desktopPid = desktopApp.processIdentifier

        // 1. 优先通过辅助功能读取真正处于聚焦状态的窗口标题（多窗口场景最准确）
        if InputInjector.isAccessibilityTrusted(prompt: false) {
            let axApp = AXUIElementCreateApplication(desktopPid)
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
               let rawWin = focusedRef,
               CFGetTypeID(rawWin) == AXUIElementGetTypeID() {
                let focusedWin = rawWin as! AXUIElement
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(focusedWin, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty {
                    return title
                }
            }
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let wins = winsRef as? [AXUIElement] {
                for win in wins {
                    var titleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                       let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !title.isEmpty {
                        return title
                    }
                }
            }
        }

        // 2. 回退读取 WindowServer 可见主窗口名称（layer == 0 且尺寸达标）
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for item in list {
            let ownerPid = item[kCGWindowOwnerPID as String] as? pid_t ?? -1
            guard ownerPid == desktopPid else { continue }
            let layer = item[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            guard let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 300,
                  cgRect.height >= 200 else {
                continue
            }
            if let name = (item[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
        }
        return nil
    }

    /// 规范化标题末尾的省略号与空白，便于匹配被截断的长窗口标题
    /// - Parameter raw: 原始标题片段
    /// - Returns: 去除末尾省略号和首尾空白后的字符串
    private func stripTrailingEllipsis(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("...") || s.hasSuffix("…") {
            if s.hasSuffix("...") {
                s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                s = String(s.dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    /// 将 Antigravity 主窗口标题匹配到 index.json 中已知的桌面端会话 ID
    /// - Parameter windowTitle: Antigravity 主窗口标题
    /// - Returns: 命中的会话 ID；未命中返回 nil
    private func matchDesktopConversationId(forWindowTitle windowTitle: String) -> String? {
        let rawTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty else { return nil }

        // 剥离末尾 " - <项目名> ..." 后缀，保留原始串与剥离串双重候选
        let strippedTitle: String
        if let sepRange = rawTitle.range(of: " - ", options: .backwards) {
            let head = String(rawTitle[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            strippedTitle = head.isEmpty ? rawTitle : head
        } else {
            strippedTitle = rawTitle
        }
        let cleanPrefix = stripTrailingEllipsis(strippedTitle)

        let desktopSummaries = allHistorySummaries.filter { ClientFilterTab.fromClient($0.client) == .app }
        guard !desktopSummaries.isEmpty else { return nil }

        // 1. 精确匹配（allHistorySummaries 已按 updatedAt 降序，首条即最新）
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty else { continue }
            if strippedTitle == cand || rawTitle == cand {
                return item.conversationId
            }
        }

        // 2. 窗口标题以完整会话标题开头（取最长标题防短前缀误匹配）
        var bestFullMatch: (id: String, length: Int)? = nil
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty, rawTitle.hasPrefix(cand) else { continue }
            let tail = rawTitle.dropFirst(cand.count)
            let validBoundary = tail.isEmpty || tail.hasPrefix(" - ") || tail.hasPrefix(" ") || tail.hasPrefix("…") || tail.hasPrefix("...")
            guard validBoundary else { continue }
            if bestFullMatch == nil || cand.count > bestFullMatch!.length {
                bestFullMatch = (item.conversationId, cand.count)
            }
        }
        if let match = bestFullMatch {
            return match.id
        }

        // 3. 长标题被窗口省略号截断时，用去省略号前缀反向匹配会话标题
        guard cleanPrefix.count >= 6 else { return nil }
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty, cand.hasPrefix(cleanPrefix) else { continue }
            return item.conversationId
        }
        return nil
    }

    /// 监控 Antigravity APP 聚焦窗口标题：标题实际变化时（或刚切回 APP 时强制对齐）自动同步浮窗显示的 APP 会话
    /// - Parameter force: 是否忽略标题缓存强制对齐一次（从其他应用切回 Antigravity 时传 true）
    func syncFocusedAppConversationIfNeeded(force: Bool = false) {
        guard overlaySyncFocusedConversation, isAntigravityActive, !showingSettings else { return }
        guard Date() >= suppressAppTitleSyncUntil else { return }
        guard let windowTitle = readAntigravityFocusedWindowTitle() else { return }
        guard force || windowTitle != lastObservedAppWindowTitle else { return }
        lastObservedAppWindowTitle = windowTitle

        guard let matchedCid = matchDesktopConversationId(forWindowTitle: windowTitle) else {
            return
        }
        let appIds = historyIds(for: .app)
        guard appIds.contains(matchedCid) else { return }

        let targetSelectedId: String? = (matchedCid == appIds.first) ? nil : matchedCid
        if activeClientTab == .app && selectedConversationId == targetSelectedId && currentThread?.conversationId == matchedCid {
            return
        }

        ConfirmBubblePresenter.shared.hide()
        toastTimer?.invalidate()
        toastTimer = nil
        toastMessage = nil
        toastTargetItemId = nil
        toastShowPermissionAction = false

        unreadTabs.remove(.app)
        activeClientTab = .app
        selectedConversationId = targetSelectedId
        lastDataSignature = ""
        refreshData(forceRender: true)
    }

    /// 返回当前展示会话在历史列表中的索引（0 表示最新会话）
    var currentHistoryIndex: Int {
        guard let selected = selectedConversationId,
              let idx = recentConversationIds.firstIndex(of: selected) else {
            return 0
        }
        return idx
    }

    /// 校验会话 ID 是否仅包含安全文件名字符，防止路径穿越
    /// - Parameter conversationId: 待校验的会话标识
    /// - Returns: 合法返回 true，包含路径分隔符或相对目录标记返回 false
    func isSafeConversationId(_ conversationId: String) -> Bool {
        guard !conversationId.isEmpty else { return false }
        return !conversationId.contains("/")
            && !conversationId.contains("\\")
            && !conversationId.contains("..")
    }

    /// 从索引文件提取全部存在的历史会话摘要列表（按更新时间降序，确保 index.latestConversationId 排在首位）
    /// - Parameter index: 解析后的索引文件对象
    /// - Returns: 有效历史会话摘要数组（新 -> 旧）
    func resolveHistorySummaries(from index: IndexFile?) -> [ConversationSummary] {
        guard let index = index else { return [] }
        let threadsDir = dataDir.appendingPathComponent("threads")
        var summaries: [ConversationSummary] = []
        var seen = Set<String>()

        if let convs = index.conversations {
            let sorted = convs.values.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.conversationId > rhs.conversationId
            }
            for item in sorted {
                let cid = item.conversationId
                guard isSafeConversationId(cid), !seen.contains(cid) else { continue }
                let threadPath = threadsDir.appendingPathComponent("\(cid).json").path
                guard FileManager.default.fileExists(atPath: threadPath) else { continue }
                summaries.append(item)
                seen.insert(cid)
            }
        }

        // 若 index.latestConversationId 存在且有效，将其提升至首位
        if let latest = index.latestConversationId,
           let idx = summaries.firstIndex(where: { $0.conversationId == latest }),
           idx > 0 {
            let item = summaries.remove(at: idx)
            summaries.insert(item, at: 0)
        }
        return summaries
    }

    /// 返回指定客户端 Tab 对应的会话 ID 列表（保持时间降序）
    /// - Parameter tab: 目标客户端 Tab
    /// - Returns: 过滤后的会话 ID 列表
    func historyIds(for tab: ClientFilterTab) -> [String] {
        allHistorySummaries
            .filter { ClientFilterTab.fromClient($0.client) == tab }
            .map { $0.conversationId }
    }

    /// 统计各个客户端 Tab 下的有效会话数量
    /// - Returns: 各 Tab 到数量的映射字典
    func clientTabCounts() -> [ClientFilterTab: Int] {
        var counts: [ClientFilterTab: Int] = [.app: 0, .cli: 0, .ide: 0]
        for item in allHistorySummaries {
            let tab = ClientFilterTab.fromClient(item.client)
            counts[tab, default: 0] += 1
        }
        return counts
    }

    /// 读取指定会话 ID 对应的本地状态文件
    /// - Parameter conversationId: 会话唯一标识
    /// - Returns: 解码后的会话状态，读取失败返回 nil
    func loadThreadState(conversationId: String) -> ThreadState? {
        guard isSafeConversationId(conversationId) else { return nil }
        let threadURL = dataDir.appendingPathComponent("threads").appendingPathComponent("\(conversationId).json")
        guard let data = try? Data(contentsOf: threadURL) else { return nil }
        return try? JSONDecoder().decode(ThreadState.self, from: data)
    }

    /// 读取最新索引与单会话建议文件，分离「后台最新状态监听」与「当前历史浏览会话」，仅在内容指纹变化时重绘 UI
    /// - Parameter forceRender: 是否强制重绘
    func refreshData(forceRender: Bool) {
        let indexURL = dataDir.appendingPathComponent("index.json")
        let indexData = try? Data(contentsOf: indexURL)
        let index = indexData.flatMap { try? JSONDecoder().decode(IndexFile.self, from: $0) }

        let summaries = resolveHistorySummaries(from: index)
        allHistorySummaries = summaries

        // 按端追踪最新会话指纹：首次启动仅建基线不误亮，后续任意端收到新 ready 建议即标记红点
        var currentTabKeys: [ClientFilterTab: String] = [:]
        for tab in ClientFilterTab.allCases {
            if let newest = summaries.first(where: { ClientFilterTab.fromClient($0.client) == tab }) {
                currentTabKeys[tab] = "\(newest.conversationId)|\(newest.status)|\(Int(newest.updatedAt))|\(newest.suggestionCount)"
            } else {
                currentTabKeys[tab] = "none"
            }
        }
        if !lastObservedTabKeys.isEmpty {
            for tab in ClientFilterTab.allCases {
                let prevKey = lastObservedTabKeys[tab] ?? "none"
                let nextKey = currentTabKeys[tab] ?? "none"
                if prevKey != nextKey,
                   let newest = summaries.first(where: { ClientFilterTab.fromClient($0.client) == tab }),
                   newest.status == "ready",
                   newest.suggestionCount > 0 {
                    unreadTabs.insert(tab)
                }
            }
        }
        lastObservedTabKeys = currentTabKeys

        // 全局最新会话始终驱动自动切 Tab、小怪兽状态与气泡提示
        let globalLatestSummary = summaries.first
        let loadedLatest = globalLatestSummary.flatMap { loadThreadState(conversationId: $0.conversationId) }
        let globalLatestKey = "\(loadedLatest?.conversationId ?? "none")|\(loadedLatest?.status ?? "idle")|\(Int(loadedLatest?.updatedAt ?? 0))|\(loadedLatest?.suggestions?.count ?? 0)"
        let hasNewGlobalUpdate: Bool
        if let prevGlobalKey = lastObservedGlobalLatestKey {
            hasNewGlobalUpdate = (prevGlobalKey != globalLatestKey && loadedLatest != nil)
        } else {
            hasNewGlobalUpdate = false
        }
        let isInitialLoad = (lastObservedGlobalLatestKey == nil)
        lastObservedGlobalLatestKey = globalLatestKey

        // 首次加载或任意端有新对话/新建议到达时，自动切换到对应 Tab 并回到最新第 1 条
        if let latest = loadedLatest, (isInitialLoad || hasNewGlobalUpdate) {
            let latestTab = ClientFilterTab.fromClient(latest.client)
            if activeClientTab != latestTab || selectedConversationId != nil {
                activeClientTab = latestTab
                selectedConversationId = nil
            }
        }

        let filteredIds = historyIds(for: activeClientTab)
        recentConversationIds = filteredIds

        // 若此前选中的历史会话不在当前 Tab 内（或已被清理），自动回退跟随当前 Tab 最新会话
        if let selected = selectedConversationId, !filteredIds.contains(selected) {
            selectedConversationId = nil
        }

        // 后台状态变化、气泡提示与自动展开始终由全局最新会话驱动，避免翻看历史触发误提示
        let nextVisualStatus = OverlayVisualStatus.resolve(from: loadedLatest)
        let nextCount = loadedLatest?.suggestions?.count ?? 0
        let nextStatusKey = "\(loadedLatest?.conversationId ?? "none")|\(nextVisualStatus.rawValue)|\(nextVisualStatus == .ready ? Int(loadedLatest?.updatedAt ?? 0) : 0)|\(nextCount)"
        let statusDidChange: Bool
        if let prevKey = lastObservedStatusKey {
            statusDidChange = (prevKey != nextStatusKey)
        } else {
            statusDidChange = false
        }
        lastObservedStatusKey = nextStatusKey

        // 当有新一轮生成完毕的建议落盘且建议小窗口当前隐藏时，自动切回对应 Tab 最新会话并平滑展开
        let shouldAutoExpand = statusDidChange
            && nextVisualStatus == .ready
            && nextCount > 0
            && windowState.collapsed
            && shouldShowOverlay
        if shouldAutoExpand, let latest = loadedLatest {
            activeClientTab = ClientFilterTab.fromClient(latest.client)
            recentConversationIds = historyIds(for: activeClientTab)
            selectedConversationId = nil
        }

        let displayThread: ThreadState?
        if let selected = selectedConversationId {
            displayThread = loadThreadState(conversationId: selected) ?? filteredIds.first.flatMap { loadThreadState(conversationId: $0) }
        } else {
            displayThread = filteredIds.first.flatMap { loadThreadState(conversationId: $0) }
        }

        let unreadKey = unreadTabs.map(\.rawValue).sorted().joined(separator: ",")
        let sig = "\(computeSignature(displayThread: displayThread, latestThread: loadedLatest))|u=\(unreadKey)"
        if !forceRender && !shouldAutoExpand && sig == lastDataSignature {
            return
        }
        lastDataSignature = sig
        latestThread = loadedLatest
        currentThread = displayThread

        if shouldAutoExpand {
            rebuildPetUI()
            setCollapsed(false, animated: true)
            return
        }

        rebuildUI()

        // 状态发生变化且小怪兽可见时，在其正上方展示 3 秒状态气泡（扣除画布顶部透明留白贴近桌宠头顶）
        if statusDidChange && petPanel.isVisible {
            StatusBubblePresenter.shared.show(
                message: nextVisualStatus.bubbleMessage(suggestionCount: nextCount),
                status: nextVisualStatus,
                anchorWindow: petPanel,
                shadowInset: shadowInset,
                topInset: OverlayScale.s(30.0),
                duration: 3.0
            )
        }
    }

    /// 生成 UI 状态签名，用于避免无变更时的无效重绘
    /// - Parameters:
    ///   - displayThread: 当前小窗口展示的会话状态
    ///   - latestThread: 后台最新会话状态（驱动顶栏与独立小怪兽颜色）
    /// - Returns: 签名字符串
    func computeSignature(displayThread: ThreadState?, latestThread: ThreadState?) -> String {
        let collapsedFlag = windowState.collapsed ? "1" : "0"
        let compactFlag = windowState.compactMode ? "1" : "0"
        let layoutFlag = windowState.horizontalLayout ? "H" : "V"
        let settingsFlag = showingSettings ? "S" : "N"
        let pinFlag = windowState.alwaysVisible ? "1" : "0"
        let permFlag = lastAccessibilityTrusted ? "1" : "0"
        let enabledFlag = autoPredictEnabled ? "1" : "0"
        let scaleFlag = "\(Int(round(overlayScale * 100)))"
        let langFlag = "\(I18n.shared.configuredLanguage):\(I18n.shared.activeLocale)"
        let shortcutFlag = overlayShortcuts.signature
        let counts = clientTabCounts()
        let tabFlag = "\(activeClientTab.rawValue)|a\(counts[.app] ?? 0)|c\(counts[.cli] ?? 0)|i\(counts[.ide] ?? 0)"
        let historyFlag = "\(selectedConversationId ?? "latest"):\(currentHistoryIndex)/\(recentConversationIds.count)"
        let latestFlag = "\(latestThread?.conversationId ?? "none"):\(latestThread?.status ?? "idle"):\(latestThread?.suggestions?.count ?? 0)"
        let toastFlag = "\(toastTargetItemId ?? ""):\(toastMessage ?? "")"
        let minuteBucket = Int(Date().timeIntervalSince1970 / 60)
        let pluginFlag = "\(pluginInstallStatus.signature)|ins\(isInstallingPlugin ? 1 : 0)"
        let titleListFlag = recentConversationIds.prefix(20).map { cid in
            let summary = allHistorySummaries.first(where: { $0.conversationId == cid })
            let t = summary?.title ?? ""
            let ts = Int(summary?.updatedAt ?? 0)
            return "\(cid.prefix(8)):\(t):\(ts)"
        }.joined(separator: ",")
        guard let t = displayThread else {
            return "none|\(tabFlag)|\(latestFlag)|\(historyFlag)|\(collapsedFlag)|\(compactFlag)|\(layoutFlag)|\(settingsFlag)|\(pinFlag)|\(permFlag)|\(enabledFlag)|sc\(scaleFlag)|lg\(langFlag)|hk\(shortcutFlag)|pi\(pluginFlag)|tl\(titleListFlag)|m\(minuteBucket)|\(toastFlag)"
        }
        let ids = (t.suggestions ?? []).map { item in
            let used = isSuggestionUsed(item, in: t) ? "1" : "0"
            return "\(item.id):\(item.tag):\(item.prompt):u\(used)"
        }.joined(separator: ";")
        return "\(t.conversationId)|\(t.status)|\(t.title ?? "")|\(t.updatedAt ?? 0)|\(t.error ?? "")|\(ids)|\(tabFlag)|\(latestFlag)|\(historyFlag)|\(collapsedFlag)|\(compactFlag)|\(layoutFlag)|\(settingsFlag)|\(pinFlag)|\(permFlag)|\(enabledFlag)|sc\(scaleFlag)|lg\(langFlag)|hk\(shortcutFlag)|pi\(pluginFlag)|tl\(titleListFlag)|m\(minuteBucket)|\(toastFlag)"
    }
}
