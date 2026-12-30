import Cocoa
import CoreText
import QuartzCore

/// 空状态纯矢量线框图标视图（空收件箱托盘 + 柔和星芒），随亮暗主题自动重绘
final class EmptyStateIconView: NSView {
    /// 初始化空状态图标视图
    /// - Parameter size: 图标正方形尺寸（pt）
    init(size: CGFloat = 44) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 系统亮暗主题变化时自动重绘图标颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 按 44×44 矢量网格等比绘制简洁克制的空收件箱托盘与微弱星芒
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        let scale = min(bounds.width, bounds.height) / 44.0
        ctx.saveGState()
        // 翻转 Y 轴以匹配 SVG 标准坐标系（0..44，原点在左上角）
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: scale, y: -scale)

        let strokeColor = OverviewTheme.secondaryText(effectiveAppearance).withAlphaComponent(0.55)
        let accentColor = OverviewTheme.secondaryText(effectiveAppearance).withAlphaComponent(0.32)

        // 去除圆底后垂直补偿居中（原图形纵向范围 7.5..32.0，中心 19.75 -> 22.0）
        ctx.translateBy(x: 0, y: 2.25)

        // 1. 空收件箱主体轮廓（SVG 风格 1.6pt 圆角线框，无背景圆盘）
        let tray = CGMutablePath()
        tray.move(to: CGPoint(x: 11.5, y: 24))
        tray.addLine(to: CGPoint(x: 14.5, y: 15))
        tray.addQuadCurve(to: CGPoint(x: 16.4, y: 13.5), control: CGPoint(x: 15.0, y: 13.5))
        tray.addLine(to: CGPoint(x: 27.6, y: 13.5))
        tray.addQuadCurve(to: CGPoint(x: 29.5, y: 15), control: CGPoint(x: 29.0, y: 13.5))
        tray.addLine(to: CGPoint(x: 32.5, y: 24))
        tray.addLine(to: CGPoint(x: 32.5, y: 29.5))
        tray.addQuadCurve(to: CGPoint(x: 30.0, y: 32.0), control: CGPoint(x: 32.5, y: 32.0))
        tray.addLine(to: CGPoint(x: 14.0, y: 32.0))
        tray.addQuadCurve(to: CGPoint(x: 11.5, y: 29.5), control: CGPoint(x: 11.5, y: 32.0))
        tray.closeSubpath()

        // 2. 收件箱前口凹槽折线
        tray.move(to: CGPoint(x: 11.5, y: 24))
        tray.addLine(to: CGPoint(x: 17.5, y: 24))
        tray.addLine(to: CGPoint(x: 19.0, y: 26.8))
        tray.addLine(to: CGPoint(x: 25.0, y: 26.8))
        tray.addLine(to: CGPoint(x: 26.5, y: 24))
        tray.addLine(to: CGPoint(x: 32.5, y: 24))

        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(tray)
        ctx.strokePath()

        // 3. 顶部微弱十字星芒点缀
        let spark = CGMutablePath()
        spark.move(to: CGPoint(x: 22, y: 7.5))
        spark.addLine(to: CGPoint(x: 22, y: 10.5))
        spark.move(to: CGPoint(x: 20.5, y: 9.0))
        spark.addLine(to: CGPoint(x: 23.5, y: 9.0))
        ctx.setStrokeColor(accentColor.cgColor)
        ctx.setLineWidth(1.3)
        ctx.addPath(spark)
        ctx.strokePath()

        ctx.restoreGState()
    }
}

/// 分段式胶囊 Tab 按钮：支持非激活悬浮窗首次点击直响、悬停微亮与手型光标
private final class ClientTabItemView: NSView {
    private let tab: ClientFilterTab
    private let titleLabel: NSTextField
    private let countBadge: NSView
    private let countLabel: NSTextField
    private let updateDot: NSView
    private let clearBtn: HoverIconButton
    private let isSelected: Bool
    private let hasItems: Bool
    private let hasUpdate: Bool
    private let onSelect: (ClientFilterTab) -> Void
    private let onClear: ((ClientFilterTab, NSView) -> Void)?
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    private var isClearHovered: Bool = false

    /// 初始化单个客户端 Tab 胶囊按钮
    /// - Parameters:
    ///   - tab: 对应客户端 Tab
    ///   - count: 该客户端当前会话数
    ///   - isSelected: 是否处于选中态
    ///   - hasUpdate: 是否有尚未查看的新更新（显示珊瑚红圆点提示）
    ///   - onSelect: 点击切换回调
    ///   - onClear: 点击右侧悬停删除按钮清空该 Tab 历史的回调
    init(
        tab: ClientFilterTab,
        count: Int,
        isSelected: Bool,
        hasUpdate: Bool = false,
        onSelect: @escaping (ClientFilterTab) -> Void,
        onClear: ((ClientFilterTab, NSView) -> Void)? = nil
    ) {
        self.tab = tab
        self.isSelected = isSelected
        self.hasItems = count > 0
        self.hasUpdate = hasUpdate
        self.onSelect = onSelect
        self.onClear = onClear
        self.titleLabel = NSTextField(labelWithString: tab.label)
        self.countBadge = NSView()
        self.countLabel = NSTextField(labelWithString: "\(count)")
        self.updateDot = NSView()

        let clearTip: String
        if isSelected {
            clearTip = ShortcutBinding.tooltip(
                L("overlay.tip.clear"),
                shortcut: OverlayShortcutConfig.current.display(for: .clearHistory)
            )
        } else {
            clearTip = L("overlay.tip.clear")
        }
        let clearBtnSize = OverlayScale.s(15.5)
        self.clearBtn = HoverIconButton(
            image: HoverIconButton.makeTrashIconImage(size: OverlayScale.s(10.0)),
            tooltip: clearTip,
            tint: .white,
            width: clearBtnSize,
            height: clearBtnSize
        )
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(10)
        self.layer?.cornerCurve = .circular

        titleLabel.font = OverlayScale.font(ofSize: 10.5, weight: isSelected ? .semibold : .medium)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        // 白色圆形数字徽章（单位数呈正圆，两位数自适应横向延展为胶囊）
        let badgeHeight = OverlayScale.s(11.5)
        let badgePadH = OverlayScale.s(2.5)
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        countBadge.wantsLayer = true
        countBadge.layer?.cornerRadius = badgeHeight / 2.0
        countBadge.layer?.cornerCurve = .circular

        countLabel.font = OverlayScale.monoDigitFont(ofSize: 8.0, weight: .semibold)
        countLabel.alignment = .center
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countBadge.addSubview(countLabel)

        NSLayoutConstraint.activate([
            countBadge.heightAnchor.constraint(equalToConstant: badgeHeight),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: badgeHeight),
            countLabel.centerXAnchor.constraint(equalTo: countBadge.centerXAnchor),
            countLabel.centerYAnchor.constraint(equalTo: countBadge.centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: countBadge.leadingAnchor, constant: badgePadH),
            countLabel.trailingAnchor.constraint(lessThanOrEqualTo: countBadge.trailingAnchor, constant: -badgePadH),
        ])

        // 新更新圆点提示（基准 8pt 实心珊瑚红，随缩放等比调整）
        let dotSize = OverlayScale.s(8)
        updateDot.translatesAutoresizingMaskIntoConstraints = false
        updateDot.wantsLayer = true
        updateDot.layer?.cornerRadius = dotSize / 2.0
        updateDot.layer?.backgroundColor = NSColor(srgbRed: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0).cgColor
        updateDot.isHidden = !hasUpdate
        NSLayoutConstraint.activate([
            updateDot.widthAnchor.constraint(equalToConstant: dotSize),
            updateDot.heightAnchor.constraint(equalToConstant: dotSize),
        ])

