import Cocoa

/// 单条下一步提示词列表项（Overview 扁平无套娃风格）：点击主体一键填充，右侧克制图标支持直接发送与纯复制
final class SuggestionCardView: NSView {
    /// 统一卡片固定高度（基准 72pt，随 overlayScale 等比缩放），保证 1 行与 2 行提示词等高对齐
    static var fixedHeight: CGFloat { OverlayScale.s(72) }

    private let item: SuggestionItem
    private let isRecommended: Bool
    private let isGenerating: Bool
    private let isDisabled: Bool
    private let isUsed: Bool
    private let showSendButton: Bool
    private var isInteractionDisabled: Bool { isGenerating || isDisabled }
    private var isMutedAppearance: Bool { isUsed || isDisabled || isGenerating }
    private let onFill: (SuggestionItem) -> Void
    private let onSend: (SuggestionItem) -> Void
    private let onCopy: (SuggestionItem) -> Void
    private let onExpandCompact: (() -> Void)?
    private let onOpenAccessibility: (() -> Void)?
    private var tagLabel: NSTextField?
    private var promptLabel: NSTextField?
    private var promptAttributedString: NSAttributedString?
    private var promptMaxLines: Int = 2
    private var defaultToolTip: String?
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    private var actionButtons: [HoverIconButton] = []

