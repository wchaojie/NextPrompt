import Cocoa
import Foundation

// MARK: - 悬浮窗内嵌设置视图与配置持久化

/// 面向界面缩放的刻度滑块：在 AppKit 同步追踪循环结束（鼠标真正松手）后可靠通知控制器应用缩放，
/// 避免拖动到目标刻度后原地松手未补发 action 导致窗口尺寸未更新
private final class ScaleTickSlider: NSSlider {
    /// 鼠标松手（结束拖动或点击轨道）后触发的回调，传入松手瞬间的滑块值
    var onTrackingEnded: ((Double) -> Void)?

    /// 拦截鼠标按下事件，待系统追踪循环结束（松开鼠标）后再回调应用新缩放比
    /// - Parameter event: 鼠标按下事件
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onTrackingEnded?(doubleValue)
    }
}

/// 配额刷新间隔预设（分钟）
private let kQuotaRefreshPresets: [Int] = [1, 3, 5, 10, 15, 30]
/// 竖向会话列表默认可见行数预设
private let kVisibleSessionsPresets: [Int] = [3, 5, 8, 10]
/// 竖向会话列表显示总数上限预设
private let kMaxSessionsPresets: [Int] = [5, 10, 15, 20]

/// 设置页快捷键录制胶囊按钮：常态展示当前组合键，点击进入蓝框录制态，右键提供「任意 ⌘ / 恢复默认 / 禁用」菜单
final class ShortcutRecorderButton: NSView {
    /// 本按钮对应的快捷键动作键
    let actionKey: ShortcutActionKey
    /// 当前是否处于录制中
    private(set) var isRecording: Bool = false
    /// 当前配置值是否为空（已禁用）
    private(set) var isDisabledValue: Bool = false
    /// 当前可否切换为「任意 ⌘」（当当前配置含左/右 Command 时为 true）
    private var canConvertToAnyCmd: Bool = false
    /// 当前值是否与默认值不同
    private var isModifiedFromDefault: Bool = false
    /// 左键点击回调（开始或取消录制）
    var onToggleRecord: ((ShortcutActionKey) -> Void)?
    /// 右键菜单「切换为任意 ⌘」回调
    var onConvertToAnyCmd: ((ShortcutActionKey) -> Void)?
    /// 右键菜单「恢复此项默认」回调
    var onResetDefault: ((ShortcutActionKey) -> Void)?
    /// 右键菜单「禁用此快捷键」回调
    var onDisableShortcut: ((ShortcutActionKey) -> Void)?

    private let titleLabel: NSTextField
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    private var hoverTip: String = ""

    /// 初始化单个快捷键录制胶囊按钮
    /// - Parameter actionKey: 关联的快捷键动作键
    init(actionKey: ShortcutActionKey) {
        self.actionKey = actionKey
        self.titleLabel = NSTextField(labelWithString: "")
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(5)
        self.layer?.cornerCurve = .continuous
        self.layer?.borderWidth = 1

        titleLabel.font = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .medium)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        let minW = OverlayScale.s(actionKey.isModifiersOnly ? 96 : 86)
        let h = OverlayScale.s(22)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: h),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minW),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OverlayScale.s(8)),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OverlayScale.s(8)),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 视图移出窗口时收起悬停气泡
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
    }

    /// 非激活悬浮窗首次点击即可触发录制
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 悬停切换手型光标
    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    /// 维护悬停追踪区域
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    /// 按最新快捷键配置与录制状态刷新胶囊文字、边框与提示文案
    /// - Parameters:
    ///   - config: 当前完整快捷键配置
    ///   - recording: 本项是否正处于录制中
    func apply(config: OverlayShortcutConfig, recording: Bool) {
        self.isRecording = recording
        let raw = config.rawValue(for: actionKey)
        self.isDisabledValue = raw.isEmpty
        self.isModifiedFromDefault = (raw != actionKey.defaultValue)
        if let b = config.binding(for: actionKey) {
            self.canConvertToAnyCmd = (
                b.cmd == .left
                || b.cmd == .right
                || b.doubleTapModifier == "lcmd"
                || b.doubleTapModifier == "rcmd"
            )
        } else {
            self.canConvertToAnyCmd = false
        }

        if recording {
            titleLabel.stringValue = actionKey.isModifiersOnly
                ? L("overlay.settings.recordPromptMod")
                : L("overlay.settings.recordPromptCombo")
            hoverTip = L("overlay.settings.recordHoverRecording")
        } else {
            titleLabel.stringValue = config.listDisplay(for: actionKey)
            hoverTip = actionKey.isModifiersOnly
                ? L("overlay.settings.recordTipMod")
                : L("overlay.settings.recordTipCombo")
        }
        updateStyle()
    }

    /// 鼠标移入时轻亮底色并弹出操作提示
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateStyle()
        if !hoverTip.isEmpty {
            FloatingTooltipPresenter.shared.scheduleShow(text: hoverTip, anchor: self)
        }
    }

    /// 鼠标移出时恢复常态并收起提示
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateStyle()
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 左键点击切换当前项的录制状态
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        onToggleRecord?(actionKey)
    }

    /// 右键弹出快捷操作菜单（切换任意 ⌘、恢复默认、禁用）
    override func rightMouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        let menu = NSMenu()
        if canConvertToAnyCmd {
            let anyCmdItem = NSMenuItem(
                title: L("overlay.settings.menuAnyCmd"),
                action: #selector(handleMenuAnyCmd),
                keyEquivalent: ""
            )
            anyCmdItem.target = self
            menu.addItem(anyCmdItem)
        }
        if isModifiedFromDefault {
            let resetItem = NSMenuItem(
                title: L("overlay.settings.menuResetOne"),
                action: #selector(handleMenuResetDefault),
                keyEquivalent: ""
            )
            resetItem.target = self
            menu.addItem(resetItem)
        }
        if !isDisabledValue {
            let disableItem = NSMenuItem(
                title: L("overlay.settings.menuDisable"),
                action: #selector(handleMenuDisable),
                keyEquivalent: ""
            )
            disableItem.target = self
            menu.addItem(disableItem)
        }
        guard !menu.items.isEmpty else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// 响应右键菜单「切换为任意 ⌘」
    @objc private func handleMenuAnyCmd() {
        onConvertToAnyCmd?(actionKey)
    }

    /// 响应右键菜单「恢复此项默认」
    @objc private func handleMenuResetDefault() {
        onResetDefault?(actionKey)
    }

    /// 响应右键菜单「禁用此快捷键」
    @objc private func handleMenuDisable() {
        onDisableShortcut?(actionKey)
    }

    /// 外观切换时同步更新边框与文字配色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    /// 根据录制态、悬停态与禁用态刷新视觉样式
    private func updateStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = OverviewTheme.isDark(effectiveAppearance)
            let accent = OverviewTheme.accent(effectiveAppearance)
            if isRecording {
                layer?.backgroundColor = accent.withAlphaComponent(dark ? 0.24 : 0.14).cgColor
                layer?.borderColor = accent.cgColor
                titleLabel.textColor = accent
            } else if isHovered {
                layer?.backgroundColor = OverviewTheme.itemHoverBg(effectiveAppearance).cgColor
                layer?.borderColor = OverviewTheme.cardBorder(effectiveAppearance).cgColor
                titleLabel.textColor = isDisabledValue
                    ? OverviewTheme.secondaryText(effectiveAppearance)
                    : OverviewTheme.primaryText(effectiveAppearance)
            } else {
                layer?.backgroundColor = (dark
                    ? NSColor.white.withAlphaComponent(0.06)
                    : NSColor.black.withAlphaComponent(0.045)).cgColor
                layer?.borderColor = (dark
                    ? NSColor.white.withAlphaComponent(0.11)
                    : NSColor.black.withAlphaComponent(0.10)).cgColor
                titleLabel.textColor = isDisabledValue
                    ? OverviewTheme.secondaryText(effectiveAppearance).withAlphaComponent(0.65)
                    : OverviewTheme.primaryText(effectiveAppearance)
            }
        }
    }
}

/// 设置页读取的 config.json 快照（仅包含悬浮窗内嵌设置页展示的字段）
private struct OverlaySettingsSnapshot {
    var language: String
    var model: String
    var optimizeModel: String
    var optimizeWithContext: Bool
    var suggestionCount: Int
    var enableApp: Bool
    var enableCli: Bool
    var enableIde: Bool
    var quotaRefreshMinutes: Int
    var overlayGlassEnabled: Bool
    var overlaySyncFocusedConversation: Bool
    var overlaySwitchTabWhileGenerating: Bool
    var overlayShowSectionHeaders: Bool
    var overlayVisibleSessions: Int
    var overlayMaxSessions: Int
    var overlayOptimizeAnchorEnabled: Bool
    var overlayOpacity: Double
    var overlayScale: Double
    var overlayShortcuts: OverlayShortcutConfig
}

extension OverlayController {
    /// 切换设置页与建议列表页；若当前处于折叠或精简态，先展开到完整窗口再进入设置
    @objc func handleToggleSettings() {
        stopShortcutRecording()
        ConfirmBubblePresenter.shared.hide()
        FloatingTooltipPresenter.shared.hide()
        let entering = !showingSettings
        if entering {
            if showingOptimize {
                setShowingOptimize(false)
            }
            if windowState.compactMode {
                windowState.compactMode = false
                saveWindowState()
            }
            if windowState.collapsed {
                windowState.collapsed = false
                saveWindowState()
            }
            showingSettings = true
        } else {
            showingSettings = false
        }
        lastDataSignature = ""
        animateExpandedResize(to: NSSize(
            width: activeExpandedWidth + shadowInset * 2,
            height: activeExpandedHeight + shadowInset * 2
        ))
    }

    /// 使用与 Node 后端（config.mjs）共享的 `<dataDir>/locks/config.lock` 串行化 config.json 的读改写临界区，
    /// 避免侧边栏（Node）与悬浮窗（Swift）并发写配置时出现跨端覆盖或写坏三端全关。
    /// - Parameter body: 受保护的同步读写闭包
    /// - Returns: 闭包返回值
    @discardableResult
    private func withConfigFileLock<T>(_ body: () -> T) -> T {
        let fm = FileManager.default
        let locksDir = dataDir.appendingPathComponent("locks")
        try? fm.createDirectory(at: locksDir, withIntermediateDirectories: true)
        let lockURL = locksDir.appendingPathComponent("config.lock")
        let token = "\(ProcessInfo.processInfo.processIdentifier)-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))"
        let deadline = Date().addingTimeInterval(0.8)
        let staleSeconds: TimeInterval = 10.0
        var acquired = false

        while !acquired {
            let fd = open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if fd >= 0 {
                let payload = "{\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"createdAt\":\(Int(Date().timeIntervalSince1970 * 1000)),\"token\":\"\(token)\"}\n"
                payload.withCString { cstr in
                    _ = Darwin.write(fd, cstr, strlen(cstr))
                }
                Darwin.close(fd)
                acquired = true
                break
            }
            if errno != EEXIST {
                break
            }
            // 超时死锁清理
            if let attrs = try? fm.attributesOfItem(atPath: lockURL.path),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) > staleSeconds {
                try? fm.removeItem(at: lockURL)
                continue
            }
            if Date() >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }

        defer {
            if acquired,
               let raw = try? Data(contentsOf: lockURL),
               let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
               (obj["token"] as? String) == token {
                try? fm.removeItem(at: lockURL)
            }
        }
        return body()
    }

    /// 在持有 config.lock 临界区内完成 config.json 的原子写盘并同步 lastConfigMtime（内部调用）
    /// - Parameter dict: 准备落盘的完整配置字典
    private func writeConfigDictLocked(_ dict: [String: Any]) {
        let cfgURL = dataDir.appendingPathComponent("config.json")
        guard let out = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) else {
            return
        }
        let tmpURL = dataDir.appendingPathComponent(".config.overlay.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(6)).tmp")
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            try out.write(to: tmpURL, options: .atomic)
            if FileManager.default.fileExists(atPath: cfgURL.path) {
                _ = try FileManager.default.replaceItemAt(cfgURL, withItemAt: tmpURL)
            } else {
                try FileManager.default.moveItem(at: tmpURL, to: cfgURL)
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cfgURL.path),
               let mtime = attrs[.modificationDate] as? Date {
                lastConfigMtime = mtime
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            showToast(L("overlay.toast.saveConfigFailed"), showPermissionAction: false)
        }
    }

    /// 原子合并写入 config.json 中的一个或多个字段（通过共享 config.lock 保护读改写临界区并同步 mtime）
    /// - Parameter patch: 需要更新的键值字典
    func updateConfigValues(_ patch: [String: Any]) {
        guard !patch.isEmpty else { return }
        withConfigFileLock {
            let cfgURL = dataDir.appendingPathComponent("config.json")
            var dict: [String: Any] = [:]
            if let data = try? Data(contentsOf: cfgURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                dict = obj
            }
            for (key, value) in patch {
                dict[key] = value
            }
            writeConfigDictLocked(dict)
        }
    }

    /// 从 config.json 读取最新设置快照（缺失字段按 src/config.mjs 默认值兜底）
    /// - Returns: 设置页展示用快照
    private func loadSettingsSnapshot() -> OverlaySettingsSnapshot {
        let cfgURL = dataDir.appendingPathComponent("config.json")
        var raw: [String: Any] = [:]
        if let data = try? Data(contentsOf: cfgURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            raw = obj
        }
        let language = I18n.normalizeLanguageSetting(raw["language"] as? String) ?? currentLanguage
        let model = ((raw["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? currentModel
        let optModel = ((raw["optimizeModel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? optimizeModel
        let optWithCtx = (raw["optimizeWithContext"] as? Bool) ?? optimizeWithContext
        let rawCount = (raw["suggestionCount"] as? Int) ?? 3
        let suggestionCount = max(1, min(3, rawCount))
        let hasAnyClientField = (raw["enableApp"] != nil)
            || (raw["enableCli"] != nil)
            || (raw["enableIde"] != nil)
        let resolvedClients: (app: Bool, cli: Bool, ide: Bool)
        if !hasAnyClientField {
            resolvedClients = (enableApp, enableCli, enableIde)
        } else {
            let candApp = (raw["enableApp"] as? Bool) ?? true
            let candCli = (raw["enableCli"] as? Bool) ?? false
            let candIde = (raw["enableIde"] as? Bool) ?? false
            resolvedClients = (!candApp && !candCli && !candIde)
                ? Self.detectDefaultClientSwitches()
                : (candApp, candCli, candIde)
        }
        let rawMinutes = (raw["quotaRefreshMinutes"] as? Int) ?? quotaRefreshMinutes
        let quotaMinutes = max(1, min(60, rawMinutes))
        let glass = (raw["overlayGlassEnabled"] as? Bool) ?? overlayGlassEnabled
        let syncFocused = (raw["overlaySyncFocusedConversation"] as? Bool) ?? overlaySyncFocusedConversation
        let switchTabWhileGen = (raw["overlaySwitchTabWhileGenerating"] as? Bool) ?? overlaySwitchTabWhileGenerating
        let showSectionHeaders = (raw["overlayShowSectionHeaders"] as? Bool) ?? overlayShowSectionHeaders
        let rawVisibleSessions = (raw["overlayVisibleSessions"] as? Int)
            ?? (raw["overlayVisibleSessions"] as? Double).map { Int($0.rounded()) }
            ?? maxVisibleVerticalTitles
        let visibleSessions = max(1, min(20, rawVisibleSessions))
        let rawMaxSessions = (raw["overlayMaxSessions"] as? Int)
            ?? (raw["overlayMaxSessions"] as? Double).map { Int($0.rounded()) }
            ?? maxTotalVerticalTitles
        let maxSessions = max(1, min(20, rawMaxSessions))
        let optAnchor = (raw["overlayOptimizeAnchorEnabled"] as? Bool) ?? overlayOptimizeAnchorEnabled
        let rawOpacity = (raw["overlayOpacity"] as? Double)
            ?? (raw["overlayOpacity"] as? Int).map { Double($0) }
            ?? Double(overlayOpacity)
        let opacity = max(0.3, min(1.0, rawOpacity))
        let rawScale = (raw["overlayScale"] as? Double)
            ?? (raw["overlayScale"] as? Int).map { Double($0) }
            ?? Double(overlayScale)
        let scale = OverlayScale.normalized(rawScale)
        let shortcuts = OverlayShortcutConfig.from(rawMap: raw["overlayShortcuts"] as? [String: String])
        return OverlaySettingsSnapshot(
            language: language,
            model: model,
            optimizeModel: optModel,
            optimizeWithContext: optWithCtx,
            suggestionCount: suggestionCount,
            enableApp: resolvedClients.app,
            enableCli: resolvedClients.cli,
            enableIde: resolvedClients.ide,
            quotaRefreshMinutes: quotaMinutes,
            overlayGlassEnabled: glass,
            overlaySyncFocusedConversation: syncFocused,
            overlaySwitchTabWhileGenerating: switchTabWhileGen,
            overlayShowSectionHeaders: showSectionHeaders,
            overlayVisibleSessions: visibleSessions,
            overlayMaxSessions: maxSessions,
            overlayOptimizeAnchorEnabled: optAnchor,
            overlayOpacity: opacity,
            overlayScale: scale,
            overlayShortcuts: shortcuts
        )
    }

    /// 应用新的整体缩放比例（同步更新圆角、阴影、宠物窗口与主悬浮窗尺寸并可选落盘 config.json）
    /// - Parameters:
    ///   - rawScale: 目标缩放比例（自动夹紧并吸附到 0.8～1.2 的 0.1 刻度）
    ///   - persist: 是否将结果写入 config.json
    func applyOverlayScale(_ rawScale: Double, persist: Bool) {
        let normalized = OverlayScale.normalized(rawScale)
        let next = CGFloat(normalized)
        overlayScale = next
        OverlayScale.current = next
        if persist {
            updateConfigValues(["overlayScale": normalized])
        }
        applyCornerRadius(OverlayScale.s(OverviewTheme.panelCornerRadius))
        shadowCardView?.updateShadowStyle()
        syncPetPanelScale()
        lastDataSignature = ""

        let targetHeight = windowState.compactMode ? compactExpandedHeight : activeExpandedHeight
        animateExpandedResize(to: NSSize(
            width: activeExpandedWidth + shadowInset * 2,
            height: targetHeight + shadowInset * 2
        ))
    }

    /// 在主悬浮窗内渲染原生毛玻璃设置页（竖向单列、横向双列，直接实时预览不透明度、磨砂与整体缩放）
    func buildSettingsUI() {
        clearGeminiUsageRefs()
        clearClaudeUsageRefs()
        shortcutRecorderButtons.removeAll()
        shortcutClearButtons.removeAll()
        shortcutResetAllButton = nil
        settingsCollapseButton = nil
        settingsToastLabel = nil

        let isHorizontal = windowState.horizontalLayout
        let snapshot = loadSettingsSnapshot()
        overlayShortcuts = snapshot.overlayShortcuts
        OverlayShortcutConfig.current = snapshot.overlayShortcuts

        let padH = OverlayScale.s(12)
        let topPad = OverlayScale.s(isHorizontal ? 10 : 12)
        let headerGap = OverlayScale.s(isHorizontal ? 6 : 6)

        // 1. 固定可拖拽顶部栏（左侧「返回 + 设置」，右侧「打开目录 / 高亮设置按钮 | 隐藏 / 关闭」）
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
        headerRow.spacing = OverlayScale.s(6)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerRow)

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: topPad),
            headerBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            headerBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            headerBar.heightAnchor.constraint(equalToConstant: OverlayScale.s(24)),

            headerRow.topAnchor.constraint(equalTo: headerBar.topAnchor),
            headerRow.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerRow.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
        ])

        let btnSize = OverlayScale.s(22)
        let iconPt = OverlayScale.f(11)

        let backBtn = HoverIconButton(
            symbolName: "chevron.left",
            tooltip: L("overlay.tip.backToSuggestions"),
            tint: OverviewTheme.secondaryText(),
            width: btnSize,
            height: btnSize,
            symbolPointSize: OverlayScale.f(11.5)
        )
        backBtn.target = self
        backBtn.action = #selector(handleToggleSettings)

        let titleLabel = NSTextField(labelWithString: L("overlay.settings.title"))
        titleLabel.font = OverlayScale.font(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = OverviewTheme.headerTitle()
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let openDirBtn = HoverIconButton(
            symbolName: "folder",
            tooltip: L("overlay.tip.openDataDir"),
            tint: OverviewTheme.secondaryText(),
            width: btnSize,
            height: btnSize,
            symbolPointSize: iconPt
        )
        openDirBtn.target = self
        openDirBtn.action = #selector(handleOpenDataDirectory)

        let activeGearBtn = makeSettingsButton(width: btnSize, symbolPointSize: iconPt)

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
            tooltip: ShortcutBinding.tooltip(L("overlay.tip.hide"), shortcut: overlayShortcuts.display(for: .toggleCollapsed)),
            tint: OverviewTheme.secondaryText(),
            width: btnSize,
            height: btnSize,
            symbolPointSize: iconPt
        )
        collapseBtn.target = self
        collapseBtn.action = #selector(handleCollapseTap)
        self.settingsCollapseButton = collapseBtn

        let closeBtn = HoverIconButton(
            symbolName: "xmark",
            tooltip: L("overlay.tip.quit"),
            tint: OverviewTheme.secondaryText(),
            width: btnSize,
            height: btnSize,
            symbolPointSize: iconPt
        )
        closeBtn.target = self
        closeBtn.action = #selector(handleCloseTap(_:))

        headerRow.addArrangedSubview(backBtn)
        headerRow.addArrangedSubview(titleLabel)
        let inlineToastLabel = NSTextField(labelWithString: toastMessage ?? "")
        inlineToastLabel.font = OverlayScale.font(ofSize: 10.5, weight: .medium)
        inlineToastLabel.textColor = toastShowPermissionAction ? NSColor.systemOrange : NSColor.systemGreen
        inlineToastLabel.lineBreakMode = .byTruncatingTail
        inlineToastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        inlineToastLabel.isHidden = (toastMessage ?? "").isEmpty
        self.settingsToastLabel = inlineToastLabel
        headerRow.addArrangedSubview(inlineToastLabel)
        headerRow.addArrangedSubview(headerSpacer)
        headerRow.addArrangedSubview(openDirBtn)
        headerRow.addArrangedSubview(activeGearBtn)
        headerRow.addArrangedSubview(actionDivider)
        headerRow.setCustomSpacing(OverlayScale.s(4), after: activeGearBtn)
        headerRow.setCustomSpacing(OverlayScale.s(4), after: actionDivider)
        headerRow.addArrangedSubview(collapseBtn)
        headerRow.addArrangedSubview(closeBtn)

        let headerDivider = NSView()
        headerDivider.wantsLayer = true
        headerDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(headerDivider)
        NSLayoutConstraint.activate([
            headerDivider.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: headerGap),
            headerDivider.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            headerDivider.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),
        ])

        // 2. 可滚动设置内容区（顶栏固定，滚动条平时隐藏、悬停或滚动时淡入显示）
        let scrollView = HoverScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: OverlayScale.s(isHorizontal ? 4 : 6)),
            scrollView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -OverlayScale.s(isHorizontal ? 6 : 8)),
            scrollView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
        ])

        let docView = FlippedDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = docView
        // 仅约束顶部与宽度，让文档视图高度由内部设置项自然撑开以触发纵向滚动
        NSLayoutConstraint.activate([
            docView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = OverlayScale.s(isHorizontal ? 8 : 6)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: OverlayScale.s(2)),
            contentStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -OverlayScale.s(4)),
            contentStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: padH),
            contentStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -padH),
        ])

        // 3. 构建配置行（语言/建议条数/预测模型/三端开关 + 显示与外观含界面缩放 + 数据管理）
        // 注：「自动预测」「合并维护会话标题」统一在 Antigravity 插件管理中设置
        let enabledClientCount = (snapshot.enableApp ? 1 : 0)
            + (snapshot.enableCli ? 1 : 0)
            + (snapshot.enableIde ? 1 : 0)
        let minOneTip = L("overlay.settings.clientMinOneTip")
        let appLocked = snapshot.enableApp && enabledClientCount <= 1
        let cliLocked = snapshot.enableCli && enabledClientCount <= 1
        let ideLocked = snapshot.enableIde && enabledClientCount <= 1

        let languageRow = makeSettingsLanguageRow(selectedLanguage: snapshot.language)
        let countRow = makeSettingsCountRow(selectedCount: snapshot.suggestionCount)
        let modelRow = makeSettingsModelRow(selectedModel: snapshot.model)
        let optimizeModelRow = makeSettingsOptimizeModelRow(selectedModel: snapshot.optimizeModel)
        let optimizeWithContextRawRow = makeSettingsSwitchRow(
            title: L("overlay.settings.optimizeWithContext"),
            isOn: snapshot.optimizeWithContext,
            action: #selector(handleSettingOptimizeWithContextChanged(_:))
        )
        let optimizeWithContextRow = HoverTooltipContainerView(contentView: optimizeWithContextRawRow)
        optimizeWithContextRow.tooltipText = L("overlay.settings.optimizeWithContextTip")
        let optimizeAnchorRawRow = makeSettingsSwitchRow(
            title: L("overlay.settings.optimizeAnchor"),
            isOn: snapshot.overlayOptimizeAnchorEnabled,
            action: #selector(handleSettingOptimizeAnchorChanged(_:))
        )
        let optimizeAnchorRow = HoverTooltipContainerView(contentView: optimizeAnchorRawRow)
        optimizeAnchorRow.tooltipText = L("overlay.settings.optimizeAnchorTip")
        let enableAppRow = makeSettingsSwitchRow(
            title: L("overlay.settings.enableApp"),
            isOn: snapshot.enableApp,
            action: #selector(handleSettingEnableAppChanged(_:)),
            isEnabled: !appLocked,
            toolTip: appLocked ? minOneTip : nil
        )
        let enableCliRow = makeSettingsSwitchRow(
            title: L("overlay.settings.enableCli"),
            isOn: snapshot.enableCli,
            action: #selector(handleSettingEnableCliChanged(_:)),
            isEnabled: !cliLocked,
            toolTip: cliLocked ? minOneTip : nil
        )
        let enableIdeRow = makeSettingsSwitchRow(
            title: L("overlay.settings.enableIde"),
            isOn: snapshot.enableIde,
            action: #selector(handleSettingEnableIdeChanged(_:)),
            isEnabled: !ideLocked,
            toolTip: ideLocked ? minOneTip : nil
        )
        let refreshRow = makeSettingsQuotaRefreshRow(selectedMinutes: snapshot.quotaRefreshMinutes)
        let syncConvRow = makeSettingsSwitchRow(
            title: L("overlay.settings.syncFocused"),
            isOn: snapshot.overlaySyncFocusedConversation,
            action: #selector(handleSettingSyncConversationChanged(_:))
        )
        let switchTabOnGenRawRow = makeSettingsSwitchRow(
            title: L("overlay.settings.switchTabWhileGenerating"),
            isOn: snapshot.overlaySwitchTabWhileGenerating,
            action: #selector(handleSettingSwitchTabWhileGeneratingChanged(_:))
        )
        let switchTabOnGenRow = HoverTooltipContainerView(contentView: switchTabOnGenRawRow)
        switchTabOnGenRow.tooltipText = L("overlay.settings.switchTabWhileGeneratingTip")
        let sectionHeadersRawRow = makeSettingsSwitchRow(
            title: L("overlay.settings.showSectionHeaders"),
            isOn: snapshot.overlayShowSectionHeaders,
            action: #selector(handleSettingShowSectionHeadersChanged(_:))
        )
        let sectionHeadersRow = HoverTooltipContainerView(contentView: sectionHeadersRawRow)
        sectionHeadersRow.tooltipText = L("overlay.settings.showSectionHeadersTip")
        let visibleSessionsRawRow = makeSettingsSessionLimitRow(
            title: L("overlay.settings.visibleSessions"),
            presets: kVisibleSessionsPresets,
            selectedCount: snapshot.overlayVisibleSessions,
            action: #selector(handleSettingVisibleSessionsChanged(_:))
        )
        let visibleSessionsRow = HoverTooltipContainerView(contentView: visibleSessionsRawRow)
        visibleSessionsRow.tooltipText = L("overlay.settings.visibleSessionsTip")
        let maxSessionsRawRow = makeSettingsSessionLimitRow(
            title: L("overlay.settings.maxSessions"),
            presets: kMaxSessionsPresets,
            selectedCount: snapshot.overlayMaxSessions,
            action: #selector(handleSettingMaxSessionsChanged(_:))
        )
        let maxSessionsRow = HoverTooltipContainerView(contentView: maxSessionsRawRow)
        maxSessionsRow.tooltipText = L("overlay.settings.maxSessionsTip")
        let glassRow = makeSettingsSwitchRow(
            title: L("overlay.settings.glass"),
            isOn: snapshot.overlayGlassEnabled,
            action: #selector(handleSettingGlassChanged(_:))
        )
        let opacityRow = makeSettingsOpacityRow(currentOpacity: snapshot.overlayOpacity)
        let scaleRow = makeSettingsScaleRow(currentScale: snapshot.overlayScale)
        let pluginStatusRow = makeSettingsPluginStatusRow()
        let clearAllRow = makeSettingsClearAllDataRow()

        if isHorizontal {
            // 横向模式下采用左右双列均衡排布（左列语言/条数/预测模型/优化模型/刷新/APP/CLI，右列 IDE/优化上下文/同步会话/加载中切 Tab/磨砂/透明度/缩放），底部追加数据管理整行
            let leftCol = NSStackView(views: [languageRow, countRow, modelRow, optimizeModelRow, refreshRow, enableAppRow, enableCliRow, enableIdeRow, maxSessionsRow])
            leftCol.orientation = .vertical
            leftCol.alignment = .leading
            leftCol.spacing = OverlayScale.s(8)
            leftCol.translatesAutoresizingMaskIntoConstraints = false
            for row in leftCol.arrangedSubviews {
                row.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true
            }

            let colDivider = NSView()
            colDivider.wantsLayer = true
            colDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            colDivider.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                colDivider.widthAnchor.constraint(equalToConstant: 1),
                colDivider.heightAnchor.constraint(equalToConstant: OverlayScale.s(258)),
            ])

            let rightCol = NSStackView(views: [optimizeWithContextRow, optimizeAnchorRow, syncConvRow, switchTabOnGenRow, sectionHeadersRow, visibleSessionsRow, glassRow, opacityRow, scaleRow])
            rightCol.orientation = .vertical
            rightCol.alignment = .leading
            rightCol.spacing = OverlayScale.s(8)
            rightCol.translatesAutoresizingMaskIntoConstraints = false
            for row in rightCol.arrangedSubviews {
                row.widthAnchor.constraint(equalTo: rightCol.widthAnchor).isActive = true
            }

            let columns = NSStackView(views: [leftCol, colDivider, rightCol])
            columns.orientation = .horizontal
            columns.distribution = .fill
            columns.alignment = .centerY
            columns.spacing = OverlayScale.s(20)
            columns.translatesAutoresizingMaskIntoConstraints = false
            leftCol.widthAnchor.constraint(equalTo: rightCol.widthAnchor).isActive = true

            let bottomDivider = NSView()
            bottomDivider.wantsLayer = true
            bottomDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            bottomDivider.translatesAutoresizingMaskIntoConstraints = false
            bottomDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

            contentStack.addArrangedSubview(columns)
            columns.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.addArrangedSubview(bottomDivider)
            bottomDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.addArrangedSubview(pluginStatusRow)
            pluginStatusRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.addArrangedSubview(clearAllRow)
            clearAllRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

            // 横向模式下在「清空全部数据」下方追加「快捷键」双列分组，随 HoverScrollView 向下滚动查看
            let shortcutDivider = NSView()
            shortcutDivider.wantsLayer = true
            shortcutDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            shortcutDivider.translatesAutoresizingMaskIntoConstraints = false
            shortcutDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

            let shortcutHeader = makeSettingsShortcutSectionHeader()
            let shortcutGrid = makeHorizontalShortcutGrid()

            contentStack.addArrangedSubview(shortcutDivider)
            shortcutDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.addArrangedSubview(shortcutHeader)
            shortcutHeader.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.addArrangedSubview(shortcutGrid)
            shortcutGrid.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

            let versionFooter = makeSettingsVersionFooter()
            contentStack.addArrangedSubview(versionFooter)
            versionFooter.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        } else {
            // 竖向模式下按「预测 / 悬浮窗与额度 / 数据管理 / 快捷键」分四组单列排布（语言置顶方便快速切换）
            let groupPredictLabel = makeSettingsSectionLabel(L("overlay.settings.groupPredict"))
            let groupOverlayLabel = makeSettingsSectionLabel(L("overlay.settings.groupOverlay"))
            let groupDataLabel = makeSettingsSectionLabel(L("overlay.settings.groupData"))
            let shortcutHeader = makeSettingsShortcutSectionHeader()

            let midDivider = NSView()
            midDivider.wantsLayer = true
            midDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            midDivider.translatesAutoresizingMaskIntoConstraints = false
            midDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

            let dataDivider = NSView()
            dataDivider.wantsLayer = true
            dataDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            dataDivider.translatesAutoresizingMaskIntoConstraints = false
            dataDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

            let shortcutDivider = NSView()
            shortcutDivider.wantsLayer = true
            shortcutDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            shortcutDivider.translatesAutoresizingMaskIntoConstraints = false
            shortcutDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

            var rows: [NSView] = [
                languageRow,
                groupPredictLabel,
                countRow,
                modelRow,
                optimizeModelRow,
                optimizeWithContextRow,
                optimizeAnchorRow,
                enableAppRow,
                enableCliRow,
                enableIdeRow,
                midDivider,
                groupOverlayLabel,
                refreshRow,
                syncConvRow,
                switchTabOnGenRow,
                sectionHeadersRow,
                visibleSessionsRow,
                maxSessionsRow,
                glassRow,
                opacityRow,
                scaleRow,
                dataDivider,
                groupDataLabel,
                pluginStatusRow,
                clearAllRow,
                shortcutDivider,
                shortcutHeader,
            ]
            for key in visibleShortcutKeys {
                rows.append(makeSettingsShortcutRow(for: key))
            }
            rows.append(makeSettingsVersionFooter())
            for view in rows {
                contentStack.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            }
            let groupGap = OverlayScale.s(4)
            contentStack.setCustomSpacing(groupGap, after: groupPredictLabel)
            contentStack.setCustomSpacing(groupGap, after: groupOverlayLabel)
            contentStack.setCustomSpacing(groupGap, after: groupDataLabel)
            contentStack.setCustomSpacing(groupGap, after: shortcutHeader)
        }
    }

    /// 创建配置页面最底部的居中版本号页脚（正式版显示 `~ v0.2.0 ~`，本地开发版显示 `~ v0.2.0+dev.1228-1201 ~`，悬停展示完整编译时间与短 commit）
    /// - Returns: 居中版本号容器视图
    private func makeSettingsVersionFooter() -> NSView {
        let rawVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (rawVersion?.isEmpty == false) ? rawVersion! : "0.2.0"

        let rawChannel = (Bundle.main.object(forInfoDictionaryKey: "NextPromptBuildChannel") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isDevBuild = (rawChannel == "dev")

        let rawBuildStamp = (Bundle.main.object(forInfoDictionaryKey: "NextPromptBuildStamp") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawBuildTime = (Bundle.main.object(forInfoDictionaryKey: "NextPromptBuildTime") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawBuildCommit = (Bundle.main.object(forInfoDictionaryKey: "NextPromptBuildCommit") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let displayVersion: String
        if isDevBuild && !rawBuildStamp.isEmpty {
            displayVersion = "\(version)+dev.\(rawBuildStamp)"
        } else {
            displayVersion = version
        }

        let channelLabel = isDevBuild
            ? L("overlay.version.channelDev")
            : L("overlay.version.channelRelease")
        var tipLines: [String] = [
            L("overlay.version.tipVersion", ["version": version, "channel": channelLabel]),
        ]
        if !rawBuildTime.isEmpty {
            tipLines.append(L("overlay.version.tipBuiltAt", ["time": rawBuildTime]))
        }
        if !rawBuildCommit.isEmpty {
            tipLines.append(L("overlay.version.tipCommit", ["commit": rawBuildCommit]))
        }
        let tooltipText = tipLines.joined(separator: "\n")

        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.setContentCompressionResistancePriority(.required, for: .vertical)

        let label = NSTextField(labelWithString: "~ v\(displayVersion) ~")
        label.font = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .regular)
        label.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.62)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let hoverTarget = HoverTooltipContainerView(contentView: label)
        hoverTarget.tooltipText = tooltipText
        wrap.addSubview(hoverTarget)

        NSLayoutConstraint.activate([
            hoverTarget.topAnchor.constraint(equalTo: wrap.topAnchor, constant: OverlayScale.s(8)),
            hoverTarget.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -OverlayScale.s(4)),
            hoverTarget.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
        ])
        return wrap
    }

    /// 创建设置分组小标题标签（固定高度并防垂直压缩，避免被上方分隔线裁切）
    /// - Parameter text: 分组文案
    /// - Returns: 配置完成的次级小标题标签
    private func makeSettingsSectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = OverlayScale.font(ofSize: 10, weight: .semibold)
        label.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.75)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.heightAnchor.constraint(equalToConstant: OverlayScale.s(15)).isActive = true
        return label
    }

    /// 创建带标题的通用设置行容器（左标题支持窄屏省略 + 悬停完整提示，右侧固定控件不被挤压）
    /// - Parameters:
    ///   - title: 设置项本地化名称
    ///   - control: 右侧交互控件
    ///   - rowHeight: 基准行高（默认 24pt，随缩放等比调整）
    /// - Returns: 水平容器视图
    private func makeSettingsRow(title: String, control: NSView, rowHeight: CGFloat = 24) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = OverlayScale.font(ofSize: 12, weight: .regular)
        label.textColor = OverviewTheme.primaryText()
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = title
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [label, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OverlayScale.s(8)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: OverlayScale.s(rowHeight)).isActive = true
        return row
    }

    /// 创建「界面语言」下拉选择行（首项显示跟随系统及当前解析结果，其余采用母语原名防误切）
    /// - Parameter selectedLanguage: 当前配置的语言值（"auto" 或 8 语种代码）
    /// - Returns: 完整设置行
    private func makeSettingsLanguageRow(selectedLanguage: String) -> NSStackView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = OverlayScale.controlSize()
        popup.font = OverlayScale.font(ofSize: 11, weight: .regular)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: OverlayScale.s(176)).isActive = true

        popup.addItem(withTitle: I18n.shared.formatAutoLanguageLabel())
        popup.lastItem?.representedObject = "auto"
        if selectedLanguage == "auto" {
            popup.select(popup.lastItem)
        }

        for code in I18n.supportedLocales {
            let nativeName = I18n.nativeNames[code] ?? code
            popup.addItem(withTitle: nativeName)
            popup.lastItem?.representedObject = code
            if code == selectedLanguage {
                popup.select(popup.lastItem)
            }
        }
        popup.target = self
        popup.action = #selector(handleSettingLanguageChanged(_:))
        return makeSettingsRow(title: L("overlay.settings.language"), control: popup)
    }

    /// 创建开关类设置行（随缩放匹配原生控件尺寸档位，支持禁用与悬停提示）
    /// - Parameters:
    ///   - title: 设置项名称
    ///   - isOn: 初始开关状态
    ///   - action: 值变化时的控制器方法
    ///   - isEnabled: 开关是否允许交互（默认 true）
    ///   - toolTip: 可选悬停提示文案
    /// - Returns: 完整设置行
    private func makeSettingsSwitchRow(
        title: String,
        isOn: Bool,
        action: Selector,
        isEnabled: Bool = true,
        toolTip: String? = nil
    ) -> NSStackView {
        let toggle = NSSwitch()
        toggle.controlSize = OverlayScale.controlSize()
        toggle.state = isOn ? .on : .off
        toggle.isEnabled = isEnabled
        toggle.toolTip = toolTip
        toggle.target = self
        toggle.action = action
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: title, control: toggle)
    }

    /// 创建预测模型下拉选择行（若 config.json 含自定义模型 ID，自动保留该项避免覆盖）
    /// - Parameter selectedModel: 当前生效的模型标识符
    /// - Returns: 完整设置行
    private func makeSettingsModelRow(selectedModel: String) -> NSStackView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = OverlayScale.controlSize()
        popup.font = OverlayScale.font(ofSize: 11, weight: .regular)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: OverlayScale.s(212)).isActive = true

        var found = false
        for item in I18n.shared.availableModelOptions() {
            popup.addItem(withTitle: item.label)
            popup.lastItem?.representedObject = item.id
            if item.id == selectedModel {
                popup.select(popup.lastItem)
                found = true
            }
        }
        if !found {
            popup.addItem(withTitle: selectedModel)
            popup.lastItem?.representedObject = selectedModel
            popup.select(popup.lastItem)
        }
        popup.target = self
        popup.action = #selector(handleSettingModelChanged(_:))
        return makeSettingsRow(title: L("overlay.settings.model"), control: popup)
    }

    /// 创建提示词优化模型下拉选择行（首项为「跟随预测模型」，支持独立指定或保留自定义模型 ID）
    /// - Parameter selectedModel: 当前生效的优化模型标识（空串表示跟随预测模型）
    /// - Returns: 完整设置行
    private func makeSettingsOptimizeModelRow(selectedModel: String) -> NSStackView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = OverlayScale.controlSize()
        popup.font = OverlayScale.font(ofSize: 11, weight: .regular)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: OverlayScale.s(212)).isActive = true

        popup.addItem(withTitle: L("overlay.settings.optimizeModelFollow"))
        popup.lastItem?.representedObject = ""
        var found = selectedModel.isEmpty
        if found {
            popup.select(popup.lastItem)
        }
        for item in I18n.shared.availableModelOptions() {
            popup.addItem(withTitle: item.label)
            popup.lastItem?.representedObject = item.id
            if !selectedModel.isEmpty && item.id == selectedModel {
                popup.select(popup.lastItem)
                found = true
            }
        }
        if !found {
            popup.addItem(withTitle: selectedModel)
            popup.lastItem?.representedObject = selectedModel
            popup.select(popup.lastItem)
        }
        popup.target = self
        popup.action = #selector(handleSettingOptimizeModelChanged(_:))
        return makeSettingsRow(title: L("overlay.settings.optimizeModel"), control: popup)
    }

    /// 创建建议条数分段选择行（1 / 2 / 3 条）
    /// - Parameter selectedCount: 当前条数（1..3）
    /// - Returns: 完整设置行
    private func makeSettingsCountRow(selectedCount: Int) -> NSStackView {
        let seg = NSSegmentedControl(
            labels: ["1", "2", "3"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(handleSettingCountChanged(_:))
        )
        seg.controlSize = OverlayScale.controlSize()
        seg.font = OverlayScale.font(ofSize: 11, weight: .medium)
        seg.selectedSegment = max(0, min(2, selectedCount - 1))
        let segWidth = OverlayScale.s(34)
        seg.setWidth(segWidth, forSegment: 0)
        seg.setWidth(segWidth, forSegment: 1)
        seg.setWidth(segWidth, forSegment: 2)
        seg.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: L("overlay.settings.count"), control: seg)
    }

    /// 创建配额刷新间隔下拉选择行（保留非预设自定义分钟值）
    /// - Parameter selectedMinutes: 当前刷新间隔（分钟）
    /// - Returns: 完整设置行
    private func makeSettingsQuotaRefreshRow(selectedMinutes: Int) -> NSStackView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = OverlayScale.controlSize()
        popup.font = OverlayScale.font(ofSize: 11, weight: .regular)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: OverlayScale.s(110)).isActive = true

        var values = kQuotaRefreshPresets
        if !values.contains(selectedMinutes) {
            values.append(selectedMinutes)
            values.sort()
        }
        for minutes in values {
            popup.addItem(withTitle: L("common.everyMinutes", ["n": "\(minutes)"]))
            popup.lastItem?.tag = minutes
            if minutes == selectedMinutes {
                popup.select(popup.lastItem)
            }
        }
        popup.target = self
        popup.action = #selector(handleSettingQuotaRefreshChanged(_:))
        return makeSettingsRow(title: L("overlay.settings.quotaRefresh"), control: popup)
    }

    /// 创建会话列表数量上限下拉选择行（预设外若 config.json 存在 1..20 自定义值则一并保留）
    /// - Parameters:
    ///   - title: 设置项标题
    ///   - presets: 常用选项预设数组
    ///   - selectedCount: 当前生效的整数值
    ///   - action: 选项变化回调
    /// - Returns: 完整设置行
    private func makeSettingsSessionLimitRow(
        title: String,
        presets: [Int],
        selectedCount: Int,
        action: Selector
    ) -> NSStackView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = OverlayScale.controlSize()
        popup.font = OverlayScale.font(ofSize: 11, weight: .regular)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: OverlayScale.s(76)).isActive = true

        var values = presets
        if !values.contains(selectedCount) {
            values.append(selectedCount)
            values.sort()
        }
        for count in values {
            popup.addItem(withTitle: "\(count)")
            popup.lastItem?.tag = count
            if count == selectedCount {
                popup.select(popup.lastItem)
            }
        }
        popup.target = self
        popup.action = action
        return makeSettingsRow(title: title, control: popup)
    }

    /// 创建背景不透明度滑块设置行（实时预览百分比并防抖写盘）
    /// - Parameter currentOpacity: 当前不透明度（0.3..1.0）
    /// - Returns: 完整设置行
    private func makeSettingsOpacityRow(currentOpacity: Double) -> NSStackView {
        let pctLabel = NSTextField(labelWithString: "\(Int(round(currentOpacity * 100)))%")
        pctLabel.font = OverlayScale.monoDigitFont(ofSize: 11, weight: .medium)
        pctLabel.textColor = OverviewTheme.secondaryText()
        pctLabel.alignment = .right
        pctLabel.translatesAutoresizingMaskIntoConstraints = false
        pctLabel.widthAnchor.constraint(equalToConstant: OverlayScale.s(38)).isActive = true
        self.settingsOpacityValueLabel = pctLabel

        let slider = NSSlider(
            value: currentOpacity,
            minValue: 0.3,
            maxValue: 1.0,
            target: self,
            action: #selector(handleSettingOpacityChanged(_:))
        )
        slider.controlSize = OverlayScale.controlSize()
        slider.isContinuous = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: OverlayScale.s(120)).isActive = true

        let rightWrap = NSStackView(views: [slider, pctLabel])
        rightWrap.orientation = .horizontal
        rightWrap.alignment = .centerY
        rightWrap.spacing = OverlayScale.s(6)
        rightWrap.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: L("overlay.settings.opacity"), control: rightWrap)
    }

    /// 创建「界面缩放」5 档刻度吸附滑块行（80%～120%，步进 10%，松手立即生效并支持双击百分比复位为 100%）
    /// - Parameter currentScale: 当前缩放比例（0.8～1.2）
    /// - Returns: 完整设置行
    private func makeSettingsScaleRow(currentScale: Double) -> NSStackView {
        let normalized = OverlayScale.normalized(currentScale)
        let pctLabel = NSTextField(labelWithString: "\(Int(round(normalized * 100)))%")
        pctLabel.font = OverlayScale.monoDigitFont(ofSize: 11, weight: .medium)
        pctLabel.textColor = OverviewTheme.secondaryText()
        pctLabel.alignment = .right
        pctLabel.toolTip = L("overlay.settings.scaleResetTip")
        pctLabel.translatesAutoresizingMaskIntoConstraints = false
        pctLabel.widthAnchor.constraint(equalToConstant: OverlayScale.s(38)).isActive = true
        let resetGesture = NSClickGestureRecognizer(target: self, action: #selector(handleResetOverlayScale))
        resetGesture.numberOfClicksRequired = 2
        pctLabel.addGestureRecognizer(resetGesture)
        self.settingsScaleValueLabel = pctLabel

        let slider = ScaleTickSlider(
            value: normalized,
            minValue: OverlayScale.minValue,
            maxValue: OverlayScale.maxValue,
            target: self,
            action: #selector(handleSettingScaleChanged(_:))
        )
        slider.controlSize = OverlayScale.controlSize()
        slider.numberOfTickMarks = OverlayScale.tickCount
        slider.allowsTickMarkValuesOnly = true
        slider.tickMarkPosition = .below
        slider.isContinuous = true
        slider.toolTip = L("overlay.settings.scaleSliderTip")
        slider.onTrackingEnded = { [weak self] rawValue in
            guard let self = self else { return }
            let snapped = OverlayScale.normalized(rawValue)
            self.settingsScaleValueLabel?.stringValue = "\(Int(round(snapped * 100)))%"
            guard abs(CGFloat(snapped) - self.overlayScale) > 0.001 else { return }
            self.applyOverlayScale(snapped, persist: true)
        }
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: OverlayScale.s(120)).isActive = true
        self.settingsScaleSlider = slider

        let rightWrap = NSStackView(views: [slider, pctLabel])
        rightWrap.orientation = .horizontal
        rightWrap.alignment = .centerY
        rightWrap.spacing = OverlayScale.s(6)
        rightWrap.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: L("overlay.settings.scale"), control: rightWrap, rowHeight: 28)
    }

    /// 创建「Antigravity 插件」安装状态行（支持检测落后版本展示手动一键更新按钮，最新态提供轻量手动同步图标，未安装提供一键离线安装）
    /// - Returns: 完整设置行
    private func makeSettingsPluginStatusRow() -> NSStackView {
        switch pluginInstallStatus {
        case .installed(_, let version, let bundledVersion, let isSymlink):
            let verText = version.map { "v\($0)" } ?? L("overlay.plugin.statusReady")
            if !isSymlink, pluginInstallStatus.needsUpdate, let targetVer = bundledVersion {
                let currentLabel = NSTextField(labelWithString: verText)
                currentLabel.font = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .medium)
                currentLabel.textColor = NSColor.systemOrange
                currentLabel.setContentHuggingPriority(.required, for: .horizontal)

                let updateBtn = NSButton(
                    title: isInstallingPlugin
                        ? L("overlay.plugin.updatingShort")
                        : L("overlay.plugin.updateBtnShort", ["ver": "v\(targetVer)"]),
                    target: self,
                    action: #selector(handleUpdatePluginTap)
                )
                updateBtn.bezelStyle = .rounded
                updateBtn.controlSize = OverlayScale.controlSize()
                updateBtn.font = OverlayScale.font(ofSize: 10.5, weight: .medium)
                updateBtn.isEnabled = !isInstallingPlugin
                updateBtn.setContentHuggingPriority(.required, for: .horizontal)

                let rightWrap = NSStackView(views: [currentLabel, updateBtn])
                rightWrap.orientation = .horizontal
                rightWrap.alignment = .centerY
                rightWrap.spacing = OverlayScale.s(6)
                rightWrap.setContentHuggingPriority(.required, for: .horizontal)
                return makeSettingsRow(title: L("overlay.plugin.settingsTitle"), control: rightWrap)
            }

            let desc = isSymlink
                ? L("overlay.plugin.statusInstalledSymlink", ["ver": verText])
                : L("overlay.plugin.statusInstalled", ["ver": verText])
            let badge = NSTextField(labelWithString: desc)
            badge.font = OverlayScale.font(ofSize: 11.0, weight: .medium)
            badge.textColor = NSColor.systemGreen
            badge.setContentHuggingPriority(.required, for: .horizontal)

            guard !isSymlink, let targetVer = bundledVersion else {
                return makeSettingsRow(title: L("overlay.plugin.settingsTitle"), control: badge)
            }

            // 非软链接且内置包可用时，附带紧凑的手动重新同步按钮，便于随时一键手动更新
            let syncBtn = HoverIconButton(
                symbolName: "arrow.triangle.2.circlepath",
                tooltip: isInstallingPlugin
                    ? L("overlay.plugin.updatingShort")
                    : L("overlay.plugin.reinstallTip", ["ver": "v\(targetVer)"]),
                tint: OverviewTheme.secondaryText(),
                width: OverlayScale.s(20),
                height: OverlayScale.s(20),
                symbolPointSize: OverlayScale.s(10.5)
            )
            syncBtn.target = self
            syncBtn.action = #selector(handleUpdatePluginTap)
            syncBtn.isEnabled = !isInstallingPlugin

            let rightWrap = NSStackView(views: [badge, syncBtn])
            rightWrap.orientation = .horizontal
            rightWrap.alignment = .centerY
            rightWrap.spacing = OverlayScale.s(4)
            rightWrap.setContentHuggingPriority(.required, for: .horizontal)
            return makeSettingsRow(title: L("overlay.plugin.settingsTitle"), control: rightWrap)
        case .notInstalled(_, let bundleAvailable):
            let btn = NSButton(
                title: isInstallingPlugin ? L("overlay.plugin.installingShort") : L("overlay.plugin.installBtnShort"),
                target: self,
                action: #selector(handleInstallPluginTap)
            )
            btn.bezelStyle = .rounded
            btn.controlSize = OverlayScale.controlSize()
            btn.font = OverlayScale.font(ofSize: 10.5, weight: .medium)
            btn.isEnabled = bundleAvailable && !isInstallingPlugin
            btn.setContentHuggingPriority(.required, for: .horizontal)
            return makeSettingsRow(title: L("overlay.plugin.settingsTitleMissing"), control: btn)
        }
    }

    /// 创建「清空全部数据」设置行（保留 config.json 与窗口位置偏好，仅清理索引与会话建议缓存）
    /// - Returns: 完整设置行
    private func makeSettingsClearAllDataRow() -> NSStackView {
        let count = countClearableThreadFiles()
        let countLabel = NSTextField(
            labelWithString: count > 0
                ? L("overlay.settings.clearAllCount", ["count": "\(count)"])
                : L("overlay.settings.clearAllEmpty")
        )
        countLabel.font = OverlayScale.font(ofSize: 10.5, weight: .regular)
        countLabel.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.78)
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let clearBtn = BubbleActionButton(title: L("overlay.settings.clearBtn"), isDestructive: true, width: 52, height: 22)
        clearBtn.applyScale()
        clearBtn.isEnabled = count > 0
        clearBtn.target = self
        clearBtn.action = #selector(handleClearAllDataTap(_:))
        clearBtn.setContentHuggingPriority(.required, for: .horizontal)

        let rightWrap = NSStackView(views: [countLabel, clearBtn])
        rightWrap.orientation = .horizontal
        rightWrap.alignment = .centerY
        rightWrap.spacing = OverlayScale.s(8)
        rightWrap.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: L("overlay.settings.clearAllTitle"), control: rightWrap)
    }

    /// 枚举 threads 目录下可清理的合法会话建议缓存文件（不触碰子目录与隐藏文件）
    /// - Returns: 可删除的 .json 文件 URL 列表
    private func listClearableThreadFiles() -> [URL] {
        let threadsDir = dataDir.appendingPathComponent("threads")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: threadsDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return []
        }
        return entries.filter { url in
            guard url.pathExtension.lowercased() == "json",
                  isSafeConversationId(url.deletingPathExtension().lastPathComponent) else {
                return false
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true
        }
    }

    /// 统计当前可清理的历史数据条数（取索引记录数与 threads 实际文件数的最大值）
    /// - Returns: 待清理条数
    private func countClearableThreadFiles() -> Int {
        max(allHistorySummaries.count, listClearableThreadFiles().count)
    }

    /// 点击「清空全部数据」按钮时弹出二次确认气泡，防止误操作
    /// - Parameter sender: 触发事件的清空按钮
    @objc private func handleClearAllDataTap(_ sender: Any?) {
        let count = countClearableThreadFiles()
        guard count > 0 else { return }
        guard let anchor = sender as? NSView else {
            performClearAllData()
            return
        }
        if ConfirmBubblePresenter.shared.isVisible(for: anchor) {
            ConfirmBubblePresenter.shared.hide()
            return
        }
        ConfirmBubblePresenter.shared.show(
            message: L("overlay.confirm.clearAll", ["count": "\(count)"]),
            anchor: anchor,
            onConfirm: { [weak self] in
                self?.performClearAllData()
            }
        )
    }

    /// 执行清空全部历史建议数据：原子重置 index.json 并逐个移除 threads/*.json，完整保留 config.json 与窗口状态
    private func performClearAllData() {
        let files = listClearableThreadFiles()
        let removedCount = max(allHistorySummaries.count, files.count)

        // 1. 原子重置 index.json 为空索引
        let indexURL = dataDir.appendingPathComponent("index.json")
        let emptyIndex: [String: Any] = [
            "latestConversationId": NSNull(),
            "conversations": [String: Any](),
        ]
        if let out = try? JSONSerialization.data(withJSONObject: emptyIndex, options: [.prettyPrinted]) {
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
                showToast(L("overlay.toast.clearAllFailed"), showPermissionAction: false)
                return
            }
        }

        // 2. 逐个移除 threads 目录下的会话建议缓存文件
        var deleteFailed = false
        for fileURL in files {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                deleteFailed = true
            }
        }

        // 3. 同步清空内存状态与观察基线，防止后续轮询误亮红点
        allHistorySummaries = []
        recentConversationIds = []
        unreadTabs.removeAll()
        unactedConversationIds.removeAll()
        lastObservedConversationStates.removeAll()
        lastReadySuggestionsDigest.removeAll()
        selectedConversationId = nil
        currentThread = nil
        latestThread = nil
        lastObservedTabKeys = [:]
        lastObservedTabNewestIds = [:]
        lastObservedGlobalLatestKey = "none|idle|0|0"
        lastObservedGlobalLatestId = nil
        lastObservedStatusKey = "none|idle|0|0"
        threadHostMetaCache.removeAll()
        pbtxtArchiveCache.removeAll()
        lastArchivedConversationIds.removeAll()

        if deleteFailed {
            showToast(L("overlay.toast.clearAllPartial"), showPermissionAction: true)
        } else {
            showToast(L("overlay.toast.clearAllDone", ["count": "\(removedCount)"]), showPermissionAction: false)
        }
    }

    /// 在 Finder 中打开插件数据目录（含 config.json 与历史缓存）
    @objc func handleOpenDataDirectory() {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dataDir)
    }

    /// 响应「界面语言」下拉选择变更：立即切换运行时语言、落盘 config.json 并实时重绘悬浮窗与桌宠
    /// - Parameter sender: 下拉框控件
    @objc private func handleSettingLanguageChanged(_ sender: NSPopUpButton) {
        guard let rawLang = sender.selectedItem?.representedObject as? String, !rawLang.isEmpty else {
            return
        }
        applySelectedLanguage(rawLang)
    }

    /// 响应「预测模型」下拉选择变更
    /// - Parameter sender: 下拉框控件
    @objc private func handleSettingModelChanged(_ sender: NSPopUpButton) {
        guard let modelId = sender.selectedItem?.representedObject as? String, !modelId.isEmpty else {
            return
        }
        currentModel = modelId
        updateConfigValues(["model": modelId])
    }

    /// 响应「建议条数」分段选择变更
    /// - Parameter sender: 分段控件
    @objc private func handleSettingCountChanged(_ sender: NSSegmentedControl) {
        let count = max(1, min(3, sender.selectedSegment + 1))
        updateConfigValues(["suggestionCount": count])
    }

    /// 响应「配额刷新」间隔变更并重建自动刷新定时器
    /// - Parameter sender: 下拉框控件
    @objc private func handleSettingQuotaRefreshChanged(_ sender: NSPopUpButton) {
        guard let minutes = sender.selectedItem?.tag, (1...60).contains(minutes) else {
            return
        }
        quotaRefreshMinutes = minutes
        updateConfigValues(["quotaRefreshMinutes": minutes])
        rescheduleUsageTimer()
    }

    /// 三端开关状态发生变更后统一同步热键规则、活跃 Tab、观察基线、可见性与窗口布局
    /// （正常切换与全关拒绝后从磁盘回同步分支均经此出口，防止残留隐藏热键或误弹状态气泡）
    /// - Parameter prevShowTabs: 变更前是否显示 Tab 栏
    private func syncAfterClientSwitchesUpdated(prevShowTabs: Bool) {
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
        if let recKey = recordingShortcutKey, !visibleShortcutKeys.contains(recKey) {
            stopShortcutRecording()
        }
        lastObservedGlobalLatestKey = nil
        lastObservedStatusKey = nil
        lastDataSignature = ""
        refreshAntigravityVisibility(force: true)

        // 竖向模式下若 Tab 栏显隐发生变化，同步平滑调整窗口高度（32pt 收紧或展开）
        if !windowState.horizontalLayout && prevShowTabs != shouldShowClientTabBar {
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: activeExpandedHeight + shadowInset * 2
            ))
        } else {
            rebuildUI()
        }
    }

    /// 统一处理单个客户端开关（APP / CLI / IDE）变更：
    /// 在共享 config.lock 临界区内一次性完成“读最新磁盘配置 -> 单字段合并 -> 防三端全关校验 -> 原子落盘”，
    /// 随后无论落盘成功还是因并发被拒绝回退，均通过统一出口刷新热键、观察基线与界面。
    /// - Parameters:
    ///   - field: 本次变更的配置键（enableApp / enableCli / enableIde）
    ///   - value: 本次切换后的布尔目标值
    ///   - sender: 触发事件的开关控件（被拒绝时用于回弹）
    private func applyClientSwitchChange(field: String, value: Bool, sender: NSSwitch) {
        let prevShowTabs = shouldShowClientTabBar
        let prevClients = (enableApp, enableCli, enableIde)

        let outcome: (rejected: Bool, finalClients: (app: Bool, cli: Bool, ide: Bool)) = withConfigFileLock {
            let cfgURL = dataDir.appendingPathComponent("config.json")
            var diskRaw: [String: Any] = [:]
            if let data = try? Data(contentsOf: cfgURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                diskRaw = obj
            }
            let diskHasAnyClientField = (diskRaw["enableApp"] != nil)
                || (diskRaw["enableCli"] != nil)
                || (diskRaw["enableIde"] != nil)
            let baseClients: (app: Bool, cli: Bool, ide: Bool)
            if diskHasAnyClientField {
                baseClients = (
                    (diskRaw["enableApp"] as? Bool) ?? true,
                    (diskRaw["enableCli"] as? Bool) ?? false,
                    (diskRaw["enableIde"] as? Bool) ?? false
                )
            } else {
                baseClients = (enableApp, enableCli, enableIde)
            }

            let nextApp = (field == "enableApp") ? value : baseClients.app
            let nextCli = (field == "enableCli") ? value : baseClients.cli
            let nextIde = (field == "enableIde") ? value : baseClients.ide
            if !nextApp && !nextCli && !nextIde {
                return (true, baseClients)
            }

            if diskHasAnyClientField {
                diskRaw[field] = value
            } else {
                diskRaw["enableApp"] = nextApp
                diskRaw["enableCli"] = nextCli
                diskRaw["enableIde"] = nextIde
            }
            writeConfigDictLocked(diskRaw)
            return (false, (nextApp, nextCli, nextIde))
        }

        enableApp = outcome.finalClients.app
        enableCli = outcome.finalClients.cli
        enableIde = outcome.finalClients.ide

        if outcome.rejected {
            sender.state = .on
            let clientsActuallyChanged = (enableApp != prevClients.0)
                || (enableCli != prevClients.1)
                || (enableIde != prevClients.2)
            if clientsActuallyChanged {
                syncAfterClientSwitchesUpdated(prevShowTabs: prevShowTabs)
            } else {
                rebuildUI()
            }
            showSettingsInlineToast(L("overlay.settings.clientMinOneTip"), isWarning: true)
            return
        }

        syncAfterClientSwitchesUpdated(prevShowTabs: prevShowTabs)
    }

    /// 响应「开启 APP」开关切换
    /// - Parameter sender: 开关控件
    @objc private func handleSettingEnableAppChanged(_ sender: NSSwitch) {
        applyClientSwitchChange(field: "enableApp", value: sender.state == .on, sender: sender)
    }

    /// 响应「开启 CLI」开关切换
    /// - Parameter sender: 开关控件
    @objc private func handleSettingEnableCliChanged(_ sender: NSSwitch) {
        applyClientSwitchChange(field: "enableCli", value: sender.state == .on, sender: sender)
    }

    /// 响应「开启 IDE」开关切换
    /// - Parameter sender: 开关控件
    @objc private func handleSettingEnableIdeChanged(_ sender: NSSwitch) {
        applyClientSwitchChange(field: "enableIde", value: sender.state == .on, sender: sender)
    }

    /// 响应「同步聚焦 APP 会话」开关切换，开启时重置标题基线以在下一次回到主界面后立即对齐
    /// - Parameter sender: 开关控件
    @objc private func handleSettingSyncConversationChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        overlaySyncFocusedConversation = enabled
        if enabled {
            lastObservedAppWindowTitle = nil
            lastObservedAppFocusedCid = nil
        }
        updateConfigValues(["overlaySyncFocusedConversation": enabled])
    }

    /// 响应「加载中立即切 Tab」开关切换：开启后跨端进入预测加载态立即切换，关闭则等成功或失败后再切换
    /// - Parameter sender: 开关控件
    @objc private func handleSettingSwitchTabWhileGeneratingChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        overlaySwitchTabWhileGenerating = enabled
        updateConfigValues(["overlaySwitchTabWhileGenerating": enabled])
    }

    /// 响应「显示区域标题」开关切换：控制竖向展开态下会话列表 / 预测建议 / 模型配额分区标题显隐，并同步调整窗口高度
    /// - Parameter sender: 开关控件
    @objc private func handleSettingShowSectionHeadersChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        guard enabled != overlayShowSectionHeaders else { return }
        overlayShowSectionHeaders = enabled
        updateConfigValues(["overlayShowSectionHeaders": enabled])
        lastDataSignature = ""
        if !windowState.horizontalLayout {
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: activeExpandedHeight + shadowInset * 2
            ))
        }
    }

    /// 响应「默认可见会话」变更：若超出当前显示总数上限则自动同步抬高上限并落盘，避免出现空白留行
    /// - Parameter sender: 下拉框控件
    @objc private func handleSettingVisibleSessionsChanged(_ sender: NSPopUpButton) {
        guard let count = sender.selectedItem?.tag, (1...20).contains(count) else {
            return
        }
        guard count != maxVisibleVerticalTitles else { return }
        maxVisibleVerticalTitles = count
        var patch: [String: Any] = ["overlayVisibleSessions": count]
        let linkedMax = count > maxTotalVerticalTitles
        if linkedMax {
            maxTotalVerticalTitles = count
            patch["overlayMaxSessions"] = count
        }
        updateConfigValues(patch)
        lastDataSignature = ""
        if !windowState.horizontalLayout {
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: activeExpandedHeight + shadowInset * 2
            ))
        } else if linkedMax && showingSettings {
            buildSettingsUI()
        }
    }

    /// 响应「会话显示上限」变更：若低于当前默认可见条数则自动收紧可见条数并落盘
    /// - Parameter sender: 下拉框控件
    @objc private func handleSettingMaxSessionsChanged(_ sender: NSPopUpButton) {
        guard let count = sender.selectedItem?.tag, (1...20).contains(count) else {
            return
        }
        guard count != maxTotalVerticalTitles else { return }
        maxTotalVerticalTitles = count
        var patch: [String: Any] = ["overlayMaxSessions": count]
        let linkedVisible = count < maxVisibleVerticalTitles
        if linkedVisible {
            maxVisibleVerticalTitles = count
            patch["overlayVisibleSessions"] = count
        }
        updateConfigValues(patch)
        lastDataSignature = ""
        if !windowState.horizontalLayout {
            animateExpandedResize(to: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: activeExpandedHeight + shadowInset * 2
            ))
        } else if linkedVisible && showingSettings {
            buildSettingsUI()
        }
    }

    /// 响应「优化结合会话上下文」开关切换
    /// - Parameter sender: 开关控件
    @objc private func handleSettingOptimizeWithContextChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        optimizeWithContext = enabled
        updateConfigValues(["optimizeWithContext": enabled])
    }

    /// 响应「输入框跟随优化图标」开关切换并同步顶栏开关、热键启用态与浮标显隐
    /// - Parameter sender: 开关控件
    @objc private func handleSettingOptimizeAnchorChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        overlayOptimizeAnchorEnabled = enabled
        hotkeyManager?.updateEnabledKeys(activeHotkeyKeys)
        updateConfigValues(["overlayOptimizeAnchorEnabled": enabled])
        if !enabled && showingOptimize {
            setShowingOptimize(false)
        }
        syncOptimizeAnchorVisibility(forceRescan: enabled)
    }

    /// 响应「优化模型」下拉变更（空串表示跟随预测模型）
    /// - Parameter sender: 下拉控件
    @objc private func handleSettingOptimizeModelChanged(_ sender: NSPopUpButton) {
        let modelId = (sender.selectedItem?.representedObject as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        optimizeModel = modelId
        updateConfigValues(["optimizeModel": modelId])
    }

    /// 响应「实时磨砂玻璃」开关切换并立即刷新玻璃底层显隐
    /// - Parameter sender: 开关控件
    @objc private func handleSettingGlassChanged(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        overlayGlassEnabled = enabled
        effectView?.isHidden = !enabled
        updateConfigValues(["overlayGlassEnabled": enabled])
    }

    /// 响应「背景不透明度」滑块拖动：立即更新玻璃表面透明度，防抖 0.18s 后落盘 config.json
    /// - Parameter sender: 滑块控件
    @objc private func handleSettingOpacityChanged(_ sender: NSSlider) {
        let clamped = max(0.3, min(1.0, sender.doubleValue))
        let rounded = (clamped * 100.0).rounded() / 100.0
        overlayOpacity = CGFloat(rounded)
        surfaceTintView?.surfaceOpacity = overlayOpacity
        settingsOpacityValueLabel?.stringValue = "\(Int(round(rounded * 100)))%"

        settingsSaveTimer?.invalidate()
        settingsSaveTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.settingsSaveTimer = nil
            self.updateConfigValues(["overlayOpacity": Double(self.overlayOpacity)])
        }
    }

    /// 响应「界面缩放」刻度滑块：拖动中仅实时预览百分比避免窗口缩放中断拖拽，松手或键盘步进时立即重排并落盘
    /// - Parameter sender: 刻度滑块控件
    @objc private func handleSettingScaleChanged(_ sender: NSSlider) {
        let snapped = OverlayScale.normalized(sender.doubleValue)
        sender.doubleValue = snapped
        settingsScaleValueLabel?.stringValue = "\(Int(round(snapped * 100)))%"

        // 左键仍处于按住状态（拖动滑块或按住轨道）时暂不重建 UI，防止滑块被销毁或随窗口漂移
        let eventType = NSApp.currentEvent?.type
        let leftButtonHeld = (NSEvent.pressedMouseButtons & 1) != 0
        if eventType != .leftMouseUp && (eventType == .leftMouseDown || eventType == .leftMouseDragged || leftButtonHeld) {
            return
        }
        guard abs(CGFloat(snapped) - overlayScale) > 0.001 else { return }
        applyOverlayScale(snapped, persist: true)
    }

    /// 双击缩放百分比标签时一键恢复 100% 默认比例
    @objc private func handleResetOverlayScale() {
        settingsScaleSlider?.doubleValue = 1.0
        settingsScaleValueLabel?.stringValue = "100%"
        guard abs(overlayScale - 1.0) > 0.001 else { return }
        applyOverlayScale(1.0, persist: true)
    }

    // MARK: - 快捷键设置分组与录制交互

    /// 构建「快捷键」分组头部（左侧分组标题 + 右侧「恢复默认」按钮）
    /// - Returns: 分组头部容器
    private func makeSettingsShortcutSectionHeader() -> NSStackView {
        let title = makeSettingsSectionLabel(L("overlay.settings.groupShortcuts"))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let resetBtn = NSButton(title: L("overlay.settings.resetShortcuts"), target: self, action: #selector(handleResetAllShortcuts(_:)))
        resetBtn.isBordered = false
        resetBtn.font = OverlayScale.font(ofSize: 10.5, weight: .medium)
        resetBtn.contentTintColor = OverviewTheme.accent()
        resetBtn.isEnabled = !overlayShortcuts.isAllDefault
        resetBtn.alphaValue = overlayShortcuts.isAllDefault ? 0.45 : 1.0
        resetBtn.toolTip = L("overlay.settings.resetShortcutsTip")
        resetBtn.setContentHuggingPriority(.required, for: .horizontal)
        self.shortcutResetAllButton = resetBtn

        let row = NSStackView(views: [title, spacer, resetBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OverlayScale.s(6)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: OverlayScale.s(18)).isActive = true
        return row
    }

    /// 构建横向模式下的双列快捷键网格（按当前可见快捷键均匀分列）
    /// - Returns: 双列水平容器
    private func makeHorizontalShortcutGrid() -> NSStackView {
        let allKeys = visibleShortcutKeys
        let splitIdx = (allKeys.count + 1) / 2
        let leftKeys = Array(allKeys[..<splitIdx])
        let rightKeys = Array(allKeys[splitIdx...])

        let leftCol = NSStackView(views: leftKeys.map { makeSettingsShortcutRow(for: $0) })
        leftCol.orientation = .vertical
        leftCol.alignment = .leading
        leftCol.spacing = OverlayScale.s(6)
        leftCol.translatesAutoresizingMaskIntoConstraints = false
        for row in leftCol.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true
        }

        let rightCol = NSStackView(views: rightKeys.map { makeSettingsShortcutRow(for: $0) })
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = OverlayScale.s(6)
        rightCol.translatesAutoresizingMaskIntoConstraints = false
        for row in rightCol.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: rightCol.widthAnchor).isActive = true
        }

        let grid = NSStackView(views: [leftCol, rightCol])
        grid.orientation = .horizontal
        grid.distribution = .fillEqually
        grid.alignment = .top
        grid.spacing = OverlayScale.s(20)
        grid.translatesAutoresizingMaskIntoConstraints = false
        return grid
    }

    /// 构建单条快捷键设置行（左侧中文动作名 + 右侧快捷键录制按钮与清除按钮）
    /// - Parameter key: 快捷键动作键
    /// - Returns: 完整设置行
    private func makeSettingsShortcutRow(for key: ShortcutActionKey) -> NSStackView {
        let recorder = ShortcutRecorderButton(actionKey: key)
        recorder.apply(config: overlayShortcuts, recording: recordingShortcutKey == key)
        recorder.onToggleRecord = { [weak self] targetKey in
            self?.toggleShortcutRecording(for: targetKey)
        }
        recorder.onConvertToAnyCmd = { [weak self] targetKey in
            self?.convertShortcutToAnyCommand(for: targetKey)
        }
        recorder.onResetDefault = { [weak self] targetKey in
            self?.applyShortcutChange(for: targetKey, canonical: targetKey.defaultValue)
        }
        recorder.onDisableShortcut = { [weak self] targetKey in
            self?.applyShortcutChange(for: targetKey, canonical: "")
        }
        shortcutRecorderButtons[key] = recorder

        let clearBtn = HoverIconButton(
            symbolName: "xmark.circle.fill",
            tooltip: L("overlay.settings.shortcutClearTip"),
            tint: OverviewTheme.secondaryText().withAlphaComponent(0.75),
            width: OverlayScale.s(18),
            height: OverlayScale.s(18),
            symbolPointSize: OverlayScale.f(11)
        )
        clearBtn.identifier = NSUserInterfaceItemIdentifier(key.rawValue)
        clearBtn.target = self
        clearBtn.action = #selector(handleClearShortcutButton(_:))
        let isEmpty = overlayShortcuts.rawValue(for: key).isEmpty
        clearBtn.isHidden = isEmpty
        shortcutClearButtons[key] = clearBtn

        let rightWrap = NSStackView(views: [recorder, clearBtn])
        rightWrap.orientation = .horizontal
        rightWrap.alignment = .centerY
        rightWrap.spacing = OverlayScale.s(4)
        rightWrap.setContentHuggingPriority(.required, for: .horizontal)
        return makeSettingsRow(title: key.title, control: rightWrap, rowHeight: 24)
    }

    /// 切换指定动作的快捷键录制态（再次点击同一项取消录制）
    /// - Parameter key: 目标动作键
    private func toggleShortcutRecording(for key: ShortcutActionKey) {
        if recordingShortcutKey == key {
            stopShortcutRecording()
            return
        }
        startShortcutRecording(for: key)
    }

    /// 进入快捷键录制模式：挂起正常热键并通过 CGEventTap 首层拦截（支持普通组合键与双击修饰键，无权限时回退本地按键监听）
    /// - Parameter key: 目标动作键
    private func startShortcutRecording(for key: ShortcutActionKey) {
        stopShortcutRecording()
        recordingShortcutKey = key
        hotkeyManager?.isSuspended = true
        hotkeyManager?.resetDoubleTapState()
        hotkeyManager?.onRecordKeyDown = { [weak self] keyCode, rawFlags in
            self?.handleRecordedKeyDown(keyCode: keyCode, rawFlags: rawFlags)
        }
        if !key.isModifiersOnly {
            hotkeyManager?.onRecordDoubleTap = { [weak self] modToken in
                self?.handleRecordedDoubleTap(modifierToken: modToken)
            }
        }

        // 若未授权辅助功能导致 CGEventTap 不可用，则兜底激活面板并使用本地按键监听器完成录制
        if hotkeyManager?.isRegistered != true {
            panel?.makeKey()
            shortcutRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self = self, self.recordingShortcutKey != nil else { return event }
                let rawFlags = event.cgEvent?.flags.rawValue ?? UInt64(event.modifierFlags.rawValue)
                self.handleRecordedKeyDown(keyCode: Int64(event.keyCode), rawFlags: rawFlags)
                return nil
            }
        }

        shortcutRecordTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { [weak self] _ in
            guard let self = self, self.recordingShortcutKey != nil else { return }
            self.stopShortcutRecording()
            self.showSettingsInlineToast(L("overlay.settings.recordTimeout"), isWarning: true)
        }

        refreshShortcutSettingsUI()
        showSettingsInlineToast(
            key.isModifiersOnly
                ? L("overlay.settings.recordPromptModToast")
                : L("overlay.settings.recordPromptComboToast"),
            isWarning: false
        )
    }

    /// 退出快捷键录制模式并恢复正常全局热键监听
    func stopShortcutRecording() {
        let wasRecording = (recordingShortcutKey != nil)
        recordingShortcutKey = nil
        shortcutRecordTimeoutTimer?.invalidate()
        shortcutRecordTimeoutTimer = nil
        hotkeyManager?.onRecordKeyDown = nil
        hotkeyManager?.onRecordDoubleTap = nil
        hotkeyManager?.resetDoubleTapState()
        hotkeyManager?.isSuspended = false
        if let monitor = shortcutRecordMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutRecordMonitor = nil
        }
        if wasRecording {
            refreshShortcutSettingsUI()
        }
    }

    /// 处理录制期间捕获到的单修饰键双击事件（如快速连按两下右 ⌘ 录为 rcmd+rcmd）
    /// - Parameter modifierToken: 纯净双击的规范修饰键 token
    private func handleRecordedDoubleTap(modifierToken: String) {
        guard let targetKey = recordingShortcutKey, !targetKey.isModifiersOnly else { return }
        guard let parsed = ShortcutBinding.doubleTap(modifierToken) else { return }
        let canonical = parsed.canonicalString
        if let conflictKey = overlayShortcuts.findConflict(for: targetKey, candidate: canonical) {
            showSettingsInlineToast(L("overlay.settings.recordConflict", ["action": conflictKey.title]), isWarning: true)
            return
        }
        stopShortcutRecording()
        applyShortcutChange(for: targetKey, canonical: canonical)
    }

    /// 处理录制期间捕获到的单次按键事件（Esc 取消、无修饰 ⌫ 禁用、合法组合键冲突校验后生效落盘）
    /// - Parameters:
    ///   - keyCode: HIToolbox 虚拟键码
    ///   - rawFlags: CGEvent 原始修饰键位掩码
    private func handleRecordedKeyDown(keyCode: Int64, rawFlags: UInt64) {
        guard let targetKey = recordingShortcutKey else { return }
        let cgFlags = CGEventFlags(rawValue: rawFlags)
        let activeMods: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let hasMods = !cgFlags.intersection(activeMods).isEmpty

        // Esc（53）取消录制
        if keyCode == 53 {
            stopShortcutRecording()
            showSettingsInlineToast(L("overlay.settings.recordCancelled"), isWarning: false)
            return
        }

        // 不带修饰键的 Backspace（51）直接清除禁用当前快捷键
        if keyCode == 51 && !hasMods {
            stopShortcutRecording()
            applyShortcutChange(for: targetKey, canonical: "")
            return
        }

        guard let parsed = ShortcutBinding.fromRecordedEvent(
            keyCode: keyCode,
            rawFlags: rawFlags,
            modifiersOnly: targetKey.isModifiersOnly
        ) else {
            showSettingsInlineToast(
                targetKey.isModifiersOnly
                    ? L("overlay.settings.recordNeedMod")
                    : L("overlay.settings.recordNeedModOrFn"),
                isWarning: true
            )
            return
        }

        let canonical = parsed.canonicalString
        if let conflictKey = overlayShortcuts.findConflict(for: targetKey, candidate: canonical) {
            showSettingsInlineToast(L("overlay.settings.recordConflict", ["action": conflictKey.title]), isWarning: true)
            return
        }

        stopShortcutRecording()
        applyShortcutChange(for: targetKey, canonical: canonical)
    }

    /// 将指定快捷键中的左/右 Command 切换为不限左右的任意 ⌘
    /// - Parameter key: 目标动作键
    private func convertShortcutToAnyCommand(for key: ShortcutActionKey) {
        guard let binding = overlayShortcuts.binding(for: key) else { return }
        let updated = binding.withAnyCommand()
        let canonical = updated.canonicalString
        if let conflictKey = overlayShortcuts.findConflict(for: key, candidate: canonical) {
            showSettingsInlineToast(L("overlay.settings.recordConflict", ["action": conflictKey.title]), isWarning: true)
            return
        }
        applyShortcutChange(for: key, canonical: canonical)
    }

    /// 响应行尾清除小按钮，禁用对应快捷键
    /// - Parameter sender: 清除按钮（identifier 为动作键 rawValue）
    @objc private func handleClearShortcutButton(_ sender: Any?) {
        guard let view = sender as? NSView,
              let rawKey = view.identifier?.rawValue,
              let key = ShortcutActionKey(rawValue: rawKey) else {
            return
        }
        if recordingShortcutKey == key {
            stopShortcutRecording()
        }
        applyShortcutChange(for: key, canonical: "")
    }

    /// 响应分组右侧「恢复默认」按钮，弹出二次确认气泡以防误重置已自定义快捷键
    /// - Parameter sender: 触发事件的「恢复默认」按钮
    @objc private func handleResetAllShortcuts(_ sender: Any?) {
        stopShortcutRecording()
        guard !overlayShortcuts.isAllDefault else { return }
        guard let anchor = (sender as? NSView) ?? shortcutResetAllButton else {
            performResetAllShortcuts()
            return
        }
        if ConfirmBubblePresenter.shared.isVisible(for: anchor) {
            ConfirmBubblePresenter.shared.hide()
            return
        }
        ConfirmBubblePresenter.shared.show(
            message: L("overlay.confirm.resetShortcuts"),
            anchor: anchor,
            onConfirm: { [weak self] in
                self?.performResetAllShortcuts()
            }
        )
    }

    /// 执行重置全部 15 项快捷键为默认配置、写入 config.json 并原地刷新设置页展示
    private func performResetAllShortcuts() {
        stopShortcutRecording()
        guard !overlayShortcuts.isAllDefault else { return }
        overlayShortcuts = .defaults
        OverlayShortcutConfig.current = .defaults
        hotkeyManager?.updateShortcuts(.defaults)
        updateConfigValues(["overlayShortcuts": overlayShortcuts.toDictionary()])
        lastDataSignature = ""
        refreshShortcutSettingsUI()
        showSettingsInlineToast(L("overlay.settings.recordResetAllDone"), isWarning: false)
    }

    /// 应用单条快捷键变更、热更新事件监听、同步写入 config.json 并原地刷新设置页展示
    /// - Parameters:
    ///   - key: 目标动作键
    ///   - canonical: 规范化后的快捷键字符串（"" 表示禁用）
    private func applyShortcutChange(for key: ShortcutActionKey, canonical: String) {
        if let conflictKey = overlayShortcuts.findConflict(for: key, candidate: canonical) {
            showSettingsInlineToast(L("overlay.settings.recordConflict", ["action": conflictKey.title]), isWarning: true)
            return
        }
        var next = overlayShortcuts
        next.values[key] = canonical
        guard next != overlayShortcuts else {
            refreshShortcutSettingsUI()
            return
        }
        overlayShortcuts = next
        OverlayShortcutConfig.current = next
        hotkeyManager?.updateShortcuts(next)
        updateConfigValues(["overlayShortcuts": next.toDictionary()])
        lastDataSignature = ""
        refreshShortcutSettingsUI()
        let desc = canonical.isEmpty
            ? L("overlay.settings.recordDisabled", ["action": key.title])
            : L("overlay.settings.recordUpdated", ["shortcut": next.listDisplay(for: key)])
        showSettingsInlineToast(desc, isWarning: false)
    }

    /// 原地刷新设置页内全部可见快捷键按钮、清除图标、「恢复默认」按钮及顶栏折叠按钮 Hover 提示（保持滚动位置不变）
    private func refreshShortcutSettingsUI() {
        for key in visibleShortcutKeys {
            if let btn = shortcutRecorderButtons[key] as? ShortcutRecorderButton {
                btn.apply(config: overlayShortcuts, recording: recordingShortcutKey == key)
            }
            if let clearBtn = shortcutClearButtons[key] {
                clearBtn.isHidden = overlayShortcuts.rawValue(for: key).isEmpty
            }
        }
        if let resetBtn = shortcutResetAllButton {
            resetBtn.isEnabled = !overlayShortcuts.isAllDefault
            resetBtn.alphaValue = overlayShortcuts.isAllDefault ? 0.45 : 1.0
        }
        if let collapseBtn = settingsCollapseButton {
            collapseBtn.hoverTooltipText = ShortcutBinding.tooltip(
                L("overlay.tip.hide"),
                shortcut: overlayShortcuts.display(for: .toggleCollapsed)
            )
        }
    }

    /// 在设置页顶栏原地展示短暂反馈提示，不重建设置页、不重置滚动位置
    /// - Parameters:
    ///   - message: 提示文本
    ///   - isWarning: 是否以橙色警示展示
    func showSettingsInlineToast(_ message: String, isWarning: Bool) {
        settingsToastTimer?.invalidate()
        settingsToastTimer = nil
        guard let label = settingsToastLabel else { return }
        label.stringValue = message
        label.textColor = isWarning ? NSColor.systemOrange : NSColor.systemGreen
        label.isHidden = message.isEmpty
        settingsToastTimer = Timer.scheduledTimer(withTimeInterval: 2.4, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.settingsToastTimer = nil
            self.settingsToastLabel?.stringValue = ""
            self.settingsToastLabel?.isHidden = true
        }
    }
}