        let rowViews: [NSView] = hasUpdate ? [updateDot, titleLabel, countBadge] : [titleLabel, countBadge]
        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OverlayScale.s(3.5)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        // 胶囊右侧内嵌删除按钮（仅鼠标 hover 且该 Tab 有历史记录时显示；红色正圆背景 + 纯白图标）
        // 使用 alphaValue 显隐并由父级胶囊统一驱动悬停态，避免初始 isHidden = true 导致 NSTrackingArea 失效
        clearBtn.layer?.cornerRadius = clearBtnSize / 2.0
        clearBtn.layer?.cornerCurve = .circular
        clearBtn.useExternalHover = true
        clearBtn.alphaValue = 0
        clearBtn.target = self
        clearBtn.action = #selector(handleClearTap)
        addSubview(clearBtn)

        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OverlayScale.s(4)),
        ])
        updateColors()
    }

    /// 触发该 Tab 的清空历史确认回调（不触发 Tab 切换）
    @objc private func handleClearTap() {
        guard hasItems else { return }
        onClear?(tab, clearBtn)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 允许非激活悬浮窗首次点击直接切换 Tab
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 放行右侧可见删除按钮的点击命中，其余区域统一接管以保证点击任意位置都能切换 Tab
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if isHovered && hasItems && onClear != nil && (hit === clearBtn || hit.isDescendant(of: clearBtn)) {
            return clearBtn
        }
        return self
    }

    /// 悬停时切换为手型光标
    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    /// 更新悬停追踪区域（包含 mouseMoved 以实时感知指针在胶囊与右侧删除按钮之间的移动）
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    /// 鼠标移入时轻亮未选中项底色、按需显示右侧删除按钮，并根据当前指针落点同步图标变红与提示文案
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        let canShowClear = hasItems && onClear != nil
        clearBtn.alphaValue = canShowClear ? 1.0 : 0.0
        updateColors()
        syncPointerHoverState(with: event, forceRefreshTooltip: true)
    }

    /// 鼠标在胶囊内移动时精确切换右侧垃圾桶图标标红态与对应悬浮提示
    override func mouseMoved(with event: NSEvent) {
        guard isHovered else { return }
        syncPointerHoverState(with: event, forceRefreshTooltip: false)
    }

    /// 鼠标移出时恢复底色、隐藏右侧删除按钮并收起气泡提示
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isClearHovered = false
        clearBtn.setExternalHover(false)
        clearBtn.alphaValue = 0.0
        updateColors()
        FloatingTooltipPresenter.shared.hide(for: self)
        FloatingTooltipPresenter.shared.hide(for: clearBtn)
    }

    /// 根据指针相对本视图的实时坐标，同步右侧垃圾桶按钮的变红悬停态与气泡提示
    /// - Parameters:
    ///   - event: 鼠标进入或移动事件
    ///   - forceRefreshTooltip: 是否无条件刷新气泡提示（首次移入胶囊时传 true）
    private func syncPointerHoverState(with event: NSEvent, forceRefreshTooltip: Bool) {
        let canShowClear = hasItems && onClear != nil
        let localPt = convert(event.locationInWindow, from: nil)
        let hitClear = canShowClear && clearBtn.frame.insetBy(dx: -2, dy: -2).contains(localPt)
        guard forceRefreshTooltip || hitClear != isClearHovered else { return }

        isClearHovered = hitClear
        clearBtn.setExternalHover(hitClear)
        if hitClear {
            FloatingTooltipPresenter.shared.hide(for: self)
            if !clearBtn.hoverTooltipText.isEmpty {
                FloatingTooltipPresenter.shared.scheduleShow(text: clearBtn.hoverTooltipText, anchor: clearBtn)
            }
        } else {
            FloatingTooltipPresenter.shared.hide(for: clearBtn)
            let key = ShortcutActionKey.forClientTab(tab)
            let tip = ShortcutBinding.tooltip(tab.label, shortcut: OverlayShortcutConfig.current.display(for: key))
            FloatingTooltipPresenter.shared.scheduleShow(text: tip, anchor: self)
        }
    }

    /// 左键点击立即切换至当前 Tab
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        onSelect(tab)
    }

    /// 系统亮暗主题变化时刷新颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    /// 刷新选中/悬停/空态配色（选中态背景由 ClientTabBarView 的滑动胶囊统一承载）
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = OverviewTheme.isDark(effectiveAppearance)
            if isSelected {
                layer?.backgroundColor = NSColor.clear.cgColor
                titleLabel.textColor = .white
                countBadge.layer?.backgroundColor = NSColor.white.cgColor
                countBadge.layer?.borderWidth = 0
                countLabel.textColor = tab.activeColor
                updateDot.layer?.borderWidth = 1.0
                updateDot.layer?.borderColor = NSColor.white.withAlphaComponent(0.92).cgColor
                clearBtn.normalBackgroundColor = nil
                clearBtn.hoverBackgroundColor = HoverIconButton.destructiveHoverBackgroundColor
                clearBtn.layer?.borderWidth = 0
                clearBtn.normalTintColor = NSColor.white.withAlphaComponent(0.92)
                clearBtn.hoverTintColor = .white
                alphaValue = 1.0
            } else {
                layer?.backgroundColor = isHovered
                    ? OverviewTheme.itemHoverBg(effectiveAppearance).cgColor
                    : NSColor.clear.cgColor
                let secondary = OverviewTheme.secondaryText(effectiveAppearance)
                titleLabel.textColor = isHovered ? OverviewTheme.primaryText(effectiveAppearance) : secondary
                // 无论明暗主题，数字徽章均采用白色圆形底，内部文字固定使用深灰墨色确保对比度
                countBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(
                    hasItems ? (dark ? 0.92 : 1.0) : (dark ? 0.72 : 0.85)
                ).cgColor
                countBadge.layer?.borderWidth = dark ? 0 : 0.5
                countBadge.layer?.borderColor = NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.10).cgColor
                if hasItems {
                    countLabel.textColor = isHovered
                        ? NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 1.0)
                        : NSColor(srgbRed: 51.0 / 255.0, green: 65.0 / 255.0, blue: 85.0 / 255.0, alpha: 1.0)
                } else {
                    countLabel.textColor = NSColor(srgbRed: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0)
                }
                updateDot.layer?.borderWidth = 0
                clearBtn.normalBackgroundColor = nil
                clearBtn.hoverBackgroundColor = HoverIconButton.destructiveHoverBackgroundColor
                clearBtn.layer?.borderWidth = 0
                clearBtn.normalTintColor = secondary
                clearBtn.hoverTintColor = .white
                alphaValue = (hasItems || isHovered || hasUpdate) ? 1.0 : 0.65
            }
        }
    }
}

/// 标题上方的三端（APP / CLI / IDE）分段式胶囊 Tab 切换条（支持横向/竖向排列与滑动变色胶囊过渡动画）
final class ClientTabBarView: NSView {
    /// 竖向模式下的固定宽度（基准 84pt，预留右侧悬停删除图标空间并随 overlayScale 等比缩放）
    static var verticalWidth: CGFloat { OverlayScale.s(84) }

    private let activeTab: ClientFilterTab
    private let orientation: NSUserInterfaceLayoutOrientation
    private var pendingPreviousTab: ClientFilterTab?
    private let stack = NSStackView()
    private let indicatorView = NSView()
    private var itemViews: [ClientFilterTab: ClientTabItemView] = [:]
    private var hasPlacedIndicator: Bool = false
    private var isAnimatingIndicator: Bool = false