    /// 构造单条建议列表项视图
    /// - Parameters:
    ///   - index: 0 起始序号（0 表示首选推荐）
    ///   - item: 建议数据
    ///   - cardWidth: 列表项可用总宽度（用于精确计算多行文本折行宽度）
    ///   - cardHeight: 列表项固定高度（默认 72pt；横向三列布局可传更高值以容纳 3 行正文）
    ///   - maxPromptLines: 正文最多展示行数（默认 2 行；横向窄列可传 3 行）
    ///   - accentColor: 当前客户端主色（用于 1/2/3 同色系递减透明度序号圆标或精简态客户端标签）
    ///   - clientBadgeLabel: 可选客户端标签文案（如 "APP"、"CLI"、"IDE"）；传入时替代序号圆标显示
    ///   - showRecommendedBadge: 是否展示「推荐」胶囊标签（精简模式传 false）
    ///   - compactTitle: 可选精简模式会话标题；传入且无内联提示时显示在标题行末尾，超长尾部省略
    ///   - isGenerating: 是否处于推理中状态；为 true 时将正文区域替换为加载转圈图标并禁用填充、发送与复制
    ///   - isDisabled: 是否处于禁用置灰态（如完整模式预测新建议期间，保留旧正文但整卡置灰且不可点击/悬停高亮）
    ///   - isUsed: 是否已执行过点击填充、复制或发送操作；为 true 时整张卡片呈现灰色已使用态
    ///   - onExpandCompact: 可选精简模式切回完整模式的回调；传入时在客户端标签前显示展开按钮
    ///   - inlineToast: 显示在该项标题后的内联轻提示文案
    ///   - inlineToastIsWarning: 内联提示是否为橙色警告样式（如未授辅助功能权限）
    ///   - onOpenAccessibility: 警告态下点击「去授权」时的回调
    ///   - onFill: 点击主体回调（一键填充）
    ///   - onSend: 点击发送按钮回调（填充并发送）
    ///   - onCopy: 点击复制按钮回调（仅复制）
    init(
        index: Int,
        item: SuggestionItem,
        cardWidth: CGFloat = 330,
        cardHeight: CGFloat = SuggestionCardView.fixedHeight,
        maxPromptLines: Int = 2,
        accentColor: NSColor = OverviewTheme.accent(),
        clientBadgeLabel: String? = nil,
        showRecommendedBadge: Bool = true,
        compactTitle: String? = nil,
        isGenerating: Bool = false,
        isDisabled: Bool = false,
        isUsed: Bool = false,
        showSendButton: Bool = true,
        onExpandCompact: (() -> Void)? = nil,
        inlineToast: String? = nil,
        inlineToastIsWarning: Bool = false,
        onOpenAccessibility: (() -> Void)? = nil,
        onFill: @escaping (SuggestionItem) -> Void,
        onSend: @escaping (SuggestionItem) -> Void,
        onCopy: @escaping (SuggestionItem) -> Void
    ) {
        self.item = item
        self.isRecommended = (index == 0)
        self.isGenerating = isGenerating
        self.isDisabled = isDisabled
        self.isUsed = isUsed
        self.showSendButton = showSendButton
        self.onFill = onFill
        self.onSend = onSend
        self.onCopy = onCopy
        self.onExpandCompact = onExpandCompact
        self.onOpenAccessibility = onOpenAccessibility
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(OverviewTheme.itemCornerRadius)
        self.layer?.cornerCurve = .continuous
        self.layer?.borderWidth = 1
        let slotNum = index + 1
        let computedToolTip: String
        if isGenerating || isDisabled {
            computedToolTip = L("overlay.bubble.generating")
        } else if (0..<3).contains(index) {
            let shortcuts = OverlayShortcutConfig.current
            let fillPart = ShortcutBinding.tooltip(L("overlay.tip.clickFill"), shortcut: shortcuts.slotDisplay(for: .fillSuggestion, slot: slotNum))
            if showSendButton, let sendSc = shortcuts.slotDisplay(for: .sendSuggestion, slot: slotNum) {
                computedToolTip = "\(fillPart) · \(L("overlay.tip.sendWithShortcut", ["shortcut": sendSc]))"
            } else {
                computedToolTip = fillPart
            }
        } else {
            computedToolTip = L("overlay.tip.clickFillInput")
        }
        self.defaultToolTip = computedToolTip
        self.toolTip = computedToolTip
        self.promptMaxLines = max(1, maxPromptLines)
        setupSubviews(
            index: index,
            cardWidth: cardWidth,
            cardHeight: cardHeight,
            maxPromptLines: maxPromptLines,
            accentColor: accentColor,
            clientBadgeLabel: clientBadgeLabel,
            showRecommendedBadge: showRecommendedBadge,
            compactTitle: compactTitle,
            inlineToast: inlineToast,
            inlineToastIsWarning: inlineToastIsWarning
        )
        if isDisabled {
            self.alphaValue = 0.58
        }
        updateBorderAndBackground()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 首次点击立即触发，无需先激活窗口
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 拦截非按钮子视图的命中测试，确保点击文本、标签或留白任意位置都稳定触发一键填充，同时不影响按钮独立点击
    /// - Parameter point: 父坐标系下的点击坐标
    /// - Returns: 命中按钮时返回对应按钮，其余卡片区域统一返回卡片自身
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var cursor: NSView? = hit
        while let current = cursor, current !== self {
            if current is NSButton {
                return current
            }
            cursor = current.superview
        }
        return self
    }

