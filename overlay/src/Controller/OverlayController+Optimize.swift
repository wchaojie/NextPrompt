import Cocoa
import Foundation

// MARK: - 提示词优化引擎调用、回填动作与悬浮窗优化视图

extension OverlayController {
    /// 提示词优化输入草稿最大字符数（与后端 predictor.mjs 保持一致）
    private static let optimizeMaxDraftChars: Int = 4000
    /// tmux 替换写回专用串行队列，避免用户连续快速切换档位时多个 send-keys / paste-buffer 交错执行
    private static let tmuxReplaceQueue = DispatchQueue(label: "local.agy.next-prompt.tmux-replace", qos: .userInitiated)

    /// 取消当前正在执行的提示词优化子进程并递增请求代次，避免旧回调污染最新界面
    func cancelActiveOptimizeProcess() {
        optimizeGeneration += 1
        if let proc = activeOptimizeProcess {
            if proc.isRunning {
                proc.terminate()
            }
            activeOptimizeProcess = nil
        }
    }

    /// 统一管理提示词优化视图的开关状态、上下文热键（右⌘Z）、自动退出监测器与跟随浮标显隐
    /// - Parameter active: true 表示进入优化视图，false 表示退出切回原视图
    func setShowingOptimize(_ active: Bool) {
        if !active {
            cancelActiveOptimizeProcess()
            stopOptimizeAutoExitMonitor()
            optimizeDidFillInput = false
            activeOptimizeInputElement = nil
        }
        showingOptimize = active
        hotkeyManager?.setOptimizeViewActive(active)
        if active {
            hideOptimizeAnchor()
            startOptimizeAutoExitMonitor()
        } else {
            syncOptimizeAnchorVisibility(forceRescan: false)
        }
    }