    /// 初始化分段胶囊切换条
    /// - Parameters:
    ///   - tabs: 需要显示的已启用端列表（默认三端全显；仅开启两项时自动两等分排布）
    ///   - activeTab: 当前选中 Tab
    ///   - previousTab: 上一次选中的 Tab（与 activeTab 不同且位于 tabs 内时自动播放滑块过渡动画）
    ///   - counts: 各 Tab 会话数量映射
    ///   - unreadTabs: 有新更新待查看的 Tab 集合
    ///   - orientation: 排列方向（默认 .horizontal；横向悬浮窗传 .vertical）
    ///   - onSelect: 切换回调
    ///   - onClear: 点击胶囊右侧悬停删除按钮清空指定 Tab 历史的回调
    init(
        tabs: [ClientFilterTab] = ClientFilterTab.allCases,
        activeTab: ClientFilterTab,
        previousTab: ClientFilterTab? = nil,
        counts: [ClientFilterTab: Int],
        unreadTabs: Set<ClientFilterTab> = [],
        orientation: NSUserInterfaceLayoutOrientation = .horizontal,
        onSelect: @escaping (ClientFilterTab) -> Void,
        onClear: ((ClientFilterTab, NSView) -> Void)? = nil
    ) {
        let effectiveTabs = tabs.isEmpty ? ClientFilterTab.allCases : tabs
        let resolvedActive = effectiveTabs.contains(activeTab) ? activeTab : effectiveTabs[0]
        self.activeTab = resolvedActive
        self.orientation = orientation
        if let prev = previousTab, prev != resolvedActive, effectiveTabs.contains(prev) {
            self.pendingPreviousTab = prev
        } else {
            self.pendingPreviousTab = nil
        }
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        let barHeight: CGFloat = OverlayScale.s(24)
        let pad: CGFloat = OverlayScale.s(2)
        self.layer?.cornerRadius = (orientation == .vertical) ? OverlayScale.s(12) : (barHeight / 2)
        self.layer?.cornerCurve = (orientation == .vertical) ? .continuous : .circular
        self.layer?.borderWidth = 1

        // 滑动胶囊底层视图（先于 stack 添加，确保永远位于文字之下）
        indicatorView.wantsLayer = true
        indicatorView.layer?.cornerRadius = OverlayScale.s(10)
        indicatorView.layer?.cornerCurve = (orientation == .vertical) ? .continuous : .circular
        indicatorView.layer?.backgroundColor = (self.pendingPreviousTab ?? resolvedActive).activeColor.cgColor
        addSubview(indicatorView)

        stack.orientation = orientation
        stack.distribution = .fillEqually
        stack.alignment = (orientation == .vertical) ? .centerX : .centerY
        stack.spacing = pad
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for tab in effectiveTabs {
            let item = ClientTabItemView(
                tab: tab,
                count: counts[tab] ?? 0,
                isSelected: tab == resolvedActive,
                hasUpdate: unreadTabs.contains(tab),
                onSelect: onSelect,
                onClear: onClear
            )
            itemViews[tab] = item
            stack.addArrangedSubview(item)
            if orientation == .vertical {
                item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            } else {
                item.heightAnchor.constraint(equalToConstant: OverlayScale.s(20)).isActive = true
            }
        }

        if orientation == .vertical {
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: Self.verticalWidth),
                stack.topAnchor.constraint(equalTo: topAnchor, constant: pad),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            ])
        } else {
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: barHeight),
                stack.topAnchor.constraint(equalTo: topAnchor, constant: pad),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            ])
        }
        updateContainerColors()
    }

    /// 返回指定 Tab 对应的胶囊锚点视图（供全局快捷键清空当前 Tab 时定位二次确认气泡）
    /// - Parameter tab: 目标客户端 Tab
    /// - Returns: 对应胶囊视图，未找到时返回 nil
    func anchorView(for tab: ClientFilterTab) -> NSView? {
        itemViews[tab]
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 布局更新时定位滑动胶囊，并在首次跨 Tab 渲染时触发平滑位移动画与底色渐变
    override func layout() {
        super.layout()
        stack.layoutSubtreeIfNeeded()
        updateIndicatorPosition()
    }

    /// 系统亮暗模式切换时刷新外槽底色与细描边
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateContainerColors()
    }

    /// 根据当前与上一次 Tab 的实际槽位矩形定位或播放胶囊滑动动画
    private func updateIndicatorPosition() {
        guard !isAnimatingIndicator else { return }
        guard bounds.width > 0, let targetItem = itemViews[activeTab] else { return }
        let targetFrame = stack.convert(targetItem.frame, to: self)
        guard targetFrame.width > 0, targetFrame.height > 0 else { return }

        if !hasPlacedIndicator, let fromTab = pendingPreviousTab, let fromItem = itemViews[fromTab] {
            let fromFrame = stack.convert(fromItem.frame, to: self)
            pendingPreviousTab = nil
            hasPlacedIndicator = true
            isAnimatingIndicator = true

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            indicatorView.frame = fromFrame
            indicatorView.layer?.backgroundColor = fromTab.activeColor.cgColor
            CATransaction.commit()

            // 先提交起始帧，再在下一个 RunLoop 周期启动水滴拉伸关键帧动画，保证起点生效不跳帧
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let indLayer = self.indicatorView.layer else {
                    self?.isAnimatingIndicator = false
                    return
                }
                let duration: CFTimeInterval = 0.32
                let tailFollow: CGFloat = 0.18
                let keyTimes: [NSNumber] = [0.0, 0.42, 1.0]
                let timings = [
                    CAMediaTimingFunction(controlPoints: 0.25, 0.9, 0.35, 1.0),
                    CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0),
                ]

                let sizeAnim: CAKeyframeAnimation
                let posAnim: CAKeyframeAnimation
                if self.orientation == .vertical {
                    let stretchBottom: CGFloat
                    let stretchTop: CGFloat
                    if targetFrame.minY >= fromFrame.minY {
                        stretchBottom = fromFrame.minY + (targetFrame.minY - fromFrame.minY) * tailFollow
                        stretchTop = targetFrame.maxY
                    } else {
                        stretchBottom = targetFrame.minY
                        stretchTop = fromFrame.maxY + (targetFrame.maxY - fromFrame.maxY) * tailFollow
                    }
                    let stretchHeight = max(targetFrame.height, stretchTop - stretchBottom)
                    let anchorY = indLayer.anchorPoint.y
                    let fromPosY = fromFrame.minY + fromFrame.height * anchorY
                    let stretchPosY = stretchBottom + stretchHeight * anchorY
                    let targetPosY = targetFrame.minY + targetFrame.height * anchorY

                    sizeAnim = CAKeyframeAnimation(keyPath: "bounds.size.height")
                    sizeAnim.values = [fromFrame.height, stretchHeight, targetFrame.height]
                    posAnim = CAKeyframeAnimation(keyPath: "position.y")
                    posAnim.values = [fromPosY, stretchPosY, targetPosY]
                } else {
                    let stretchLeft: CGFloat
                    let stretchRight: CGFloat
                    if targetFrame.minX >= fromFrame.minX {
                        stretchLeft = fromFrame.minX + (targetFrame.minX - fromFrame.minX) * tailFollow
                        stretchRight = targetFrame.maxX
                    } else {
                        stretchLeft = targetFrame.minX
                        stretchRight = fromFrame.maxX + (targetFrame.maxX - fromFrame.maxX) * tailFollow
                    }
                    let stretchWidth = max(targetFrame.width, stretchRight - stretchLeft)
                    let anchorX = indLayer.anchorPoint.x
                    let fromPosX = fromFrame.minX + fromFrame.width * anchorX
                    let stretchPosX = stretchLeft + stretchWidth * anchorX
                    let targetPosX = targetFrame.minX + targetFrame.width * anchorX

                    sizeAnim = CAKeyframeAnimation(keyPath: "bounds.size.width")
                    sizeAnim.values = [fromFrame.width, stretchWidth, targetFrame.width]
                    posAnim = CAKeyframeAnimation(keyPath: "position.x")
                    posAnim.values = [fromPosX, stretchPosX, targetPosX]
                }

                // 先无隐式动画写入终态，保证关键帧结束后无缝落位
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.indicatorView.frame = targetFrame
                indLayer.backgroundColor = self.activeTab.activeColor.cgColor
                CATransaction.commit()

                CATransaction.begin()
                CATransaction.setAnimationDuration(duration)
                CATransaction.setCompletionBlock { [weak self] in
                    self?.isAnimatingIndicator = false
                }

                sizeAnim.keyTimes = keyTimes
                sizeAnim.timingFunctions = timings
                sizeAnim.duration = duration

                posAnim.keyTimes = keyTimes
                posAnim.timingFunctions = timings
                posAnim.duration = duration

                let colorAnim = CABasicAnimation(keyPath: "backgroundColor")
                colorAnim.fromValue = fromTab.activeColor.cgColor
                colorAnim.toValue = self.activeTab.activeColor.cgColor
                colorAnim.duration = duration
                colorAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

                indLayer.add(sizeAnim, forKey: "tabStretchSize")
                indLayer.add(posAnim, forKey: "tabStretchPos")
                indLayer.add(colorAnim, forKey: "tabColor")
                CATransaction.commit()
            }
            return
        }

        hasPlacedIndicator = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indicatorView.frame = targetFrame
        indicatorView.layer?.backgroundColor = activeTab.activeColor.cgColor
        CATransaction.commit()
    }

    /// 应用柔和槽位底色与极淡描边
    private func updateContainerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = OverviewTheme.isDark(effectiveAppearance)
            layer?.backgroundColor = (dark
                ? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
                : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.075)
            ).cgColor
            layer?.borderColor = (dark
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06)
                : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.13)
            ).cgColor
        }
    }
}