    /// 装配建议项内的序号、标签、内联提示、清爽左对齐多行正文与克制的右侧发送/复制图标按钮
    /// - Parameters:
    ///   - index: 0 起始序号
    ///   - cardWidth: 建议项可用总宽度
    ///   - cardHeight: 建议项固定高度（pt）
    ///   - maxPromptLines: 正文最多展示行数
    ///   - accentColor: 当前客户端主色（用于同色系序号徽标或精简态客户端标签）
    ///   - clientBadgeLabel: 可选客户端标签文案；非空时替代序号圆标显示
    ///   - showRecommendedBadge: 是否展示「推荐」胶囊标签
    ///   - compactTitle: 可选精简模式会话标题，显示在标题行末尾
    ///   - inlineToast: 显示在标题后的内联轻提示文案
    ///   - inlineToastIsWarning: 内联提示是否为警告态
    private func setupSubviews(
        index: Int,
        cardWidth: CGFloat,
        cardHeight: CGFloat,
        maxPromptLines: Int,
        accentColor: NSColor,
        clientBadgeLabel: String?,
        showRecommendedBadge: Bool,
        compactTitle: String?,
        inlineToast: String?,
        inlineToastIsWarning: Bool
    ) {
        let isCompactHeight = cardHeight < Self.fixedHeight
        let actionButtonWidth: CGFloat = OverlayScale.s(30)
        let actionButtonHeight: CGFloat = OverlayScale.s(isCompactHeight ? 24 : 26)
        let verticalPad: CGFloat = OverlayScale.s(isCompactHeight ? 5 : 7)

        // 左侧文本区域（序号 + 标签 + 内联提示 + 左对齐舒展多行正文）
        let textCol = NSStackView()
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = OverlayScale.s(isCompactHeight ? 2 : 4)
        textCol.translatesAutoresizingMaskIntoConstraints = false

        let metaRow = NSStackView()
        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = OverlayScale.s(6)
        metaRow.translatesAutoresizingMaskIntoConstraints = false

        if onExpandCompact != nil {
            let expandSymbol = NSImage(systemSymbolName: "rectangle.expand.vertical", accessibilityDescription: nil) != nil
                ? "rectangle.expand.vertical"
                : "list.bullet"
            let expandBtn = HoverIconButton(
                symbolName: expandSymbol,
                tooltip: ShortcutBinding.tooltip(
                    L("overlay.tip.showAll"),
                    shortcut: OverlayShortcutConfig.current.display(for: .toggleCompactMode)
                ),
                tint: OverviewTheme.secondaryText(),
                width: OverlayScale.s(22),
                height: OverlayScale.s(18),
                symbolPointSize: OverlayScale.f(10.5)
            )
            expandBtn.target = self
            expandBtn.action = #selector(handleExpandCompactTap)
            expandBtn.onHoverChanged = { [weak self] hovering in
                self?.handleActionButtonHoverChanged(hovering)
            }
            actionButtons.append(expandBtn)
            expandBtn.setContentHuggingPriority(.required, for: .horizontal)
            expandBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
            metaRow.addArrangedSubview(expandBtn)
        }

        let effectiveAccent = isMutedAppearance ? OverviewTheme.usedItemMuted() : accentColor
        if let badgeText = clientBadgeLabel, !badgeText.isEmpty {
            let clientBadge = PillBadgeView(text: badgeText, tint: effectiveAccent, solid: true)
            clientBadge.setContentHuggingPriority(.required, for: .horizontal)
            clientBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
            metaRow.addArrangedSubview(clientBadge)
        } else {
            let badge = CircularBadgeView(
                text: "\(index + 1)",
                baseColor: effectiveAccent,
                index: index,
                diameter: OverlayScale.s(16),
                showCheckmark: isUsed
            )
            metaRow.addArrangedSubview(badge)
        }

        if !item.tag.isEmpty {
            let label = NSTextField(labelWithString: item.tag)
            label.font = OverlayScale.font(ofSize: 11, weight: .bold)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            self.tagLabel = label
            metaRow.addArrangedSubview(label)
        }

        if isRecommended && showRecommendedBadge {
            // 已使用或禁用态统一置灰；未用态暗色用柔和浅绿 #6EE7B7，浅色加深为 #059669 保证描边与文字清晰度
            let recTint: NSColor = isMutedAppearance
                ? OverviewTheme.usedItemMuted()
                : NSColor(name: nil) { appearance in
                    if OverviewTheme.isDark(appearance) {
                        return NSColor(srgbRed: 110.0 / 255.0, green: 231.0 / 255.0, blue: 183.0 / 255.0, alpha: 1.0)
                    }
                    return NSColor(srgbRed: 5.0 / 255.0, green: 150.0 / 255.0, blue: 105.0 / 255.0, alpha: 1.0)
                }
            let recBadge = PillBadgeView(text: L("common.recommendedBadge"), tint: recTint)
            recBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
            metaRow.addArrangedSubview(recBadge)
        }

        if let title = compactTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty,
           (inlineToast?.isEmpty ?? true) {
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = OverlayScale.font(ofSize: 10.5, weight: .regular)
            titleLabel.textColor = OverviewTheme.secondaryText()
            titleLabel.usesSingleLineMode = true
            titleLabel.maximumNumberOfLines = 1
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.toolTip = title
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            metaRow.addArrangedSubview(titleLabel)
        }

        if let msg = inlineToast, !msg.isEmpty {
            let toastLabel = NSTextField(labelWithString: msg)
            toastLabel.font = OverlayScale.font(ofSize: 10, weight: .semibold)
            toastLabel.textColor = inlineToastIsWarning ? NSColor.systemOrange : NSColor.systemGreen
            toastLabel.lineBreakMode = .byTruncatingTail
            toastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            metaRow.addArrangedSubview(toastLabel)

            if inlineToastIsWarning, onOpenAccessibility != nil {
                let authBtn = NSButton(title: L("overlay.btn.authorize"), target: self, action: #selector(handleOpenAuthTap))
                authBtn.bezelStyle = .rounded
                authBtn.controlSize = OverlayScale.controlSize()
                authBtn.font = OverlayScale.font(ofSize: 9.5, weight: .medium)
                authBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
                metaRow.addArrangedSubview(authBtn)
            }
        }

        // 推理中将正文区域替换为居中的加载转圈图标，否则按正常左对齐多行正文展示
        textCol.addArrangedSubview(metaRow)
        metaRow.setContentHuggingPriority(.required, for: .vertical)
        let bodyView: NSView
        if isGenerating {
            let spinnerWrap = NSView()
            spinnerWrap.translatesAutoresizingMaskIntoConstraints = false
            spinnerWrap.setContentHuggingPriority(.defaultLow, for: .vertical)
            let spinner = GeneratingSpinnerView(size: OverlayScale.s(18), color: OverviewTheme.statusGenerating(), lineWidth: OverlayScale.s(2.0))
            spinnerWrap.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: spinnerWrap.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: spinnerWrap.centerYAnchor),
            ])
            bodyView = spinnerWrap
        } else {
            // 采用与 Overview 列表一致的干净左对齐和舒展行距，提升阅读节奏
            let promptFont = OverlayScale.font(ofSize: 12.5, weight: .regular)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = OverlayScale.s(isCompactHeight ? 1.5 : 3)
            paragraphStyle.lineBreakMode = .byWordWrapping

            let promptLabel = NSTextField(wrappingLabelWithString: "")
            let attrPrompt = NSAttributedString(
                string: item.prompt,
                attributes: [
                    .font: promptFont,
                    .foregroundColor: isMutedAppearance ? OverviewTheme.usedItemText() : OverviewTheme.primaryText(),
                    .paragraphStyle: paragraphStyle,
                ]
            )
            promptLabel.attributedStringValue = attrPrompt
            promptLabel.usesSingleLineMode = false
            promptLabel.cell?.wraps = true
            promptLabel.cell?.isScrollable = false
            promptLabel.cell?.truncatesLastVisibleLine = true
            promptLabel.lineBreakMode = .byTruncatingTail
            promptLabel.maximumNumberOfLines = max(1, maxPromptLines)
            promptLabel.preferredMaxLayoutWidth = max(OverlayScale.s(120), cardWidth - OverlayScale.s(28) - actionButtonWidth)
            promptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            promptLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            self.promptLabel = promptLabel
            self.promptAttributedString = attrPrompt
            bodyView = promptLabel
        }
        textCol.addArrangedSubview(bodyView)
        if isGenerating {
            bodyView.widthAnchor.constraint(equalTo: textCol.widthAnchor).isActive = true
        }

        // 右侧克制动作图标（发送 + 复制文本，点击文本主体本身直接一键填充）
        let actionCol = NSStackView()
        actionCol.orientation = .vertical
        actionCol.alignment = .centerX
        actionCol.spacing = OverlayScale.s(isCompactHeight ? 2 : 4)
        actionCol.translatesAutoresizingMaskIntoConstraints = false
        actionCol.setContentHuggingPriority(.required, for: .horizontal)

        let sendTooltip: String
        if (0..<3).contains(index) {
            sendTooltip = ShortcutBinding.tooltip(
                L("overlay.tip.fillAndSend"),
                shortcut: OverlayShortcutConfig.current.slotDisplay(for: .sendSuggestion, slot: index + 1)
            )
        } else {
            sendTooltip = L("overlay.tip.fillAndSendDirect")
        }
        let sendBtn = HoverIconButton(
            symbolName: "arrow.up.circle.fill",
            tooltip: isInteractionDisabled ? L("overlay.bubble.generating") : sendTooltip,
            tint: isMutedAppearance ? OverviewTheme.usedItemMuted() : OverviewTheme.accent(),
            width: actionButtonWidth,
            height: actionButtonHeight,
            symbolPointSize: OverlayScale.f(14.5)
        )
        sendBtn.isInteractive = !isInteractionDisabled
        sendBtn.target = self
        sendBtn.action = #selector(handleSendTap)
        sendBtn.onHoverChanged = { [weak self] hovering in
            self?.handleActionButtonHoverChanged(hovering)
        }
        actionButtons.append(sendBtn)

        // 复制按钮作为次级动作弱化视觉权重：图标缩小至 11pt、常态浅灰退后，悬停时加深至主文字色以提供明确反馈
        let mutedCopyTint = isMutedAppearance
        let copyNormalTint = NSColor(name: nil) { appearance in
            if mutedCopyTint {
                return OverviewTheme.isDark(appearance)
                    ? NSColor(srgbRed: 132.0 / 255.0, green: 142.0 / 255.0, blue: 162.0 / 255.0, alpha: 0.40)
                    : NSColor(srgbRed: 120.0 / 255.0, green: 132.0 / 255.0, blue: 150.0 / 255.0, alpha: 0.46)
            }
            let base = OverviewTheme.secondaryText(appearance)
            return base.withAlphaComponent(OverviewTheme.isDark(appearance) ? 0.48 : 0.45)
        }
        let copyHoverTint = NSColor(name: nil) { appearance in
            OverviewTheme.primaryText(appearance)
        }
        let copyBtn = HoverIconButton(
            symbolName: "doc.on.doc",
            tooltip: isInteractionDisabled ? L("overlay.bubble.generating") : L("overlay.tip.copyText"),
            tint: copyNormalTint,
            width: actionButtonWidth,
            height: actionButtonHeight,
            symbolPointSize: OverlayScale.f(11.0)
        )
        copyBtn.normalTintColor = copyNormalTint
        copyBtn.hoverTintColor = copyHoverTint
        copyBtn.isInteractive = !isInteractionDisabled
        copyBtn.target = self
        copyBtn.action = #selector(handleCopyTap)
        copyBtn.onHoverChanged = { [weak self] hovering in
            self?.handleActionButtonHoverChanged(hovering)
        }
        actionButtons.append(copyBtn)

        if showSendButton {
            actionCol.addArrangedSubview(sendBtn)
        }
        actionCol.addArrangedSubview(copyBtn)

        addSubview(textCol)
        addSubview(actionCol)

        self.setContentHuggingPriority(.required, for: .vertical)
        self.setContentCompressionResistancePriority(.required, for: .vertical)

        let textColBottomConstraint = isGenerating
            ? textCol.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalPad)
            : textCol.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -verticalPad)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: cardHeight),
            metaRow.widthAnchor.constraint(lessThanOrEqualTo: textCol.widthAnchor),

            actionCol.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionCol.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OverlayScale.s(6)),
            actionCol.widthAnchor.constraint(equalToConstant: actionButtonWidth),

            textCol.topAnchor.constraint(equalTo: topAnchor, constant: verticalPad),
            textCol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OverlayScale.s(8)),
            textCol.trailingAnchor.constraint(equalTo: actionCol.leadingAnchor, constant: -OverlayScale.s(8)),
            textColBottomConstraint,
        ])
    }

    /// 销毁时确保清理可能残留的完整提示词浮层
    deinit {
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 视图移出窗口时立即收起完整提示词浮层，防止列表刷新残留气泡
    /// - Parameter newWindow: 目标新窗口（移除时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// 精确判断当前提示词正文在限定行数或可视高度下是否发生截断省略
    /// - Returns: 实际折行行数超过上限或真实排版高度超出可视区域时返回 true
    private func isPromptTruncated() -> Bool {
        guard !isInteractionDisabled,
              let label = promptLabel,
              let attrStr = promptAttributedString,
              !item.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let availableWidth: CGFloat
        if label.bounds.width > 1 {
            let drawingW = label.cell?.drawingRect(forBounds: label.bounds).width ?? label.bounds.width
            availableWidth = drawingW > 1 ? drawingW : label.bounds.width
        } else {
            availableWidth = label.preferredMaxLayoutWidth
        }
        guard availableWidth > 1 else { return false }

        // 与 AppKit NSTextFieldCell 保持一致的 2pt 左右内边距，精确统计真实折行行数与完整排版高度
        let textStorage = NSTextStorage(attributedString: attrStr)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: availableWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 2.0
        textContainer.maximumNumberOfLines = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        var lineCount = 0
        var glyphIndex = 0
        let totalGlyphs = layoutManager.numberOfGlyphs
        while glyphIndex < totalGlyphs {
            var lineRange = NSRange(location: 0, length: 0)
            layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
            lineCount += 1
            if lineCount > promptMaxLines {
                return true
            }
            glyphIndex = NSMaxRange(lineRange)
        }

        if label.bounds.height > 1 {
            let usedRect = layoutManager.usedRect(for: textContainer)
            if usedRect.height > label.bounds.height + 1.0 {
                return true
            }
        }
        return false
    }

    /// 判断当前卡片局部坐标是否落在内部操作按钮（发送/复制/展开）范围内
    /// - Parameter localPoint: 卡片自身坐标系下的点
    /// - Returns: 位于任意可见操作按钮内返回 true
    private func isPointInActionButton(_ localPoint: NSPoint) -> Bool {
        for btn in actionButtons where !btn.isHidden {
            let ptInBtn = btn.convert(localPoint, from: self)
            if btn.bounds.contains(ptInBtn) {
                return true
            }
        }
        return false
    }

    /// 按需弹出完整提示词悬停浮层（仅在正文被截断且指针未停留在右侧操作按钮上时触发）
    private func showPromptTooltipIfNeeded() {
        guard !isInteractionDisabled, isHovered else { return }
        if isPromptTruncated() {
            // 截断时使用无延迟自定义浮层完整展示提示词，并临时禁用原生 tooltip 避免遮挡
            self.toolTip = nil
            let bubbleMaxWidth = max(OverlayScale.s(280), min(OverlayScale.s(420), bounds.width))
            FloatingTooltipPresenter.shared.scheduleShow(
                text: item.prompt,
                anchor: self,
                maxWidth: bubbleMaxWidth
            )
        } else {
            self.toolTip = defaultToolTip
        }
    }

    /// 子操作按钮悬停状态变化时协调气泡归属：从发送/复制按钮移回卡片正文区域时立即恢复完整提示词浮层
    /// - Parameter hoveringButton: 指针是否刚进入子操作按钮
    private func handleActionButtonHoverChanged(_ hoveringButton: Bool) {
        guard !hoveringButton, isHovered, !isInteractionDisabled, let win = window, win.isVisible else {
            return
        }
        let localPt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(localPt), !isPointInActionButton(localPt) else {
            return
        }
        showPromptTooltipIfNeeded()
    }

    /// 响应发送按钮点击
    @objc private func handleSendTap() {
        FloatingTooltipPresenter.shared.hide(for: self)
        onSend(item)
    }

    /// 响应复制文本按钮点击
    @objc private func handleCopyTap() {
        FloatingTooltipPresenter.shared.hide(for: self)
        onCopy(item)
    }

    /// 响应卡片内联「去授权」按钮点击
    @objc private func handleOpenAuthTap() {
        FloatingTooltipPresenter.shared.hide(for: self)
        onOpenAccessibility?()
    }

    /// 响应精简模式下切回完整模式的展开按钮点击
    @objc private func handleExpandCompactTap() {
        FloatingTooltipPresenter.shared.hide(for: self)
        onExpandCompact?()
    }

    /// 点击建议文本项目非按钮区域时一键填充到当前输入框（推理中禁用以防误发旧建议）
    /// - Parameter event: 鼠标抬起事件
    override func mouseUp(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        guard !isInteractionDisabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        onFill(item)
    }

    /// 更新悬停追踪区域；并在卡片刚渲染完成且鼠标已落入卡片范围内时同步初始悬停态与完整提示词气泡
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking {
            removeTrackingArea(old)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if !isInteractionDisabled && !isHidden,
           let win = window,
           win.isVisible {
            let localPt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            let pointerInside = bounds.contains(localPt)
            if pointerInside {
                options.insert(.assumeInside)
            }
            if pointerInside && !isHovered {
                isHovered = true
                updateBorderAndBackground()
                if !isPointInActionButton(localPt) {
                    showPromptTooltipIfNeeded()
                }
            } else if !pointerInside && isHovered {
                isHovered = false
                updateBorderAndBackground()
                FloatingTooltipPresenter.shared.hide(for: self)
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

    /// 悬停进入高亮建议项；预测禁用期间保持静默置灰不触发高亮或截断浮层
    override func mouseEntered(with event: NSEvent) {
        guard !isInteractionDisabled else {
            self.toolTip = defaultToolTip
            return
        }
        isHovered = true
        updateBorderAndBackground()
        let localPt = convert(event.locationInWindow, from: nil)
        if !isPointInActionButton(localPt) {
            showPromptTooltipIfNeeded()
        }
    }

    /// 悬停离开恢复建议项通透态并收起完整提示词浮层
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateBorderAndBackground()
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 系统亮暗主题变化时刷新底色与边框
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderAndBackground()
    }

    /// 同步建议项底色、边框与加粗标题标签文字色（预测禁用与已使用态整体置灰，未用态暗色纯白、浅色深灰保证可读）
    private func updateBorderAndBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isDisabled {
                tagLabel?.textColor = OverviewTheme.usedItemText()
                layer?.backgroundColor = OverviewTheme.usedItemBg(effectiveAppearance).cgColor
                layer?.borderColor = OverviewTheme.usedItemBorder(effectiveAppearance).cgColor
            } else if isUsed {
                tagLabel?.textColor = OverviewTheme.usedItemText()
                layer?.backgroundColor = (isHovered
                    ? OverviewTheme.usedItemHoverBg(effectiveAppearance)
                    : OverviewTheme.usedItemBg(effectiveAppearance)).cgColor
                layer?.borderColor = (isHovered
                    ? OverviewTheme.itemHoverBorder(effectiveAppearance)
                    : OverviewTheme.usedItemBorder(effectiveAppearance)).cgColor
            } else {
                tagLabel?.textColor = OverviewTheme.isDark(effectiveAppearance)
                    ? .white
                    : OverviewTheme.primaryText(effectiveAppearance)
                if isHovered {
                    layer?.backgroundColor = OverviewTheme.itemHoverBg(effectiveAppearance).cgColor
                    layer?.borderColor = OverviewTheme.itemHoverBorder(effectiveAppearance).cgColor
                } else if isRecommended {
                    layer?.backgroundColor = OverviewTheme.recommendedIdleBg(effectiveAppearance).cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                } else {
                    layer?.backgroundColor = NSColor.clear.cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                }
            }
        }
    }
}
