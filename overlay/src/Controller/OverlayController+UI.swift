import Cocoa
import Foundation
import QuartzCore

/// 承载单次 Tab 内容页的轻量透明容器；淡出期间设置 isFadingOut = true 自动穿透鼠标命中
private final class CrossfadePageView: NSView {
    /// 是否正在执行退场淡出动画（true 时忽略所有鼠标点击）
    var isFadingOut: Bool = false

    /// 淡出期间返回 nil，确保用户点击立即落到新 Tab 内容上
    override func hitTest(_ point: NSPoint) -> NSView? {
        if isFadingOut {
            return nil
        }
        return super.hitTest(point)
    }
}

// MARK: - 常驻小怪兽与展开卡片视图构建

extension OverlayController {
    /// 同步重建常驻像素小怪兽与展开建议小窗口（两者独立存在、可同时显示）
    func rebuildUI() {
        // 同步重建主动打断尚未结束的缩放过渡动画，避免旧动画回调覆盖最新视图或残留半透明状态
        isAnimatingExpandedResize = false
        deferredRefreshAfterResizeAnimation = false
        transitionGeneration += 1
        rootContainer?.alphaValue = 1.0
        FloatingTooltipPresenter.shared.hide()
        rebuildPetUI()
        rebuildExpandedWindowUI()
    }

    /// 重建常驻无边框四宠（火蟹 / 小紫猫 / 小白龙 / 小蓝鲸）像素小怪兽窗口内容（保留视图实例防 10 FPS 帧循环中断）
    func rebuildPetUI() {
        let currentKind = MascotKind.from(windowState.mascotKind)
        let petSourceThread = latestThread ?? currentThread
        let visualStatus = OverlayVisualStatus.resolve(from: petSourceThread)
        let count = petSourceThread?.suggestions?.count ?? 0
        let statusHint: String
        if let preview = manualPetPose {
            let label = ClawdPoseCatalog.entries.first(where: { $0.key == preview })?.label ?? preview
            statusHint = L("overlay.tip.petPreview", ["pose": label])
        } else {
            statusHint = autoPredictEnabled
                ? visualStatus.bubbleMessage(suggestionCount: count)
                : L("overlay.tip.autoPaused")
        }
        let toggleHint = windowState.collapsed
            ? L("overlay.tip.petClickExpand")
            : L("overlay.tip.petClickHide")
        let tipText = "\(currentKind.shortName) · \(statusHint) · \(toggleHint)"
        let statusToken = [
            visualStatus.rawValue,
            autoPredictEnabled ? "on" : "paused",
            petSourceThread?.conversationId ?? "none",
            String(petSourceThread?.updatedAt ?? 0),
        ].joined(separator: "|")

        if let existingBtn = activePetButton, let existingPet = activePetView {
            existingBtn.hoverTooltipText = tipText
            existingBtn.enableTooltipTypewriter = true
            existingBtn.tooltipCursorColorProvider = { appearance in
                currentKind.cursorColor(for: appearance)
            }
            existingPet.applyVisualState(
                kind: currentKind,
                status: visualStatus,
                isPaused: !autoPredictEnabled,
                manualPreview: manualPetPose,
                statusToken: statusToken
            )
            return
        }

        for sub in petRootContainer.subviews {
            sub.removeFromSuperview()
        }

        let iconButton = DraggableHeaderView()
        iconButton.translatesAutoresizingMaskIntoConstraints = false
        iconButton.enableHoverHighlight = false
        iconButton.hoverTooltipText = tipText
        iconButton.enableTooltipTypewriter = true
        iconButton.tooltipCursorColorProvider = { appearance in
            currentKind.cursorColor(for: appearance)
        }
        // 桌宠画布顶部约 35pt 为特效透明留白，内缩 30pt（随缩放）让悬停气泡紧贴桌宠头顶
        iconButton.tooltipTopInsetProvider = { OverlayScale.s(30.0) }
        // 仅让身体及附近区域接收点击与拖拽，头顶留给火焰/符号的透明区域穿透到底下窗口
        iconButton.hitTestRectProvider = { bounds in
            let hitW = OverlayScale.s(54)
            let hitH = OverlayScale.s(40)
            return CGRect(x: max(0, (bounds.width - hitW) / 2), y: 0, width: min(bounds.width, hitW), height: min(bounds.height, hitH))
        }
        iconButton.contextMenuProvider = { [weak self] in
            self?.buildPetContextMenu()
        }
        iconButton.onClick = { [weak self] in
            self?.activePetView?.triggerTransientPose("pet", durationTicks: 12)
            self?.toggleCollapsed()
        }
        iconButton.onDragBegan = { [weak self] in
            self?.isPetBeingDragged = true
            self?.petDockAnimationGeneration += 1
            self?.activePetView?.setDragging(true)
        }
        iconButton.onDragFinished = { [weak self] in
            self?.isPetBeingDragged = false
            self?.activePetView?.setDragging(false)
            self?.persistPetOrigin()
        }
        petRootContainer.addSubview(iconButton)

        NSLayoutConstraint.activate([
            iconButton.topAnchor.constraint(equalTo: petRootContainer.topAnchor),
            iconButton.bottomAnchor.constraint(equalTo: petRootContainer.bottomAnchor),
            iconButton.leadingAnchor.constraint(equalTo: petRootContainer.leadingAnchor),
            iconButton.trailingAnchor.constraint(equalTo: petRootContainer.trailingAnchor),
        ])

        let petView = ClawdSpriteView(frame: .zero)
        petView.translatesAutoresizingMaskIntoConstraints = false
        iconButton.addSubview(petView)

        NSLayoutConstraint.activate([
            petView.topAnchor.constraint(equalTo: iconButton.topAnchor),
            petView.bottomAnchor.constraint(equalTo: iconButton.bottomAnchor),
            petView.leadingAnchor.constraint(equalTo: iconButton.leadingAnchor),
            petView.trailingAnchor.constraint(equalTo: iconButton.trailingAnchor),
        ])

        activePetButton = iconButton
        activePetView = petView
        lastPetAnimationKey = visualStatus.rawValue

        petRootContainer.layoutSubtreeIfNeeded()
        petView.applyVisualState(
            kind: currentKind,
            status: visualStatus,
            isPaused: !autoPredictEnabled,
            manualPreview: manualPetPose,
            statusToken: statusToken
        )
    }

    /// 重建独立展开建议小窗口的内容与自适应高度，按 windowState.collapsed 决定是否显示
    /// - Parameter resizeFrame: 是否立即同步调整窗口 frame（切换动画期间传 false 由动画统一驱动）
    func rebuildExpandedWindowUI(resizeFrame: Bool = true) {
        let shouldReuseTabHost = !windowState.compactMode
            && !showingSettings
            && !showingOptimize
            && lastBuiltHorizontalLayout == windowState.horizontalLayout
            && lastBuiltScale == overlayScale
            && lastBuiltShowClientTabBar == shouldShowClientTabBar
            && lastBuiltShowSectionHeaders == overlayShowSectionHeaders
        for sub in rootContainer.subviews {
            if shouldReuseTabHost, let host = tabContentContainer, sub === host {
                continue
            }
            sub.removeFromSuperview()
        }
        if !shouldReuseTabHost {
            tabContentContainer = nil
        }

        effectView.isHidden = !overlayGlassEnabled
        surfaceTintView.isHidden = false
        borderOverlayView.isHidden = false
        shadowCardView.updateShadowStyle()
        clipContainer.layer?.masksToBounds = true
        borderOverlayView.customStrokeColor = nil
        applyCornerRadius(OverlayScale.s(OverviewTheme.panelCornerRadius))

        let panelHeight: CGFloat
        if showingSettings {
            lastBuiltHorizontalLayout = nil
            lastBuiltScale = nil
            lastBuiltShowClientTabBar = nil
            lastBuiltShowSectionHeaders = nil
            buildSettingsUI()
            panelHeight = activeExpandedHeight
        } else if showingOptimize {
            lastBuiltHorizontalLayout = nil
            lastBuiltScale = nil
            lastBuiltShowClientTabBar = nil
            lastBuiltShowSectionHeaders = nil
            buildOptimizeUI()
            panelHeight = activeExpandedHeight
        } else if windowState.compactMode {
            lastBuiltHorizontalLayout = nil
            lastBuiltScale = nil
            lastBuiltShowClientTabBar = nil
            lastBuiltShowSectionHeaders = nil
            buildCompactUI()
            panelHeight = compactExpandedHeight
        } else {
            lastBuiltHorizontalLayout = windowState.horizontalLayout
            lastBuiltScale = overlayScale
            lastBuiltShowClientTabBar = shouldShowClientTabBar
            lastBuiltShowSectionHeaders = overlayShowSectionHeaders
            buildExpandedUI()
            panelHeight = activeExpandedHeight
        }
        if resizeFrame {
            // 完整态（竖向/横向）与精简态各自固定尺寸，切换 Tab、翻页或生成中状态切换时窗口绝不跳动
            positionExpandedPanel(for: NSSize(
                width: activeExpandedWidth + shadowInset * 2,
                height: panelHeight + shadowInset * 2
            ))
        }
        rootContainer.layoutSubtreeIfNeeded()

        let shouldShowApp = shouldShowOverlay
        if shouldShowApp && !windowState.collapsed {
            panel.orderFrontRegardless()
            if windowState.petDockedToTop {
                petPanel.orderFrontRegardless()
            }
        } else {
            panel.orderOut(nil)
        }
    }