/// 精致的圆角胶囊 Badge（用于「推荐」标签、来源端标签与历史会话项目名标签）
final class PillBadgeView: NSView {
    /// 项目名胶囊的 10 色高区分度明暗双主题调色板（避开误导性纯红，兼顾暗底可读性与浅底对比度）
    private static let projectPalette: [(dark: (CGFloat, CGFloat, CGFloat), light: (CGFloat, CGFloat, CGFloat))] = [
        // 0. 晴空蓝 Sky
        (dark: (96, 165, 250), light: (37, 99, 235)),
        // 1. 翡翠绿 Emerald
        (dark: (52, 211, 153), light: (5, 150, 105)),
        // 2. 紫罗兰 Violet
        (dark: (167, 139, 250), light: (124, 58, 237)),
        // 3. 琥珀金 Amber
        (dark: (251, 191, 36), light: (217, 119, 6)),
        // 4. 青蓝 Cyan
        (dark: (34, 211, 238), light: (8, 145, 178)),
        // 5. 玫粉 Pink
        (dark: (244, 114, 182), light: (219, 39, 119)),
        // 6. 靛蓝 Indigo
        (dark: (129, 140, 248), light: (79, 70, 229)),
        // 7. 蓝绿 Teal
        (dark: (45, 212, 191), light: (13, 148, 136)),
        // 8. 暖橙 Orange
        (dark: (251, 146, 60), light: (234, 88, 12)),
        // 9. 品紫 Fuchsia
        (dark: (232, 121, 249), light: (192, 38, 211)),
    ]

    /// 基于 FNV-1a 32-bit 确定性哈希，将项目名跨重启稳定映射到明暗自适应动态色
    /// - Parameter projectName: 项目目录名
    /// - Returns: 随系统亮暗外观自动解析的动态 NSColor
    static func projectBadgeTint(for projectName: String) -> NSColor {
        let normalized = projectName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt32 = 2166136261
        for byte in normalized.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        let pair = projectPalette[Int(hash % UInt32(projectPalette.count))]
        return NSColor(name: nil) { appearance in
            let rgb = OverviewTheme.isDark(appearance) ? pair.dark : pair.light
            return NSColor(
                srgbRed: rgb.0 / 255.0,
                green: rgb.1 / 255.0,
                blue: rgb.2 / 255.0,
                alpha: 1.0
            )
        }
    }

    private let label: NSTextField
    private let customTint: NSColor?
    private let isSolid: Bool
    private let isNeutral: Bool
    private let isOutline: Bool

    /// 初始化圆角胶囊标签
    /// - Parameters:
    ///   - text: 标签文案（如 "推荐"、"桌面"、"IDE"、"CLI" 或项目名）
    ///   - tint: 可选自定义强调色；为 nil 时使用默认 Overview 强调蓝
    ///   - solid: 是否使用实心填充白字无描边样式（默认 false，保持「推荐」标签原有描边风格）
    ///   - neutral: 是否使用低饱和中性微透样式（用于普通会话等无项目归属标签）
    ///   - outline: 是否使用彩色淡底 + 清晰 1pt 同色系边框的 outline 样式（用于区分不同项目）
    ///   - height: 可选自定义胶囊高度（已缩放，默认 OverlayScale.s(16)）
    ///   - fontSize: 基准字号（未缩放，默认 9.5）
    ///   - fontWeight: 字重（默认 .semibold）
    ///   - paddingH: 基准水平内边距（未缩放，默认 6）
    ///   - fixedWidth: 可选固定宽度（已缩放）；传入后严格锁定宽度并在超出时单行裁剪
    ///   - maxWidth: 可选最大宽度（已缩放，未传 fixedWidth 时生效）；传入后启用单行裁剪防止撑宽容器
    ///   - lineBreakMode: 启用宽度限制时的单行裁剪方式（默认尾部省略）
    init(
        text: String,
        tint: NSColor? = nil,
        solid: Bool = false,
        neutral: Bool = false,
        outline: Bool = false,
        height: CGFloat? = nil,
        fontSize: CGFloat = 9.5,
        fontWeight: NSFont.Weight = .semibold,
        paddingH: CGFloat = 6,
        fixedWidth: CGFloat? = nil,
        maxWidth: CGFloat? = nil,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail
    ) {
        self.label = NSTextField(labelWithString: text)
        self.customTint = tint
        self.isSolid = solid
        self.isNeutral = neutral
        self.isOutline = outline
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        let badgeHeight: CGFloat = height ?? OverlayScale.s(16)
        self.layer?.cornerRadius = badgeHeight / 2
        self.layer?.cornerCurve = .circular
        self.layer?.borderWidth = solid ? 0 : 1
        self.layer?.masksToBounds = true

        label.font = OverlayScale.font(ofSize: fontSize, weight: fontWeight)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        if fixedWidth != nil || maxWidth != nil {
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = lineBreakMode
            label.cell?.wraps = false
            label.cell?.isScrollable = false
            label.cell?.truncatesLastVisibleLine = true
            label.setContentHuggingPriority(fixedWidth != nil ? .defaultLow : .required, for: .horizontal)
            // fixedWidth 场景允许完全让位给固定宽度约束；maxWidth 场景设为 240（高于弹性 spacer 的 1，低于窗口锁宽 500），避免被空白挤窄也绝不撑宽窗口
            label.setContentCompressionResistancePriority(fixedWidth != nil ? .init(1) : .init(240), for: .horizontal)
        } else {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        addSubview(label)

        let scaledPadH = OverlayScale.s(paddingH)
        var constraints: [NSLayoutConstraint] = [
            self.heightAnchor.constraint(equalToConstant: badgeHeight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: scaledPadH),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -scaledPadH),
        ]
        if let fixedW = fixedWidth {
            constraints.append(self.widthAnchor.constraint(equalToConstant: fixedW))
            self.setContentHuggingPriority(.required, for: .horizontal)
            self.setContentCompressionResistancePriority(.required, for: .horizontal)
        } else if let maxW = maxWidth {
            constraints.append(self.widthAnchor.constraint(lessThanOrEqualToConstant: maxW))
        }
        NSLayoutConstraint.activate(constraints)
        updateColors()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 系统亮暗模式切换时刷新胶囊底色、描边与文字色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    /// 应用胶囊配色：实心模式无描边白字，中性模式为克制灰底细描边，outline 模式为柔和彩色淡底配清晰同色边框
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = OverviewTheme.isDark(effectiveAppearance)
            if isNeutral {
                layer?.backgroundColor = (dark
                    ? NSColor.white.withAlphaComponent(0.08)
                    : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.065)
                ).cgColor
                layer?.borderColor = (dark
                    ? NSColor.white.withAlphaComponent(0.20)
                    : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.18)
                ).cgColor
                layer?.borderWidth = 1
                label.textColor = OverviewTheme.secondaryText(effectiveAppearance).withAlphaComponent(0.86)
                return
            }
            let accent = customTint ?? OverviewTheme.accent(effectiveAppearance)
            if isSolid {
                layer?.backgroundColor = accent.cgColor
                layer?.borderColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                label.textColor = NSColor.white
            } else if isOutline {
                layer?.backgroundColor = accent.withAlphaComponent(dark ? 0.16 : 0.11).cgColor
                layer?.borderColor = accent.withAlphaComponent(dark ? 0.46 : 0.40).cgColor
                layer?.borderWidth = 1
                label.textColor = accent
            } else {
                layer?.backgroundColor = accent.withAlphaComponent(0.14).cgColor
                layer?.borderColor = accent.withAlphaComponent(0.28).cgColor
                layer?.borderWidth = 1
                label.textColor = accent
            }
        }
    }
}

/// 展开卡片顶栏左上角的静态角色像素 LOGO 视图（跟随桌宠物种切换，无阴影、不随状态变色或呼吸）
final class MascotStaticLogoView: NSView {
    /// 当前展示的桌宠物种
    var mascotKind: MascotKind = .clawd {
        didSet {
            if oldValue != mascotKind {
                needsDisplay = true
            }
        }
    }