    /// 启动优化视图轻量发送监测：用户发送提示词（无论点击填入后手动回车，还是直接回车发送）导致输入框清空时，自动切回建议列表页
    private func startOptimizeAutoExitMonitor() {
        stopOptimizeAutoExitMonitor()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.30, repeats: true) { [weak self] _ in
            guard let self = self, self.showingOptimize else {
                self?.stopOptimizeAutoExitMonitor()
                return
            }
            // 仅在优化结果就绪后且来自 Antigravity 桌面端/IDE 真实全量输入框时检测是否因发送而被清空（选区、第三方通用框与 CLI 不轮询）
            guard self.optimizeState.phase == .ready,
                  self.optimizeState.isAntigravityTarget,
                  !self.optimizeState.isSelectionOptimize,
                  self.optimizeState.targetClient != .cli,
                  self.optimizeState.readSource != .selectedText,
                  self.optimizeState.readSource != .richSelection,
                  self.optimizeState.readSource != .genericInputBox,
                  self.optimizeState.readSource != .opaqueInputBox,
                  self.optimizeState.readSource != .terminalSelection,
                  self.optimizeState.readSource != .tmuxInput,
                  let pid = self.optimizeState.targetAppPid else {
                return
            }
            let isIde = (self.optimizeState.targetClient == .ide)
            guard let inputEl = InputInjector.findPromptInputElement(pid: pid, strictChatOnly: isIde) else {
                return
            }
            if !InputInjector.hasPromptText(in: inputEl) {
                self.stopOptimizeAutoExitMonitor()
                // 短暂延迟 0.12s 二次确认仍为空（避免粘贴替换瞬间的空窗误判），随后自动切回建议列表
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self = self, self.showingOptimize else { return }
                    if let recheckEl = InputInjector.findPromptInputElement(pid: pid, strictChatOnly: isIde),
                       !InputInjector.hasPromptText(in: recheckEl) {
                        self.handleExitOptimizeView()
                    } else if self.showingOptimize {
                        self.startOptimizeAutoExitMonitor()
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        optimizeAutoExitMonitorTimer = timer
    }

    /// 停止优化视图输入框发送监测定时器
    private func stopOptimizeAutoExitMonitor() {
        optimizeAutoExitMonitorTimer?.invalidate()
        optimizeAutoExitMonitorTimer = nil
    }

    /// 响应悬浮窗顶栏星芒按钮点击：开启或关闭提示词优化功能（同步输入框跟随小图标、全局热键与 config.json）
    @objc func handleToggleOptimizeEnabled() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        overlayOptimizeAnchorEnabled.toggle()
        let enabled = overlayOptimizeAnchorEnabled
        hotkeyManager?.updateEnabledKeys(activeHotkeyKeys)
        updateConfigValues(["overlayOptimizeAnchorEnabled": enabled])
        if !enabled && showingOptimize {
            syncOptimizeAnchorVisibility(forceRescan: enabled)
            exitOptimizeView(
                animated: true,
                toastMessage: L("overlay.toast.optimizeDisabled"),
                toastShowPermissionAction: false
            )
            return
        }
        syncOptimizeAnchorVisibility(forceRescan: enabled)
        lastDataSignature = ""
        showToast(
            enabled ? L("overlay.toast.optimizeEnabled") : L("overlay.toast.optimizeDisabled"),
            showPermissionAction: false
        )
    }

    /// 响应全局快捷键触发提示词优化：先轮询等待物理修饰键松开，避免干扰剪贴板兜底时的 Cmd+A / Cmd+C
    func handleOptimizePromptByHotkey() {
        guard overlayOptimizeAnchorEnabled else { return }
        let deadline = Date().addingTimeInterval(0.35)

        /// 轮询等待全部物理修饰键释放后再开始读取输入框
        func waitAndTrigger() {
            let flags = CGEventSource.flagsState(.hidSystemState)
            let activeModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            let holdingModifier = !flags.intersection(activeModifiers).isEmpty
            if holdingModifier && Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard self != nil else { return }
                    waitAndTrigger()
                }
                return
            }
            self.handleOptimizePromptTap()
        }
        waitAndTrigger()
    }

    /// 点击顶栏优化按钮或按下快捷键时读取当前输入框提示词（或选中文本）并启动优化流程
    @objc func handleOptimizePromptTap() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()

        guard InputInjector.isAccessibilityTrusted(prompt: false) else {
            lastAccessibilityTrusted = false
            if windowState.collapsed {
                setCollapsed(false, animated: true)
            }
            showToast(L("overlay.toast.optimizeNeedAuth"), showPermissionAction: true)
            return
        }

        let target = resolveOptimizeTargetApplication()
        if target.isTerminalTarget {
            handleOptimizeTerminalPrompt(target: target)
            return
        }

        guard let targetPid = target.pid else {
            showToast(L("overlay.toast.optimizeNoInput"), showPermissionAction: false)
            return
        }

        let delay: TimeInterval = target.switchedFromOtherApp ? 0.16 : 0.02
        let targetClient = target.client
        let isAntigravityTarget = target.isAntigravityTarget
        let strictChatOnly = isAntigravityTarget && targetClient == .ide

        /// 统一处理 Antigravity 与第三方通用文本输入框的读取结果并进入优化视图
        let handleReadResult: (InputInjector.PromptReadResult) -> Void = { [weak self] result in
            guard let self = self else { return }
            guard result.accessibilityGranted else {
                self.lastAccessibilityTrusted = false
                self.showToast(L("overlay.toast.optimizeNeedAuth"), showPermissionAction: true)
                return
            }
            switch result.failureReason {
            case .excludedControl:
                self.showToast(L("overlay.toast.optimizeUnsupportedInput"), showPermissionAction: false)
                return
            case .noFocusedInput:
                self.showToast(L("overlay.toast.optimizeNoInput"), showPermissionAction: false)
                return
            case .noPermission:
                self.lastAccessibilityTrusted = false
                self.showToast(L("overlay.toast.optimizeNeedAuth"), showPermissionAction: true)
                return
            case .emptyText, .none:
                break
            }
            let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                self.showToast(L("overlay.toast.optimizeEmpty"), showPermissionAction: false)
                return
            }
            if let snap = result.richSnapshot, !snap.hasEditableText {
                self.showToast(L("overlay.toast.optimizeRichNoText"), showPermissionAction: false)
                return
            }
            // 仅 Antigravity APP / IDE 注入会话上下文，第三方通用输入框自动隔离上下文仅做纯文本润色
            let contextMeta: (conversationId: String?, cwd: String?) = isAntigravityTarget
                ? self.resolveOptimizeConversationMeta(for: targetClient)
                : (nil, nil)
            let isSelectionMode = result.source.isSelection
            let preferUndo = (result.source == .richSelection || result.isRichTextContainer || result.selectionRange == nil)
            // 保留局部纯文本选区原始前导与尾随空白，替换写回时避免吞掉相邻分隔空格
            var leadingWs = ""
            var trailingWs = ""
            if isSelectionMode && result.source != .richSelection {
                if let firstNonWs = result.text.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) {
                    leadingWs = String(result.text[..<firstNonWs])
                }
                if let lastNonWs = result.text.lastIndex(where: { !$0.isWhitespace && !$0.isNewline }) {
                    let afterLast = result.text.index(after: lastNonWs)
                    trailingWs = String(result.text[afterLast...])
                }
            }
            self.activeOptimizeInputElement = result.targetElement
            self.enterOptimizeViewAndStartWorker(
                draft: trimmed,
                readSource: result.source,
                targetClient: targetClient,
                isAntigravityTarget: isAntigravityTarget,
                isSelectionOptimize: isSelectionMode,
                selectionContextBefore: result.selectionContextBefore,
                selectionContextAfter: result.selectionContextAfter,
                selectionLeadingWhitespace: leadingWs,
                selectionTrailingWhitespace: trailingWs,
                selectionReplaceLocation: result.selectionRange?.location,
                selectionLastAppliedLength: (result.text as NSString).length,
                preferUndoForSelectionReplace: preferUndo,
                targetAppPid: targetPid,
                targetAppBundleId: target.bundleId,
                targetAppName: target.appName,
                tmuxPane: nil,
                tmuxSocket: nil,
                tmuxLineCount: 1,
                richSnapshot: result.richSnapshot,
                conversationId: contextMeta.conversationId,
                cwd: contextMeta.cwd
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard self != nil else { return }
            if isAntigravityTarget {
                InputInjector.readCurrentPrompt(
                    pid: targetPid,
                    allowClipboardFallback: true,
                    strictChatOnly: strictChatOnly,
                    completion: handleReadResult
                )
            } else {
                InputInjector.readFromFocusedGenericInput(
                    pid: targetPid,
                    bundleId: target.bundleId,
                    allowClipboardFallback: true,
                    completion: handleReadResult
                )
            }
        }
    }

    /// 校验草稿长度后切换悬浮窗至提示词优化视图并启动后台优化进程
    /// - Parameters:
    ///   - draft: 已去首尾空白的原始提示词草稿
    ///   - readSource: 读取来源渠道
    ///   - targetClient: 目标客户端类型（APP / IDE / CLI）
    ///   - isAntigravityTarget: 是否来自 Antigravity APP / IDE
    ///   - isSelectionOptimize: 是否为局部选区优化模式
    ///   - selectionContextBefore: 同框选区前文只读参考
    ///   - selectionContextAfter: 同框选区后文只读参考
    ///   - selectionReplaceLocation: 原生 AX 选区起始 UTF-16 偏移
    ///   - selectionLastAppliedLength: 当前选区内容 UTF-16 长度
    ///   - preferUndoForSelectionReplace: 富文本/含芯片选区是否优先走 ⌘Z 撤销策略
    ///   - targetAppPid: 来源应用进程 ID
    ///   - targetAppBundleId: 来源应用 Bundle ID
    ///   - targetAppName: 来源应用展示名
    ///   - tmuxPane: 关联的 tmux pane ID（仅 tmux 通道有效）
    ///   - tmuxSocket: 关联的 tmux socket 路径
    ///   - tmuxLineCount: tmux 原输入草稿逻辑行数（用于回填清空）
    ///   - richSnapshot: 可选 Lexical 富文本快照
    ///   - conversationId: 上下文会话 ID
    ///   - cwd: 上下文工作区目录
    private func enterOptimizeViewAndStartWorker(
        draft: String,
        readSource: InputInjector.PromptReadSource,
        targetClient: ClientFilterTab,
        isAntigravityTarget: Bool = true,
        isSelectionOptimize: Bool = false,
        selectionContextBefore: String? = nil,
        selectionContextAfter: String? = nil,
        selectionLeadingWhitespace: String = "",
        selectionTrailingWhitespace: String = "",
        selectionReplaceLocation: Int? = nil,
        selectionLastAppliedLength: Int = 0,
        preferUndoForSelectionReplace: Bool = false,
        targetAppPid: pid_t?,
        targetAppBundleId: String?,
        targetAppName: String?,
        tmuxPane: String?,
        tmuxSocket: String?,
        tmuxLineCount: Int,
        richSnapshot: LexicalRichSnapshot? = nil,
        conversationId: String?,
        cwd: String?
    ) {
        if draft.count > Self.optimizeMaxDraftChars {
            showToast(
                L("overlay.toast.optimizeTooLong", ["max": "\(Self.optimizeMaxDraftChars)"]),
                showPermissionAction: false
            )
            return
        }

        // 折叠态、设置页或精简态下触发时自动展开到完整窗口并进入优化视图
        if showingSettings {
            stopShortcutRecording()
            showingSettings = false
            preSettingsHorizontalOrigin = nil
        }
        if windowState.compactMode {
            windowState.compactMode = false
            saveWindowState()
        }
        let wasCollapsed = windowState.collapsed
        if wasCollapsed {
            windowState.collapsed = false
            saveWindowState()
        }

        let effectiveAllowContext = (isAntigravityTarget || targetClient == .cli) && optimizeWithContext
        optimizeState = PromptOptimizeState(
            phase: .loading,
            originalText: draft,
            readSource: readSource,
            targetClient: targetClient,
            isAntigravityTarget: isAntigravityTarget,
            isSelectionOptimize: isSelectionOptimize,
            selectionContextBefore: selectionContextBefore,
            selectionContextAfter: selectionContextAfter,
            selectionLeadingWhitespace: selectionLeadingWhitespace,
            selectionTrailingWhitespace: selectionTrailingWhitespace,
            selectionReplaceLocation: selectionReplaceLocation,
            selectionLastAppliedLength: max(0, selectionLastAppliedLength),
            selectionHasAppliedOnce: false,
            preferUndoForSelectionReplace: preferUndoForSelectionReplace,
            targetAppPid: targetAppPid,
            targetAppBundleId: targetAppBundleId,
            targetAppName: targetAppName,
            tmuxPane: tmuxPane,
            tmuxSocket: tmuxSocket,
            tmuxLineCount: max(1, tmuxLineCount),
            richSnapshot: richSnapshot,
            conversationId: effectiveAllowContext ? conversationId : nil,
            cwd: effectiveAllowContext ? cwd : nil,
            options: [],
            usedOptionIds: [],
            errorMessage: nil,
            usedContext: effectiveAllowContext && (conversationId != nil || cwd != nil),
            modelUsed: effectiveOptimizeModel
        )
        setShowingOptimize(true)
        toastTimer?.invalidate()
        toastTimer = nil
        toastMessage = nil
        toastTargetItemId = nil
        toastShowPermissionAction = false
        lastDataSignature = ""
        if wasCollapsed {
            rebuildUI()
            if windowState.petDockedToTop {
                syncDockedPetPosition(animated: false, persist: false)
            }
        } else {
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: activeExpandedHeight + shadowInset * 2
            ))
        }
        startOptimizeWorker(stateSnapshot: optimizeState)
    }

    /// 处理 CLI 终端场景的提示词读取：优先读取终端选区（AX / 静默 Cmd+C），为空时回退调用 Node `tmux-read` 抓取当前输入行
    /// - Parameter target: 已解析的目标终端元信息
    private func handleOptimizeTerminalPrompt(target: OptimizeTargetApplication) {
        let cliMeta = resolveCliOptimizeMeta(forTerminalBundleId: target.bundleId)
        let readToken = optimizeGeneration

        /// 选区未命中时在后台尝试读取当前活跃或绑定 tmux pane 的输入行
        let tryTmuxCapture: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.runTmuxReadCli(
                preferredPane: cliMeta.tmuxPane,
                preferredSocket: cliMeta.tmuxSocket,
                preferredCwd: cliMeta.cwd
            ) { [weak self] resp in
                guard let self = self, self.optimizeGeneration == readToken else { return }
                if let resp = resp,
                   resp.status == "ok",
                   let text = resp.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    let resolvedCid = (resp.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? cliMeta.conversationId
                    let resolvedCwd = (resp.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? cliMeta.cwd
                    self.enterOptimizeViewAndStartWorker(
                        draft: text,
                        readSource: .tmuxInput,
                        targetClient: .cli,
                        isAntigravityTarget: false,
                        isSelectionOptimize: false,
                        targetAppPid: target.pid,
                        targetAppBundleId: target.bundleId,
                        targetAppName: target.appName,
                        tmuxPane: resp.pane,
                        tmuxSocket: resp.socket,
                        tmuxLineCount: max(1, resp.lineCount ?? 1),
                        conversationId: resolvedCid,
                        cwd: resolvedCwd
                    )
                    return
                }
                let code = (resp?.code ?? "").uppercased()
                if (code == "IN_COPY_MODE" || code == "UNSAFE_PANE_COMMAND"),
                   let err = resp?.error, !err.isEmpty {
                    self.showToast(err, showPermissionAction: false)
                } else {
                    self.showToast(L("overlay.toast.optimizeTerminalEmpty"), showPermissionAction: false)
                }
            }
        }

        guard let targetPid = target.pid else {
            tryTmuxCapture()
            return
        }

        let delay: TimeInterval = target.switchedFromOtherApp ? 0.14 : 0.02
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            InputInjector.readTerminalSelectedText(
                pid: targetPid,
                allowSilentCopyFallback: !target.switchedFromOtherApp
            ) { [weak self] result in
                guard let self = self else { return }
                guard result.accessibilityGranted else {
                    self.lastAccessibilityTrusted = false
                    self.showToast(L("overlay.toast.optimizeNeedAuth"), showPermissionAction: true)
                    return
                }
                let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    self.enterOptimizeViewAndStartWorker(
                        draft: trimmed,
                        readSource: .terminalSelection,
                        targetClient: .cli,
                        isAntigravityTarget: false,
                        isSelectionOptimize: true,
                        preferUndoForSelectionReplace: true,
                        targetAppPid: targetPid,
                        targetAppBundleId: target.bundleId,
                        targetAppName: target.appName,
                        tmuxPane: cliMeta.tmuxPane,
                        tmuxSocket: cliMeta.tmuxSocket,
                        tmuxLineCount: max(1, trimmed.components(separatedBy: .newlines).count),
                        conversationId: cliMeta.conversationId,
                        cwd: cliMeta.cwd
                    )
                    return
                }
                tryTmuxCapture()
            }
        }
    }

    /// 目标应用解析结果结构体（统一覆盖 Antigravity APP / IDE 与 CLI 终端）
    private struct OptimizeTargetApplication {
        let pid: pid_t?
        let client: ClientFilterTab
        let isAntigravityTarget: Bool
        let isTerminalTarget: Bool
        let switchedFromOtherApp: Bool
        let bundleId: String?
        let appName: String?
    }

    /// 结合当前前台应用确定读取/回填的目标应用：
    /// 前台为 Antigravity APP / IDE、终端或任意第三方应用时一律原地处理，不再强行抢切回 Antigravity；
    /// 仅当前台焦点就在悬浮窗自身时，才按当前激活 Tab 回退至对应的 CLI / IDE / APP。
    /// - Returns: 目标应用的进程 ID、客户端类型与终端/宿主标记
    private func resolveOptimizeTargetApplication() -> OptimizeTargetApplication {
        let front = NSWorkspace.shared.frontmostApplication
        let desktopApp = findRunningAntigravityApp()
        let ideApp = findRunningAntigravityIdeApp()
        let selfPid = ProcessInfo.processInfo.processIdentifier

        // 1. 前台不是悬浮窗自身时，一律原地处理当前前台应用（Antigravity APP/IDE、CLI 终端或任意第三方应用）
        if let frontApp = front, frontApp.processIdentifier != selfPid {
            if let desk = desktopApp, desk.processIdentifier == frontApp.processIdentifier {
                return OptimizeTargetApplication(
                    pid: desk.processIdentifier,
                    client: .app,
                    isAntigravityTarget: true,
                    isTerminalTarget: false,
                    switchedFromOtherApp: false,
                    bundleId: desk.bundleIdentifier,
                    appName: desk.localizedName
                )
            }
            if let ide = ideApp, ide.processIdentifier == frontApp.processIdentifier {
                return OptimizeTargetApplication(
                    pid: ide.processIdentifier,
                    client: .ide,
                    isAntigravityTarget: true,
                    isTerminalTarget: false,
                    switchedFromOtherApp: false,
                    bundleId: ide.bundleIdentifier,
                    appName: ide.localizedName
                )
            }
            if enableCli && isKnownOrTrackedTerminalApp(frontApp) {
                return OptimizeTargetApplication(
                    pid: frontApp.processIdentifier,
                    client: .cli,
                    isAntigravityTarget: false,
                    isTerminalTarget: true,
                    switchedFromOtherApp: false,
                    bundleId: frontApp.bundleIdentifier,
                    appName: frontApp.localizedName
                )
            }
            // 任意第三方应用：原地读取其当前聚焦的合法文本输入框（不抢切回 Antigravity，且不继承 .cli 页签避免误走终端分支）
            return OptimizeTargetApplication(
                pid: frontApp.processIdentifier,
                client: .app,
                isAntigravityTarget: false,
                isTerminalTarget: false,
                switchedFromOtherApp: false,
                bundleId: frontApp.bundleIdentifier,
                appName: frontApp.localizedName
            )
        }

        // 2. 前台焦点在悬浮窗自身时，按当前激活 Tab 聚焦对应 CLI / IDE / APP
        if enableCli && activeClientTab == .cli {
            let cliMeta = resolveCliOptimizeMeta(forTerminalBundleId: nil)
            if let termApp = findRunningTerminalApp(bundleId: cliMeta.sourceAppBundleId, appName: cliMeta.sourceAppName) {
                return OptimizeTargetApplication(
                    pid: termApp.processIdentifier,
                    client: .cli,
                    isAntigravityTarget: false,
                    isTerminalTarget: true,
                    switchedFromOtherApp: NSWorkspace.shared.frontmostApplication?.processIdentifier != termApp.processIdentifier,
                    bundleId: termApp.bundleIdentifier,
                    appName: termApp.localizedName
                )
            }
            if cliMeta.tmuxPane != nil {
                return OptimizeTargetApplication(
                    pid: nil,
                    client: .cli,
                    isAntigravityTarget: false,
                    isTerminalTarget: true,
                    switchedFromOtherApp: false,
                    bundleId: cliMeta.sourceAppBundleId,
                    appName: cliMeta.sourceAppName
                )
            }
        }

        if activeClientTab == .ide, ideApp != nil {
            let focusRes = focusAntigravityIde(preferredCwd: currentThread?.cwd)
            if focusRes.activated, let ide = ideApp {
                return OptimizeTargetApplication(
                    pid: ide.processIdentifier,
                    client: .ide,
                    isAntigravityTarget: true,
                    isTerminalTarget: false,
                    switchedFromOtherApp: focusRes.switchedFromOtherApp,
                    bundleId: ide.bundleIdentifier,
                    appName: ide.localizedName
                )
            }
        }
        if desktopApp != nil {
            let focusRes = focusAntigravityDesktop()
            if focusRes.activated, let desk = desktopApp {
                return OptimizeTargetApplication(
                    pid: desk.processIdentifier,
                    client: .app,
                    isAntigravityTarget: true,
                    isTerminalTarget: false,
                    switchedFromOtherApp: focusRes.switchedFromOtherApp,
                    bundleId: desk.bundleIdentifier,
                    appName: desk.localizedName
                )
            }
        }
        if ideApp != nil {
            let focusRes = focusAntigravityIde(preferredCwd: currentThread?.cwd)
            if focusRes.activated, let ide = ideApp {
                return OptimizeTargetApplication(
                    pid: ide.processIdentifier,
                    client: .ide,
                    isAntigravityTarget: true,
                    isTerminalTarget: false,
                    switchedFromOtherApp: focusRes.switchedFromOtherApp,
                    bundleId: ide.bundleIdentifier,
                    appName: ide.localizedName
                )
            }
        }

        return OptimizeTargetApplication(
            pid: nil,
            client: activeClientTab,
            isAntigravityTarget: false,
            isTerminalTarget: false,
            switchedFromOtherApp: false,
            bundleId: nil,
            appName: nil
        )
    }

    /// 汇总当前 CLI 终端对应的会话上下文与 tmux 元数据（优先匹配当前终端 Bundle ID，其次使用当前选中/最新 CLI 会话）
    /// - Parameter bundleId: 当前前台终端 Bundle ID
    /// - Returns: 会话 ID、cwd、tmuxPane、tmuxSocket 与来源终端信息
    private func resolveCliOptimizeMeta(forTerminalBundleId bundleId: String?) -> (
        conversationId: String?,
        cwd: String?,
        tmuxPane: String?,
        tmuxSocket: String?,
        sourceAppBundleId: String?,
        sourceAppName: String?
    ) {
        let normalizedBid = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        /// 从单条 ThreadState 中提取归一化非空字段
        func extract(_ thread: ThreadState) -> (String?, String?, String?, String?, String?, String?) {
            let pane = thread.tmuxPane?.trimmingCharacters(in: .whitespacesAndNewlines)
            let socket = thread.tmuxSocket?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = thread.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                thread.conversationId,
                (cwd?.isEmpty == false) ? cwd : nil,
                (pane?.isEmpty == false) ? pane : nil,
                (socket?.isEmpty == false) ? socket : nil,
                thread.sourceAppBundleId,
                thread.sourceAppName
            )
        }

        if let current = currentThread, ClientFilterTab.fromClient(current.client) == .cli {
            let curBid = current.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if normalizedBid.isEmpty || curBid == normalizedBid {
                return extract(current)
            }
        }
        if !normalizedBid.isEmpty {
            for cid in historyIds(for: .cli).prefix(10) {
                if let thread = loadThreadState(conversationId: cid),
                   let sourceBid = thread.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   sourceBid == normalizedBid {
                    return extract(thread)
                }
            }
        }
        if let latestCli = allHistorySummaries.first(where: { ClientFilterTab.fromClient($0.client) == .cli }),
           let loaded = loadThreadState(conversationId: latestCli.conversationId) {
            return extract(loaded)
        }
        return (nil, nil, nil, nil, bundleId, nil)
    }

    /// 在后台派生 `node src/cli.mjs tmux-read` 读取目标或活跃白名单 tmux pane 当前输入草稿
    /// - Parameters:
    ///   - preferredPane: 可选绑定 pane ID
    ///   - preferredSocket: 可选 tmux socket 路径
    ///   - preferredCwd: 可选工作区路径（用于多 pane 打分）
    ///   - completion: 主线程回调解码结果
    private func runTmuxReadCli(
        preferredPane: String?,
        preferredSocket: String?,
        preferredCwd: String?,
        completion: @escaping (TmuxReadCliResponse?) -> Void
    ) {
        let cliScript = pluginRoot.appendingPathComponent("src").appendingPathComponent("cli.mjs")
        guard FileManager.default.fileExists(atPath: cliScript.path) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        var args = [cliScript.path, "tmux-read", "--data-dir", dataDir.path]
        if let pane = preferredPane, !pane.isEmpty {
            args.append(contentsOf: ["--pane", pane])
        }
        if let socket = preferredSocket, !socket.isEmpty {
            args.append(contentsOf: ["--socket", socket])
        }
        if let cwd = preferredCwd, !cwd.isEmpty {
            args.append(contentsOf: ["--cwd", cwd])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = args
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try proc.run()
                let ioGroup = DispatchGroup()
                var outData = Data()
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.wait()
                proc.waitUntilExit()
                let decoded = try? JSONDecoder().decode(TmuxReadCliResponse.self, from: outData)
                DispatchQueue.main.async {
                    completion(decoded)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(nil)
                }
            }
        }
    }

    /// 在后台派生 `node src/cli.mjs tmux-replace` 安全清空原输入行并回填新文本（通过 stdin 传文本避免参数泄露）
    /// - Parameters:
    ///   - text: 待写入的提示词文本
    ///   - pane: 目标 tmux pane ID
    ///   - socket: 可选 tmux socket 路径
    ///   - clearLines: 替换前待清空的原草稿逻辑行数
    ///   - autoSend: 是否在填入后发送回车
    ///   - completion: 主线程回调解码结果
    private func runTmuxReplaceCli(
        text: String,
        pane: String,
        socket: String?,
        clearLines: Int,
        autoSend: Bool,
        completion: @escaping (TmuxReplaceCliResponse?) -> Void
    ) {
        let cliScript = pluginRoot.appendingPathComponent("src").appendingPathComponent("cli.mjs")
        guard FileManager.default.fileExists(atPath: cliScript.path) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        var args = [
            cliScript.path,
            "tmux-replace",
            "--data-dir", dataDir.path,
            "--pane", pane,
            "--clear-lines", "\(max(0, min(20, clearLines)))",
        ]
        if let socket = socket, !socket.isEmpty {
            args.append(contentsOf: ["--socket", socket])
        }
        if autoSend {
            args.append("--send")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = args
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        let payloadData = Data(text.utf8)

        Self.tmuxReplaceQueue.async {
            do {
                try proc.run()
                try? stdinPipe.fileHandleForWriting.write(contentsOf: payloadData)
                try? stdinPipe.fileHandleForWriting.close()

                let ioGroup = DispatchGroup()
                var outData = Data()
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.wait()
                proc.waitUntilExit()
                let decoded = try? JSONDecoder().decode(TmuxReplaceCliResponse.self, from: outData)
                DispatchQueue.main.async {
                    completion(decoded)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(nil)
                }
            }
        }
    }

    /// 解析当前用于优化上下文注入的会话 ID 与工作区目录
    /// - Parameter targetClient: 目标客户端类型（APP / IDE）
    /// - Returns: 匹配到的会话 ID 与目录路径
    private func resolveOptimizeConversationMeta(for targetClient: ClientFilterTab) -> (conversationId: String?, cwd: String?) {
        if let current = currentThread, ClientFilterTab.fromClient(current.client) == targetClient {
            return (current.conversationId, current.cwd)
        }
        if let latestForTab = allHistorySummaries.first(where: { ClientFilterTab.fromClient($0.client) == targetClient }) {
            let loaded = loadThreadState(conversationId: latestForTab.conversationId)
            return (latestForTab.conversationId, loaded?.cwd)
        }
        return (currentThread?.conversationId, currentThread?.cwd)
    }

    /// 返回当前实际用于提示词优化的模型名称（独立配置优先，空串时跟随预测模型）
    var effectiveOptimizeModel: String {
        let trimmed = optimizeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? currentModel : trimmed
    }

    /// 在后台派生 `node src/cli.mjs optimize` 进程并通过 stdin 传递原始草稿，完成后在主线程更新优化视图
    /// - Parameter stateSnapshot: 发起本次请求时的优化状态快照
    private func startOptimizeWorker(stateSnapshot: PromptOptimizeState) {
        cancelActiveOptimizeProcess()
        let generation = optimizeGeneration

        let cliScript = pluginRoot.appendingPathComponent("src").appendingPathComponent("cli.mjs")
        guard FileManager.default.fileExists(atPath: cliScript.path) else {
            optimizeState.phase = .error
            optimizeState.errorMessage = L("overlay.toast.workerNotFound")
            lastDataSignature = ""
            rebuildUI()
            return
        }

        var args = [cliScript.path, "optimize", "--data-dir", dataDir.path]
        let allowContext = (stateSnapshot.isAntigravityTarget || stateSnapshot.targetClient == .cli) && optimizeWithContext
        if allowContext {
            if let cid = stateSnapshot.conversationId, !cid.isEmpty {
                args.append(contentsOf: ["--conversation", cid])
            }
            if let cwd = stateSnapshot.cwd, !cwd.isEmpty {
                args.append(contentsOf: ["--cwd", cwd])
            }
        } else {
            args.append("--no-context")
        }
        let trimmedOptModel = optimizeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOptModel.isEmpty {
            args.append(contentsOf: ["--model", trimmedOptModel])
        }
        if let chipsJson = stateSnapshot.richSnapshot?.chipsJsonString() {
            args.append(contentsOf: ["--chips-json", chipsJson])
        }
        if let selCtxJson = stateSnapshot.selectionContextJsonString() {
            args.append(contentsOf: ["--selection-context-json", selCtxJson])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = args

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        activeOptimizeProcess = proc

        let draftData = Data(stateSnapshot.originalText.utf8)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try proc.run()
                // 使用抛出式 write(contentsOf:) 避免子进程提前退出引发 SIGPIPE / ObjC 异常
                try? stdinPipe.fileHandleForWriting.write(contentsOf: draftData)
                try? stdinPipe.fileHandleForWriting.close()

                // 并发排空 stdout 与 stderr，防止任一管道超过系统缓冲区（64KB）引发子进程写阻塞死锁
                let ioGroup = DispatchGroup()
                var outData = Data()
                var errData = Data()
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.wait()
                proc.waitUntilExit()

                let decoded = try? JSONDecoder().decode(OptimizeCliResponse.self, from: outData)
                let stderrText = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                DispatchQueue.main.async {
                    guard let self = self, self.optimizeGeneration == generation else { return }
                    self.activeOptimizeProcess = nil

                    if let resp = decoded, resp.status == "ok", let options = resp.options, !options.isEmpty {
                        self.optimizeState.phase = .ready
                        self.optimizeState.options = options
                        self.optimizeState.usedOptionIds = []
                        self.optimizeState.errorMessage = nil
                        self.optimizeState.usedContext = resp.usedContext ?? self.optimizeState.usedContext
                        self.optimizeState.modelUsed = resp.modelUsed ?? self.effectiveOptimizeModel
                    } else {
                        let rawErr = decoded?.error
                            ?? (stderrText.isEmpty ? L("common.unknownError") : String(stderrText.prefix(160)))
                        self.optimizeState.phase = .error
                        self.optimizeState.errorMessage = rawErr
                    }
                    self.lastDataSignature = ""
                    self.animateExpandedResize(to: NSSize(
                        width: self.activeExpandedWidth + self.shadowInset * 2,
                        height: self.activeExpandedHeight + self.shadowInset * 2
                    ))
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self, self.optimizeGeneration == generation else { return }
                    self.activeOptimizeProcess = nil
                    self.optimizeState.phase = .error
                    self.optimizeState.errorMessage = error.localizedDescription
                    self.lastDataSignature = ""
                    self.animateExpandedResize(to: NSSize(
                        width: self.activeExpandedWidth + self.shadowInset * 2,
                        height: self.activeExpandedHeight + self.shadowInset * 2
                    ))
                }
            }
        }
    }

    /// 退出「提示词优化」视图并平滑过渡回「下一步建议」主视图（可选附带轻提示，避免同步重绘打断过渡动画）
    /// - Parameters:
    ///   - animated: 是否播放过渡动画
    ///   - pendingToast: 可选退回后展示的轻提示文案
    ///   - toastShowPermissionAction: 轻提示是否附带辅助功能授权按钮
    func exitOptimizeView(
        animated: Bool = true,
        toastMessage pendingToast: String? = nil,
        toastShowPermissionAction: Bool = false
    ) {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        setShowingOptimize(false)
        if let msg = pendingToast, !msg.isEmpty {
            showToast(msg, showPermissionAction: toastShowPermissionAction, renderImmediately: false)
        }
        lastDataSignature = ""
        refreshData(forceRender: true, animatedResize: animated)
    }

    /// 退出「提示词优化」视图并切回「下一步建议」主视图
    @objc func handleExitOptimizeView() {
        exitOptimizeView(animated: true)
    }

    /// 基于当前保存的原始草稿重新发起优化（不重新抢焦点读输入框，避免读到刚刚填入的候选文本）
    @objc func handleReoptimizeTap() {
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        let draft = optimizeState.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else {
            handleOptimizePromptTap()
            return
        }
        optimizeState.phase = .loading
        optimizeState.options = []
        optimizeState.usedOptionIds = []
        optimizeState.errorMessage = nil
        optimizeState.modelUsed = effectiveOptimizeModel
        let allowContext = (optimizeState.isAntigravityTarget || optimizeState.targetClient == .cli) && optimizeWithContext
        optimizeState.usedContext = allowContext && (optimizeState.conversationId != nil || optimizeState.cwd != nil)
        lastDataSignature = ""
        animateExpandedResize(to: NSSize(
            width: activeExpandedWidth + shadowInset * 2,
            height: activeExpandedHeight + shadowInset * 2
        ))
        startOptimizeWorker(stateSnapshot: optimizeState)
    }

    /// 将本次优化前的原始草稿写回目标输入框（不发送、停留在优化视图便于继续换档）
    @objc func handleRestoreOriginalPromptTap() {
        let original = optimizeState.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return }
        let restoreToast: String
        if optimizeState.readSource == .tmuxInput, let pane = optimizeState.tmuxPane, !pane.isEmpty {
            restoreToast = L("overlay.toast.optimizeTmuxRestored", ["pane": pane])
        } else {
            restoreToast = L("overlay.toast.optimizeRestored")
        }
        writeTextToOptimizeTarget(
            text: original,
            autoSend: false,
            successToast: restoreToast,
            exitAfterSuccess: false,
            isRestoreOriginal: true
        )
    }

    /// 将选中的某档优化结果回填到原输入框或选区：
    /// 无论「填入」还是「填入并发送」，成功后均返回之前的页面；「填入并发送」仅在允许自动发送的场景生效
    /// - Parameters:
    ///   - item: 被选中的优化条目
    ///   - autoSend: 是否在粘贴后自动发送回车
    func performApplyOptimizedPrompt(_ item: SuggestionItem, autoSend: Bool) {
        let trimmed = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let effectiveAutoSend = autoSend && optimizeState.allowAutoSend
        optimizeState.usedOptionIds.insert(item.id)
        let toastText: String
        if optimizeState.readSource == .tmuxInput, let pane = optimizeState.tmuxPane, !pane.isEmpty {
            toastText = effectiveAutoSend
                ? L("overlay.toast.optimizeTmuxSent", ["pane": pane])
                : L("overlay.toast.optimizeTmuxFilled", ["pane": pane])
        } else if optimizeState.isSelectionOptimize {
            toastText = effectiveAutoSend
                ? L("overlay.toast.optimizeSelectionSent")
                : L("overlay.toast.optimizeSelectionFilled")
        } else {
            toastText = effectiveAutoSend
                ? L("overlay.toast.filledAndSent")
                : L("overlay.toast.filled")
        }
        writeTextToOptimizeTarget(
            text: trimmed,
            autoSend: effectiveAutoSend,
            successToast: toastText,
            exitAfterSuccess: true,
            isRestoreOriginal: false
        )
    }

    /// 仅复制某档优化结果到剪贴板，标记为已使用并返回之前的页面（富文本模式同时写入原生 Lexical 载荷与可读纯文本）
    /// - Parameter item: 目标优化条目
    func performCopyOptimizedPrompt(_ item: SuggestionItem) {
        optimizeState.usedOptionIds.insert(item.id)
        if let snap = optimizeState.richSnapshot {
            if let payload = snap.buildPasteboardPayload(fromOptimizedText: item.prompt) {
                InputInjector.copyRichToPasteboard(payload)
            } else {
                InputInjector.copyToPasteboard(snap.expandDisplayText(item.prompt))
            }
        } else if optimizeState.isAntigravityTarget,
                  let listPayload = RichTextCodec.buildStructuredListPayloadIfNeeded(from: item.prompt) {
            InputInjector.copyRichToPasteboard(listPayload)
        } else {
            InputInjector.copyToPasteboard(item.prompt)
        }
        exitOptimizeView(
            animated: true,
            toastMessage: L("overlay.toast.copied"),
            toastShowPermissionAction: false
        )
    }

    /// 将指定文本安全写回发起优化时的目标应用输入框（支持 tmux、局部选区连续换档/还原、第三方通用文本框与 Antigravity 全量框）
    /// - Parameters:
    ///   - text: 待写入的文本
    ///   - autoSend: 是否在写入后自动按回车发送
    ///   - successToast: 成功后的轻提示文案
    ///   - exitAfterSuccess: 成功后是否退出优化视图切回「下一步建议」
    ///   - isRestoreOriginal: 本次操作是否为「还原原文」
    private func writeTextToOptimizeTarget(
        text: String,
        autoSend: Bool,
        successToast: String,
        exitAfterSuccess: Bool,
        isRestoreOriginal: Bool = false
    ) {
        // 1. tmux 输入行通道：经由 Node `tmux-replace` 先校验前台白名单与清空原输入行，再以 Bracketed Paste 安全填入
        if optimizeState.readSource == .tmuxInput,
           let pane = optimizeState.tmuxPane, !pane.isEmpty {
            let clearLines = max(1, optimizeState.tmuxLineCount)
            let socket = optimizeState.tmuxSocket
            let expectedGeneration = optimizeGeneration
            runTmuxReplaceCli(
                text: text,
                pane: pane,
                socket: socket,
                clearLines: clearLines,
                autoSend: autoSend
            ) { [weak self] resp in
                guard let self = self else { return }
                if let resp = resp, resp.status == "ok" {
                    // 同步记录当前已写入输入框的行数，确保连续切换档位或「还原原文」时能清空干净
                    if self.optimizeGeneration == expectedGeneration {
                        self.optimizeState.tmuxLineCount = max(1, text.components(separatedBy: .newlines).count)
                    }
                    if exitAfterSuccess {
                        self.exitOptimizeView(
                            animated: true,
                            toastMessage: successToast,
                            toastShowPermissionAction: false
                        )
                    } else {
                        self.optimizeDidFillInput = true
                        self.showToast(successToast, showPermissionAction: false)
                    }
                } else {
                    InputInjector.copyToPasteboard(text)
                    let detail = (resp?.error?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? L("common.unknownError")
                    self.showToast(
                        L("overlay.toast.optimizeTmuxBlocked", ["detail": detail]),
                        showPermissionAction: false
                    )
                }
            }
            return
        }

        guard InputInjector.isAccessibilityTrusted(prompt: false) else {
            lastAccessibilityTrusted = false
            InputInjector.copyToPasteboard(text)
            showToast(L("overlay.toast.copiedNeedAuth"), showPermissionAction: true)
            return
        }

        let isSelectionMode = optimizeState.isSelectionOptimize
        let targetClient = optimizeState.targetClient
        let isRichSource = (optimizeState.readSource == .richInputBox || optimizeState.readSource == .richSelection)
        let richSnap = isRichSource ? optimizeState.richSnapshot : nil
        var richPayload: RichPasteboardPayload? = nil
        if let snap = richSnap {
            guard let rebuilt = snap.buildPasteboardPayload(fromOptimizedText: text) else {
                // 占位符不守恒或重建失败时严禁覆盖，降级仅复制可读纯文本以保护输入框中的 Skill / @引用
                InputInjector.copyToPasteboard(snap.expandDisplayText(text))
                showToast(L("overlay.toast.optimizeRichFallbackCopied"), showPermissionAction: false)
                return
            }
            richPayload = rebuilt
        } else if optimizeState.isAntigravityTarget && !isSelectionMode {
            // 无芯片的 Antigravity 全量输入框回填：若优化文本包含 `- ` / `1. ` 等列表行，自动转为原生缩进列表节点
            richPayload = RichTextCodec.buildStructuredListPayloadIfNeeded(from: text)
        }

        /// 实际执行粘贴与收尾状态切换（clearBeforePaste 由调用场景决定）
        let executePaste: (Bool) -> Void = { [weak self] clearBeforePaste in
            guard let self = self else { return }
            let actualText = isSelectionMode ? self.optimizeState.wrappingSelectionWhitespace(text) : text
            let res: InputInjector.FillResult
            if let payload = richPayload {
                res = InputInjector.fillRichPrompt(
                    payload,
                    autoSend: autoSend,
                    clearBeforePaste: clearBeforePaste
                )
            } else {
                res = InputInjector.fillPrompt(
                    actualText,
                    autoSend: autoSend,
                    clearBeforePaste: clearBeforePaste,
                    preserveEdgeWhitespace: isSelectionMode
                )
            }
            switch res {
            case .filled, .filledAndSent:
                if isSelectionMode {
                    self.optimizeState.selectionHasAppliedOnce = true
                    self.optimizeState.selectionLastAppliedLength = (actualText as NSString).length
                }
                if exitAfterSuccess {
                    self.exitOptimizeView(
                        animated: true,
                        toastMessage: successToast,
                        toastShowPermissionAction: false
                    )
                } else {
                    self.optimizeDidFillInput = true
                    self.showToast(successToast, showPermissionAction: false)
                }
            case .copiedFallback:
                self.lastAccessibilityTrusted = false
                self.showToast(L("overlay.toast.copiedNeedAuth"), showPermissionAction: true)
            case .empty:
                break
            }
        }

        /// 将目标文本（富文本优先写原生载荷）复制到剪贴板作为安全降级
        let copyAsFallback: () -> Void = {
            if let payload = richPayload {
                InputInjector.copyRichToPasteboard(payload)
            } else if let snap = richSnap {
                InputInjector.copyToPasteboard(snap.expandDisplayText(text))
            } else {
                InputInjector.copyToPasteboard(text)
            }
        }

        // 2. 局部选区模式与非 tmux 终端：仅覆盖选区并支持连续换档及一键还原原文（绝不发 Cmd+A）
        if isSelectionMode || targetClient == .cli {
            let targetApp: NSRunningApplication?
            if let pid = optimizeState.targetAppPid,
               let byPid = NSRunningApplication(processIdentifier: pid),
               !byPid.isTerminated {
                targetApp = byPid
            } else if targetClient == .cli {
                targetApp = findRunningTerminalApp(
                    bundleId: optimizeState.targetAppBundleId,
                    appName: optimizeState.targetAppName
                )
            } else {
                targetApp = nil
            }
            guard let app = targetApp else {
                copyAsFallback()
                let fallbackMsg = (targetClient == .cli)
                    ? L("overlay.toast.optimizeTerminalCopied")
                    : L("overlay.toast.optimizeTargetLost")
                showToast(fallbackMsg, showPermissionAction: false)
                return
            }

            /// 在目标应用处于前台后，根据首次替换 / AX 重选 / ⌘Z 撤销策略安全写回选区
            let performSelectionWrite: () -> Void = { [weak self] in
                guard let self = self else { return }
                // 非选区终端（仅 targetClient == .cli 但非选区）保持直接粘贴
                if !isSelectionMode {
                    executePaste(false)
                    return
                }
                // 首次替换：直接粘贴覆盖当前高亮选区
                if !self.optimizeState.selectionHasAppliedOnce {
                    if isRestoreOriginal {
                        // 从未填入过时点还原原文，保持当前选区不变并轻提示
                        self.showToast(successToast, showPermissionAction: false)
                        return
                    }
                    executePaste(false)
                    return
                }
                // 富文本/含芯片选区或终端选区点击「还原原文」：直接 ⌘Z 一步无损撤销回原文（芯片亦原样恢复）
                if isRestoreOriginal && (self.optimizeState.preferUndoForSelectionReplace || self.optimizeState.readSource == .terminalSelection) {
                    if InputInjector.performUndoKeystroke() {
                        self.optimizeState.selectionHasAppliedOnce = false
                        self.optimizeState.selectionLastAppliedLength = (self.optimizeState.originalText as NSString).length
                        self.showToast(successToast, showPermissionAction: false)
                    } else {
                        copyAsFallback()
                        self.showToast(L("overlay.toast.copiedNeedAuth"), showPermissionAction: true)
                    }
                    return
                }
                // 原生纯文本选区且支持 AX 范围重选：精准重选上次写入的片段后覆盖
                if !self.optimizeState.preferUndoForSelectionReplace,
                   let el = self.activeOptimizeInputElement,
                   let loc = self.optimizeState.selectionReplaceLocation,
                   self.optimizeState.selectionLastAppliedLength > 0,
                   InputInjector.reselectRange(in: el, location: loc, length: self.optimizeState.selectionLastAppliedLength) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                        executePaste(false)
                    }
                    return
                }
                // 富文本或 AX 无法重选时的连续换档：先 ⌘Z 撤销上次粘贴，确认选区已恢复后再安全贴入新档
                let readableOrig = self.optimizeState.richSnapshot?.readableOriginal
                    ?? self.optimizeState.wrappingSelectionWhitespace(self.optimizeState.originalText)
                InputInjector.performUndoThenReplaceSelection(
                    element: self.activeOptimizeInputElement,
                    originalPlainText: readableOrig,
                    pasteAction: {
                        executePaste(false)
                    },
                    fallbackCopyAction: { [weak self] in
                        guard let self = self else { return }
                        self.optimizeState.selectionHasAppliedOnce = false
                        copyAsFallback()
                        self.showToast(L("overlay.toast.copied"), showPermissionAction: false)
                    }
                )
            }

            let switched = (NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier)
            if switched {
                if #available(macOS 14.0, *) {
                    app.activate()
                } else {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: performSelectionWrite)
            } else {
                performSelectionWrite()
            }
            return
        }

        // 3. 第三方通用文本输入框全量模式：
        //    - 标准 AX 应用：激活原应用并验证原文本框仍可聚焦后再全量覆盖（失效则仅复制，严禁盲发 Cmd+A）；
        //    - 无 AX 节点的白名单自绘应用（如微信 4.x，readSource == .opaqueInputBox）：确认目标应用处于前台后以无损剪贴板 ⌘A + ⌘V 覆盖。
        if !optimizeState.isAntigravityTarget {
            guard let pid = optimizeState.targetAppPid,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated else {
                copyAsFallback()
                showToast(L("overlay.toast.optimizeTargetLost"), showPermissionAction: false)
                return
            }

            let isOpaqueClipboardMode = (optimizeState.readSource == .opaqueInputBox)

            /// 确认原通用文本框仍存活并重新聚焦（或确认白名单自绘应用位于前台）后再执行全量覆盖粘贴
            let focusGenericAndPaste: () -> Void = { [weak self] in
                guard let self = self else { return }
                if isOpaqueClipboardMode {
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                        copyAsFallback()
                        self.showToast(L("overlay.toast.optimizeTargetLost"), showPermissionAction: false)
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                        executePaste(true)
                    }
                    return
                }
                let targetEl: AXUIElement?
                if let savedEl = self.activeOptimizeInputElement,
                   InputInjector.axRectAttribute(savedEl) != nil {
                    targetEl = savedEl
                } else {
                    let lookup = InputInjector.findFocusedGenericTextInput(
                        pid: pid,
                        bundleId: self.optimizeState.targetAppBundleId
                    )
                    targetEl = (lookup.status == .allowed) ? lookup.element : nil
                }
                guard let el = targetEl, InputInjector.focusElement(el) else {
                    copyAsFallback()
                    self.showToast(L("overlay.toast.optimizeTargetLost"), showPermissionAction: false)
                    return
                }
                self.activeOptimizeInputElement = el
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    executePaste(true)
                }
            }

            let switched = (NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier)
            if switched {
                if #available(macOS 14.0, *) {
                    app.activate()
                } else {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: focusGenericAndPaste)
            } else {
                focusGenericAndPaste()
            }
            return
        }

        // 4. Antigravity 全量输入框模式：聚焦对应的 Antigravity IDE 或桌面端并确认焦点落入真实输入框
        let targetPid: pid_t
        let switchedFromOtherApp: Bool
        if targetClient == .ide {
            let focusRes = focusAntigravityIde(preferredCwd: optimizeState.cwd)
            guard focusRes.activated, let idePid = findRunningAntigravityIdeApp()?.processIdentifier else {
                copyAsFallback()
                showToast(L("overlay.toast.copiedIdeNotFound"), showPermissionAction: false)
                return
            }
            targetPid = idePid
            switchedFromOtherApp = focusRes.switchedFromOtherApp
        } else {
            let focusRes = focusAntigravityDesktop()
            guard focusRes.activated, let desktopPid = findRunningAntigravityApp()?.processIdentifier else {
                copyAsFallback()
                showToast(L("overlay.toast.copiedDesktopNotFound"), showPermissionAction: false)
                return
            }
            targetPid = desktopPid
            switchedFromOtherApp = focusRes.switchedFromOtherApp
        }

        /// 确认输入框聚焦后再执行清空覆盖粘贴
        let focusAndPaste: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard InputInjector.focusPromptInput(pid: targetPid, strictChatOnly: targetClient == .ide) else {
                copyAsFallback()
                self.showToast(L("overlay.toast.copiedInputNotFound"), showPermissionAction: false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                executePaste(true)
            }
        }

        if switchedFromOtherApp {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: focusAndPaste)
        } else {
            focusAndPaste()
        }
    }

    // MARK: - 优化视图自适应高度与渲染

    /// 估算单张优化结果卡片在当前宽度下的展示行数（2～4 行）与精确高度，保证长文本多行展示且窗口不留多余空白
    /// - Parameters:
    ///   - item: 优化结果条目
    ///   - cardWidth: 卡片总宽度
    ///   - isHorizontal: 是否为横向布局
    /// - Returns: (卡片高度, 正文最大行数)
    private func optimizeCardMetrics(
        for item: SuggestionItem,
        cardWidth: CGFloat,
        isHorizontal: Bool
    ) -> (height: CGFloat, maxLines: Int) {
        if isHorizontal {
            return (OverlayScale.s(84), 3)
        }
        let actionButtonWidth = OverlayScale.s(30)
        let textWidth = max(OverlayScale.s(120), cardWidth - OverlayScale.s(28) - actionButtonWidth)
        let promptFont = OverlayScale.font(ofSize: 12.5, weight: .regular)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = OverlayScale.s(3)
        paragraphStyle.lineBreakMode = .byWordWrapping

        let attr = NSAttributedString(
            string: item.prompt,
            attributes: [
                .font: promptFont,
                .paragraphStyle: paragraphStyle,
            ]
        )
        let rect = attr.boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let singleLineHeight = max(1, promptFont.ascender - promptFont.descender + promptFont.leading + OverlayScale.s(3))
        let estimatedLines = max(1, Int(ceil((rect.height + OverlayScale.s(2)) / singleLineHeight)))
        let clampedLines = max(2, min(4, estimatedLines))
        let extraLines = max(0, clampedLines - 2)
        let perExtraLineHeight = max(OverlayScale.s(18), ceil(singleLineHeight))
        let height = SuggestionCardView.fixedHeight + CGFloat(extraLines) * perExtraLineHeight
        return (height, clampedLines)
    }

    /// 计算「提示词优化」视图在当前状态（加载 / 失败 / 1～3 张卡片）与布局方向下的自适应视觉高度
    var optimizeExpandedHeight: CGFloat {
        let isHorizontal = windowState.horizontalLayout
        let padH = OverlayScale.s(12)
        let topPad = OverlayScale.s(isHorizontal ? 8 : 12)
        let headerHeight = OverlayScale.s(24)
        let mainSpacing = OverlayScale.s(isHorizontal ? 5 : 8)
        let bottomPad = OverlayScale.s(isHorizontal ? 8 : 10)

        if isHorizontal {
            // 横向模式：顶栏(含内联原文) + 分隔线 + 固定紧凑内容区（加载/失败/横排卡片等高）
            let bodyHeight: CGFloat = OverlayScale.s(84)
            return topPad + headerHeight + mainSpacing + 1 + mainSpacing + bodyHeight + bottomPad
        }

        // 竖向模式：顶栏 + 分隔线 + 原文摘要栏 + 按状态自适应的内容区
        let bannerSpan = OverlayScale.s(6) + OverlayScale.s(20) + OverlayScale.s(6)
        let chromeHeight = topPad + headerHeight + mainSpacing + 1 + bannerSpan + bottomPad
        let contentWidth = expandedWidth - padH * 2

        switch optimizeState.phase {
        case .loading:
            return chromeHeight + OverlayScale.s(108)
        case .error:
            return chromeHeight + OverlayScale.s(122)
        case .ready, .idle:
            let options = optimizeState.options
            guard !options.isEmpty else {
                return chromeHeight + OverlayScale.s(108)
            }
            let cardGap = OverlayScale.s(6)
            var cardsHeight: CGFloat = 0
            for (idx, item) in options.enumerated() {
                let sizedItem: SuggestionItem
                if let snap = optimizeState.richSnapshot {
                    sizedItem = SuggestionItem(
                        id: item.id,
                        tag: item.tag,
                        prompt: snap.expandDisplayText(item.prompt),
                        reason: item.reason
                    )
                } else {
                    sizedItem = item
                }
                let metrics = optimizeCardMetrics(for: sizedItem, cardWidth: contentWidth, isHorizontal: false)
                cardsHeight += metrics.height
                if idx > 0 {
                    cardsHeight += cardGap
                }
            }
            return chromeHeight + cardsHeight
        }
    }

    /// 渲染悬浮窗内嵌「提示词优化」临时视图（完整适配竖向与横向布局、明暗外观与整体缩放）
    func buildOptimizeUI() {
        clearGeminiUsageRefs()
        clearClaudeUsageRefs()

        let isHorizontal = windowState.horizontalLayout
        let padH = OverlayScale.s(12)
        let topPad = OverlayScale.s(isHorizontal ? 8 : 12)
        let mainSpacing = OverlayScale.s(isHorizontal ? 5 : 8)
        let headerHeight = OverlayScale.s(24)
        // 右侧工具按钮规格对齐主界面 headerActions（横向 24×22 / 竖向 18×22），确保三页顶栏右侧位置一致且竖向不突破 350pt
        let backBtnWidth = OverlayScale.s(isHorizontal ? 22 : 18)
        let toolBtnHeight = OverlayScale.s(22)
        let actionBtnWidth = OverlayScale.s(isHorizontal ? 24 : 18)
        let actionIconSize = OverlayScale.f(isHorizontal ? 11.5 : 10.5)
        let shortcuts = OverlayShortcutConfig.current

        // 1. 顶部可拖拽栏：左侧「返回 + 标题 + 上下文微标签」，右侧「还原原文 / 重新优化 | 隐藏 / 关闭」
        let headerBar = DraggableHeaderView()
        headerBar.isDragEnabled = !windowState.positionLocked
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.onDragBegan = { [weak self] in
            self?.beginPanelEdgeDrag()
        }
        headerBar.dragOriginFilter = { [weak self] proposed, startOrigin, dx, dy in
            self?.filterPanelDragOrigin(proposed: proposed, startOrigin: startOrigin, dx: dx, dy: dy) ?? proposed
        }
        headerBar.onDragged = { [weak self] in
            self?.syncDockedPetPosition(animated: false, persist: false)
        }
        headerBar.onDragFinished = { [weak self] in
            self?.persistExpandedOrigin()
        }
        rootContainer.addSubview(headerBar)

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = OverlayScale.s(isHorizontal ? 5 : 3)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerRow)

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: topPad),
            headerBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            headerBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            headerBar.heightAnchor.constraint(equalToConstant: headerHeight),

            headerRow.topAnchor.constraint(equalTo: headerBar.topAnchor),
            headerRow.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerRow.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
        ])

        let backBtn = HoverIconButton(
            symbolName: "chevron.left",
            tooltip: L("overlay.tip.backToSuggestions"),
            tint: OverviewTheme.secondaryText(),
            width: backBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        backBtn.target = self
        backBtn.action = #selector(handleExitOptimizeView)

        let sparkleIcon = NSImageView()
        if let sym = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: OverlayScale.f(11.5), weight: .semibold)
            sparkleIcon.image = sym.withSymbolConfiguration(cfg)
            sparkleIcon.contentTintColor = OverviewTheme.accent()
        }
        sparkleIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sparkleIcon.widthAnchor.constraint(equalToConstant: OverlayScale.s(14)),
            sparkleIcon.heightAnchor.constraint(equalToConstant: OverlayScale.s(14)),
        ])

        let titleLabel = NSTextField(labelWithString: L("overlay.optimize.title"))
        titleLabel.font = OverlayScale.font(ofSize: 12, weight: .semibold)
        titleLabel.textColor = OverviewTheme.headerTitle()
        titleLabel.usesSingleLineMode = true
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = false
        titleLabel.cell?.isScrollable = false
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        // 压缩优先级低于 NSWindow 锁宽优先级（500），多语言超长标题时截断而不撑宽悬浮窗
        titleLabel.setContentCompressionResistancePriority(.init(300), for: .horizontal)

        let badgePadH: CGFloat = isHorizontal ? 6 : 5
        let badgeMaxW: CGFloat = OverlayScale.s(isHorizontal ? 110 : 64)
        let scopeBadge = PillBadgeView(
            text: optimizeState.isSelectionOptimize ? L("overlay.optimize.scopeSelection") : L("overlay.optimize.scopeAll"),
            tint: optimizeState.isSelectionOptimize ? NSColor.systemOrange : OverviewTheme.accent(),
            paddingH: badgePadH,
            maxWidth: badgeMaxW
        )
        scopeBadge.setContentHuggingPriority(.required, for: .horizontal)

        let ctxBadge = PillBadgeView(
            text: optimizeState.usedContext ? L("overlay.optimize.contextOn") : L("overlay.optimize.contextOff"),
            tint: optimizeState.usedContext ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            paddingH: badgePadH,
            maxWidth: badgeMaxW
        )
        ctxBadge.setContentHuggingPriority(.required, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        headerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let restoreShortcut = ShortcutBinding.parse("rcmd+z")?.displayText
        let restoreBtn = HoverIconButton(
            symbolName: "arrow.uturn.backward",
            tooltip: ShortcutBinding.tooltip(L("overlay.optimize.restoreOriginal"), shortcut: restoreShortcut),
            tint: OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        restoreBtn.isInteractive = !optimizeState.originalText.isEmpty
        restoreBtn.target = self
        restoreBtn.action = #selector(handleRestoreOriginalPromptTap)

        let reoptBtn = HoverIconButton(
            symbolName: "arrow.clockwise",
            tooltip: ShortcutBinding.tooltip(L("overlay.optimize.reoptimize"), shortcut: shortcuts.display(for: .regenerate)),
            tint: OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        reoptBtn.isInteractive = (optimizeState.phase != .loading)
        reoptBtn.target = self
        reoptBtn.action = #selector(handleReoptimizeTap)

        let actionDivider = NSView()
        actionDivider.wantsLayer = true
        actionDivider.layer?.backgroundColor = OverviewTheme.secondaryText().withAlphaComponent(0.28).cgColor
        actionDivider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            actionDivider.widthAnchor.constraint(equalToConstant: 1),
            actionDivider.heightAnchor.constraint(equalToConstant: OverlayScale.s(12)),
        ])

        let collapseBtn = HoverIconButton(
            symbolName: "minus",
            tooltip: ShortcutBinding.tooltip(L("overlay.tip.hide"), shortcut: shortcuts.display(for: .toggleCollapsed)),
            tint: OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        collapseBtn.target = self
        collapseBtn.action = #selector(handleCollapseTap)

        let closeBtn = HoverIconButton(
            symbolName: "xmark",
            tooltip: L("overlay.tip.quit"),
            tint: OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        closeBtn.target = self
        closeBtn.action = #selector(handleCloseTap(_:))

        let headerActions = NSStackView()
        headerActions.orientation = .horizontal
        headerActions.alignment = .centerY
        headerActions.spacing = OverlayScale.s(isHorizontal ? 2 : 1)
        headerActions.translatesAutoresizingMaskIntoConstraints = false
        headerActions.setContentHuggingPriority(.required, for: .horizontal)
        headerActions.setContentCompressionResistancePriority(.required, for: .horizontal)

        headerActions.addArrangedSubview(restoreBtn)
        headerActions.addArrangedSubview(reoptBtn)
        headerActions.addArrangedSubview(actionDivider)
        let dividerGap: CGFloat = OverlayScale.s(isHorizontal ? 4 : 2)
        headerActions.setCustomSpacing(dividerGap, after: reoptBtn)
        headerActions.setCustomSpacing(dividerGap, after: actionDivider)
        headerActions.addArrangedSubview(collapseBtn)
        headerActions.addArrangedSubview(closeBtn)

        headerRow.addArrangedSubview(backBtn)
        headerRow.addArrangedSubview(sparkleIcon)
        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(scopeBadge)
        headerRow.addArrangedSubview(ctxBadge)
        if isHorizontal {
            // 横向模式下在顶栏中间直接展示单行原文摘要或即时 Toast，节省下方卡片空间
            let inlineDraftView = makeOptimizeBannerRow()
            inlineDraftView.setContentHuggingPriority(.defaultLow, for: .horizontal)
            inlineDraftView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            headerRow.addArrangedSubview(inlineDraftView)
        } else {
            headerRow.addArrangedSubview(headerSpacer)
        }
        headerRow.addArrangedSubview(headerActions)

        let headerDivider = NSView()
        headerDivider.wantsLayer = true
        headerDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(headerDivider)
        NSLayoutConstraint.activate([
            headerDivider.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: mainSpacing),
            headerDivider.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            headerDivider.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),
        ])

        var contentTopAnchor = headerDivider.bottomAnchor
        var contentTopGap = mainSpacing

        // 2. 竖向模式下在分隔线下方展示单行原文摘要 / 轻提示条（悬停可看完整原文）
        if !isHorizontal {
            let bannerRow = makeOptimizeBannerRow()
            bannerRow.translatesAutoresizingMaskIntoConstraints = false
            rootContainer.addSubview(bannerRow)
            NSLayoutConstraint.activate([
                bannerRow.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: OverlayScale.s(6)),
                bannerRow.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
                bannerRow.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
                bannerRow.heightAnchor.constraint(equalToConstant: OverlayScale.s(20)),
            ])
            contentTopAnchor = bannerRow.bottomAnchor
            contentTopGap = OverlayScale.s(6)
        }

        // 3. 主内容容器（加载态 / 错误态 / 2~3 档优化卡片）
        let bodyContainer = NSView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(bodyContainer)
        NSLayoutConstraint.activate([
            bodyContainer.topAnchor.constraint(equalTo: contentTopAnchor, constant: contentTopGap),
            bodyContainer.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            bodyContainer.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            bodyContainer.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -OverlayScale.s(isHorizontal ? 8 : 10)),
        ])

        let contentWidth = activeExpandedWidth - padH * 2
        switch optimizeState.phase {
        case .loading:
            buildOptimizeLoadingBody(in: bodyContainer)
        case .error:
            buildOptimizeErrorBody(in: bodyContainer)
        case .ready, .idle:
            buildOptimizeCardsBody(in: bodyContainer, isHorizontal: isHorizontal, contentWidth: contentWidth)
        }
    }

    /// 构造原文摘要或即时轻提示单行栏（有 Toast 时优先展示反馈，否则展示截断原文并支持悬停看全文）
    /// - Returns: 单行摘要视图
    private func makeOptimizeBannerRow() -> NSView {
        if let msg = toastMessage, !msg.isEmpty {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = OverlayScale.s(6)
            let label = NSTextField(labelWithString: msg)
            label.font = OverlayScale.font(ofSize: 11, weight: .semibold)
            label.textColor = toastShowPermissionAction ? NSColor.systemOrange : NSColor.systemGreen
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.cell?.wraps = false
            label.cell?.isScrollable = false
            label.cell?.truncatesLastVisibleLine = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(label)
            if toastShowPermissionAction {
                let authBtn = NSButton(title: L("overlay.btn.authorize"), target: self, action: #selector(handleOpenAccessibilityGuide))
                authBtn.bezelStyle = .rounded
                authBtn.controlSize = OverlayScale.controlSize()
                authBtn.font = OverlayScale.font(ofSize: 10, weight: .medium)
                authBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(authBtn)
            }
            return row
        }

        let displayOriginal = optimizeState.richSnapshot?.readableOriginal ?? optimizeState.originalText
        let singleLineDraft = displayOriginal
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = NSTextField(labelWithString: "\(L("overlay.optimize.originalPrefix"))\(singleLineDraft)")
        label.font = OverlayScale.font(ofSize: 11, weight: .regular)
        label.textColor = OverviewTheme.secondaryText()
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.cell?.wraps = false
        label.cell?.isScrollable = false
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hoverWrap = HoverTooltipContainerView(contentView: label)
        hoverWrap.tooltipText = displayOriginal
        hoverWrap.tooltipMaxWidth = OverlayScale.s(300)
        hoverWrap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return hoverWrap
    }

    /// 构建优化加载态居中视图（旋转指示器 + 模型文案 + 取消按钮）
    /// - Parameter container: 内容宿主容器
    private func buildOptimizeLoadingBody(in container: NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = OverlayScale.s(8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let spinner = GeneratingSpinnerView(
            size: OverlayScale.s(22),
            color: OverviewTheme.accent(),
            lineWidth: OverlayScale.s(2.2)
        )
        let label = NSTextField(labelWithString: L("overlay.optimize.loading"))
        label.font = OverlayScale.font(ofSize: 12, weight: .medium)
        label.textColor = OverviewTheme.secondaryText()
        label.alignment = .center
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let cancelBtn = NSButton(title: L("overlay.optimize.cancelBtn"), target: self, action: #selector(handleExitOptimizeView))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = OverlayScale.controlSize()
        cancelBtn.font = OverlayScale.font(ofSize: 11, weight: .medium)

        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(cancelBtn)
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: OverlayScale.s(12)),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -OverlayScale.s(12)),
        ])
    }

    /// 构建优化失败居中视图（报错说明 + 重试按钮）
    /// - Parameter container: 内容宿主容器
    private func buildOptimizeErrorBody(in container: NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = OverlayScale.s(6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: L("overlay.optimize.failedTitle"))
        titleLabel.font = OverlayScale.font(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = NSColor.systemOrange
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let errDetail = NSTextField(wrappingLabelWithString: optimizeState.errorMessage ?? L("common.unknownError"))
        errDetail.font = OverlayScale.font(ofSize: 11, weight: .regular)
        errDetail.textColor = OverviewTheme.secondaryText()
        errDetail.alignment = .center
        errDetail.maximumNumberOfLines = 3
        errDetail.lineBreakMode = .byTruncatingTail
        errDetail.preferredMaxLayoutWidth = max(OverlayScale.s(120), activeExpandedWidth - OverlayScale.s(48))
        errDetail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let retryBtn = NSButton(title: L("overlay.optimize.retryBtn"), target: self, action: #selector(handleReoptimizeTap))
        retryBtn.bezelStyle = .rounded
        retryBtn.controlSize = OverlayScale.controlSize()
        retryBtn.font = OverlayScale.font(ofSize: 11, weight: .medium)

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(errDetail)
        stack.addArrangedSubview(retryBtn)
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: OverlayScale.s(12)),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -OverlayScale.s(12)),
        ])
    }

    /// 构建优化完成后的 2～3 档候选卡片列表（复用 SuggestionCardView，支持悬停完整多行预览与 1/2/3 热键）
    /// - Parameters:
    ///   - container: 内容宿主容器
    ///   - isHorizontal: 当前是否为横向三列布局
    ///   - contentWidth: 内容区可用宽度
    private func buildOptimizeCardsBody(in container: NSView, isHorizontal: Bool, contentWidth: CGFloat) {
        let options = optimizeState.options
        let accentColor = (optimizeState.isAntigravityTarget || optimizeState.targetClient == .cli)
            ? optimizeState.targetClient.activeColor
            : OverviewTheme.accent()
        let allowSend = optimizeState.allowAutoSend
        let stack = NSStackView()
        stack.orientation = isHorizontal ? .horizontal : .vertical
        stack.alignment = isHorizontal ? .centerY : .leading
        stack.distribution = isHorizontal ? .fillEqually : .fill
        stack.spacing = OverlayScale.s(isHorizontal ? 8 : 6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let cardSpacing = OverlayScale.s(8)
        let cardWidth: CGFloat = isHorizontal
            ? max(OverlayScale.s(180), (contentWidth - cardSpacing * CGFloat(max(0, options.count - 1))) / CGFloat(max(1, options.count)))
            : contentWidth

        for (idx, item) in options.enumerated() {
            // 富文本模式下将卡片展示文本中的 [[CHIP_N]] 展开为可读标签（如 /grill-me、@index.html），动作回调仍传原始 item 以精确重建节点
            let displayItem: SuggestionItem
            if let snap = optimizeState.richSnapshot {
                displayItem = SuggestionItem(
                    id: item.id,
                    tag: item.tag,
                    prompt: snap.expandDisplayText(item.prompt),
                    reason: item.reason
                )
            } else {
                displayItem = item
            }
            let metrics = optimizeCardMetrics(for: displayItem, cardWidth: cardWidth, isHorizontal: isHorizontal)
            let card = SuggestionCardView(
                index: idx,
                item: displayItem,
                cardWidth: cardWidth,
                cardHeight: metrics.height,
                maxPromptLines: metrics.maxLines,
                accentColor: accentColor,
                showRecommendedBadge: false,
                isUsed: optimizeState.usedOptionIds.contains(item.id),
                showSendButton: allowSend,
                onFill: { [weak self] _ in
                    self?.performApplyOptimizedPrompt(item, autoSend: false)
                },
                onSend: { [weak self] _ in
                    self?.performApplyOptimizedPrompt(item, autoSend: true)
                },
                onCopy: { [weak self] _ in
                    self?.performCopyOptimizedPrompt(item)
                }
            )
            stack.addArrangedSubview(card)
            if !isHorizontal {
                card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        container.addSubview(stack)
        if isHorizontal {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: container.topAnchor),
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
        }
    }
}