    /// 渲染精简模式悬浮窗：保留首条提示卡片（空态显示居中线框图标），有 usage-monitor 时底部挂载单行 Gemini 用量栏
    func buildCompactUI() {
        let padding: CGFloat = OverlayScale.s(8)
        let clientKind = (currentThread?.client ?? "desktop").lowercased()
        let isGenerating = currentThread?.status == "generating"
        let hasUsageFooter = UsageQuotaLoader.isAvailable
        let cardBottomInset: CGFloat = hasUsageFooter ? (compactUsageFooterHeight + OverlayScale.s(8)) : padding

        if let firstItem = currentThread?.suggestions?.first {
            let badgeTab = ClientFilterTab.fromClient(clientKind)
            let sessionTitle = currentThread?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let card = SuggestionCardView(
                index: 0,
                item: firstItem,
                cardWidth: expandedWidth - padding * 2,
                accentColor: badgeTab.activeColor,
                clientBadgeLabel: badgeTab.label,
                showRecommendedBadge: false,
                compactTitle: (sessionTitle?.isEmpty == false) ? sessionTitle : nil,
                isGenerating: isGenerating,
                isUsed: isSuggestionUsed(firstItem, in: currentThread),
                onExpandCompact: { [weak self] in
                    self?.handleToggleCompactMode()
                },
                onFill: { [weak self] selected in
                    self?.performFill(selected, autoSend: false)
                },
                onSend: { [weak self] selected in
                    self?.performFill(selected, autoSend: true)
                },
                onCopy: { [weak self] selected in
                    self?.performCopy(selected)
                }
            )
            rootContainer.addSubview(card)
            NSLayoutConstraint.activate([
                // 仅锚定底边与固定卡高，避免平滑收缩动画过程中触发垂直约束冲突
                card.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -cardBottomInset),
                card.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padding),
                card.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padding),
            ])
        } else {
            let centerView: NSView
            if !pluginInstallStatus.isInstalled {
                centerView = makePluginInstallPromptView(compact: true)
            } else if isGenerating {
                centerView = GeneratingSpinnerView(size: OverlayScale.s(20), color: OverviewTheme.statusGenerating(), lineWidth: OverlayScale.s(2.0))
            } else {
                centerView = EmptyStateIconView(size: OverlayScale.s(36))
            }
            rootContainer.addSubview(centerView)
            // AppKit Y 轴向上，正向偏移才能将空态/加载图标居中在底部用量栏以上的卡片区域
            let emptyCenterOffset: CGFloat = hasUsageFooter ? (compactUsageFooterHeight / 2.0) : 0
            NSLayoutConstraint.activate([
                centerView.centerXAnchor.constraint(equalTo: rootContainer.centerXAnchor),
                centerView.centerYAnchor.constraint(equalTo: rootContainer.centerYAnchor, constant: emptyCenterOffset),
            ])
            if !pluginInstallStatus.isInstalled {
                centerView.leadingAnchor.constraint(greaterThanOrEqualTo: rootContainer.leadingAnchor, constant: padding).isActive = true
                centerView.trailingAnchor.constraint(lessThanOrEqualTo: rootContainer.trailingAnchor, constant: -padding).isActive = true
            }
        }

        // 精简模式不展示 Claude 行，先清空引用防止 applyUsageFooterState 误更新已移除视图
        clearClaudeUsageRefs()
        if hasUsageFooter {
            // 精简模式底部用量条本身作为整窗拖拽手柄，拖拽时宠物同步跟随、松手持久化坐标
            let usageDragBar = makeUsageDragBar()
            rootContainer.addSubview(usageDragBar)

            let timeLabel = makeUsageTimeLabel()
            let refreshBtn = makeUsageRefreshButton()
            let geminiRow = makeQuotaRow(name: "Gemini", trailingViews: [timeLabel])
            let footerRow = NSStackView(views: [geminiRow.container, refreshBtn])
            footerRow.orientation = .horizontal
            footerRow.distribution = .fill
            footerRow.alignment = .centerY
            footerRow.spacing = OverlayScale.s(6)
            footerRow.translatesAutoresizingMaskIntoConstraints = false
            usageDragBar.addSubview(footerRow)

            let padH = OverlayScale.s(12)
            NSLayoutConstraint.activate([
                usageDragBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                usageDragBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                usageDragBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),
                usageDragBar.heightAnchor.constraint(equalToConstant: compactUsageFooterHeight + OverlayScale.s(6)),

                footerRow.leadingAnchor.constraint(equalTo: usageDragBar.leadingAnchor, constant: padH),
                footerRow.trailingAnchor.constraint(equalTo: usageDragBar.trailingAnchor, constant: -padH),
                footerRow.bottomAnchor.constraint(equalTo: usageDragBar.bottomAnchor, constant: -OverlayScale.s(6)),
            ])

            self.usageRowContainer = geminiRow.container
            self.usageDotView = geminiRow.dot
            self.usageSummaryLabel = geminiRow.summary
            self.usageProgressSeparator = geminiRow.sep
            self.usageProgressTrack = geminiRow.track
            self.usageProgressFill = geminiRow.fill
            self.usageProgressFillWidth = geminiRow.fillWidth
            self.usageTimeLabel = timeLabel
            self.usageRefreshButton = refreshBtn
            applyUsageFooterState()
        } else {
            clearGeminiUsageRefs()
        }
    }

    /// 构建单行配额视图（状态圆点 + 固定宽度模型名 + 5h/Week 文本 + 胶囊进度条 + 可选右侧附件），并用整行悬停热区容器包裹
    /// - Parameters:
    ///   - name: 模型展示名（如 "Gemini" / "Claude"）
    ///   - trailingViews: 右侧附加控件（如重置倒计时标签）
    ///   - includeTrailingSpacer: 是否在进度条与右侧附件间填充弹性空白（横向单行双池模式传 false）
    /// - Returns: 整行悬停容器及需要动态刷新的子视图引用元组
    private func makeQuotaRow(
        name: String,
        trailingViews: [NSView],
        includeTrailingSpacer: Bool = true
    ) -> (
        container: HoverTooltipContainerView,
        dot: NSView,
        summary: NSTextField,
        sep: NSTextField,
        track: NSView,
        fill: NSView,
        fillWidth: NSLayoutConstraint
    ) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OverlayScale.s(5)
        row.translatesAutoresizingMaskIntoConstraints = false

        let dotSize = OverlayScale.s(6)
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = dotSize / 2
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: dotSize),
            dot.heightAnchor.constraint(equalToConstant: dotSize),
        ])

        let quotaFont = OverlayScale.monoDigitFont(ofSize: 10.5, weight: .medium)
        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = quotaFont
        nameLabel.textColor = OverviewTheme.secondaryText()
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.widthAnchor.constraint(equalToConstant: OverlayScale.s(42)).isActive = true

        let summaryLabel = NSTextField(labelWithString: "")
        summaryLabel.font = quotaFont
        summaryLabel.textColor = OverviewTheme.secondaryText()
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(includeTrailingSpacer ? .defaultLow : .required, for: .horizontal)

        let progressSep = NSTextField(labelWithString: "·")
        progressSep.font = quotaFont
        progressSep.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.65)
        progressSep.setContentHuggingPriority(.required, for: .horizontal)

        // 周配额剩余百分比加粗胶囊进度条（基准 46×6pt）
        let trackH = OverlayScale.s(6)
        let progressTrack = NSView()
        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = trackH / 2
        progressTrack.layer?.masksToBounds = true
        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        let progressFill = NSView()
        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = trackH / 2
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.addSubview(progressFill)
        let fillWidth = progressFill.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            progressTrack.widthAnchor.constraint(equalToConstant: OverlayScale.s(46)),
            progressTrack.heightAnchor.constraint(equalToConstant: trackH),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            fillWidth,
        ])

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(dot)
        row.addArrangedSubview(nameLabel)
        row.addArrangedSubview(summaryLabel)
        row.addArrangedSubview(progressSep)
        row.addArrangedSubview(progressTrack)
        if includeTrailingSpacer {
            row.addArrangedSubview(footerSpacer)
        }
        for extra in trailingViews {
            row.addArrangedSubview(extra)
        }
        row.heightAnchor.constraint(equalToConstant: OverlayScale.s(18)).isActive = true
        let container = HoverTooltipContainerView(contentView: row)
        if includeTrailingSpacer {
            container.setContentHuggingPriority(.defaultLow, for: .horizontal)
            container.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        } else {
            container.setContentHuggingPriority(.required, for: .horizontal)
        }
        return (container, dot, summaryLabel, progressSep, progressTrack, progressFill, fillWidth)
    }

    /// 创建底部用量区可拖拽容器（完整态与精简态共用，保留内部刷新/锁按钮独立点击并遵循位置锁定状态）
    /// - Returns: 配置好宠物跟随与位置持久化回调的拖拽容器
    private func makeUsageDragBar() -> DraggableHeaderView {
        let dragBar = DraggableHeaderView()
        dragBar.enableHoverHighlight = false
        dragBar.interceptNonButtonHits = true
        dragBar.isDragEnabled = !windowState.positionLocked
        dragBar.translatesAutoresizingMaskIntoConstraints = false
        dragBar.onDragBegan = { [weak self] in
            self?.beginPanelEdgeDrag()
        }
        dragBar.dragOriginFilter = { [weak self] proposed, startOrigin, dx, dy in
            self?.filterPanelDragOrigin(proposed: proposed, startOrigin: startOrigin, dx: dx, dy: dy) ?? proposed
        }
        dragBar.onDragged = { [weak self] in
            self?.syncDockedPetPosition(animated: false, persist: false)
        }
        dragBar.onDragFinished = { [weak self] in
            self?.persistExpandedOrigin()
        }
        return dragBar
    }

    /// 创建顶栏位置锁定/解锁切换按钮（与顶栏其他工具按钮同尺寸，锁定后禁止拖动悬浮窗）
    /// - Parameters:
    ///   - width: 按钮固定宽度（pt，已缩放）
    ///   - height: 按钮固定高度（pt，已缩放）
    ///   - symbolPointSize: SF Symbol 字号（pt，已缩放）
    /// - Returns: 绑定 handleTogglePositionLock 的图标按钮
    private func makePositionLockButton(
        width: CGFloat = OverlayScale.s(22),
        height: CGFloat = OverlayScale.s(22),
        symbolPointSize: CGFloat = OverlayScale.f(11.5)
    ) -> HoverIconButton {
        let locked = windowState.positionLocked
        let lockBtn = HoverIconButton(
            symbolName: locked ? "lock.fill" : "lock.open",
            tooltip: locked ? L("overlay.tip.unlockPos") : L("overlay.tip.lockPos"),
            tint: locked ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: width,
            height: height,
            symbolPointSize: symbolPointSize
        )
        if locked {
            lockBtn.activeTintColor = OverviewTheme.accent()
        }
        lockBtn.target = self
        lockBtn.action = #selector(handleTogglePositionLock)
        lockBtn.setContentHuggingPriority(.required, for: .horizontal)
        return lockBtn
    }

    /// 创建顶栏全局置顶/取消置顶图钉按钮（与顶栏其他工具按钮同尺寸）
    /// - Parameters:
    ///   - width: 按钮固定宽度（pt，已缩放）
    ///   - symbolPointSize: SF Symbol 字号（pt，已缩放）
    /// - Returns: 绑定 handleToggleAlwaysVisible 的图标按钮
    private func makePinButton(width: CGFloat = OverlayScale.s(24), symbolPointSize: CGFloat = OverlayScale.f(11.5)) -> HoverIconButton {
        let pinned = windowState.alwaysVisible
        let pinShortcut = OverlayShortcutConfig.current.display(for: .toggleAlwaysVisible)
        let pinBtn = HoverIconButton(
            symbolName: pinned ? "pin.fill" : "pin",
            tooltip: ShortcutBinding.tooltip(
                pinned ? L("overlay.tip.unpin") : L("overlay.tip.pin"),
                shortcut: pinShortcut
            ),
            tint: pinned ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: width,
            height: OverlayScale.s(22),
            symbolPointSize: symbolPointSize
        )
        if pinned {
            pinBtn.activeTintColor = OverviewTheme.accent()
        }
        pinBtn.target = self
        pinBtn.action = #selector(handleToggleAlwaysVisible)
        pinBtn.setContentHuggingPriority(.required, for: .horizontal)
        return pinBtn
    }

    /// 创建顶栏设置按钮（进入/退出内嵌设置页）
    /// - Parameters:
    ///   - width: 按钮固定宽度（pt，已缩放）
    ///   - symbolPointSize: SF Symbol 字号（pt，已缩放）
    /// - Returns: 绑定 handleToggleSettings 的齿轮图标按钮
    func makeSettingsButton(width: CGFloat = OverlayScale.s(22), symbolPointSize: CGFloat = OverlayScale.f(11.5)) -> HoverIconButton {
        let settingsShortcut = OverlayShortcutConfig.current.display(for: .toggleSettings)
        let btn = HoverIconButton(
            symbolName: showingSettings ? "gearshape.fill" : "gearshape",
            tooltip: ShortcutBinding.tooltip(
                showingSettings ? L("overlay.tip.backToSuggestions") : L("overlay.tip.settings"),
                shortcut: settingsShortcut
            ),
            tint: showingSettings ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: width,
            height: OverlayScale.s(22),
            symbolPointSize: symbolPointSize
        )
        if showingSettings {
            btn.activeTintColor = OverviewTheme.accent()
        }
        btn.target = self
        btn.action = #selector(handleToggleSettings)
        btn.setContentHuggingPriority(.required, for: .horizontal)
        return btn
    }

    /// 创建顶栏横/竖向布局切换按钮（竖向展示三列图标，横向高亮并展示上下分栏图标）
    /// - Parameters:
    ///   - width: 按钮固定宽度（pt，已缩放）
    ///   - symbolPointSize: SF Symbol 字号（pt，已缩放）
    /// - Returns: 绑定 handleToggleHorizontalLayout 的图标按钮
    private func makeLayoutOrientationButton(width: CGFloat = OverlayScale.s(22), symbolPointSize: CGFloat = OverlayScale.f(11.5)) -> HoverIconButton {
        let isHorizontal = windowState.horizontalLayout
        let primary = isHorizontal ? "rectangle.split.1x2" : "rectangle.split.3x1"
        let fallback = isHorizontal ? "rectangle.stack" : "rectangle.split.2x1"
        let symbol = NSImage(systemSymbolName: primary, accessibilityDescription: nil) != nil ? primary : fallback
        let layoutShortcut = OverlayShortcutConfig.current.display(for: .toggleHorizontalLayout)
        let btn = HoverIconButton(
            symbolName: symbol,
            tooltip: ShortcutBinding.tooltip(
                isHorizontal ? L("overlay.tip.verticalLayout") : L("overlay.tip.horizontalLayout"),
                shortcut: layoutShortcut
            ),
            tint: isHorizontal ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: width,
            height: OverlayScale.s(22),
            symbolPointSize: symbolPointSize
        )
        if isHorizontal {
            btn.activeTintColor = OverviewTheme.accent()
        }
        btn.target = self
        btn.action = #selector(handleToggleHorizontalLayout)
        btn.setContentHuggingPriority(.required, for: .horizontal)
        return btn
    }

    /// 创建竖向展开视图的分区小标题标签（与设置页分组标题保持一致的克制字号与透明度）
    /// - Parameter text: 本地化分区标题文案
    /// - Returns: 固定高度、防垂直压缩的小标题标签
    private func makeMainSectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = OverlayScale.font(ofSize: 10.0, weight: .semibold)
        label.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.75)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.heightAnchor.constraint(equalToConstant: OverlayScale.s(14)).isActive = true
        return label
    }

    /// 创建顶部工具栏左上角 AGY 品牌 LOGO 视图（优先加载打包的 Google Antigravity 彩色高清图标，缺失时回退静态桌宠图标）
    /// - Parameter isHorizontal: 是否处于横向布局
    /// - Returns: 固定尺寸的品牌图标视图
    private func makeHeaderBrandLogoView(isHorizontal: Bool) -> NSView {
        if let logoURL = Bundle.main.url(forResource: "antigravity-logo", withExtension: "png"),
           let image = NSImage(contentsOf: logoURL) {
            let side = OverlayScale.s(isHorizontal ? 20 : 18)
            image.isTemplate = false
            let imageView = NSImageView(image: image)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageFrameStyle = .none
            imageView.isEditable = false
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.setContentHuggingPriority(.required, for: .horizontal)
            NSLayoutConstraint.activate([
                imageView.widthAnchor.constraint(equalToConstant: side),
                imageView.heightAnchor.constraint(equalToConstant: side),
            ])
            return imageView
        }

        let fallbackLogo = MascotStaticLogoView(frame: .zero)
        fallbackLogo.translatesAutoresizingMaskIntoConstraints = false
        fallbackLogo.mascotKind = MascotKind.from(windowState.mascotKind)
        NSLayoutConstraint.activate([
            fallbackLogo.widthAnchor.constraint(equalToConstant: OverlayScale.s(isHorizontal ? 24 : 22)),
            fallbackLogo.heightAnchor.constraint(equalToConstant: OverlayScale.s(isHorizontal ? 18 : 17)),
        ])
        return fallbackLogo
    }

    /// 创建用量栏右侧重置倒计时标签（固定 usageTimeSlotWidth 左对齐列，悬停提示统一由外层整行容器承载）
    /// - Returns: 配置好等宽数字字体的静态文本标签
    private func makeUsageTimeLabel() -> NSTextField {
        let timeLabel = NSTextField(labelWithString: "")
        timeLabel.font = OverlayScale.monoDigitFont(ofSize: 9.5, weight: .regular)
        timeLabel.textColor = OverviewTheme.secondaryText().withAlphaComponent(0.68)
        timeLabel.alignment = .left
        timeLabel.lineBreakMode = .byClipping
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            timeLabel.widthAnchor.constraint(equalToConstant: usageTimeSlotWidth),
        ])
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        return timeLabel
    }

    /// 创建用量栏右侧手动刷新按钮（采用双箭头环形图标与顶栏「重新生成」区分，旋转时视觉更对称）
    /// - Returns: 绑定 handleRefreshUsage 的刷新图标按钮
    private func makeUsageRefreshButton() -> HoverIconButton {
        let refreshBtn = HoverIconButton(
            symbolName: "arrow.triangle.2.circlepath",
            tooltip: L("overlay.tip.refreshUsage", ["minutes": "\(quotaRefreshMinutes)"]),
            tint: OverviewTheme.secondaryText(),
            width: OverlayScale.s(20),
            height: OverlayScale.s(18),
            symbolPointSize: OverlayScale.f(9.5)
        )
        refreshBtn.target = self
        refreshBtn.action = #selector(handleRefreshUsage)
        refreshBtn.setContentHuggingPriority(.required, for: .horizontal)
        return refreshBtn
    }

    /// 清空 Gemini 用量栏与公共时间/刷新控件的弱引用，避免视图重建后残留失效指针
    func clearGeminiUsageRefs() {
        self.usageRowContainer = nil
        self.usageDotView = nil
        self.usageSummaryLabel = nil
        self.usageProgressSeparator = nil
        self.usageProgressTrack = nil
        self.usageProgressFill = nil
        self.usageProgressFillWidth = nil
        self.usageTimeLabel = nil
        self.usageRefreshButton = nil
    }

    /// 清空 Claude 用量栏视图引用，防止精简模式下误更新已卸载的子视图
    func clearClaudeUsageRefs() {
        self.claudeUsageRowContainer = nil
        self.claudeUsageDotView = nil
        self.claudeUsageSummaryLabel = nil
        self.claudeUsageProgressSeparator = nil
        self.claudeUsageProgressTrack = nil
        self.claudeUsageProgressFill = nil
        self.claudeUsageProgressFillWidth = nil
        self.claudeUsageTimeLabel = nil
    }

    /// 渲染展开态悬浮卡片（竖向与横向双布局：横向模式下 Tab 改竖排置左、卡片三列横排、额度栏单行横排置底）
    func buildExpandedUI() {
        let isHorizontal = windowState.horizontalLayout
        let padH: CGFloat = OverlayScale.s(12)
        let topPadding: CGFloat = OverlayScale.s(isHorizontal ? 8 : 12)
        let mainSpacing: CGFloat = OverlayScale.s(isHorizontal ? 5 : 8)
        let headerHeight: CGFloat = OverlayScale.s(24)
        let toolBtnHeight: CGFloat = OverlayScale.s(22)
        let actionBtnWidth: CGFloat = OverlayScale.s(isHorizontal ? 24 : 18)
        let actionIconSize: CGFloat = OverlayScale.f(isHorizontal ? 11.5 : 10.5)

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = mainSpacing
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: topPadding),
            mainStack.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
            mainStack.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
        ])

        // 1. 可拖拽顶部栏（与 Overview 头部弱对比标题 + 克制图标保持一致）
        let headerBar = DraggableHeaderView()
        headerBar.isDragEnabled = !windowState.positionLocked
        headerBar.interceptNonButtonHits = true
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

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = OverlayScale.s(isHorizontal ? 6 : 3)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerRow)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: headerBar.topAnchor),
            headerRow.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerRow.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: isHorizontal ? OverlayScale.s(2) : 0),
            headerRow.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: headerHeight),
        ])

        let isGenerating = currentThread?.status == "generating"

        // 顶部左侧 AGY 官方彩色 LOGO（缺失资源时兜底回退静态桌宠图标）
        let headerLogo = makeHeaderBrandLogoView(isHorizontal: isHorizontal)

        // LOGO 右侧加粗显示插件名称（替代原前进/后退/页码/删除按钮，释放顶栏视觉空间）
        let brandTitleLabel = NSTextField(labelWithString: "NextPrompt")
        brandTitleLabel.font = OverlayScale.font(ofSize: isHorizontal ? 12.5 : 12.0, weight: .bold)
        brandTitleLabel.textColor = OverviewTheme.headerTitle()
        brandTitleLabel.usesSingleLineMode = true
        brandTitleLabel.maximumNumberOfLines = 1
        brandTitleLabel.lineBreakMode = .byTruncatingTail
        brandTitleLabel.cell?.wraps = false
        brandTitleLabel.cell?.isScrollable = false
        brandTitleLabel.cell?.truncatesLastVisibleLine = true
        brandTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        brandTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        // 压缩优先级低于 NSWindow 锁宽优先级（500），未授权多出锁盾图标时避免把主视图撑宽
        brandTitleLabel.setContentCompressionResistancePriority(.init(400), for: .horizontal)

        let shortcuts = OverlayShortcutConfig.current
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let pauseBtn = HoverIconButton(
            symbolName: autoPredictEnabled ? "pause.fill" : "play.fill",
            tooltip: ShortcutBinding.tooltip(
                autoPredictEnabled ? L("overlay.tip.pause") : L("overlay.tip.resume"),
                shortcut: shortcuts.display(for: .togglePause)
            ),
            tint: autoPredictEnabled ? OverviewTheme.secondaryText() : NSColor.systemOrange,
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        if !autoPredictEnabled {
            pauseBtn.activeTintColor = NSColor.systemOrange
        }
        pauseBtn.target = self
        pauseBtn.action = #selector(handleTogglePause)

        let refreshBtn = HoverIconButton(
            symbolName: "arrow.clockwise",
            tooltip: ShortcutBinding.tooltip(L("overlay.tip.regenerate"), shortcut: shortcuts.display(for: .regenerate)),
            tint: OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        refreshBtn.target = self
        refreshBtn.action = #selector(handleRegenerateTap)

        let optimizeOn = overlayOptimizeAnchorEnabled
        let optimizeToggleShortcut = shortcuts.display(for: .toggleOptimizePrompt)
        let optimizeBtn = HoverIconButton(
            symbolName: "sparkles",
            tooltip: ShortcutBinding.tooltip(
                optimizeOn ? L("overlay.tip.optimizeToggleOn") : L("overlay.tip.optimizeToggleOff"),
                shortcut: optimizeToggleShortcut
            ),
            tint: optimizeOn ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        if optimizeOn {
            optimizeBtn.activeTintColor = OverviewTheme.accent()
        }
        optimizeBtn.target = self
        optimizeBtn.action = #selector(handleToggleOptimizeEnabled)

        let compactSymbolPrimary = windowState.compactMode
            ? "rectangle.expand.vertical"
            : "rectangle.compress.vertical"
        let compactSymbolFallback = windowState.compactMode ? "list.bullet" : "1.circle"
        let compactSymbol = NSImage(systemSymbolName: compactSymbolPrimary, accessibilityDescription: nil) != nil
            ? compactSymbolPrimary
            : compactSymbolFallback
        let compactBtn = HoverIconButton(
            symbolName: compactSymbol,
            tooltip: ShortcutBinding.tooltip(
                windowState.compactMode ? L("overlay.tip.showAll") : L("overlay.tip.compactMode"),
                shortcut: shortcuts.display(for: .toggleCompactMode)
            ),
            tint: windowState.compactMode ? OverviewTheme.accent() : OverviewTheme.secondaryText(),
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        if windowState.compactMode {
            compactBtn.activeTintColor = OverviewTheme.accent()
        }
        compactBtn.target = self
        compactBtn.action = #selector(handleToggleCompactMode)

        let appearanceMode = OverlayAppearanceMode.from(windowState.appearanceMode)
        let themeTint: NSColor
        switch appearanceMode {
        case .system:
            themeTint = OverviewTheme.secondaryText()
        case .light:
            themeTint = NSColor.systemOrange
        case .dark:
            themeTint = OverviewTheme.accent()
        }
        let themeBtn = HoverIconButton(
            symbolName: appearanceMode.symbolName,
            tooltip: appearanceMode.tooltip,
            tint: themeTint,
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        themeBtn.target = self
        themeBtn.action = #selector(handleCycleAppearanceMode)

        let layoutBtn = makeLayoutOrientationButton(width: actionBtnWidth, symbolPointSize: actionIconSize)
        let pinBtn = makePinButton(width: actionBtnWidth, symbolPointSize: actionIconSize)
        let lockBtn = makePositionLockButton(
            width: actionBtnWidth,
            height: toolBtnHeight,
            symbolPointSize: actionIconSize
        )
        let settingsBtn = makeSettingsButton(width: actionBtnWidth, symbolPointSize: actionIconSize)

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

        if !lastAccessibilityTrusted {
            let permBtn = HoverIconButton(
                symbolName: "lock.shield",
                tooltip: L("overlay.tip.noAccessibility"),
                tint: NSColor.systemOrange,
                width: actionBtnWidth,
                height: toolBtnHeight,
                symbolPointSize: actionIconSize
            )
            permBtn.activeTintColor = NSColor.systemOrange
            permBtn.target = self
            permBtn.action = #selector(handleOpenAccessibilityGuide)
            headerActions.addArrangedSubview(permBtn)
        }

        headerActions.addArrangedSubview(optimizeBtn)
        headerActions.addArrangedSubview(pauseBtn)
        headerActions.addArrangedSubview(refreshBtn)
        headerActions.addArrangedSubview(compactBtn)
        headerActions.addArrangedSubview(themeBtn)
        headerActions.addArrangedSubview(layoutBtn)
        headerActions.addArrangedSubview(lockBtn)
        headerActions.addArrangedSubview(pinBtn)
        headerActions.addArrangedSubview(settingsBtn)

        // 功能图标组与窗口操作（隐藏 / 关闭）之间的细分隔竖线
        let windowActionDivider = NSView()
        windowActionDivider.wantsLayer = true
        windowActionDivider.layer?.backgroundColor = OverviewTheme.secondaryText().withAlphaComponent(0.28).cgColor
        windowActionDivider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            windowActionDivider.widthAnchor.constraint(equalToConstant: 1),
            windowActionDivider.heightAnchor.constraint(equalToConstant: OverlayScale.s(12)),
        ])
        headerActions.addArrangedSubview(windowActionDivider)
        let dividerGap: CGFloat = OverlayScale.s(isHorizontal ? 4 : 2)
        headerActions.setCustomSpacing(dividerGap, after: settingsBtn)
        headerActions.setCustomSpacing(dividerGap, after: windowActionDivider)

        headerActions.addArrangedSubview(collapseBtn)
        headerActions.addArrangedSubview(closeBtn)

        headerRow.addArrangedSubview(headerLogo)
        headerRow.addArrangedSubview(brandTitleLabel)
        headerRow.setCustomSpacing(OverlayScale.s(isHorizontal ? 6 : 5), after: headerLogo)
        headerRow.addArrangedSubview(spacer)
        headerRow.addArrangedSubview(headerActions)

        let clientKind = (currentThread?.client ?? "desktop").lowercased()
        // 横向模式下铺满左右工具按钮之间的全部空间，并排展示最多 3 个会话标题（无记录时回退单行居中提示）
        if isHorizontal, let headerTitlesBar = makeHorizontalTitleBarView(isGenerating: isGenerating, clientKind: clientKind) {
            headerBar.addSubview(headerTitlesBar)
            let sideGap = OverlayScale.s(12)
            if !recentConversationIds.isEmpty {
                NSLayoutConstraint.activate([
                    headerTitlesBar.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
                    headerTitlesBar.leadingAnchor.constraint(equalTo: brandTitleLabel.trailingAnchor, constant: sideGap),
                    headerTitlesBar.trailingAnchor.constraint(equalTo: headerActions.leadingAnchor, constant: -sideGap),
                ])
            } else {
                let centerConstraint = headerTitlesBar.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor)
                centerConstraint.priority = .defaultHigh
                NSLayoutConstraint.activate([
                    centerConstraint,
                    headerTitlesBar.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
                    headerTitlesBar.leadingAnchor.constraint(greaterThanOrEqualTo: brandTitleLabel.trailingAnchor, constant: sideGap),
                    headerTitlesBar.trailingAnchor.constraint(lessThanOrEqualTo: headerActions.leadingAnchor, constant: -sideGap),
                ])
            }
        }

        mainStack.addArrangedSubview(headerBar)
        headerBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        // 顶部栏与标题/状态提示栏之间的极细分隔线
        let headerDivider = NSView()
        headerDivider.wantsLayer = true
        headerDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        headerDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        mainStack.addArrangedSubview(headerDivider)
        headerDivider.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        // 1.5. 来源端切换胶囊 Tab（仅开启 >= 2 个端时显示；竖向横排置顶，横向竖排置左；仅开启 1 个端时隐藏并释放对应空间）
        let showTabBar = shouldShowClientTabBar
        let visibleTabs = enabledClientTabs
        let previousClientTab = lastRenderedClientTab
        let tabSwitched = showTabBar
            && previousClientTab != nil
            && previousClientTab != activeClientTab
            && visibleTabs.contains(previousClientTab!)
        lastRenderedClientTab = activeClientTab

        let hasUsageFooter = UsageQuotaLoader.isAvailable
        let tabBarHeight = OverlayScale.s(24)
        let showSectionHeaders = !isHorizontal && overlayShowSectionHeaders
        let sectionHeaderHeight = OverlayScale.s(14)
        let sectionHeaderGap = OverlayScale.s(4)
        let sectionHeaderSpan = showSectionHeaders ? (sectionHeaderHeight + sectionHeaderGap) : 0
        // 竖向模式下且开启「显示区域标题」时，在顶栏分隔线下方放置「会话列表」分区标题
        if showSectionHeaders {
            let sessionsTitleLabel = makeMainSectionLabel(L("overlay.section.sessions"))
            mainStack.addArrangedSubview(sessionsTitleLabel)
            sessionsTitleLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
            mainStack.setCustomSpacing(sectionHeaderGap, after: sessionsTitleLabel)
        }
        let bodyTopInset: CGFloat
        if isHorizontal {
            bodyTopInset = topPadding + headerHeight + mainSpacing + 1 + mainSpacing
        } else if showTabBar {
            bodyTopInset = topPadding + headerHeight + mainSpacing + 1 + mainSpacing + sectionHeaderSpan + tabBarHeight + mainSpacing
        } else {
            bodyTopInset = topPadding + headerHeight + mainSpacing + 1 + mainSpacing + sectionHeaderSpan
        }
        let bodyBottomInset: CGFloat = isHorizontal
            ? (hasUsageFooter ? -(horizontalUsageFooterHeight + OverlayScale.s(9)) : -OverlayScale.s(8))
            : (hasUsageFooter ? -(usageFooterHeight + OverlayScale.s(9)) : -OverlayScale.s(9))
        let leadingGap = OverlayScale.s(10)

        if showTabBar {
            let clientTabBar = ClientTabBarView(
                tabs: visibleTabs,
                activeTab: activeClientTab,
                previousTab: previousClientTab,
                counts: clientTabCounts(),
                unreadTabs: unreadTabs,
                orientation: isHorizontal ? .vertical : .horizontal,
                onSelect: { [weak self] tab in
                    self?.handleSelectClientTab(tab)
                },
                onClear: { [weak self] tab, anchorView in
                    self?.handleClearTabHistory(tab: tab, anchor: anchorView)
                }
            )
            self.clearHistoryAnchor = clientTabBar.anchorView(for: activeClientTab) ?? headerLogo
            if isHorizontal {
                rootContainer.addSubview(clientTabBar)
                NSLayoutConstraint.activate([
                    clientTabBar.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: bodyTopInset),
                    clientTabBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: bodyBottomInset),
                    clientTabBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
                ])
            } else {
                mainStack.addArrangedSubview(clientTabBar)
                clientTabBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
            }
        } else {
            self.clearHistoryAnchor = headerLogo
        }

        // 复用常驻内容容器（切换 Tab 时保留旧页同步执行双层交叉淡入淡出）
        let contentHost: NSView
        if let existing = tabContentContainer {
            contentHost = existing
        } else {
            let host = NSView()
            host.translatesAutoresizingMaskIntoConstraints = false
            host.wantsLayer = true
            host.layer?.masksToBounds = true
            rootContainer.addSubview(host)
            let leadingInset: CGFloat = (isHorizontal && showTabBar)
                ? (padH + ClientTabBarView.verticalWidth + leadingGap)
                : padH
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: bodyTopInset),
                host.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: bodyBottomInset),
                host.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: leadingInset),
                host.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
            ])
            tabContentContainer = host
            contentHost = host
        }

        if hasUsageFooter {
            let footerDivider = NSView()
            footerDivider.wantsLayer = true
            footerDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            footerDivider.translatesAutoresizingMaskIntoConstraints = false
            rootContainer.addSubview(footerDivider)

            let timeLabel = makeUsageTimeLabel()
            let claudeTimeLabel = makeUsageTimeLabel()
            let refreshBtn = makeUsageRefreshButton()

            let usageDragBar = makeUsageDragBar()
            rootContainer.addSubview(usageDragBar)

            let geminiRow: (
                container: HoverTooltipContainerView,
                dot: NSView,
                summary: NSTextField,
                sep: NSTextField,
                track: NSView,
                fill: NSView,
                fillWidth: NSLayoutConstraint
            )
            let claudeRow: (
                container: HoverTooltipContainerView,
                dot: NSView,
                summary: NSTextField,
                sep: NSTextField,
                track: NSView,
                fill: NSView,
                fillWidth: NSLayoutConstraint
            )

            if isHorizontal {
                // 横向布局底部采用单行双池横排额度栏：Gemini | Claude + 右侧刷新按钮
                geminiRow = makeQuotaRow(name: "Gemini", trailingViews: [timeLabel], includeTrailingSpacer: false)
                claudeRow = makeQuotaRow(name: "Claude", trailingViews: [claudeTimeLabel], includeTrailingSpacer: false)

                let poolDivider = NSView()
                poolDivider.wantsLayer = true
                poolDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
                poolDivider.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    poolDivider.widthAnchor.constraint(equalToConstant: 1),
                    poolDivider.heightAnchor.constraint(equalToConstant: OverlayScale.s(12)),
                ])

                let footerSpacer = NSView()
                footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

                let footerRow = NSStackView(views: [geminiRow.container, poolDivider, claudeRow.container, footerSpacer, refreshBtn])
                footerRow.orientation = .horizontal
                footerRow.alignment = .centerY
                footerRow.spacing = OverlayScale.s(6)
                footerRow.setCustomSpacing(OverlayScale.s(14), after: geminiRow.container)
                footerRow.setCustomSpacing(OverlayScale.s(14), after: poolDivider)
                footerRow.translatesAutoresizingMaskIntoConstraints = false
                usageDragBar.addSubview(footerRow)

                let footerDivOffset = horizontalUsageFooterHeight + OverlayScale.s(3)
                NSLayoutConstraint.activate([
                    footerDivider.heightAnchor.constraint(equalToConstant: 1),
                    footerDivider.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
                    footerDivider.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
                    footerDivider.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -footerDivOffset),

                    usageDragBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                    usageDragBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                    usageDragBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),
                    usageDragBar.heightAnchor.constraint(equalToConstant: footerDivOffset),

                    footerRow.leadingAnchor.constraint(equalTo: usageDragBar.leadingAnchor, constant: padH),
                    footerRow.trailingAnchor.constraint(equalTo: usageDragBar.trailingAnchor, constant: -padH),
                    footerRow.centerYAnchor.constraint(equalTo: usageDragBar.centerYAnchor, constant: 1),
                ])
            } else {
                // 竖向布局底部：按需显示「模型配额」分区标题 + 双行堆叠用量栏与右侧垂直居中刷新按钮
                geminiRow = makeQuotaRow(name: "Gemini", trailingViews: [timeLabel])
                claudeRow = makeQuotaRow(name: "Claude", trailingViews: [claudeTimeLabel])

                let rowsStack = NSStackView(views: [geminiRow.container, claudeRow.container])
                rowsStack.orientation = .vertical
                rowsStack.alignment = .leading
                rowsStack.spacing = OverlayScale.s(4)
                rowsStack.translatesAutoresizingMaskIntoConstraints = false
                rowsStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
                rowsStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let footerRow = NSStackView(views: [rowsStack, refreshBtn])
                footerRow.orientation = .horizontal
                footerRow.distribution = .fill
                footerRow.alignment = .centerY
                footerRow.spacing = OverlayScale.s(6)
                footerRow.translatesAutoresizingMaskIntoConstraints = false
                usageDragBar.addSubview(footerRow)

                let footerDivOffset = usageFooterHeight + OverlayScale.s(3)
                var footerConstraints: [NSLayoutConstraint] = [
                    footerDivider.heightAnchor.constraint(equalToConstant: 1),
                    footerDivider.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: padH),
                    footerDivider.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -padH),
                    footerDivider.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -footerDivOffset),

                    usageDragBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                    usageDragBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                    usageDragBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),
                    usageDragBar.heightAnchor.constraint(equalToConstant: footerDivOffset),

                    footerRow.leadingAnchor.constraint(equalTo: usageDragBar.leadingAnchor, constant: padH),
                    footerRow.trailingAnchor.constraint(equalTo: usageDragBar.trailingAnchor, constant: -padH),
                    footerRow.bottomAnchor.constraint(equalTo: usageDragBar.bottomAnchor, constant: -OverlayScale.s(6)),
                    geminiRow.container.widthAnchor.constraint(equalTo: rowsStack.widthAnchor),
                    claudeRow.container.widthAnchor.constraint(equalTo: rowsStack.widthAnchor),
                ]
                if showSectionHeaders {
                    let quotaSectionLabel = makeMainSectionLabel(L("overlay.section.quota"))
                    usageDragBar.addSubview(quotaSectionLabel)
                    footerConstraints.append(contentsOf: [
                        quotaSectionLabel.topAnchor.constraint(equalTo: usageDragBar.topAnchor, constant: OverlayScale.s(6)),
                        quotaSectionLabel.leadingAnchor.constraint(equalTo: usageDragBar.leadingAnchor, constant: padH),
                        quotaSectionLabel.trailingAnchor.constraint(equalTo: usageDragBar.trailingAnchor, constant: -padH),
                        footerRow.topAnchor.constraint(equalTo: quotaSectionLabel.bottomAnchor, constant: OverlayScale.s(4)),
                    ])
                }
                NSLayoutConstraint.activate(footerConstraints)
            }

            self.usageRowContainer = geminiRow.container
            self.usageDotView = geminiRow.dot
            self.usageSummaryLabel = geminiRow.summary
            self.usageProgressSeparator = geminiRow.sep
            self.usageProgressTrack = geminiRow.track
            self.usageProgressFill = geminiRow.fill
            self.usageProgressFillWidth = geminiRow.fillWidth

            self.claudeUsageRowContainer = claudeRow.container
            self.claudeUsageDotView = claudeRow.dot
            self.claudeUsageSummaryLabel = claudeRow.summary
            self.claudeUsageProgressSeparator = claudeRow.sep
            self.claudeUsageProgressTrack = claudeRow.track
            self.claudeUsageProgressFill = claudeRow.fill
            self.claudeUsageProgressFillWidth = claudeRow.fillWidth
            self.claudeUsageTimeLabel = claudeTimeLabel

            self.usageTimeLabel = timeLabel
            self.usageRefreshButton = refreshBtn
            applyUsageFooterState()
        } else {
            clearGeminiUsageRefs()
            clearClaudeUsageRefs()
        }

        // 先清掉已经处于退场状态的更老视图，防止快速连点时多层堆叠
        var previousPage: CrossfadePageView? = nil
        for sub in contentHost.subviews {
            if let page = sub as? CrossfadePageView {
                if page.isFadingOut || !tabSwitched {
                    page.removeFromSuperview()
                } else {
                    previousPage = page
                }
            } else {
                sub.removeFromSuperview()
            }
        }

        let newPage = CrossfadePageView()
        newPage.translatesAutoresizingMaskIntoConstraints = false
        newPage.wantsLayer = true
        contentHost.addSubview(newPage)
        NSLayoutConstraint.activate([
            newPage.topAnchor.constraint(equalTo: contentHost.topAnchor),
            newPage.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            newPage.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            newPage.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        ])

        if tabSwitched, let oldPage = previousPage {
            // 退场旧页必须脱离 Auto Layout 约束再淡出，否则其内部卡片/标题高度会反向撑死窗口并顶掉底部配额栏
            let snapshotFrame = oldPage.frame
            oldPage.removeFromSuperview()
            oldPage.translatesAutoresizingMaskIntoConstraints = true
            oldPage.autoresizingMask = []
            oldPage.frame = snapshotFrame
            oldPage.isFadingOut = true
            contentHost.addSubview(oldPage, positioned: .below, relativeTo: newPage)
            newPage.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.34
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                oldPage.animator().alphaValue = 0.0
                newPage.animator().alphaValue = 1.0
            }, completionHandler: {
                oldPage.removeFromSuperview()
            })
        } else {
            previousPage?.removeFromSuperview()
            newPage.alphaValue = 1.0
        }

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = OverlayScale.s(isHorizontal ? 6 : 8)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        newPage.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: newPage.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: newPage.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: newPage.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: newPage.trailingAnchor),
        ])

        // 2. 标题区域（竖向完整模式默认展示 overlayVisibleSessions 条，总数不超过 overlayMaxSessions，超出滚动；下方附 1pt 分隔横线区分建议区；横向模式在顶栏展示）
        if !isHorizontal, let titleSection = makeVerticalTitleListView(isGenerating: isGenerating, clientKind: clientKind) {
            contentStack.addArrangedSubview(titleSection)
            titleSection.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

            // 标题区与下方建议卡片区之间的极细分隔线（与顶栏/底栏分隔线保持同色同宽）
            let titleDivider = NSView()
            titleDivider.wantsLayer = true
            titleDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
            titleDivider.translatesAutoresizingMaskIntoConstraints = false
            titleDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
            contentStack.addArrangedSubview(titleDivider)
            titleDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

            let dividerGap = OverlayScale.s(6)
            contentStack.setCustomSpacing(dividerGap, after: titleSection)
            contentStack.setCustomSpacing(dividerGap, after: titleDivider)
        }

        // 3. 主体建议列表区或空态（竖向完整模式且开启开关时先展示「预测建议」分区标题；空态严格居中显示线框图标）
        if showSectionHeaders {
            let suggestionsTitleLabel = makeMainSectionLabel(L("overlay.section.suggestions"))
            contentStack.addArrangedSubview(suggestionsTitleLabel)
            suggestionsTitleLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            contentStack.setCustomSpacing(sectionHeaderGap, after: suggestionsTitleLabel)
        }
        let suggestions = currentThread?.suggestions ?? []
        if !suggestions.isEmpty {
            if !pluginInstallStatus.isInstalled {
                let installBanner = makePluginInstallBannerView()
                contentStack.addArrangedSubview(installBanner)
                installBanner.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            }
            let cardsWrap = NSView()
            cardsWrap.translatesAutoresizingMaskIntoConstraints = false

            let cardsStack = NSStackView()
            cardsStack.orientation = isHorizontal ? .horizontal : .vertical
            // AppKit NSStackView 默认 distribution 为 .gravityAreas，横向必须显式设为 .fill 才能让卡片铺满右侧边缘无多余留白
            if isHorizontal {
                cardsStack.distribution = .fill
            }
            cardsStack.alignment = isHorizontal ? .centerY : .leading
            cardsStack.spacing = OverlayScale.s(isHorizontal ? 6 : 3)
            cardsStack.translatesAutoresizingMaskIntoConstraints = false
            cardsStack.alphaValue = isGenerating ? 0.65 : 1.0

            let badgeAccent = ClientFilterTab.fromClient(clientKind).activeColor
            let maxVisible = windowState.compactMode ? 1 : 3
            let visibleItems = Array(suggestions.prefix(maxVisible))
            let cardCount = max(1, visibleItems.count)
            let horizontalTabDeduction: CGFloat = showTabBar ? (ClientTabBarView.verticalWidth + leadingGap) : 0
            let horizontalContentWidth = horizontalExpandedWidth - padH * 2 - horizontalTabDeduction
            let horizontalGapSpan = OverlayScale.s(6) * 2 + 1
            let horizontalCardWidth = (horizontalContentWidth - CGFloat(max(0, cardCount - 1)) * horizontalGapSpan) / CGFloat(cardCount)
            var firstHorizontalCard: SuggestionCardView? = nil

            for (idx, item) in visibleItems.enumerated() {
                let card = SuggestionCardView(
                    index: idx,
                    item: item,
                    cardWidth: isHorizontal ? horizontalCardWidth : (expandedWidth - padH * 2),
                    cardHeight: isHorizontal ? OverlayScale.s(62) : SuggestionCardView.fixedHeight,
                    maxPromptLines: 2,
                    accentColor: badgeAccent,
                    isDisabled: isGenerating,
                    isUsed: isSuggestionUsed(item, in: currentThread),
                    onFill: { [weak self] selected in
                        self?.performFill(selected, autoSend: false)
                    },
                    onSend: { [weak self] selected in
                        self?.performFill(selected, autoSend: true)
                    },
                    onCopy: { [weak self] selected in
                        self?.performCopy(selected)
                    }
                )
                cardsStack.addArrangedSubview(card)
                if isHorizontal {
                    if let anchorCard = firstHorizontalCard {
                        card.widthAnchor.constraint(equalTo: anchorCard.widthAnchor).isActive = true
                    } else {
                        firstHorizontalCard = card
                    }
                } else {
                    card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor).isActive = true
                }

                if idx < visibleItems.count - 1 {
                    let rowDivider = NSView()
                    rowDivider.wantsLayer = true
                    rowDivider.layer?.backgroundColor = OverviewTheme.divider().cgColor
                    rowDivider.translatesAutoresizingMaskIntoConstraints = false
                    cardsStack.addArrangedSubview(rowDivider)
                    if isHorizontal {
                        NSLayoutConstraint.activate([
                            rowDivider.widthAnchor.constraint(equalToConstant: 1),
                            rowDivider.heightAnchor.constraint(equalToConstant: OverlayScale.s(46)),
                        ])
                    } else {
                        rowDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
                        rowDivider.widthAnchor.constraint(equalTo: cardsStack.widthAnchor, constant: -OverlayScale.s(16)).isActive = true
                    }
                }
            }

            cardsWrap.addSubview(cardsStack)
            if isHorizontal {
                NSLayoutConstraint.activate([
                    cardsStack.centerYAnchor.constraint(equalTo: cardsWrap.centerYAnchor),
                    cardsStack.topAnchor.constraint(greaterThanOrEqualTo: cardsWrap.topAnchor),
                    cardsStack.bottomAnchor.constraint(lessThanOrEqualTo: cardsWrap.bottomAnchor),
                    cardsStack.leadingAnchor.constraint(equalTo: cardsWrap.leadingAnchor),
                    cardsStack.trailingAnchor.constraint(equalTo: cardsWrap.trailingAnchor),
                ])
            } else {
                NSLayoutConstraint.activate([
                    cardsStack.topAnchor.constraint(equalTo: cardsWrap.topAnchor),
                    cardsStack.bottomAnchor.constraint(lessThanOrEqualTo: cardsWrap.bottomAnchor),
                    cardsStack.leadingAnchor.constraint(equalTo: cardsWrap.leadingAnchor),
                    cardsStack.trailingAnchor.constraint(equalTo: cardsWrap.trailingAnchor),
                ])
            }

            contentStack.addArrangedSubview(cardsWrap)
            cardsWrap.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            cardsWrap.setContentHuggingPriority(.defaultLow, for: .vertical)
            cardsWrap.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        } else {
            let emptyWrap = NSView()
            emptyWrap.translatesAutoresizingMaskIntoConstraints = false

            if !pluginInstallStatus.isInstalled {
                let promptView = makePluginInstallPromptView(compact: isHorizontal)
                emptyWrap.addSubview(promptView)
                NSLayoutConstraint.activate([
                    promptView.centerXAnchor.constraint(equalTo: emptyWrap.centerXAnchor),
                    promptView.centerYAnchor.constraint(equalTo: emptyWrap.centerYAnchor),
                    promptView.leadingAnchor.constraint(greaterThanOrEqualTo: emptyWrap.leadingAnchor, constant: OverlayScale.s(12)),
                    promptView.trailingAnchor.constraint(lessThanOrEqualTo: emptyWrap.trailingAnchor, constant: -OverlayScale.s(12)),
                ])
            } else {
                let emptyIcon = EmptyStateIconView(size: OverlayScale.s(isHorizontal ? 40 : 48))
                emptyWrap.addSubview(emptyIcon)
                NSLayoutConstraint.activate([
                    emptyIcon.centerXAnchor.constraint(equalTo: emptyWrap.centerXAnchor),
                    // 横/竖向空态图标均在内容区域内严格居中
                    emptyIcon.centerYAnchor.constraint(equalTo: emptyWrap.centerYAnchor),
                ])
            }

            contentStack.addArrangedSubview(emptyWrap)
            emptyWrap.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            emptyWrap.setContentHuggingPriority(.defaultLow, for: .vertical)
            emptyWrap.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }
    }

    /// 构建空态下未安装插件的引导卡片（包含说明文案与一键离线安装按钮）
    /// - Parameter compact: 是否为精简/横向紧凑布局
    /// - Returns: 引导卡片视图
    private func makePluginInstallPromptView(compact: Bool) -> NSView {
        let bundleAvailable: Bool
        if case .notInstalled(_, let avail) = pluginInstallStatus {
            bundleAvailable = avail
        } else {
            bundleAvailable = false
        }

        let stack = NSStackView()
        stack.orientation = compact ? .horizontal : .vertical
        stack.alignment = .centerY
        stack.spacing = OverlayScale.s(compact ? 10 : 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: OverlayScale.f(compact ? 18 : 24), weight: .regular)
            iconView.image = sym.withSymbolConfiguration(cfg)
            iconView.contentTintColor = NSColor.systemOrange
        }
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: L("overlay.plugin.notInstalledTitle"))
        titleLabel.font = OverlayScale.font(ofSize: compact ? 11.5 : 12.5, weight: .semibold)
        titleLabel.textColor = OverviewTheme.headerTitle()
        titleLabel.alignment = compact ? .left : .center

        let descLabel = NSTextField(labelWithString: bundleAvailable
            ? L("overlay.plugin.notInstalledSubAvailable")
            : L("overlay.plugin.notInstalledSubMissing"))
        descLabel.font = OverlayScale.font(ofSize: 10.5, weight: .regular)
        descLabel.textColor = OverviewTheme.secondaryText()
        descLabel.alignment = compact ? .left : .center
        descLabel.lineBreakMode = .byTruncatingTail

        let installBtn = NSButton(
            title: isInstallingPlugin ? L("overlay.plugin.installing") : L("overlay.plugin.installBtn"),
            target: self,
            action: #selector(handleInstallPluginTap)
        )
        installBtn.bezelStyle = .rounded
        installBtn.controlSize = compact ? .small : .regular
        installBtn.font = OverlayScale.font(ofSize: 11.0, weight: .medium)
        installBtn.isEnabled = bundleAvailable && !isInstallingPlugin
        installBtn.setContentHuggingPriority(.required, for: .horizontal)
        installBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        if compact {
            let textCol = NSStackView(views: [titleLabel, descLabel])
            textCol.orientation = .vertical
            textCol.alignment = .leading
            textCol.spacing = OverlayScale.s(2)
            stack.addArrangedSubview(iconView)
            stack.addArrangedSubview(textCol)
            stack.addArrangedSubview(installBtn)
        } else {
            stack.alignment = .centerX
            stack.addArrangedSubview(iconView)
            stack.addArrangedSubview(titleLabel)
            stack.addArrangedSubview(descLabel)
            stack.addArrangedSubview(installBtn)
        }
        return stack
    }

    /// 构建已有历史缓存但插件未安装时的顶部橙色提示横幅（带一键安装按钮）
    /// - Returns: 横幅容器视图
    private func makePluginInstallBannerView() -> NSView {
        let bundleAvailable: Bool
        if case .notInstalled(_, let avail) = pluginInstallStatus {
            bundleAvailable = avail
        } else {
            bundleAvailable = false
        }

        let wrap = NSView()
        wrap.wantsLayer = true
        wrap.layer?.cornerRadius = OverlayScale.s(6)
        wrap.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
        wrap.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OverlayScale.s(6)
        row.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: L("overlay.plugin.bannerMissing"))
        label.font = OverlayScale.font(ofSize: 10.8, weight: .medium)
        label.textColor = NSColor.systemOrange
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let btn = NSButton(
            title: isInstallingPlugin ? L("overlay.plugin.installingShort") : L("overlay.plugin.installBtnShort"),
            target: self,
            action: #selector(handleInstallPluginTap)
        )
        btn.bezelStyle = .rounded
        btn.controlSize = OverlayScale.controlSize()
        btn.font = OverlayScale.font(ofSize: 10.0, weight: .medium)
        btn.isEnabled = bundleAvailable && !isInstallingPlugin
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addArrangedSubview(label)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(btn)
        wrap.addSubview(row)

        let padH = OverlayScale.s(8)
        NSLayoutConstraint.activate([
            wrap.heightAnchor.constraint(equalToConstant: OverlayScale.s(26)),
            row.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: padH),
            row.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -padH),
            row.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
        ])
        return wrap
    }

    /// 构建横向模式顶栏居中的多条会话标题条（最多 3 条并排，宽度不足时等比截断并以 ... 结尾）
    /// - Parameters:
    ///   - isGenerating: 当前选中会话是否正在生成预测
    ///   - clientKind: 当前会话客户端标识（desktop / cli / ide）
    /// - Returns: 横向标题容器视图；无记录时回退单行状态提示
    private func makeHorizontalTitleBarView(isGenerating: Bool, clientKind: String) -> NSView? {
        let ids = recentConversationIds
        guard !ids.isEmpty else {
            return makeStatusBannerView(isGenerating: isGenerating, clientKind: clientKind)
        }

        let activeIndex = currentHistoryIndex
        let activeCid = ids[min(activeIndex, ids.count - 1)]
        let displayIds: [String]
        if ids.count <= 3 || activeIndex < 3 {
            displayIds = Array(ids.prefix(3))
        } else {
            // 当前选中了第 4 条及以后时，保留最新 2 条并将第 3 位替换为当前选中会话
            displayIds = [ids[0], ids[1], activeCid]
        }

        let rowH = OverlayScale.s(20)
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .centerY
        stack.spacing = OverlayScale.s(6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for cid in displayIds {
            let isSelected = (cid == activeCid)
            let summary = allHistorySummaries.first(where: { $0.conversationId == cid })
            let rowView = makeTitleListRowView(
                conversationId: cid,
                summaryTitle: summary?.title,
                summaryUpdatedAt: summary?.updatedAt,
                summaryStatus: summary?.status,
                isSelected: isSelected,
                isGenerating: isGenerating,
                clientKind: clientKind,
                rowHeight: rowH,
                collapseDeleteWhenIdle: true
            )
            rowView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(rowView)
        }

        return stack
    }

    /// 构建竖向完整模式下的多条会话标题列表（最新在上，仅截取前 maxTotalVerticalTitles 条渲染，默认露出 maxVisibleVerticalTitles 行，超出滚动）
    /// - Parameters:
    ///   - isGenerating: 当前选中会话是否正在生成预测
    ///   - clientKind: 当前会话客户端标识（desktop / cli / ide）
    /// - Returns: 标题列表容器视图；无记录且无动态提示时返回 nil
    private func makeVerticalTitleListView(isGenerating: Bool, clientKind: String) -> NSView? {
        let ids = recentConversationIds
        guard !ids.isEmpty else {
            return makeStatusBannerView(isGenerating: isGenerating, clientKind: clientKind)
        }

        let maxTotal = max(1, maxTotalVerticalTitles)
        let displayIds = Array(ids.prefix(maxTotal))
        let effectiveVisible = max(1, min(maxVisibleVerticalTitles, maxTotal))
        let activeIndex = currentHistoryIndex
        let rowH = OverlayScale.s(20)
        let rowGap = OverlayScale.s(2)

        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = rowGap
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        var selectedRowView: NSView? = nil
        for (idx, cid) in displayIds.enumerated() {
            let isSelected = (idx == activeIndex)
            let summary = allHistorySummaries.first(where: { $0.conversationId == cid })
            let projectName = resolveProjectName(for: cid, summaryCwd: summary?.cwd)
            let rowView = makeTitleListRowView(
                conversationId: cid,
                summaryTitle: summary?.title,
                summaryUpdatedAt: summary?.updatedAt,
                summaryStatus: summary?.status,
                projectName: projectName,
                isSelected: isSelected,
                isGenerating: isGenerating,
                clientKind: clientKind,
                rowHeight: rowH
            )
            rowsStack.addArrangedSubview(rowView)
            rowView.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            if isSelected {
                selectedRowView = rowView
            }
        }

        guard displayIds.count > effectiveVisible else {
            return rowsStack
        }

        let visibleHeight = CGFloat(effectiveVisible) * rowH
            + CGFloat(max(0, effectiveVisible - 1)) * rowGap
        let totalContentHeight = CGFloat(displayIds.count) * rowH
            + CGFloat(max(0, displayIds.count - 1)) * rowGap
        let initialWidth = max(OverlayScale.s(120), expandedWidth - OverlayScale.s(24))

        let scrollView = HoverScrollView()
        scrollView.locksHorizontalScroll = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.heightAnchor.constraint(equalToConstant: visibleHeight).isActive = true
        scrollView.setContentHuggingPriority(.required, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.required, for: .vertical)

        // 使用标准帧布局的翻转文档视图（宽度随 clipView 自适应、高度严格等于全部行总高），
        // 避免 docView.topAnchor 绑定 contentView.topAnchor 在部分 macOS 版本下锁死滚轮滚动
        let docView = FlippedDocumentView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: totalContentHeight))
        docView.translatesAutoresizingMaskIntoConstraints = true
        docView.autoresizingMask = [.width]
        scrollView.documentView = docView
        docView.addSubview(rowsStack)

        NSLayoutConstraint.activate([
            rowsStack.topAnchor.constraint(equalTo: docView.topAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
        ])

        let tabForScroll = activeClientTab
        let savedOffsetY = verticalTitleScrollOffsets[tabForScroll] ?? 0
        let maxOffsetY = max(0, totalContentHeight - visibleHeight)
        let clampedOffsetY = min(max(0, savedOffsetY), maxOffsetY)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedOffsetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        scrollView.onScrollOffsetChanged = { [weak self] offsetY in
            self?.verticalTitleScrollOffsets[tabForScroll] = offsetY
        }

        if let targetRow = selectedRowView, activeIndex < displayIds.count, activeIndex >= effectiveVisible {
            DispatchQueue.main.async {
                let rowMinY = CGFloat(activeIndex) * (rowH + rowGap)
                let rowMaxY = rowMinY + rowH
                let curTop = scrollView.contentView.bounds.origin.y
                let curBottom = curTop + visibleHeight
                if rowMinY < curTop || rowMaxY > curBottom {
                    targetRow.scrollToVisible(targetRow.bounds)
                }
            }
        }
        return scrollView
    }

    /// 复用当天时分格式化器，避免每次界面重绘重复创建
    private static let titleTodayTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale.autoupdatingCurrent
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    /// 复用跨天月日时分格式化器
    private static let titleCrossDayTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale.autoupdatingCurrent
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt
    }()

    /// 将毫秒或秒级时间戳格式化为标题行尾展示文本：1 小时内显示“刚刚 / X分钟前”，超过 1 小时当天显示 HH:mm，跨天显示 MM-dd HH:mm
    /// - Parameter updatedAt: 毫秒或秒级时间戳
    /// - Returns: 格式化后的时间文本；无效时间戳返回 nil
    private func formatTitleTimestamp(_ updatedAt: Double?) -> String? {
        guard let raw = updatedAt, raw.isFinite, raw > 0 else { return nil }
        let seconds = raw > 1_000_000_000_000 ? raw / 1000.0 : raw
        let now = Date().timeIntervalSince1970
        let diff = now - seconds
        if diff < 60 {
            return L("common.timeJustNow")
        }
        if diff < 3600 {
            let mins = max(1, Int(diff / 60))
            return L("common.timeMinutesAgoCompact", ["n": "\(mins)"])
        }
        let date = Date(timeIntervalSince1970: seconds)
        if Calendar.current.isDateInToday(date) {
            return Self.titleTodayTimeFormatter.string(from: date)
        }
        return Self.titleCrossDayTimeFormatter.string(from: date)
    }

    /// 跨分钟时原位更新仍挂载的相对时间，避免重建会话列表、滚动位置和桌宠。
    func refreshTitleTimestamps() {
        for case let label as NSTextField in titleTimestamps.keyEnumerator() {
            guard let timestamp = titleTimestamps.object(forKey: label),
                  let text = formatTitleTimestamp(timestamp.doubleValue),
                  label.stringValue != text else { continue }
            label.stringValue = text
        }
    }

    /// 创建标题行尾统一样式的时间标签（等宽数字、防截断、右对齐）
    /// - Parameters:
    ///   - text: 时间文案
    ///   - tint: 文字颜色
    /// - Returns: 配置完成的标签视图
    private func makeTitleTimeLabel(text: String, tint: NSColor, updatedAt: Double?) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        if let updatedAt = updatedAt {
            titleTimestamps.setObject(NSNumber(value: updatedAt), forKey: label)
        }
        label.font = NSFont.monospacedDigitSystemFont(ofSize: OverlayScale.f(10.0), weight: .regular)
        label.textColor = tint
        label.alignment = .right
        label.lineBreakMode = .byClipping
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    /// 构建多条标题列表中的单行视图（移除前导端标签；选中行高亮并承载临时提示/转圈，失败行在删除按钮左侧显示刷新重试按钮）
    /// - Parameters:
    ///   - conversationId: 本行对应的会话 ID
    ///   - summaryTitle: 索引摘要中的标题
    ///   - summaryUpdatedAt: 索引摘要中的更新时间（毫秒时间戳）
    ///   - summaryStatus: 索引摘要中的会话状态（用于识别生成中与失败历史行）
    ///   - projectName: 可选的项目目录名（竖向列表以固定宽度胶囊显示在行首标题左侧，超宽时尾部裁剪）
    ///   - isSelected: 是否为当前选中会话
    ///   - isGenerating: 当前选中会话是否正在推理
    ///   - clientKind: 当前会话客户端标识
    ///   - rowHeight: 行高（已缩放）
    ///   - collapseDeleteWhenIdle: 未悬停且无时间时是否折叠删除按钮占位
    /// - Returns: 可点击标题行视图
    private func makeTitleListRowView(
        conversationId: String,
        summaryTitle: String?,
        summaryUpdatedAt: Double?,
        summaryStatus: String? = nil,
        projectName: String? = nil,
        isSelected: Bool,
        isGenerating: Bool,
        clientKind: String,
        rowHeight: CGFloat,
        collapseDeleteWhenIdle: Bool = false
    ) -> ClickableBannerView {
        let isCliSession = (clientKind == "cli")
        let isUnacted = unactedConversationIds.contains(conversationId)
        let rowStack = NSStackView()
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = OverlayScale.s(5)
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        let accentColor = ClientFilterTab.fromClient(clientKind).activeColor
        let indicator = NSView()
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = OverlayScale.s(1)
        indicator.layer?.backgroundColor = isSelected ? accentColor.cgColor : NSColor.clear.cgColor
        indicator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            indicator.widthAnchor.constraint(equalToConstant: OverlayScale.s(2.5)),
            indicator.heightAnchor.constraint(equalToConstant: OverlayScale.s(11)),
        ])
        rowStack.addArrangedSubview(indicator)

        let rawTitle = (summaryTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Next Prompt"

        var canClickRow = true
        let cleanProjectName = projectName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullTooltip = (cleanProjectName.flatMap { $0.isEmpty ? nil : $0 }).map { "\(rawTitle) · \($0)" } ?? rawTitle
        var tooltipText = fullTooltip
        /// 选中行处于加载中时，将转圈图标放入行尾原删除槽位并隐藏删除按钮
        var trailingSpinnerColor: NSColor? = nil
        var hideTimeLabel = false

        /// 在标题最左侧插入固定宽度的项目名 outline 胶囊（不同项目按名称稳定映射不同配色，普通会话保持中性灰，超宽尾部裁剪）
        let appendLeadingProjectBadge: () -> Void = {
            guard let project = cleanProjectName, !project.isEmpty else { return }
            let isGeneralSession = (project == L("overlay.generalSession"))
            let projectBadge = PillBadgeView(
                text: project,
                tint: isGeneralSession ? nil : PillBadgeView.projectBadgeTint(for: project),
                neutral: isGeneralSession,
                outline: !isGeneralSession,
                height: OverlayScale.s(15),
                fontSize: 9.0,
                fontWeight: .medium,
                paddingH: 3.5,
                fixedWidth: OverlayScale.s(48),
                lineBreakMode: .byTruncatingTail
            )
            rowStack.addArrangedSubview(projectBadge)
        }

        if isSelected {
            let bannerInfo = resolveStatusBannerContent(
                isGenerating: isGenerating,
                hasSuggestions: !(currentThread?.suggestions ?? []).isEmpty,
                fallbackTitle: summaryTitle
            )
            if !bannerInfo.showAuthButton && toastMessage == nil {
                appendLeadingProjectBadge()
            }
            if toastMessage != nil,
               let toastItemId = toastTargetItemId,
               let itemIdx = currentThread?.suggestions?.firstIndex(where: { $0.id == toastItemId }) {
                let numberBadge = CircularBadgeView(
                    text: "\(itemIdx + 1)",
                    baseColor: accentColor,
                    index: itemIdx,
                    diameter: OverlayScale.s(14)
                )
                numberBadge.setContentHuggingPriority(.required, for: .horizontal)
                numberBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
                rowStack.addArrangedSubview(numberBadge)
            }

            let label = NSTextField(labelWithString: bannerInfo.text)
            label.font = OverlayScale.font(ofSize: bannerInfo.fontSize, weight: bannerInfo.fontWeight)
            label.textColor = bannerInfo.color
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            label.setContentCompressionResistancePriority(.init(240), for: .horizontal)
            rowStack.addArrangedSubview(label)

            if bannerInfo.showAuthButton {
                hideTimeLabel = true
                let authBtn = NSButton(title: L("overlay.btn.authorize"), target: self, action: #selector(handleOpenAccessibilityGuide))
                authBtn.bezelStyle = .rounded
                authBtn.controlSize = OverlayScale.controlSize()
                authBtn.font = OverlayScale.font(ofSize: 10, weight: .medium)
                authBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
                rowStack.addArrangedSubview(authBtn)
            } else if toastMessage != nil {
                hideTimeLabel = true
            } else if isGenerating {
                trailingSpinnerColor = bannerInfo.color
            }

            let cliTerminalBid = currentThread?.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cliTerminalName = currentThread?.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasCliSourceApp = !cliTerminalBid.isEmpty || !cliTerminalName.isEmpty
            canClickRow = !bannerInfo.showAuthButton && toastMessage == nil && (!isCliSession || hasCliSourceApp || isUnacted)
            // 仅在展示 Toast 或授权按钮时清空提示；无来源终端的 CLI 会话虽不可点击，仍保留完整标题与项目名提示
            if !bannerInfo.showAuthButton && toastMessage == nil {
                tooltipText = fullTooltip
            } else {
                tooltipText = ""
            }
        } else {
            appendLeadingProjectBadge()
            let isRowGenerating = (summaryStatus == "generating")
            let label = NSTextField(labelWithString: rawTitle)
            label.font = OverlayScale.font(ofSize: 11.5, weight: isRowGenerating ? .medium : .regular)
            label.textColor = isRowGenerating ? OverviewTheme.statusGenerating() : OverviewTheme.secondaryText()
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            label.setContentCompressionResistancePriority(.init(240), for: .horizontal)
            rowStack.addArrangedSubview(label)
            if isRowGenerating {
                trailingSpinnerColor = OverviewTheme.statusGenerating()
            }
        }

        // 右侧弹性留白 + 时间与行尾槽位（加载中时间位于转圈左侧；常态时间与删除按钮原地切换避免文字跳动）
        let rightSpacer = NSView()
        rightSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        rightSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        rowStack.addArrangedSubview(rightSpacer)

        let effectiveUpdatedAt = isSelected ? (currentThread?.updatedAt ?? summaryUpdatedAt) : summaryUpdatedAt
        let timeText = hideTimeLabel ? nil : formatTitleTimestamp(effectiveUpdatedAt)
        let timeTint: NSColor = (trailingSpinnerColor != nil)
            ? NSColor.systemOrange.withAlphaComponent(0.85)
            : OverviewTheme.secondaryText().withAlphaComponent(0.75)

        let deleteBtnSize = OverlayScale.s(16)
        var deleteBtnRef: HoverIconButton? = nil
        var swapTimeViewRef: NSView? = nil

        let isErrorRow: Bool
        if isSelected {
            isErrorRow = !isGenerating && currentThread?.status == "error" && !hideTimeLabel
        } else {
            isErrorRow = (summaryStatus == "error")
        }

        if let spinnerColor = trailingSpinnerColor {
            if let timeText = timeText {
                let timeLabel = makeTitleTimeLabel(text: timeText, tint: timeTint, updatedAt: effectiveUpdatedAt)
                rowStack.addArrangedSubview(timeLabel)
            }

            let spinnerSlot = NSView()
            spinnerSlot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                spinnerSlot.widthAnchor.constraint(equalToConstant: deleteBtnSize),
                spinnerSlot.heightAnchor.constraint(equalToConstant: deleteBtnSize),
            ])
            spinnerSlot.setContentHuggingPriority(.required, for: .horizontal)
            spinnerSlot.setContentCompressionResistancePriority(.required, for: .horizontal)

            let spinner = GeneratingSpinnerView(
                size: OverlayScale.s(11),
                color: spinnerColor,
                lineWidth: OverlayScale.s(1.6)
            )
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinnerSlot.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: spinnerSlot.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: spinnerSlot.centerYAnchor),
            ])
            rowStack.addArrangedSubview(spinnerSlot)
        } else {
            if isErrorRow {
                let retryBtn = HoverIconButton(
                    symbolName: "arrow.clockwise",
                    tooltip: L("overlay.tip.refreshPredict"),
                    tint: NSColor.systemRed.withAlphaComponent(0.88),
                    width: deleteBtnSize,
                    height: deleteBtnSize,
                    symbolPointSize: OverlayScale.f(10.0)
                )
                retryBtn.identifier = NSUserInterfaceItemIdentifier(conversationId)
                retryBtn.target = self
                retryBtn.action = #selector(handleRegenerateHistoryTap(_:))
                retryBtn.setContentHuggingPriority(.required, for: .horizontal)
                retryBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
                rowStack.addArrangedSubview(retryBtn)
            }

            let deleteBtnNormalTint = NSColor(name: nil) { appearance in
                OverviewTheme.secondaryText(appearance).withAlphaComponent(0.72)
            }
            let deleteBtn = HoverIconButton(
                image: HoverIconButton.makeTrashIconImage(size: OverlayScale.s(10.4)),
                tooltip: L("overlay.tip.deleteHistory"),
                tint: deleteBtnNormalTint,
                width: deleteBtnSize,
                height: deleteBtnSize
            )
            deleteBtn.layer?.cornerRadius = deleteBtnSize / 2.0
            deleteBtn.layer?.cornerCurve = .circular
            deleteBtn.normalBackgroundColor = nil
            deleteBtn.hoverBackgroundColor = HoverIconButton.destructiveHoverBackgroundColor
            deleteBtn.normalTintColor = deleteBtnNormalTint
            deleteBtn.hoverTintColor = .white
            deleteBtn.identifier = NSUserInterfaceItemIdentifier(conversationId)
            deleteBtn.target = self
            deleteBtn.action = #selector(handleDeleteSingleHistoryTap(_:))
            deleteBtn.setContentHuggingPriority(.required, for: .horizontal)
            deleteBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
            deleteBtn.isHidden = true
            deleteBtnRef = deleteBtn

            if let timeText = timeText {
                // 使用共享行尾容器叠放时间（含未操作圆点）与删除按钮：常态显示时间与圆点、悬停原地切换为删除按钮，标题不左右跳动
                let timeLabel = makeTitleTimeLabel(text: timeText, tint: timeTint, updatedAt: effectiveUpdatedAt)
                timeLabel.translatesAutoresizingMaskIntoConstraints = false

                let timeDisplayView: NSView
                if isUnacted {
                    let dotSize = OverlayScale.s(6.0)
                    let unactedDot = NSView()
                    unactedDot.translatesAutoresizingMaskIntoConstraints = false
                    unactedDot.wantsLayer = true
                    unactedDot.layer?.cornerRadius = dotSize / 2.0
                    unactedDot.layer?.backgroundColor = NSColor(
                        srgbRed: 239.0 / 255.0,
                        green: 68.0 / 255.0,
                        blue: 68.0 / 255.0,
                        alpha: 1.0
                    ).cgColor
                    unactedDot.setContentHuggingPriority(.required, for: .horizontal)
                    unactedDot.setContentCompressionResistancePriority(.required, for: .horizontal)
                    NSLayoutConstraint.activate([
                        unactedDot.widthAnchor.constraint(equalToConstant: dotSize),
                        unactedDot.heightAnchor.constraint(equalToConstant: dotSize),
                    ])

                    let timeStack = NSStackView(views: [timeLabel, unactedDot])
                    timeStack.orientation = .horizontal
                    timeStack.alignment = .centerY
                    timeStack.spacing = OverlayScale.s(4.0)
                    timeStack.translatesAutoresizingMaskIntoConstraints = false
                    timeStack.setContentHuggingPriority(.required, for: .horizontal)
                    timeStack.setContentCompressionResistancePriority(.required, for: .horizontal)
                    timeDisplayView = timeStack
                } else {
                    timeDisplayView = timeLabel
                }
                swapTimeViewRef = timeDisplayView

                let trailingSlot = NSView()
                trailingSlot.translatesAutoresizingMaskIntoConstraints = false
                trailingSlot.setContentHuggingPriority(.required, for: .horizontal)
                trailingSlot.setContentCompressionResistancePriority(.required, for: .horizontal)
                trailingSlot.addSubview(timeDisplayView)
                trailingSlot.addSubview(deleteBtn)
                NSLayoutConstraint.activate([
                    trailingSlot.heightAnchor.constraint(equalToConstant: deleteBtnSize),
                    trailingSlot.widthAnchor.constraint(greaterThanOrEqualToConstant: deleteBtnSize),
                    timeDisplayView.leadingAnchor.constraint(greaterThanOrEqualTo: trailingSlot.leadingAnchor),
                    timeDisplayView.trailingAnchor.constraint(equalTo: trailingSlot.trailingAnchor),
                    timeDisplayView.centerYAnchor.constraint(equalTo: trailingSlot.centerYAnchor),
                    deleteBtn.trailingAnchor.constraint(equalTo: trailingSlot.trailingAnchor),
                    deleteBtn.centerYAnchor.constraint(equalTo: trailingSlot.centerYAnchor),
                ])
                rowStack.addArrangedSubview(trailingSlot)
            } else if collapseDeleteWhenIdle {
                // 横向模式无时间时直接加入 rowStack，isHidden = true 时由 NSStackView 自动折叠宽度和间距
                rowStack.addArrangedSubview(deleteBtn)
            } else {
                // 竖向模式无时间时使用固定宽高槽位承载，避免悬停时多行文字左右跳动
                let deleteSlot = NSView()
                deleteSlot.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    deleteSlot.widthAnchor.constraint(equalToConstant: deleteBtnSize),
                    deleteSlot.heightAnchor.constraint(equalToConstant: deleteBtnSize),
                ])
                deleteSlot.setContentHuggingPriority(.required, for: .horizontal)
                deleteSlot.setContentCompressionResistancePriority(.required, for: .horizontal)
                deleteSlot.addSubview(deleteBtn)
                NSLayoutConstraint.activate([
                    deleteBtn.centerXAnchor.constraint(equalTo: deleteSlot.centerXAnchor),
                    deleteBtn.centerYAnchor.constraint(equalTo: deleteSlot.centerYAnchor),
                ])
                rowStack.addArrangedSubview(deleteSlot)
            }
        }

        let rowWrap = ClickableBannerView(frame: .zero)
        rowWrap.translatesAutoresizingMaskIntoConstraints = false
        rowWrap.layer?.cornerRadius = OverlayScale.s(5)
        if isSelected {
            rowWrap.defaultBackgroundColor = NSColor(name: nil) { appearance in
                let isDark = OverviewTheme.isDark(appearance)
                return accentColor.withAlphaComponent(isDark ? 0.14 : 0.10)
            }
        }
        rowWrap.isInteractive = canClickRow
        rowWrap.hoverTooltipText = tooltipText
        rowWrap.hoverTooltipMaxWidth = OverlayScale.s(360)
        if let deleteBtn = deleteBtnRef {
            rowWrap.onHoverChanged = { [weak deleteBtn, weak swapTimeViewRef] hovering in
                guard let btn = deleteBtn else { return }
                let showDelete = hovering || ConfirmBubblePresenter.shared.isVisible(for: btn)
                btn.isHidden = !showDelete
                swapTimeViewRef?.isHidden = showDelete
            }
        }
        rowWrap.onClick = { [weak self] in
            self?.handleSelectHistoryConversation(conversationId)
        }
        rowWrap.addSubview(rowStack)
        let padH = OverlayScale.s(4)
        NSLayoutConstraint.activate([
            rowWrap.heightAnchor.constraint(equalToConstant: rowHeight),
            rowStack.centerYAnchor.constraint(equalTo: rowWrap.centerYAnchor),
            rowStack.leadingAnchor.constraint(equalTo: rowWrap.leadingAnchor, constant: padH),
            rowStack.trailingAnchor.constraint(equalTo: rowWrap.trailingAnchor, constant: -padH),
        ])
        return rowWrap
    }

    /// 构建可点击的会话标题/状态提示栏（横向顶栏居中与空态竖向共用，已移除前导端标签）
    /// - Parameters:
    ///   - isGenerating: 当前会话是否正在生成预测
    ///   - clientKind: 当前会话客户端标识（desktop / cli / ide）
    /// - Returns: 配置完成的横条视图；无会话且无动态提示时返回 nil
    private func makeStatusBannerView(isGenerating: Bool, clientKind: String) -> ClickableBannerView? {
        let isCliSession = (clientKind == "cli")
        let hasBannerToast = !(toastMessage ?? "").isEmpty
        let shouldHideEmptyBanner = (currentThread == nil) && !hasBannerToast && !isGenerating && autoPredictEnabled
        guard !shouldHideEmptyBanner else { return nil }

        let statusBannerRow = NSStackView()
        statusBannerRow.orientation = .horizontal
        statusBannerRow.alignment = .centerY
        statusBannerRow.spacing = OverlayScale.s(6)
        statusBannerRow.translatesAutoresizingMaskIntoConstraints = false

        let bannerInfo = resolveStatusBannerContent(isGenerating: isGenerating, hasSuggestions: !(currentThread?.suggestions ?? []).isEmpty)
        if toastMessage != nil,
           let toastItemId = toastTargetItemId,
           let itemIdx = currentThread?.suggestions?.firstIndex(where: { $0.id == toastItemId }) {
            let badgeTab = ClientFilterTab.fromClient(clientKind)
            let numberBadge = CircularBadgeView(
                text: "\(itemIdx + 1)",
                baseColor: badgeTab.activeColor,
                index: itemIdx,
                diameter: OverlayScale.s(15)
            )
            numberBadge.setContentHuggingPriority(.required, for: .horizontal)
            numberBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
            statusBannerRow.addArrangedSubview(numberBadge)
        }
        let statusBannerLabel = NSTextField(labelWithString: bannerInfo.text)
        statusBannerLabel.font = NSFont.systemFont(ofSize: OverlayScale.f(bannerInfo.fontSize), weight: bannerInfo.fontWeight)
        statusBannerLabel.textColor = bannerInfo.color
        statusBannerLabel.lineBreakMode = .byTruncatingTail
        statusBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusBannerRow.addArrangedSubview(statusBannerLabel)

        if bannerInfo.showAuthButton {
            let spacerBanner = NSView()
            spacerBanner.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let authBtn = NSButton(title: L("overlay.btn.authorize"), target: self, action: #selector(handleOpenAccessibilityGuide))
            authBtn.bezelStyle = .rounded
            authBtn.controlSize = OverlayScale.controlSize()
            authBtn.font = OverlayScale.font(ofSize: 10, weight: .medium)
            authBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
            statusBannerRow.addArrangedSubview(spacerBanner)
            statusBannerRow.addArrangedSubview(authBtn)
        } else if toastMessage == nil {
            let isBannerError = !isGenerating && currentThread?.status == "error"
            let bannerTimeText = formatTitleTimestamp(currentThread?.updatedAt)
            if isGenerating || isBannerError || bannerTimeText != nil {
                let spacerBanner = NSView()
                spacerBanner.setContentHuggingPriority(.init(1), for: .horizontal)
                spacerBanner.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                statusBannerRow.addArrangedSubview(spacerBanner)
            }
            if isBannerError {
                let retrySize = OverlayScale.s(16)
                let retryBtn = HoverIconButton(
                    symbolName: "arrow.clockwise",
                    tooltip: L("overlay.tip.refreshPredict"),
                    tint: NSColor.systemRed.withAlphaComponent(0.88),
                    width: retrySize,
                    height: retrySize,
                    symbolPointSize: OverlayScale.f(10.0)
                )
                retryBtn.target = self
                retryBtn.action = #selector(handleRegenerateTap)
                retryBtn.setContentHuggingPriority(.required, for: .horizontal)
                retryBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
                statusBannerRow.addArrangedSubview(retryBtn)
            }
            if let timeText = bannerTimeText {
                let timeTint = isGenerating
                    ? NSColor.systemOrange.withAlphaComponent(0.85)
                    : OverviewTheme.secondaryText().withAlphaComponent(0.75)
                statusBannerRow.addArrangedSubview(makeTitleTimeLabel(text: timeText, tint: timeTint, updatedAt: currentThread?.updatedAt))
            }
            if isGenerating {
                let spinner = GeneratingSpinnerView(size: OverlayScale.s(12), color: bannerInfo.color, lineWidth: OverlayScale.s(1.6))
                spinner.setContentHuggingPriority(.required, for: .horizontal)
                spinner.setContentCompressionResistancePriority(.required, for: .horizontal)
                statusBannerRow.addArrangedSubview(spinner)
            }
        }

        let cliTerminalBid = currentThread?.sourceAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cliTerminalName = currentThread?.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCliSourceApp = !cliTerminalBid.isEmpty || !cliTerminalName.isEmpty
        let canFocusBanner = !bannerInfo.showAuthButton && toastMessage == nil && (!isCliSession || hasCliSourceApp)
        let focusTooltip: String
        let isIdeSession = (clientKind == "ide") || (activeClientTab == .ide && !isCliSession)
        if !canFocusBanner {
            focusTooltip = ""
        } else if isCliSession {
            let termName = cliTerminalName.isEmpty ? L("overlay.tip.sourceTerminal") : cliTerminalName
            focusTooltip = L("overlay.tip.focusTerminal", ["name": termName])
        } else if isIdeSession {
            focusTooltip = L("overlay.tip.focusIde")
        } else {
            focusTooltip = L("overlay.tip.focusDesktop")
        }

        let statusBannerWrap = ClickableBannerView(frame: .zero)
        statusBannerWrap.translatesAutoresizingMaskIntoConstraints = false
        statusBannerWrap.isInteractive = canFocusBanner
        statusBannerWrap.hoverTooltipText = focusTooltip
        statusBannerWrap.onClick = { [weak self] in
            self?.performFocusAntigravity()
        }
        statusBannerWrap.addSubview(statusBannerRow)
        let bannerPad = OverlayScale.s(4)
        NSLayoutConstraint.activate([
            statusBannerWrap.heightAnchor.constraint(equalToConstant: OverlayScale.s(20)),
            statusBannerRow.centerYAnchor.constraint(equalTo: statusBannerWrap.centerYAnchor),
            statusBannerRow.leadingAnchor.constraint(equalTo: statusBannerWrap.leadingAnchor, constant: bannerPad),
            statusBannerRow.trailingAnchor.constraint(equalTo: statusBannerWrap.trailingAnchor, constant: -bannerPad),
        ])
        return statusBannerWrap
    }

    /// 汇总常驻标题/状态提示栏的文案、字号、字重、颜色与权限按钮显示状态（默认显示完整会话标题，预测中保持原标题并切换为橙色加粗）
    /// - Parameters:
    ///   - isGenerating: 当前展示会话是否正在生成预测
    ///   - hasSuggestions: 当前展示会话是否存在可展示的建议列表
    ///   - fallbackTitle: 历史摘要回退标题（当 currentThread.title 暂为空时兜底）
    /// - Returns: 提示栏展示配置
    func resolveStatusBannerContent(
        isGenerating: Bool,
        hasSuggestions: Bool,
        fallbackTitle: String? = nil
    ) -> (text: String, color: NSColor, fontSize: CGFloat, fontWeight: NSFont.Weight, showAuthButton: Bool) {
        let displayTitle: String
        if let t = currentThread?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            displayTitle = t
        } else if let fb = fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            displayTitle = fb
        } else {
            displayTitle = "Next Prompt"
        }

        if let msg = toastMessage, !msg.isEmpty {
            return (
                text: msg,
                color: toastShowPermissionAction ? NSColor.systemOrange : NSColor.systemGreen,
                fontSize: 11.5,
                fontWeight: .medium,
                showAuthButton: toastShowPermissionAction
            )
        }
        if isGenerating {
            return (
                text: displayTitle,
                color: NSColor.systemOrange,
                fontSize: 12.0,
                fontWeight: .bold,
                showAuthButton: false
            )
        }
        if currentThread?.status == "error" {
            return (
                text: L("overlay.status.predictFailed", ["error": currentThread?.error ?? L("common.unknownError")]),
                color: NSColor.systemRed,
                fontSize: 11.5,
                fontWeight: .medium,
                showAuthButton: false
            )
        }
        if !autoPredictEnabled {
            return (
                text: L("overlay.status.pausedWithTitle", ["title": displayTitle]),
                color: NSColor.systemOrange,
                fontSize: 12.0,
                fontWeight: .medium,
                showAuthButton: false
            )
        }
        // 默认状态直接展示当前会话完整标题
        _ = hasSuggestions
        return (
            text: displayTitle,
            color: OverviewTheme.headerTitle(),
            fontSize: 12.0,
            fontWeight: .medium,
            showAuthButton: false
        )
    }
}