    /// 初始化静态角色像素图标视图
    /// - Parameter frameRect: 视图尺寸
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 忽略点击命中，由父级头部拖拽视图统一处理
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 使用 CoreGraphics 精确计算当前物种待机帧的实际像素边界，等比居中锐利绘制
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        let layers = ClawdPoseBuilder.buildLayers(
            kind: mascotKind,
            poseKey: "idle",
            tickIdx: 0,
            clipTick: 0,
            noShadow: true
        )
        let palette = ClawdAtlas.palettes[mascotKind.rawValue] ?? ClawdAtlas.palette

        // 计算非透明像素包围盒，确保带耳朵/尾巴/翅鳍的不同物种都视觉居中且等大
        var minX = Int.max
        var maxX = Int.min
        var minY = Int.max
        var maxY = Int.min
        for layer in layers {
            for (ry, row) in layer.rows.enumerated() {
                for (rx, ch) in row.enumerated() {
                    if ch == "." || ch == " " || palette[ch] == nil { continue }
                    let gx = layer.ox + rx
                    let gy = layer.oy + ry
                    minX = min(minX, gx)
                    maxX = max(maxX, gx)
                    minY = min(minY, gy)
                    maxY = max(maxY, gy)
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return }

        let contentW = CGFloat(maxX - minX + 1)
        let contentH = CGFloat(maxY - minY + 1)
        let px = min(bounds.width / contentW, bounds.height / contentH)
        let drawW = contentW * px
        let drawH = contentH * px
        let offsetX = (bounds.width - drawW) / 2.0
        let offsetY = (bounds.height - drawH) / 2.0

        ctx.saveGState()
        ctx.setShouldAntialias(false)
        ctx.interpolationQuality = .none

        for layer in layers {
            for (ry, row) in layer.rows.enumerated() {
                let gy = layer.oy + ry
                let drawY = offsetY + CGFloat(maxY - gy) * px
                for (rx, ch) in row.enumerated() {
                    if ch == "." || ch == " " { continue }
                    guard let color = palette[ch] else { continue }
                    let gx = layer.ox + rx
                    let drawX = offsetX + CGFloat(gx - minX) * px
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(CGRect(x: drawX, y: drawY, width: px, height: px))
                }
            }
        }

        ctx.restoreGState()
    }
}

/// 基于官方 claude-code SVG 原路径（24×24，内容区 y: 5..20）纯矢量绘制的无边框像素小怪兽视图
/// 四条小短腿紧贴视图最底边，支持按状态着色与柔和贴身阴影
final class ClaudeCodePetView: NSView {
    /// 当前小怪兽填充主色（默认官方原色 #D97757，运行中变绿）
    var fillColor: NSColor = OverviewTheme.claudePetBrand() {
        didSet { needsDisplay = true }
    }
    /// 是否绘制柔和贴身阴影（桌面独立小怪兽开启，卡片顶栏小 LOGO 关闭以保持清爽）
    var showsShadow: Bool = true {
        didSet {
            self.layer?.shadowOpacity = showsShadow ? 0.34 : 0
        }
    }

    /// 初始化无边框像素小怪兽视图
    /// - Parameter frameRect: 视图尺寸（推荐 32×20 等比区域）
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.layer?.masksToBounds = false
        self.layer?.shadowColor = NSColor.black.cgColor
        self.layer?.shadowOpacity = 0.34
        self.layer?.shadowRadius = 3
        self.layer?.shadowOffset = CGSize(width: 0, height: -1)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 忽略自身点击命中，由父级 DraggableHeaderView 统一处理单击展开与拖拽
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 清除挂载在小怪兽图层上的全部状态动画，并恢复默认变换矩阵
    func clearPetAnimations() {
        guard let targetLayer = layer else { return }
        targetLayer.removeAllAnimations()
        targetLayer.transform = CATransform3DIdentity
    }

    /// 构造保持脚底（y = 0）贴地不飘移的缩放与位移组合变换矩阵，避免修改 anchorPoint 影响 Auto Layout
    /// - Parameters:
    ///   - tx: 水平位移（pt）
    ///   - ty: 垂直抬起位移（pt，向上为正）
    ///   - sx: 水平缩放倍率
    ///   - sy: 垂直缩放倍率
    ///   - angle: 绕中心旋转弧度
    ///   - viewHeight: 小怪兽视图高度（pt）
    /// - Returns: 组合后的 3D 变换矩阵
    private func groundedTransform(
        tx: CGFloat = 0,
        ty: CGFloat = 0,
        sx: CGFloat = 1.0,
        sy: CGFloat = 1.0,
        angle: CGFloat = 0,
        viewHeight: CGFloat
    ) -> CATransform3D {
        // 默认锚点在视图中线，垂直缩放时补偿 (sy - 1) * (H / 2) 可保证底边脚丫始终贴地
        let footOffsetY = (sy - 1.0) * (viewHeight / 2.0)
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, tx, ty + footOffsetY, 0)
        if angle != 0 {
            t = CATransform3DRotate(t, angle, 0, 0, 1)
        }
        if sx != 1.0 || sy != 1.0 {
            t = CATransform3DScale(t, sx, sy, 1.0)
        }
        return t
    }

    /// 按当前会话视觉状态与暂停状态挂载纯 GPU 合成的 CALayer 动画
    /// - Parameters:
    ///   - status: 当前小怪兽视觉状态
    ///   - isPaused: 自动预测是否处于暂停态（手动推理中不受暂停限制）
    ///   - isTransition: 是否为状态刚刚切换（仅在切换瞬间播放 ready 跳跃、error 摇头、skipped 点头等一次性动效）
    func applyPetAnimation(status: OverlayVisualStatus, isPaused: Bool, isTransition: Bool) {
        wantsLayer = true
        guard let targetLayer = layer else { return }
        clearPetAnimations()

        let effectivePaused = isPaused && status != .generating
        let restingAlpha: CGFloat = effectivePaused ? 0.52 : (status == .skipped ? 0.78 : 1.0)
        alphaValue = restingAlpha
        targetLayer.opacity = Float(restingAlpha)

        // 尊重 macOS 系统「减少动态效果」无障碍设置，开启时仅保留静态配色与透明度
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            return
        }

        // 暂停且非推理中时保持安静静止，与运行中形成清晰区分
        if effectivePaused {
            return
        }

        let height = bounds.height > 0 ? bounds.height : 28.0
        switch status {
        case .idle:
            // 空闲态：3.2s 慢节奏柔和上下呼吸浮动，叠加轻微贴地伸缩
            let idleAnim = CAKeyframeAnimation(keyPath: "transform")
            idleAnim.values = [
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 1.5, sx: 0.99, sy: 1.02, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
            ]
            idleAnim.keyTimes = [0.0, 0.5, 1.0]
            idleAnim.timingFunctions = [
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeInEaseOut),
            ]
            idleAnim.duration = 3.2
            idleAnim.repeatCount = .infinity
            targetLayer.add(idleAnim, forKey: "petIdleBreath")

