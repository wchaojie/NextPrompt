import Cocoa
import Foundation

// MARK: - 数据轮询与历史索引管理

extension OverlayController {
    /// 匹配 pbtxt 中双引号字符串字面量的复用正则（用于剔除标题文本，防止标题含 archived:true 误判）
    private static let pbtxtQuotedStringRegex = try! NSRegularExpression(pattern: "\"(?:\\\\.|[^\"\\\\])*\"")
    /// 匹配 pbtxt 顶层 archived:true 字段的复用正则
    private static let pbtxtArchivedTrueRegex = try! NSRegularExpression(pattern: "(?:^|\\s)archived:\\s*true(?=$|\\s)")
    /// 匹配 pbtxt 顶层 last_user_view_time:{seconds:... nanos:...} 字段的复用正则
    private static let pbtxtLastViewTimeRegex = try! NSRegularExpression(
        pattern: "last_user_view_time:\\s*\\{\\s*seconds:\\s*(\\d+)(?:\\s+nanos:\\s*(\\d+))?"
    )

    /// 定时轮询：检查配置开关、权限状态变化及建议文件更新
    func tickPoll() {
        checkConfigForShutdown()
        refreshAntigravityVisibility()
        // 屏幕变化已有系统通知，定期兜底即可。打开设置时仍及时反映安装状态。
        let uptime = ProcessInfo.processInfo.systemUptime
        let maintenanceDue = uptime - lastMaintenanceTime >= 15
        if maintenanceDue {
            lastMaintenanceTime = uptime
            if !isAnimatingExpandedResize {
                ensurePanelsOnVisibleScreen(animated: true)
            }
        }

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
        let nextPluginStatus = maintenanceDue || showingSettings ? PluginInstaller.inspect() : pluginInstallStatus
        let pluginStatusChanged = (nextPluginStatus != pluginInstallStatus)
        if pluginStatusChanged {
            pluginInstallStatus = nextPluginStatus
        }
        let force = permissionChanged || pluginStatusChanged
        if force || lastDataSignature.isEmpty || pollSnapshot?.needsRefresh() != false {
            refreshData(forceRender: force)
        }
        syncFocusedAppConversationIfNeeded()
        let minute = Int(Date().timeIntervalSince1970 / 60)
        if minute != lastTitleMinute {
            lastTitleMinute = minute
            refreshTitleTimestamps()
        }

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
        if let optCtx = cfg.optimizeWithContext, optCtx != optimizeWithContext {
            optimizeWithContext = optCtx
        }
        if let rawOptModel = cfg.optimizeModel {
            let trimmedOpt = rawOptModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedOpt != optimizeModel {
                optimizeModel = trimmedOpt
            }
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
                lastObservedAppFocusedCid = nil
            }
        }
        if let switchOnGen = cfg.overlaySwitchTabWhileGenerating, switchOnGen != overlaySwitchTabWhileGenerating {
            overlaySwitchTabWhileGenerating = switchOnGen
        }
        if let showSections = cfg.overlayShowSectionHeaders, showSections != overlayShowSectionHeaders {
            overlayShowSectionHeaders = showSections
            lastDataSignature = ""
            if isUiReady {
                rebuildUI()
            }
        }
        var sessionListLimitsChanged = false
        if let rawVisible = cfg.overlayVisibleSessions {
            let clamped = max(1, min(20, rawVisible))
            if clamped != maxVisibleVerticalTitles {
                maxVisibleVerticalTitles = clamped
                sessionListLimitsChanged = true
            }
        }
        if let rawMax = cfg.overlayMaxSessions {
            let clamped = max(1, min(20, rawMax))
            if clamped != maxTotalVerticalTitles {
                maxTotalVerticalTitles = clamped
                sessionListLimitsChanged = true
            }
        }
        if sessionListLimitsChanged {
            lastDataSignature = ""
            if isUiReady {
                if !windowState.compactMode && (!windowState.horizontalLayout || showingSettings) && !windowState.collapsed && !showingOptimize {
                    animateExpandedResize(to: NSSize(
                        width: activeExpandedWidth + shadowInset * 2,
                        height: activeExpandedHeight + shadowInset * 2
                    ))
                } else {
                    rebuildUI()
                }
            }
        }
        if let anchorEnabled = cfg.overlayOptimizeAnchorEnabled, anchorEnabled != overlayOptimizeAnchorEnabled {
            overlayOptimizeAnchorEnabled = anchorEnabled
            hotkeyManager?.updateEnabledKeys(activeHotkeyKeys)
            if !anchorEnabled && showingOptimize {
                setShowingOptimize(false)
            }
            lastDataSignature = ""
            if isUiReady {
                syncOptimizeAnchorVisibility(forceRescan: anchorEnabled)
                rebuildUI()
            }
        }
        let nextShortcuts = OverlayShortcutConfig.from(rawMap: cfg.overlayShortcuts)
        if nextShortcuts != overlayShortcuts {
            overlayShortcuts = nextShortcuts
            OverlayShortcutConfig.current = nextShortcuts
            optimizeAnchorButton?.updateTooltip()
            hotkeyManager?.updateShortcuts(nextShortcuts, enabledKeys: activeHotkeyKeys)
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

        // 同步三端平等开关（配置文件未显式包含任意一端字段时，回落至首次安装探测结果）
        let nextClients: (app: Bool, cli: Bool, ide: Bool)
        if cfg.enableApp == nil && cfg.enableCli == nil && cfg.enableIde == nil {
            nextClients = Self.detectDefaultClientSwitches()
        } else {
            let candApp = cfg.enableApp ?? true
            let candCli = cfg.enableCli ?? false
            let candIde = cfg.enableIde ?? false
            if !candApp && !candCli && !candIde {
                nextClients = Self.detectDefaultClientSwitches()
            } else {
                nextClients = (candApp, candCli, candIde)
            }
        }
        let clientsChanged = (nextClients.app != enableApp)
            || (nextClients.cli != enableCli)
            || (nextClients.ide != enableIde)
        if clientsChanged {
            enableApp = nextClients.app
            enableCli = nextClients.cli
            enableIde = nextClients.ide
            hotkeyManager?.updateEnabledKeys(activeHotkeyKeys)
            let enabledSet = Set(enabledClientTabs)
            unreadTabs = unreadTabs.intersection(enabledSet)
            if !enabledSet.contains(activeClientTab) {
                activeClientTab = enabledClientTabs[0]
                selectedConversationId = nil
            }
            if !enableApp {
                lastObservedAppWindowTitle = nil
                lastObservedAppFocusedCid = nil
            }
            // 客户端集合变化时静默重置全局与状态观察基线，避免回退到另一端旧建议时误触发折叠态自动弹出或气泡
            lastObservedGlobalLatestKey = nil
            lastObservedStatusKey = nil
            lastDataSignature = ""
            if isUiReady {
                refreshAntigravityVisibility(force: true)
                if showingSettings {
                    if let recKey = recordingShortcutKey, !visibleShortcutKeys.contains(recKey) {
                        stopShortcutRecording()
                    }
                    rebuildUI()
                } else {
                    refreshData(forceRender: true)
                }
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

    /// 将 Antigravity 主窗口标题匹配到 index.json 中已知的全部同层级桌面端候选会话 ID（支持 fork 同名会话）
    /// - Parameter windowTitle: Antigravity 主窗口标题
    /// - Returns: 命中的候选会话 ID 数组（按 allHistorySummaries 降序排列）；未命中返回空数组
    private func matchDesktopConversationIds(forWindowTitle windowTitle: String) -> [String] {
        let rawTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty else { return [] }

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
        guard !desktopSummaries.isEmpty else { return [] }

        // 1. 精确匹配（收集所有同名会话，供后续按 last_user_view_time 精准消歧）
        var exactMatches: [String] = []
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty else { continue }
            if strippedTitle == cand || rawTitle == cand {
                exactMatches.append(item.conversationId)
            }
        }
        if !exactMatches.isEmpty {
            return exactMatches
        }

        // 2. 窗口标题以完整会话标题开头（取最长标题长度并保留全部等长同名候选）
        var bestFullLen = 0
        var fullMatches: [String] = []
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty, rawTitle.hasPrefix(cand) else { continue }
            let tail = rawTitle.dropFirst(cand.count)
            let validBoundary = tail.isEmpty || tail.hasPrefix(" - ") || tail.hasPrefix(" ") || tail.hasPrefix("…") || tail.hasPrefix("...")
            guard validBoundary else { continue }
            if cand.count > bestFullLen {
                bestFullLen = cand.count
                fullMatches = [item.conversationId]
            } else if cand.count == bestFullLen {
                fullMatches.append(item.conversationId)
            }
        }
        if !fullMatches.isEmpty {
            return fullMatches
        }

        // 3. 长标题被窗口省略号截断时，用去省略号前缀反向匹配全部候选会话标题
        guard cleanPrefix.count >= 6 else { return [] }
        var prefixMatches: [String] = []
        for item in desktopSummaries {
            let cand = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty, cand.hasPrefix(cleanPrefix) else { continue }
            prefixMatches.append(item.conversationId)
        }
        return prefixMatches
    }

    /// 在多个同名（如 fork 产生）候选桌面会话中，根据 annotations/<cid>.pbtxt 的 last_user_view_time 与 mtime 选出最近查看的会话 ID
    /// - Parameter candidateIds: 候选会话 ID 列表
    /// - Returns: 最近查看的会话 ID（读取不到查看时间时回退列表首项）
    private func resolveMostRecentlyViewedConversationId(from candidateIds: [String]) -> String? {
        guard let first = candidateIds.first else { return nil }
        guard candidateIds.count > 1 else { return first }

        let defaultDesktopAppDataDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .path

        var bestId = first
        var bestKey: (sec: Int64, nanos: Int64, mtime: TimeInterval) = (-1, -1, -1)

        for cid in candidateIds {
            let meta = readCachedThreadHostMeta(conversationId: cid)
            let appDir = (meta?.appDataDir.isEmpty == false) ? meta!.appDataDir : defaultDesktopAppDataDir
            guard let pbtxtMeta = readCachedPbtxtMeta(conversationId: cid, appDataDir: appDir) else {
                continue
            }
            let key = (sec: pbtxtMeta.lastViewSeconds, nanos: pbtxtMeta.lastViewNanos, mtime: pbtxtMeta.stamp.modificationDate.timeIntervalSince1970)
            if key.sec > bestKey.sec
                || (key.sec == bestKey.sec && key.nanos > bestKey.nanos)
                || (key.sec == bestKey.sec && key.nanos == bestKey.nanos && key.mtime > bestKey.mtime) {
                bestKey = key
                bestId = cid
            }
        }
        return bestId
    }

    /// 监控 Antigravity APP 聚焦窗口：支持按窗口标题匹配，并在存在同名 fork 会话时按 last_user_view_time 精准消歧同步
    /// - Parameter force: 是否忽略缓存强制对齐一次（从其他应用切回 Antigravity 时传 true）
    func syncFocusedAppConversationIfNeeded(force: Bool = false) {
        guard enableApp, overlaySyncFocusedConversation, isAntigravityActive, !showingSettings, !showingOptimize else { return }
        guard Date() >= suppressAppTitleSyncUntil else { return }
        guard let windowTitle = readAntigravityFocusedWindowTitle() else { return }

        let candidates = matchDesktopConversationIds(forWindowTitle: windowTitle)
        guard !candidates.isEmpty else {
            lastObservedAppWindowTitle = windowTitle
            lastObservedAppFocusedCid = nil
            return
        }

        // 单一候选时沿用标题去重快速路径；多候选（如 fork 同名会话）时按 last_user_view_time 实时消歧
        let matchedCid: String
        if candidates.count == 1 {
            matchedCid = candidates[0]
            guard force || windowTitle != lastObservedAppWindowTitle || lastObservedAppFocusedCid != matchedCid else {
                return
            }
        } else {
            guard let resolvedCid = resolveMostRecentlyViewedConversationId(from: candidates) else {
                return
            }
            matchedCid = resolvedCid
            guard force || windowTitle != lastObservedAppWindowTitle || matchedCid != lastObservedAppFocusedCid else {
                return
            }
        }

        lastObservedAppWindowTitle = windowTitle
        lastObservedAppFocusedCid = matchedCid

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
        refreshData(forceRender: true, preserveCurrentViewing: false)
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

    /// 从 annotations pbtxt 原文中解析顶层 last_user_view_time 的秒与纳秒（先剥离双引号字符串避免标题误匹配）
    /// - Parameter raw: pbtxt 原文
    /// - Returns: (seconds, nanos) 二元组；不存在时返回 (0, 0)
    func parsePbtxtLastViewTime(_ raw: String) -> (seconds: Int64, nanos: Int64) {
        guard !raw.isEmpty else { return (0, 0) }
        let fullRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let stripped = Self.pbtxtQuotedStringRegex.stringByReplacingMatches(
            in: raw,
            options: [],
            range: fullRange,
            withTemplate: "\"\""
        )
        let strippedRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
        guard let match = Self.pbtxtLastViewTimeRegex.firstMatch(in: stripped, options: [], range: strippedRange),
              let secRange = Range(match.range(at: 1), in: stripped),
              let sec = Int64(stripped[secRange]) else {
            return (0, 0)
        }
        var nanos: Int64 = 0
        if match.numberOfRanges > 2,
           match.range(at: 2).location != NSNotFound,
           let nanosRange = Range(match.range(at: 2), in: stripped),
           let parsedNanos = Int64(stripped[nanosRange]) {
            nanos = parsedNanos
        }
        return (sec, nanos)
    }

    /// 读取并按 mtime+size 缓存单会话 annotations/<cid>.pbtxt 的归档状态与最后查看时间（文件未变时零读取）
    /// - Parameters:
    ///   - conversationId: 会话 UUID
    ///   - appDataDir: 宿主数据目录绝对路径
    /// - Returns: 缓存或新解析的 pbtxt 元信息；文件不存在或不可读返回 nil
    private func readCachedPbtxtMeta(conversationId: String, appDataDir: String, snapshot: OverlayPollSnapshot? = nil) -> CachedArchiveCheck? {
        guard isSafeConversationId(conversationId), !appDataDir.isEmpty else { return nil }
        let pbtxtURL = URL(fileURLWithPath: appDataDir, isDirectory: true)
            .appendingPathComponent("annotations", isDirectory: true)
            .appendingPathComponent("\(conversationId).pbtxt")
        let version = snapshot == nil ? OverlayFileStamp(pbtxtURL.path) : snapshot?.watchFile(pbtxtURL.path)
        guard let stamp = version else {
            pbtxtArchiveCache.removeValue(forKey: conversationId)
            return nil
        }
        if let cached = pbtxtArchiveCache[conversationId],
           cached.path == pbtxtURL.path,
           cached.stamp == stamp {
            return cached
        }
        guard let rawText = try? String(contentsOf: pbtxtURL, encoding: .utf8) else {
            snapshot?.retry = true
            return nil
        }
        let archived = isPbtxtArchived(rawText)
        let viewTime = parsePbtxtLastViewTime(rawText)
        let meta = CachedArchiveCheck(
            path: pbtxtURL.path,
            stamp: stamp,
            isArchived: archived,
            lastViewSeconds: viewTime.seconds,
            lastViewNanos: viewTime.nanos
        )
        pbtxtArchiveCache[conversationId] = meta
        return meta
    }

    /// 判断 annotations pbtxt 文本中是否声明了顶层 archived:true（先剥离双引号字符串避免标题内容误判）
    /// - Parameter raw: pbtxt 原文
    /// - Returns: 已归档返回 true，未归档或取消归档返回 false
    func isPbtxtArchived(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        let fullRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let stripped = Self.pbtxtQuotedStringRegex.stringByReplacingMatches(
            in: raw,
            options: [],
            range: fullRange,
            withTemplate: "\"\""
        )
        let strippedRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
        return Self.pbtxtArchivedTrueRegex.firstMatch(in: stripped, options: [], range: strippedRange) != nil
    }

    /// 读取并按文件 mtime+size 缓存单会话的宿主目录与状态信息，避免 0.9s 轮询重复解码 JSON
    /// - Parameter conversationId: 会话 UUID
    /// - Returns: 缓存或新解析的宿主元信息；文件不存在或不可读返回 nil
    private func readCachedThreadHostMeta(conversationId: String, snapshot: OverlayPollSnapshot? = nil) -> CachedThreadHostMeta? {
        guard isSafeConversationId(conversationId) else { return nil }
        let threadURL = dataDir.appendingPathComponent("threads").appendingPathComponent("\(conversationId).json")
        let version = snapshot == nil ? OverlayFileStamp(threadURL.path) : snapshot?.watchFile(threadURL.path)
        guard let stamp = version else {
            threadHostMetaCache.removeValue(forKey: conversationId)
            return nil
        }
        if let cached = threadHostMetaCache[conversationId], cached.stamp == stamp {
            return cached
        }
        guard let data = try? Data(contentsOf: threadURL),
              let rawObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            snapshot?.retry = true
            return nil
        }
        let appDataDir = (rawObj["appDataDir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcriptPath = (rawObj["transcriptPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let status = (rawObj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "idle"
        let cwd = (rawObj["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let meta = CachedThreadHostMeta(
            stamp: stamp,
            sourceAppBundleId: (rawObj["sourceAppBundleId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "",
            appDataDir: appDataDir,
            transcriptPath: transcriptPath,
            status: status,
            cwd: cwd
        )
        threadHostMetaCache[conversationId] = meta
        return meta
    }

    /// 解析指定会话的项目目录名称（优先读取 index 摘要中的 cwd，缺失时回退到已缓存的 threads/<cid>.json）
    /// 排除空串、根目录 `/` 与用户主目录 `~`；将 Antigravity 默认 `scratch` 临时目录映射为本地化「普通会话」。
    /// - Parameters:
    ///   - conversationId: 会话唯一标识
    ///   - summaryCwd: 索引摘要中的 cwd（可选）
    /// - Returns: 末级项目目录名或「普通会话」；无法解析有效项目名时返回 nil
    func resolveProjectName(for conversationId: String, summaryCwd: String? = nil) -> String? {
        let cachedMeta = readCachedThreadHostMeta(conversationId: conversationId)
        let candidateRaw = (summaryCwd?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? cachedMeta?.cwd
            ?? ""
        guard !candidateRaw.isEmpty else { return nil }
        let normalized = URL(fileURLWithPath: candidateRaw).standardizedFileURL.path
        let homePath = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        if normalized.isEmpty || normalized == "/" || normalized == homePath {
            return nil
        }
        let last = URL(fileURLWithPath: normalized).lastPathComponent
        if last.isEmpty || last == "/" || last == "." {
            return nil
        }
        if last.lowercased() == "scratch" {
            let lowerPath = normalized.lowercased()
            let appDataPath = (cachedMeta?.appDataDir ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedAppData = appDataPath.isEmpty
                ? ""
                : URL(fileURLWithPath: appDataPath).standardizedFileURL.path.lowercased()
            let isHostBrainScratch = lowerPath.contains("/brain/") && lowerPath.hasSuffix("/scratch")
            let isUnderAntigravityDir = lowerPath.contains("/.gemini/antigravity/")
                || (!normalizedAppData.isEmpty && (lowerPath == "\(normalizedAppData)/scratch" || lowerPath.hasPrefix("\(normalizedAppData)/")))
            if isHostBrainScratch || isUnderAntigravityDir {
                return L("overlay.generalSession")
            }
        }
        return last
    }

    /// 检测目标会话在 Antigravity 宿主目录中的实时存活与归档状态（先判删除再判归档，无可靠目录时安全默认为 active）
    /// - Parameter conversationId: 会话 UUID
    /// - Returns: 宿主同步状态（active / archived / deleted）
    func inspectHostConversationState(conversationId: String, snapshot: OverlayPollSnapshot) -> HostConversationSyncState {
        guard let meta = readCachedThreadHostMeta(conversationId: conversationId, snapshot: snapshot),
              !meta.appDataDir.isEmpty else {
            return .active
        }

        let fm = FileManager.default
        let appDataURL = URL(fileURLWithPath: meta.appDataDir, isDirectory: true)
        snapshot.watchPresence(appDataURL.path)
        var isRootDir: ObjCBool = false
        guard fm.fileExists(atPath: appDataURL.path, isDirectory: &isRootDir), isRootDir.boolValue else {
            return .active
        }

        let conversationsDir = appDataURL.appendingPathComponent("conversations", isDirectory: true)
        let brainDir = appDataURL.appendingPathComponent("brain", isDirectory: true)
        snapshot.watchPresence(conversationsDir.path)
        snapshot.watchPresence(brainDir.path)
        var isConvDir: ObjCBool = false
        let hasConversationsDir = fm.fileExists(atPath: conversationsDir.path, isDirectory: &isConvDir) && isConvDir.boolValue
        var isBrainDir: ObjCBool = false
        let hasBrainDir = fm.fileExists(atPath: brainDir.path, isDirectory: &isBrainDir) && isBrainDir.boolValue
        guard hasConversationsDir || hasBrainDir else {
            return .active
        }

        // 1. 删除判定（generating 占位阶段不触发删除，避免宿主刚落盘瞬间误清理）
        if meta.status != "generating" {
            if hasConversationsDir {
                let dbPath = conversationsDir.appendingPathComponent("\(conversationId).db").path
                let pbPath = conversationsDir.appendingPathComponent("\(conversationId).pb").path
                snapshot.watchPresence(dbPath)
                snapshot.watchPresence(pbPath)
                if !fm.fileExists(atPath: dbPath) && !fm.fileExists(atPath: pbPath) {
                    pbtxtArchiveCache.removeValue(forKey: conversationId)
                    return .deleted
                }
            } else if hasBrainDir {
                let convBrainPath = brainDir.appendingPathComponent(conversationId, isDirectory: true).path
                snapshot.watchPresence(convBrainPath)
                if !meta.transcriptPath.isEmpty { snapshot.watchPresence(meta.transcriptPath) }
                let hasTranscript = !meta.transcriptPath.isEmpty && fm.fileExists(atPath: meta.transcriptPath)
                if !fm.fileExists(atPath: convBrainPath) && !hasTranscript {
                    pbtxtArchiveCache.removeValue(forKey: conversationId)
                    return .deleted
                }
            }
        }

        // 2. 归档判定（复用 mtime+size 缓存读取 annotations/<cid>.pbtxt，文件未变时零读取）
        guard let pbtxtMeta = readCachedPbtxtMeta(conversationId: conversationId, appDataDir: meta.appDataDir, snapshot: snapshot) else {
            return .active
        }
        return pbtxtMeta.isArchived ? .archived : .active
    }

    /// 尝试获取与 Node 后端共用的非阻塞文件锁（locks/index.lock），抢不到锁时返回 nil 等下轮轮询重试
    /// - Parameter staleSeconds: 判定过期死锁的秒数阈值（默认 10 秒，与 storage.mjs 保持一致）
    /// - Returns: 抢锁成功返回安全释放闭包，否则返回 nil
    private func tryAcquireIndexFileLock(staleSeconds: TimeInterval = 10.0) -> (() -> Void)? {
        let fm = FileManager.default
        let locksDir = dataDir.appendingPathComponent("locks", isDirectory: true)
        do {
            try fm.createDirectory(at: locksDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let lockURL = locksDir.appendingPathComponent("index.lock")
        let token = "\(ProcessInfo.processInfo.processIdentifier)-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(12))"

        for attempt in 0..<2 {
            let fd = open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, mode_t(0o600))
            if fd >= 0 {
                let payload: [String: Any] = [
                    "pid": Int(ProcessInfo.processInfo.processIdentifier),
                    "createdAt": Int(Date().timeIntervalSince1970 * 1000),
                    "token": token,
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                   var text = String(data: jsonData, encoding: .utf8) {
                    text.append("\n")
                    text.withCString { ptr in
                        _ = Darwin.write(fd, ptr, strlen(ptr))
                    }
                }
                close(fd)
                return {
                    // 仅当锁文件 token 仍属于本次抢占时才删除，避免误删他进程新获取的锁
                    guard let data = try? Data(contentsOf: lockURL),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          (obj["token"] as? String) == token else {
                        return
                    }
                    try? FileManager.default.removeItem(at: lockURL)
                }
            }
            if errno != EEXIST {
                return nil
            }
            if attempt == 0 {
                let now = Date()
                var isStale = false
                if let attrs = try? fm.attributesOfItem(atPath: lockURL.path),
                   let mtime = attrs[.modificationDate] as? Date,
                   now.timeIntervalSince(mtime) > staleSeconds {
                    isStale = true
                } else if let data = try? Data(contentsOf: lockURL),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let createdAtMs = (obj["createdAt"] as? Double) ?? (obj["createdAt"] as? Int).map(Double.init),
                          (now.timeIntervalSince1970 * 1000.0 - createdAtMs) > (staleSeconds * 1000.0) {
                    isStale = true
                }
                if isStale {
                    try? fm.removeItem(at: lockURL)
                    continue
                }
            }
            return nil
        }
        return nil
    }

    /// 将已在宿主中永久删除的会话从本地 index.json 与 threads/<cid>.json 同步清理（不触碰 title_states/）
    /// - Parameter deletedIds: 本轮检测到的已删除会话 ID 集合
    private func pruneDeletedConversationsFromDisk(_ deletedIds: Set<String>) {
        let safeIds = Set(deletedIds.filter { isSafeConversationId($0) })
        guard !safeIds.isEmpty else { return }

        // 与 Node 侧共享 index.lock，冲突时本次跳过落盘，下一次 0.9s 轮询会自动重试
        guard let releaseLock = tryAcquireIndexFileLock() else { return }
        defer { releaseLock() }

        let fm = FileManager.default
        let indexURL = dataDir.appendingPathComponent("index.json")
        if let data = try? Data(contentsOf: indexURL),
           let rawObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let rawConvs = rawObj["conversations"] as? [String: Any] {
            var remainingConversations: [String: Any] = [:]
            var nextLatestCid: String? = nil
            var nextLatestTime: Double = -1
            var changed = false

            for (cid, val) in rawConvs {
                if safeIds.contains(cid) {
                    changed = true
                    continue
                }
                guard let entry = val as? [String: Any] else { continue }
                remainingConversations[cid] = entry
                let ts = (entry["updatedAt"] as? Double) ?? Double((entry["updatedAt"] as? Int) ?? 0)
                if ts >= nextLatestTime {
                    nextLatestTime = ts
                    nextLatestCid = cid
                }
            }
            let oldLatest = rawObj["latestConversationId"] as? String
            if let oldLatest = oldLatest, remainingConversations[oldLatest] != nil {
                nextLatestCid = oldLatest
            } else if oldLatest != nextLatestCid {
                changed = true
            }

            if changed {
                let updatedIndexPayload: [String: Any] = [
                    "latestConversationId": nextLatestCid ?? NSNull(),
                    "conversations": remainingConversations,
                ]
                if let out = try? JSONSerialization.data(withJSONObject: updatedIndexPayload, options: [.prettyPrinted]) {
                    let tmpURL = dataDir.appendingPathComponent(".index.sync.\(ProcessInfo.processInfo.processIdentifier).tmp")
                    do {
                        try out.write(to: tmpURL, options: .atomic)
                        if fm.fileExists(atPath: indexURL.path) {
                            _ = try fm.replaceItemAt(indexURL, withItemAt: tmpURL)
                        } else {
                            try fm.moveItem(at: tmpURL, to: indexURL)
                        }
                    } catch {
                        try? fm.removeItem(at: tmpURL)
                    }
                }
            }
        }

        let threadsDir = dataDir.appendingPathComponent("threads", isDirectory: true)
        for cid in safeIds {
            let threadURL = threadsDir.appendingPathComponent("\(cid).json")
            try? fm.removeItem(at: threadURL)
            threadHostMetaCache.removeValue(forKey: cid)
            pbtxtArchiveCache.removeValue(forKey: cid)
        }
    }

    /// 从索引文件提取全部活跃历史会话摘要，并识别宿主侧已归档（隐藏）与已删除（待清理）会话
    /// - Parameter index: 解析后的索引文件对象
    /// - Returns: 活跃会话摘要数组（新 -> 旧）、归档隐藏 ID 集合与已删除 ID 集合
    func resolveActiveHistorySummaries(
        from index: IndexFile?,
        snapshot: OverlayPollSnapshot = OverlayPollSnapshot()
    ) -> (summaries: [ConversationSummary], archivedIds: Set<String>, deletedIds: Set<String>) {
        guard let index = index else {
            threadHostMetaCache.removeAll()
            pbtxtArchiveCache.removeAll()
            return ([], [], [])
        }
        let threadsDir = dataDir.appendingPathComponent("threads")
        var summaries: [ConversationSummary] = []
        var archivedIds = Set<String>()
        var deletedIds = Set<String>()
        var seen = Set<String>()
        var indexedIds = Set<String>()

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
                seen.insert(cid)
                indexedIds.insert(cid)
                let threadPath = threadsDir.appendingPathComponent("\(cid).json").path
                guard snapshot.watchFile(threadPath) != nil else { continue }

                switch inspectHostConversationState(conversationId: cid, snapshot: snapshot) {
                case .deleted:
                    deletedIds.insert(cid)
                case .archived:
                    archivedIds.insert(cid)
                case .active:
                    summaries.append(item)
                }
            }
        }

        // 清理已移出索引的缓存条目，保证常驻内存有严格上界
        threadHostMetaCache = threadHostMetaCache.filter { indexedIds.contains($0.key) && !deletedIds.contains($0.key) }
        pbtxtArchiveCache = pbtxtArchiveCache.filter { indexedIds.contains($0.key) && !deletedIds.contains($0.key) }

        // 若 index.latestConversationId 存在且仍为活跃会话，将其提升至首位
        if let latest = index.latestConversationId,
           let idx = summaries.firstIndex(where: { $0.conversationId == latest }),
           idx > 0 {
            let item = summaries.remove(at: idx)
            summaries.insert(item, at: 0)
        }
        return (summaries, archivedIds, deletedIds)
    }

    /// 从索引文件提取全部存在的历史会话摘要列表（按更新时间降序，确保 index.latestConversationId 排在首位）
    /// - Parameter index: 解析后的索引文件对象
    /// - Returns: 有效历史会话摘要数组（新 -> 旧）
    func resolveHistorySummaries(from index: IndexFile?) -> [ConversationSummary] {
        resolveActiveHistorySummaries(from: index).summaries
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
    /// - Parameters:
    ///   - forceRender: 是否强制重绘
    ///   - preserveCurrentViewing: 同端其他会话有新更新（generating/ready/error/skipped）时，是否保持停留在当前查看的会话；用户主动切换会话、Tab 或聚焦窗口时传 false
    ///   - animatedResize: 是否使用尺寸与淡入淡出过渡动画更新展开窗口（用于从提示词优化视图平滑切回主视图）
    func refreshData(forceRender: Bool, preserveCurrentViewing: Bool = true, animatedResize: Bool = false) {
        let indexURL = dataDir.appendingPathComponent("index.json")
        let snapshot = OverlayPollSnapshot()
        let indexExists = snapshot.watchFile(indexURL.path) != nil
        let indexData = try? Data(contentsOf: indexURL)
        let index = indexData.flatMap { try? JSONDecoder().decode(IndexFile.self, from: $0) }

        let resolved = resolveActiveHistorySummaries(from: index, snapshot: snapshot)
        // 索引暂时不可读或清理时锁冲突，均在下一轮重试，不能将异常当成稳定状态。
        if (indexExists && index == nil) || !resolved.deletedIds.isEmpty { snapshot.retry = true }
        pollSnapshot = snapshot
        if !resolved.deletedIds.isEmpty {
            pruneDeletedConversationsFromDisk(resolved.deletedIds)
        }
        let summaries = resolved.summaries
        let activeIdSet = Set(summaries.map { $0.conversationId })
        let restoredArchivedIds = lastArchivedConversationIds.intersection(activeIdSet)
        lastArchivedConversationIds = resolved.archivedIds

        if let currentCid = currentThread?.conversationId,
           resolved.archivedIds.contains(currentCid) || resolved.deletedIds.contains(currentCid) {
            lastObservedAppWindowTitle = nil
            lastObservedAppFocusedCid = nil
        }

        allHistorySummaries = summaries

        // 仅在已启用客户端集合内维护活跃 Tab、红点基线、全局最新与自动展开，磁盘保留关闭端历史不删除
        let enabledTabs = enabledClientTabs
        let enabledTabSet = Set(enabledTabs)
        unreadTabs = unreadTabs.intersection(enabledTabSet)
        if !enabledTabSet.contains(activeClientTab) {
            activeClientTab = enabledTabs[0]
            selectedConversationId = nil
        }
        let enabledSummaries = summaries.filter { enabledTabSet.contains(ClientFilterTab.fromClient($0.client)) }

        // 会话级未操作圆点追踪：首次启动仅建基线不误亮旧历史；后续当某会话完成新一轮建议生成（ready 且有建议）时点亮，
        // 若仅因合并标题延迟写回刷新了 updatedAt（建议内容未变），不重复点亮已消除的圆点。
        var nextConversationStates: [String: (status: String, updatedAt: Int, suggestionCount: Int)] = [:]
        for summary in summaries {
            let cid = summary.conversationId
            let curState = (
                status: summary.status,
                updatedAt: Int(summary.updatedAt),
                suggestionCount: summary.suggestionCount
            )
            nextConversationStates[cid] = curState

            guard hasObservedConversationBaseline else {
                if curState.status == "ready" && curState.suggestionCount > 0,
                   let thread = loadThreadState(conversationId: cid) {
                    lastReadySuggestionsDigest[cid] = makeSuggestionsDigest(thread)
                }
                continue
            }
            let tab = ClientFilterTab.fromClient(summary.client)
            guard enabledTabSet.contains(tab) else { continue }
            guard !restoredArchivedIds.contains(cid) else { continue }

            let prevState = lastObservedConversationStates[cid]
            let changed = (prevState == nil)
                || prevState!.status != curState.status
                || prevState!.updatedAt != curState.updatedAt
                || prevState!.suggestionCount != curState.suggestionCount
            guard changed else { continue }

            if curState.status == "generating" {
                unactedConversationIds.remove(cid)
            } else if curState.status == "ready" && curState.suggestionCount > 0 {
                if prevState?.status == "ready" {
                    // 此前已为 ready：核对建议正文指纹，过滤仅标题写回导致的 updatedAt 递增
                    let digest = loadThreadState(conversationId: cid).map { makeSuggestionsDigest($0) } ?? ""
                    if !digest.isEmpty && digest != lastReadySuggestionsDigest[cid] {
                        lastReadySuggestionsDigest[cid] = digest
                        unactedConversationIds.insert(cid)
                    }
                } else {
                    if let thread = loadThreadState(conversationId: cid) {
                        lastReadySuggestionsDigest[cid] = makeSuggestionsDigest(thread)
                    }
                    unactedConversationIds.insert(cid)
                }
            }
        }
        hasObservedConversationBaseline = true
        lastObservedConversationStates = nextConversationStates
        unactedConversationIds = unactedConversationIds.intersection(activeIdSet)
        lastReadySuggestionsDigest = lastReadySuggestionsDigest.filter { activeIdSet.contains($0.key) }

        // 按已启用端追踪最新会话指纹：首次启动仅建基线不误亮，归档/删除回退或取消归档恢复时静默更新基线不误亮红点
        var currentTabKeys: [ClientFilterTab: String] = [:]
        var currentTabNewestIds: [ClientFilterTab: String] = [:]
        for tab in enabledTabs {
            if let newest = enabledSummaries.first(where: { ClientFilterTab.fromClient($0.client) == tab }) {
                currentTabKeys[tab] = "\(newest.conversationId)|\(newest.status)|\(Int(newest.updatedAt))|\(newest.suggestionCount)"
                currentTabNewestIds[tab] = newest.conversationId
            } else {
                currentTabKeys[tab] = "none"
            }
        }
        if !lastObservedTabKeys.isEmpty {
            for tab in enabledTabs {
                // 仅对已在基线中观察过的端比较变化，避免刚开启某端开关时旧历史误触发红点
                guard let prevKey = lastObservedTabKeys[tab] else { continue }
                let nextKey = currentTabKeys[tab] ?? "none"
                if prevKey != nextKey,
                   let newest = enabledSummaries.first(where: { ClientFilterTab.fromClient($0.client) == tab }),
                   newest.status == "ready",
                   newest.suggestionCount > 0 {
                    let prevId = lastObservedTabNewestIds[tab]
                    let isFallbackAfterHostRemoval = (prevId != nil && prevId != newest.conversationId && !activeIdSet.contains(prevId!))
                    let isRestoredFromArchive = restoredArchivedIds.contains(newest.conversationId)
                    if !isFallbackAfterHostRemoval && !isRestoredFromArchive {
                        unreadTabs.insert(tab)
                    }
                }
            }
        }
        lastObservedTabKeys = currentTabKeys
        lastObservedTabNewestIds = currentTabNewestIds

        // 全局最新会话始终从已启用端中选取，驱动自动切 Tab、小怪兽状态与气泡提示
        let globalLatestSummary = enabledSummaries.first
        let loadedLatest = globalLatestSummary.flatMap { loadThreadState(conversationId: $0.conversationId) }
        let nextGlobalId = loadedLatest?.conversationId
        let globalLatestKey = "\(nextGlobalId ?? "none")|\(loadedLatest?.status ?? "idle")|\(Int(loadedLatest?.updatedAt ?? 0))|\(loadedLatest?.suggestions?.count ?? 0)"
        let isGlobalFallbackAfterHostRemoval = (
            lastObservedGlobalLatestId != nil
            && lastObservedGlobalLatestId != nextGlobalId
            && !activeIdSet.contains(lastObservedGlobalLatestId!)
        )
        let isGlobalRestoredFromArchive = (nextGlobalId != nil && restoredArchivedIds.contains(nextGlobalId!))
        let suppressHostSyncAlerts = isGlobalFallbackAfterHostRemoval || isGlobalRestoredFromArchive

        let hasNewGlobalUpdate: Bool
        if let prevGlobalKey = lastObservedGlobalLatestKey {
            hasNewGlobalUpdate = (!suppressHostSyncAlerts && prevGlobalKey != globalLatestKey && loadedLatest != nil)
        } else {
            hasNewGlobalUpdate = false
        }
        let isInitialLoad = (lastObservedGlobalLatestKey == nil)
        lastObservedGlobalLatestKey = globalLatestKey
        lastObservedGlobalLatestId = nextGlobalId

        // 记录本次刷新前用户当前正在查看的同 Tab 会话，用于防止其他同端会话更新时自动抢切当前视图
        let prevTabViewingCid: String? = {
            if let selected = selectedConversationId {
                return selected
            }
            if let current = currentThread,
               ClientFilterTab.fromClient(current.client) == activeClientTab {
                return current.conversationId
            }
            return nil
        }()

        // 首次加载或任意已启用端有新更新到达时自动对齐目标 Tab 与当前会话：
        // - 多 Tab 跨端场景下，默认等待预测成功（ready）或失败（error）后再切过去；若用户开启「加载中立即切 Tab」，则 generating 时即切换；
        // - 同 Tab 内保持停留在用户当前正在查看的会话，不因其他会话进入 generating / ready / error / skipped 而自动切走；
        //   仅当当前查看的会话自身更新（回到第 1 条）或尚未选中任何有效会话时跟随第 1 条。
        if let latest = loadedLatest, (isInitialLoad || hasNewGlobalUpdate) {
            let latestTab = ClientFilterTab.fromClient(latest.client)
            if enabledTabSet.contains(latestTab) {
                let shouldSwitchCrossTab = (latest.status == "ready" || latest.status == "error")
                    || (overlaySwitchTabWhileGenerating && latest.status == "generating")
                if isInitialLoad {
                    if activeClientTab != latestTab || selectedConversationId != nil {
                        activeClientTab = latestTab
                        selectedConversationId = nil
                    }
                } else if activeClientTab == latestTab {
                    let isSameAsViewing = (prevTabViewingCid != nil && latest.conversationId == prevTabViewingCid)
                    if !preserveCurrentViewing || isSameAsViewing {
                        if selectedConversationId != nil {
                            selectedConversationId = nil
                        }
                    } else if let keepCid = prevTabViewingCid {
                        // 即使当前查看的会话此前排在第 1 条（selectedConversationId == nil），也显式锁定它避免被其他新会话顶走
                        selectedConversationId = keepCid
                    }
                } else if shouldSwitchCrossTab {
                    activeClientTab = latestTab
                    selectedConversationId = nil
                }
            }
        }

        let filteredIds = historyIds(for: activeClientTab)
        recentConversationIds = filteredIds

        // 兜底保护（覆盖非全局最新但同 Tab 顶部被其他会话插队的并发场景）：
        // 若此前跟随第 1 条（selectedConversationId == nil）且同 Tab 首位变为另一会话，显式锁定原查看会话不跳走。
        if !isInitialLoad,
           preserveCurrentViewing,
           selectedConversationId == nil,
           let keepCid = prevTabViewingCid,
           filteredIds.contains(keepCid),
           let topCid = filteredIds.first,
           topCid != keepCid {
            selectedConversationId = keepCid
        }

        // 若此前选中的历史会话不在当前 Tab 内（或已被清理/归档），或恰好回到首位，归一化 selectedConversationId
        if let selected = selectedConversationId {
            if !filteredIds.contains(selected) || selected == filteredIds.first {
                selectedConversationId = nil
            }
        }

        // 后台状态变化、气泡提示与自动展开始终由全局最新会话驱动，避免翻看历史或宿主归档/删除回退触发误提示
        let nextVisualStatus = OverlayVisualStatus.resolve(from: loadedLatest)
        let nextCount = loadedLatest?.suggestions?.count ?? 0
        let nextStatusKey = "\(nextGlobalId ?? "none")|\(nextVisualStatus.rawValue)|\(nextVisualStatus == .ready ? Int(loadedLatest?.updatedAt ?? 0) : 0)|\(nextCount)"
        let statusDidChange: Bool
        if let prevKey = lastObservedStatusKey {
            statusDidChange = (!suppressHostSyncAlerts && prevKey != nextStatusKey)
        } else {
            statusDidChange = false
        }
        lastObservedStatusKey = nextStatusKey

        // 当有新一轮生成完毕的建议落盘且建议小窗口当前隐藏时，自动切回对应已启用端最新会话并平滑展开
        let shouldAutoExpand = statusDidChange
            && nextVisualStatus == .ready
            && nextCount > 0
            && windowState.collapsed
            && shouldShowOverlay
        if shouldAutoExpand, let latest = loadedLatest {
            let latestTab = ClientFilterTab.fromClient(latest.client)
            if enabledTabSet.contains(latestTab) {
                activeClientTab = latestTab
                recentConversationIds = historyIds(for: activeClientTab)
                selectedConversationId = nil
            }
        }

        let displayThread: ThreadState?
        if let selected = selectedConversationId {
            let selectedThread = loadThreadState(conversationId: selected)
            if selectedThread == nil { snapshot.retry = true }
            displayThread = selectedThread ?? filteredIds.first.flatMap { loadThreadState(conversationId: $0) }
        } else {
            displayThread = filteredIds.first.flatMap { loadThreadState(conversationId: $0) }
        }
        // 索引和正文可能分步落盘，避免将读取失败后的空面板缓存到下一次定期复核。
        if (globalLatestSummary != nil && loadedLatest == nil) || (!filteredIds.isEmpty && displayThread == nil) {
            snapshot.retry = true
        }

        let unreadKey = unreadTabs.map(\.rawValue).sorted().joined(separator: ",")
        let unactedKey = unactedConversationIds.sorted().joined(separator: ",")
        let sig = "\(computeSignature(displayThread: displayThread, latestThread: loadedLatest))|u=\(unreadKey)|ua=\(unactedKey)"
        if !forceRender && !shouldAutoExpand && sig == lastDataSignature {
            return
        }
        lastDataSignature = sig
        latestThread = loadedLatest
        currentThread = displayThread

        if shouldAutoExpand && !showingOptimize {
            rebuildPetUI()
            setCollapsed(false, animated: true)
            return
        }

        // 正在提示词优化期间或优化结果展示期间，绝不因其他会话的新建议预测到达而自动退出或重建优化视图；
        // 后台数据与桌宠状态照常静默刷新，待用户完成操作或手动退出优化视图后即呈现最新建议。
        if showingOptimize && !forceRender {
            rebuildPetUI()
            if statusDidChange && petPanel.isVisible {
                let petCursorColor = MascotKind.from(windowState.mascotKind).cursorColor(for: petPanel.effectiveAppearance)
                StatusBubblePresenter.shared.show(
                    message: nextVisualStatus.bubbleMessage(suggestionCount: nextCount),
                    status: nextVisualStatus,
                    anchorWindow: petPanel,
                    shadowInset: shadowInset,
                    topInset: OverlayScale.s(30.0),
                    duration: 3.0,
                    cursorColor: petCursorColor
                )
            }
            return
        }

        // 正在展开窗三阶段尺寸切换过渡动画期间，仅同步最新内存状态与签名，不在此刻调用 rebuildUI 打断缩放动画或覆写目标位置；
        // 若在淡入阶段之后仍有新数据到达，动画完成回调会自动补刷。
        if isAnimatingExpandedResize && !forceRender {
            deferredRefreshAfterResizeAnimation = true
            return
        }

        if animatedResize {
            let targetHeight = windowState.compactMode ? compactExpandedHeight : activeExpandedHeight
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: targetHeight + shadowInset * 2
            ))
        } else {
            rebuildUI()
        }

        // 状态发生变化且小怪兽可见时，在其正上方展示 3 秒状态气泡（扣除画布顶部透明留白贴近桌宠头顶）
        if statusDidChange && petPanel.isVisible {
            let petCursorColor = MascotKind.from(windowState.mascotKind).cursorColor(for: petPanel.effectiveAppearance)
            StatusBubblePresenter.shared.show(
                message: nextVisualStatus.bubbleMessage(suggestionCount: nextCount),
                status: nextVisualStatus,
                anchorWindow: petPanel,
                shadowInset: shadowInset,
                topInset: OverlayScale.s(30.0),
                duration: 3.0,
                cursorColor: petCursorColor
            )
        }
    }

    /// 生成当前已渲染界面对应的完整数据签名（与 refreshData 保持同构，供动画结束时同步签名防重复重绘）
    /// - Returns: 含未读与未操作标记的完整签名字符串
    func currentRenderedDataSignature() -> String {
        let unreadKey = unreadTabs.map(\.rawValue).sorted().joined(separator: ",")
        let unactedKey = unactedConversationIds.sorted().joined(separator: ",")
        return "\(computeSignature(displayThread: currentThread, latestThread: latestThread))|u=\(unreadKey)|ua=\(unactedKey)"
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
        let settingsFlag = showingSettings ? "S" : (showingOptimize ? "O:\(optimizeState.phase):\(optimizeState.options.count):\(optimizeState.usedOptionIds.count):\(optimizeState.errorMessage ?? "")" : "N")
        let pinFlag = windowState.alwaysVisible ? "1" : "0"
        let permFlag = lastAccessibilityTrusted ? "1" : "0"
        let enabledFlag = "\(autoPredictEnabled ? "1" : "0"):\(overlayOptimizeAnchorEnabled ? "1" : "0"):\(overlayShowSectionHeaders ? "1" : "0"):\(maxVisibleVerticalTitles):\(maxTotalVerticalTitles)"
        let scaleFlag = "\(Int(round(overlayScale * 100)))"
        let langFlag = "\(I18n.shared.configuredLanguage):\(I18n.shared.activeLocale)"
        let shortcutFlag = overlayShortcuts.signature
        let counts = clientTabCounts()
        let clientFlags = "\(enableApp ? 1 : 0)\(enableCli ? 1 : 0)\(enableIde ? 1 : 0)"
        let tabFlag = "\(activeClientTab.rawValue)|ec\(clientFlags)|a\(counts[.app] ?? 0)|c\(counts[.cli] ?? 0)|i\(counts[.ide] ?? 0)"
        let historyFlag = "\(selectedConversationId ?? "latest"):\(currentHistoryIndex)/\(recentConversationIds.count)"
        let latestFlag = "\(latestThread?.conversationId ?? "none"):\(latestThread?.status ?? "idle"):\(latestThread?.suggestions?.count ?? 0)"
        let toastFlag = "\(toastTargetItemId ?? ""):\(toastMessage ?? "")"
        let pluginFlag = "\(pluginInstallStatus.signature)|ins\(isInstallingPlugin ? 1 : 0)"
        let titleListFlag = recentConversationIds.prefix(20).map { cid in
            let summary = allHistorySummaries.first(where: { $0.conversationId == cid })
            let t = summary?.title ?? ""
            let st = summary?.status ?? ""
            let ts = Int(summary?.updatedAt ?? 0)
            let pn = resolveProjectName(for: cid, summaryCwd: summary?.cwd) ?? ""
            return "\(cid.prefix(8)):\(t):\(st):\(ts):\(pn)"
        }.joined(separator: ",")
        guard let t = displayThread else {
            return "none|\(tabFlag)|\(latestFlag)|\(historyFlag)|\(collapsedFlag)|\(compactFlag)|\(layoutFlag)|\(settingsFlag)|\(pinFlag)|\(permFlag)|\(enabledFlag)|sc\(scaleFlag)|lg\(langFlag)|hk\(shortcutFlag)|pi\(pluginFlag)|tl\(titleListFlag)|\(toastFlag)"
        }
        let ids = (t.suggestions ?? []).map { item in
            let used = isSuggestionUsed(item, in: t) ? "1" : "0"
            return "\(item.id):\(item.tag):\(item.prompt):u\(used)"
        }.joined(separator: ";")
        return "\(t.conversationId)|\(t.status)|\(t.title ?? "")|\(t.updatedAt ?? 0)|\(t.error ?? "")|\(ids)|\(tabFlag)|\(latestFlag)|\(historyFlag)|\(collapsedFlag)|\(compactFlag)|\(layoutFlag)|\(settingsFlag)|\(pinFlag)|\(permFlag)|\(enabledFlag)|sc\(scaleFlag)|lg\(langFlag)|hk\(shortcutFlag)|pi\(pluginFlag)|tl\(titleListFlag)|\(toastFlag)"
    }

    /// 计算单会话建议列表的内容指纹（用于区分新一轮建议产出与仅刷新标题导致的 updatedAt 变化）
    /// - Parameter thread: 已加载的会话状态
    /// - Returns: 建议内容拼接摘要字符串
    func makeSuggestionsDigest(_ thread: ThreadState) -> String {
        (thread.suggestions ?? []).map { "\($0.id)|\($0.tag)|\($0.prompt)" }.joined(separator: "\n")
    }
}