        case .generating:
            // 预测中：轻快小跑颠步 + ±3° 倾摆 + 柔和透明度呼吸
            let bounce = CAKeyframeAnimation(keyPath: "transform")
            bounce.values = [
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.04, sy: 0.94, angle: 0.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 2.6, sx: 0.98, sy: 1.04, angle: 0.052, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.03, sy: 0.95, angle: 0.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 2.1, sx: 0.98, sy: 1.03, angle: -0.052, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.04, sy: 0.94, angle: 0.0, viewHeight: height)),
            ]
            bounce.keyTimes = [0.0, 0.25, 0.5, 0.75, 1.0]
            bounce.duration = 0.65
            bounce.repeatCount = .infinity

            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.62
            pulse.duration = 0.65
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            targetLayer.add(bounce, forKey: "petGeneratingBounce")
            targetLayer.add(pulse, forKey: "petGeneratingPulse")

        case .ready:
            guard isTransition else { return }
            // 就绪态：刚生成新建议时轻跳两下并落地微压，随后静止避免持续打扰阅读
            let hop = CAKeyframeAnimation(keyPath: "transform")
            hop.values = [
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.08, sy: 0.88, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 6.2, sx: 0.96, sy: 1.06, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.06, sy: 0.91, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 3.6, sx: 0.98, sy: 1.03, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.03, sy: 0.96, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
            ]
            hop.keyTimes = [0.0, 0.12, 0.34, 0.52, 0.72, 0.88, 1.0]
            hop.timingFunctions = [
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeIn),
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeIn),
                CAMediaTimingFunction(name: .easeOut),
            ]
            hop.duration = 0.78
            hop.isRemovedOnCompletion = true
            targetLayer.add(hop, forKey: "petReadyHop")

        case .error:
            guard isTransition else { return }
            // 错误态：切入时左右阻尼摇头抖动，随后停稳保持珊瑚红提示
            let shake = CAKeyframeAnimation(keyPath: "transform")
            shake.values = [
                NSValue(caTransform3D: groundedTransform(tx: 0.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: -4.5, angle: -0.04, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: 4.5, angle: 0.04, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: -3.0, angle: -0.025, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: 3.0, angle: 0.025, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: -1.4, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: 1.4, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(tx: 0.0, viewHeight: height)),
            ]
            shake.keyTimes = [0.0, 0.12, 0.26, 0.42, 0.58, 0.74, 0.88, 1.0]
            shake.duration = 0.46
            shake.isRemovedOnCompletion = true
            targetLayer.add(shake, forKey: "petErrorShake")

        case .skipped:
            guard isTransition else { return }
            // 跳过态：轻微点头回弹一次，表达已看到本轮但未生成建议
            let nod = CAKeyframeAnimation(keyPath: "transform")
            nod.values = [
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: -1.5, sx: 1.04, sy: 0.92, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.4, sx: 0.99, sy: 1.01, viewHeight: height)),
                NSValue(caTransform3D: groundedTransform(ty: 0.0, sx: 1.0, sy: 1.0, viewHeight: height)),
            ]
            nod.keyTimes = [0.0, 0.35, 0.72, 1.0]
            nod.timingFunctions = [
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeOut),
            ]
            nod.duration = 0.34
            nod.isRemovedOnCompletion = true
            targetLayer.add(nod, forKey: "petSkippedNod")
        }
    }

    /// 使用 CoreGraphics evenOdd 规则精确绘制 claude-code 像素轮廓与镂空双眼
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        // SVG 内容原始范围：x ∈ [0, 24]，y ∈ [5, 20]（宽 24、高 15）
        let srcW: CGFloat = 24.0
        let srcH: CGFloat = 15.0
        let scale = min(bounds.width / srcW, bounds.height / srcH)
        let drawW = srcW * scale
        let offsetX = (bounds.width - drawW) / 2.0

        /// 将 SVG 坐标 (sx, sy) 映射为 AppKit 底部贴齐坐标（sy = 20 严格落在 y = 0）
        /// - Parameters:
        ///   - sx: SVG X 坐标（0..24）
        ///   - sy: SVG Y 坐标（5..20）
        /// - Returns: 视图坐标系中的点
        func pt(_ sx: CGFloat, _ sy: CGFloat) -> CGPoint {
            CGPoint(x: offsetX + sx * scale, y: (20.0 - sy) * scale)
        }

        let path = CGMutablePath()
        // 主体外轮廓（与 https://thesvg.org/icons/claude-code/default.svg 完全一致）
        let bodyPoints: [(CGFloat, CGFloat)] = [
            (20.998, 10.949),
            (24.0, 10.949),
            (24.0, 14.051),
            (21.0, 14.051),
            (21.0, 17.079),
            (19.513, 17.079),
            (19.513, 20.0),
            (18.0, 20.0),
            (18.0, 17.079),
            (16.513, 17.079),
            (16.513, 20.0),
            (15.0, 20.0),
            (15.0, 17.079),
            (9.0, 17.079),
            (9.0, 20.0),
            (7.488, 20.0),
            (7.488, 17.079),
            (6.0, 17.079),
            (6.0, 20.0),
            (4.487, 20.0),
            (4.487, 17.079),
            (3.0, 17.079),
            (3.0, 14.05),
            (0.0, 14.05),
            (0.0, 10.95),
            (3.0, 10.95),
            (3.0, 5.0),
            (20.998, 5.0),
        ]
        path.move(to: pt(bodyPoints[0].0, bodyPoints[0].1))
        for p in bodyPoints.dropFirst() {
            path.addLine(to: pt(p.0, p.1))
        }
        path.closeSubpath()

        // 左眼镂空（SVG: x 6..7.488, y 8.102..10.949）
        path.addRect(CGRect(
            x: offsetX + 6.0 * scale,
            y: (20.0 - 10.949) * scale,
            width: 1.488 * scale,
            height: 2.847 * scale
        ))

        // 右眼镂空（SVG: x 16.51..18, y 8.102..10.949）
        path.addRect(CGRect(
            x: offsetX + 16.51 * scale,
            y: (20.0 - 10.949) * scale,
            width: 1.49 * scale,
            height: 2.847 * scale
        ))

        ctx.saveGState()
        ctx.setFillColor(fillColor.cgColor)
        ctx.addPath(path)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }
}

/// 支持悬停高亮、悬浮提示气泡、不抢焦点且首次点击即响应的紧凑图标按钮
final class HoverIconButton: NSButton {
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    var hoverTooltipText: String
    /// 旋转加载时临时承载 SF Symbol 的纯 CALayer 子图层（完全脱离 AppKit NSView 托管，保证 anchorPoint=(0.5,0.5) 零位移零裁切）
    private var spinLayer: CALayer?
    /// 进入旋转态前缓存的原始按钮图标，停止旋转后恢复
    private var cachedStaticImage: NSImage?
    /// 按钮处于强调/激活态时的底色
    var activeTintColor: NSColor? = nil {
        didSet { updateAppearance() }
    }
    /// 可选常态背景底色（未设置时保持透明，设置后常态即绘制该底色）
    var normalBackgroundColor: NSColor? = nil {
        didSet { updateAppearance() }
    }
    /// 可选自定义悬停底色（未设置时沿用 OverviewTheme.itemHoverBg）
    var hoverBackgroundColor: NSColor? = nil {
        didSet { updateAppearance() }
    }
    /// 是否关闭悬停背景底色（true 时悬停保持纯透明背景，仅依赖图标前景色变化反馈）
    var suppressHoverBackground: Bool = false {
        didSet { updateAppearance() }
    }
    /// 可选常态图标前景色（配合 hoverTintColor 实现无背景纯图标变色悬停反馈）
    var normalTintColor: NSColor? = nil {
        didSet { updateAppearance() }
    }
    /// 可选悬停态图标前景色（设置后悬停时将 contentTintColor 切为该色，移出恢复 normalTintColor）
    var hoverTintColor: NSColor? = nil {
        didSet { updateAppearance() }
    }
    /// 是否由父视图统一接管悬停状态与提示气泡（避免父子 NSTrackingArea 竞态导致图标不触发变色）
    var useExternalHover: Bool = false
    /// 悬停状态变化回调（供父容器如 SuggestionCardView 在鼠标移出子按钮回到卡片主体时恢复卡片提示气泡）
    var onHoverChanged: ((Bool) -> Void)? = nil

    /// 由父视图同步更新当前悬停状态并立即刷新图标配色
    /// - Parameter hovered: 指针是否位于按钮热区内
    func setExternalHover(_ hovered: Bool) {
        let nextHovered = isInteractive && hovered
        guard isHovered != nextHovered else { return }
        isHovered = nextHovered
        updateAppearance()
    }
    /// 是否允许点击交互（禁用时自动置灰并忽略点击，但悬停仍可展示说明性提示气泡）
    var isInteractive: Bool = true {
        didSet {
            if !isInteractive {
                isHovered = false
            }
            alphaValue = isSpinning ? 1.0 : (isInteractive ? 1.0 : 0.34)
            updateAppearance()
        }
    }
    /// 是否播放围绕图标中心的顺时针旋转加载动画（如底部用量刷新按钮）
    var isSpinning: Bool = false {
        didSet {
            guard oldValue != isSpinning else { return }
            alphaValue = isSpinning ? 1.0 : (isInteractive ? 1.0 : 0.34)
            updateSpinAnimation()
        }
    }

    /// 清除 SF Symbol 透传到 NSButton 的 alignmentRect 内边距，
    /// 确保按钮真实 frame 严格等于约束宽高，避免在 NSStackView 中发生上下重叠或越界溢出
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    /// 破坏性删除按钮悬停态使用的正红色圆底（#E7000B）
    static let destructiveHoverBackgroundColor = NSColor(
        srgbRed: 231.0 / 255.0,
        green: 0.0 / 255.0,
        blue: 11.0 / 255.0,
        alpha: 1.0
    )

    /// 绘制圆角粗线条双竖线垃圾桶模板图标，支持随 contentTintColor 动态着色
    /// - Parameter size: 图标正方形画布尺寸（pt）
    /// - Returns: 可直接赋给 NSButton.image 的模板 NSImage
    static func makeTrashIconImage(size: CGFloat) -> NSImage {
        let clampedSize = max(1.0, size)
        let img = NSImage(
            size: NSSize(width: clampedSize, height: clampedSize),
            flipped: true
        ) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext,
                  rect.width > 0,
                  rect.height > 0 else {
                return false
            }

            let scale = min(rect.width, rect.height) / 24.0
            let drawSize = 24.0 * scale
            let offsetX = rect.minX + (rect.width - drawSize) * 0.5
            let offsetY = rect.minY + (rect.height - drawSize) * 0.5

            ctx.saveGState()
            ctx.translateBy(x: offsetX, y: offsetY + 0.1 * scale)
            ctx.scaleBy(x: scale, y: scale)

            let path = CGMutablePath()
            // 1. 顶部横盖（左右略超出桶身，圆头端点）
            path.move(to: CGPoint(x: 4.2, y: 6.6))
            path.addLine(to: CGPoint(x: 19.8, y: 6.6))

            // 2. 顶部圆角拱形提手
            path.move(to: CGPoint(x: 8.9, y: 6.6))
            path.addLine(to: CGPoint(x: 8.9, y: 4.6))
            path.addQuadCurve(to: CGPoint(x: 10.5, y: 3.0), control: CGPoint(x: 8.9, y: 3.0))
            path.addLine(to: CGPoint(x: 13.5, y: 3.0))
            path.addQuadCurve(to: CGPoint(x: 15.1, y: 4.6), control: CGPoint(x: 15.1, y: 3.0))
            path.addLine(to: CGPoint(x: 15.1, y: 6.6))

            // 3. 桶身外框（直壁 + 底部圆角）
            path.move(to: CGPoint(x: 6.0, y: 6.6))
            path.addLine(to: CGPoint(x: 6.0, y: 18.2))
            path.addQuadCurve(to: CGPoint(x: 8.5, y: 20.8), control: CGPoint(x: 6.0, y: 20.8))
            path.addLine(to: CGPoint(x: 15.5, y: 20.8))
            path.addQuadCurve(to: CGPoint(x: 18.0, y: 18.2), control: CGPoint(x: 18.0, y: 20.8))
            path.addLine(to: CGPoint(x: 18.0, y: 6.6))

            // 4. 桶内两条等距居中竖线
            path.move(to: CGPoint(x: 10.0, y: 10.6))
            path.addLine(to: CGPoint(x: 10.0, y: 16.8))
            path.move(to: CGPoint(x: 14.0, y: 10.6))
            path.addLine(to: CGPoint(x: 14.0, y: 16.8))

            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(2.3)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }

    /// 隐藏时自动清除悬停态与悬浮提示，重新显示时重建追踪区避免首帧漏触发悬停
    override var isHidden: Bool {
        didSet {
            guard oldValue != isHidden else { return }
            if isHidden {
                FloatingTooltipPresenter.shared.hide(for: self)
                if isHovered {
                    isHovered = false
                    updateAppearance()
                }
            } else if !useExternalHover {
                updateTrackingAreas()
            }
        }
    }

    /// 创建 SF Symbol 图标按钮
    /// - Parameters:
    ///   - symbolName: SF Symbol 名称
    ///   - tooltip: 悬停提示文案
    ///   - tint: 图标颜色
    ///   - width: 按钮固定宽度（pt）
    ///   - height: 按钮固定高度（pt）
    ///   - symbolPointSize: SF Symbol 图标字号（pt），默认 11.5 保持顶部工具栏一致
    convenience init(
        symbolName: String,
        tooltip: String,
        tint: NSColor = NSColor.secondaryLabelColor,
        width: CGFloat = 30,
        height: CGFloat = 22,
        symbolPointSize: CGFloat = 11.5
    ) {
        let iconImage: NSImage?
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            let cfg = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
            let configured = img.withSymbolConfiguration(cfg) ?? img
            configured.isTemplate = true
            iconImage = configured
        } else {
            iconImage = nil
        }
        self.init(
            image: iconImage,
            tooltip: tooltip,
            tint: tint,
            width: width,
            height: height
        )
    }

    /// 创建自定义图标按钮（支持矢量模板图）
    /// - Parameters:
    ///   - image: 按钮图标（推荐设置 isTemplate = true 以响应着色）
    ///   - tooltip: 悬停提示文案
    ///   - tint: 图标颜色
    ///   - width: 按钮固定宽度（pt）
    ///   - height: 按钮固定高度（pt）
    init(
        image: NSImage?,
        tooltip: String,
        tint: NSColor = NSColor.secondaryLabelColor,
        width: CGFloat = 30,
        height: CGFloat = 22
    ) {
        self.hoverTooltipText = tooltip
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        self.isBordered = false
        self.title = ""
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(6)
        // 关闭系统默认迟钝 tooltip，改由自定义 FloatingTooltipPresenter 统一即时呈现
        self.toolTip = nil
        self.imagePosition = .imageOnly
        self.imageScaling = .scaleNone
        self.contentTintColor = tint
        self.image = image
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: width),
            self.heightAnchor.constraint(equalToConstant: height),
        ])
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 保证在非激活悬浮面板中首次点击立即响应
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 按钮从窗口移除时立即隐藏关联的提示气泡并停止加载旋转动画
    /// - Parameter newWindow: 目标父窗口（销毁时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
            teardownSpinIconView()
        }
    }

    /// 视图布局尺寸就绪后同步旋转图层的居中位置，并按需补启动动画
    override func layout() {
        super.layout()
        guard isSpinning else { return }
        if let sLayer = spinLayer, bounds.width > 0, bounds.height > 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.commit()
            if sLayer.animation(forKey: "hoverIconSpin") == nil {
                startSpinBasicAnimation(on: sLayer)
            }
        } else if spinLayer == nil {
            updateSpinAnimation()
        }
    }

    /// 启停旋转加载态：使用纯 CALayer 承载居中正方形位图并执行标量角度旋转，彻底避免 AppKit NSView 改写 anchorPoint 造成位移与裁切
    private func updateSpinAnimation() {
        guard isSpinning,
              bounds.width > 0,
              bounds.height > 0,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            teardownSpinIconView()
            return
        }
        guard let sourceImage = cachedStaticImage ?? self.image else { return }
        cachedStaticImage = sourceImage
        self.image = nil

        guard let hostLayer = self.layer else { return }
        hostLayer.masksToBounds = false

        let side: CGFloat = min(bounds.width, bounds.height)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let tintColor = resolveSpinTintColor()
        guard let bitmap = renderCenteredSymbolImage(sourceImage, side: side, scale: scale, tint: tintColor) else {
            teardownSpinIconView()
            return
        }

        let sLayer: CALayer
        if let existing = spinLayer {
            sLayer = existing
        } else {
            let l = CALayer()
            hostLayer.addSublayer(l)
            spinLayer = l
            sLayer = l
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sLayer.contents = bitmap
        sLayer.contentsScale = scale
        sLayer.contentsGravity = .resizeAspect
        sLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        sLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        sLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()

        startSpinBasicAnimation(on: sLayer)
    }

    /// 解析当前外观下旋转图标的高亮前景色（使用主题强调色突出加载态）
    /// - Returns: 已按当前 effectiveAppearance 解析的高亮 NSColor
    private func resolveSpinTintColor() -> NSColor {
        var resolved: NSColor = OverviewTheme.accent(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = OverviewTheme.accent(effectiveAppearance)
        }
        return resolved
    }

    /// 将 SF Symbol 严格居中并按 tint 着色渲染到指定边长与缩放倍率的正方形 CGImage
    /// - Parameters:
    ///   - image: 源 SF Symbol 图标
    ///   - side: 正方形边长（pt）
    ///   - scale: 屏幕像素倍率（如 2.0）
    ///   - tint: 着色颜色
    /// - Returns: 居中着色后的 CGImage，失败时返回 nil
    private func renderCenteredSymbolImage(
        _ image: NSImage,
        side: CGFloat,
        scale: CGFloat,
        tint: NSColor
    ) -> CGImage? {
        let pxSide = max(1, Int(ceil(side * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: pxSide,
            height: pxSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.scaleBy(x: scale, y: scale)

        // 先按源尺寸（等比限制在 side - 2pt 内以留出旋转余量）计算严格居中矩形
        let srcSize = image.size
        guard srcSize.width > 0, srcSize.height > 0 else { return nil }
        let maxDraw = max(1, side - 2)
        let ratio = min(1.0, min(maxDraw / srcSize.width, maxDraw / srcSize.height))
        let drawW = srcSize.width * ratio
        let drawH = srcSize.height * ratio
        let drawRect = CGRect(
            x: (side - drawW) * 0.5,
            y: (side - drawH) * 0.5,
            width: drawW,
            height: drawH
        )

        var proposedRect = drawRect
        guard let rawCg = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }
        ctx.clip(to: drawRect, mask: rawCg)
        ctx.setFillColor(tint.cgColor)
        ctx.fill(drawRect)
        return ctx.makeImage()
    }

    /// 在纯 CALayer 图层上添加标量角度 CABasicAnimation（严格绕中心顺时针 360°）
    /// - Parameter targetLayer: 独立旋转图层
    private func startSpinBasicAnimation(on targetLayer: CALayer) {
        targetLayer.removeAnimation(forKey: "hoverIconSpin")
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0.0
        anim.toValue = -Double.pi * 2.0
        anim.duration = 0.85
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        targetLayer.add(anim, forKey: "hoverIconSpin")
    }

    /// 移除临时旋转图层并恢复按钮静态图标
    private func teardownSpinIconView() {
        if let sLayer = spinLayer {
            sLayer.removeAnimation(forKey: "hoverIconSpin")
            sLayer.removeFromSuperlayer()
            spinLayer = nil
        }
        if let restored = cachedStaticImage {
            self.image = restored
            cachedStaticImage = nil
        }
    }

    /// 系统亮暗模式切换时刷新图标前景色与背景色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    /// 更新鼠标悬停追踪区域；并在按钮刚显示且指针已落入按钮范围内时同步初始悬停态
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking {
            removeTrackingArea(old)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if !useExternalHover && !isHidden && isInteractive,
           let win = window,
           win.isVisible {
            let localPt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            let pointerInside = bounds.contains(localPt)
            if pointerInside {
                options.insert(.assumeInside)
            }
            if isHovered != pointerInside {
                isHovered = pointerInside
                updateAppearance()
            }
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    /// 鼠标移入时高亮按钮背景；仅在配置了非空提示文案时弹出悬浮提示
    override func mouseEntered(with event: NSEvent) {
        guard !useExternalHover else { return }
        if isInteractive {
            isHovered = true
            updateAppearance()
        }
        onHoverChanged?(true)
        if !hoverTooltipText.isEmpty {
            FloatingTooltipPresenter.shared.scheduleShow(text: hoverTooltipText, anchor: self)
        }
    }

    /// 鼠标移出时恢复按钮背景并收起悬浮提示
    override func mouseExited(with event: NSEvent) {
        guard !useExternalHover else { return }
        isHovered = false
        updateAppearance()
        FloatingTooltipPresenter.shared.hide(for: self)
        onHoverChanged?(false)
    }

    /// 点击按下时立刻收起悬浮提示，禁用态忽略点击动作
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        guard isInteractive else { return }
        super.mouseDown(with: event)
    }

    /// 刷新按钮背景色与强调态视觉（采用 Overview 极克制的微透底色；支持无背景纯图标变色模式）
    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let hoverTint = hoverTintColor {
                let restingTint = normalTintColor ?? contentTintColor
                contentTintColor = (isInteractive && isHovered) ? hoverTint : restingTint
            } else if let restingTint = normalTintColor {
                contentTintColor = restingTint
            }
            guard isInteractive else {
                layer?.backgroundColor = NSColor.clear.cgColor
                needsDisplay = true
                return
            }
            if suppressHoverBackground {
                layer?.backgroundColor = NSColor.clear.cgColor
                needsDisplay = true
                return
            }
            if let active = activeTintColor {
                layer?.backgroundColor = active.withAlphaComponent(isHovered ? 0.22 : 0.12).cgColor
            } else {
                layer?.backgroundColor = isHovered
                    ? (hoverBackgroundColor ?? OverviewTheme.itemHoverBg(effectiveAppearance)).cgColor
                    : (normalBackgroundColor ?? NSColor.clear).cgColor
            }
            needsDisplay = true
        }
    }
}

/// 圆形序号徽标视图：未用态使用当前客户端同色系实心正圆与数字，已使用态切换为实心绿底白字对勾
final class CircularBadgeView: NSView {
    private let text: String
    private let baseColor: NSColor
    private let index: Int
    private let diameter: CGFloat
    private let showCheckmark: Bool

    /// 初始化圆形序号徽标（支持常规序号数字态与已使用绿底白字对勾态）
    /// - Parameters:
    ///   - text: 展示的数字文本（如 "1"、"2"、"3"）
    ///   - baseColor: 当前客户端主色（APP 蓝 / CLI 绿 / IDE 紫）
    ///   - index: 0 起始序号，用于递减圆底透明度形成视觉层级
    ///   - diameter: 圆形直径（pt）
    ///   - showCheckmark: 为 true 时忽略数字与分阶透明度，渲染实心翡翠绿底与居中白色矢量对勾
    init(text: String, baseColor: NSColor, index: Int, diameter: CGFloat = 16, showCheckmark: Bool = false) {
        self.text = text
        self.baseColor = baseColor
        self.index = index
        self.diameter = diameter
        self.showCheckmark = showCheckmark
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: diameter),
            self.heightAnchor.constraint(equalToConstant: diameter),
        ])
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 跟随系统亮暗主题自动重绘背景与文字颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 绘制圆形徽标：已使用态绘制实心绿底与居中白色矢量对勾，其余绘制同色系分阶透明度正圆与居中数字
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if showCheckmark {
            OverviewTheme.statusReady(effectiveAppearance).setFill()
            NSBezierPath(ovalIn: bounds).fill()

            // 使用矢量折线绘制居中白色对勾（AppKit 默认坐标系 Y 轴向上）
            let w = bounds.width
            let h = bounds.height
            let checkPath = NSBezierPath()
            checkPath.move(to: NSPoint(x: w * 0.28, y: h * 0.50))
            checkPath.line(to: NSPoint(x: w * 0.44, y: h * 0.34))
            checkPath.line(to: NSPoint(x: w * 0.73, y: h * 0.66))
            checkPath.lineWidth = max(1.5, diameter * 0.125)
            checkPath.lineCapStyle = .round
            checkPath.lineJoinStyle = .round
            NSColor.white.setStroke()
            checkPath.stroke()
            return
        }

        let dark = OverviewTheme.isDark(effectiveAppearance)
        let alphas: [CGFloat] = dark ? [1.0, 0.54, 0.26] : [1.0, 0.44, 0.18]
        let clampedIdx = max(0, min(index, alphas.count - 1))
        baseColor.withAlphaComponent(alphas[clampedIdx]).setFill()
        NSBezierPath(ovalIn: bounds).fill()

        // 暗色主题统一用白字；浅色主题下第 2/3 档底色偏浅，改用同色系加深 35% 的文字保证对比度 >= 4.1:1
        let fgColor: NSColor
        if !dark && index >= 1 {
            let srgbBase = baseColor.usingColorSpace(.sRGB) ?? baseColor
            fgColor = srgbBase.blended(withFraction: 0.35, of: NSColor.black) ?? baseColor
        } else {
            fgColor = .white
        }
        let font = OverlayScale.monoDigitFont(ofSize: 10, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor.cgColor,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        let glyphBounds = CTLineGetImageBounds(line, ctx)
        let drawX = bounds.midX - glyphBounds.midX
        let drawY = bounds.midY - glyphBounds.midY
        ctx.textPosition = CGPoint(x: drawX, y: drawY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
