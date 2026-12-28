import Cocoa

/// 面向非激活确认气泡的紧凑圆角文字按钮，支持首次点击即响应与悬停态反馈
final class BubbleActionButton: NSButton {
    private let isDestructive: Bool
    private let baseWidth: CGFloat
    private let baseHeight: CGFloat
    private var widthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false

    /// 构造确认气泡内操作按钮
    /// - Parameters:
    ///   - title: 按钮文案（如「确定」「取消」）
    ///   - isDestructive: 是否为危险操作强调样式（珊瑚红）
    ///   - width: 100% 基准宽度（pt）
    ///   - height: 100% 基准高度（pt）
    init(title: String, isDestructive: Bool, width: CGFloat = 46, height: CGFloat = 22) {
        self.isDestructive = isDestructive
        self.baseWidth = width
        self.baseHeight = height
        super.init(frame: NSRect(x: 0, y: 0, width: OverlayScale.s(width), height: OverlayScale.s(height)))
        self.isBordered = false
        self.title = title
        self.font = OverlayScale.font(ofSize: 11, weight: isDestructive ? .semibold : .medium)
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(6)
        self.layer?.cornerCurve = .continuous
        self.layer?.borderWidth = isDestructive ? 0 : 1
        self.translatesAutoresizingMaskIntoConstraints = false
        let wc = self.widthAnchor.constraint(equalToConstant: OverlayScale.s(width))
        let hc = self.heightAnchor.constraint(equalToConstant: OverlayScale.s(height))
        self.widthConstraint = wc
        self.heightConstraint = hc
        NSLayoutConstraint.activate([wc, hc])
        updateAppearance()
    }

    /// 按当前 OverlayScale 与文案长度动态刷新按钮尺寸、圆角与字号（适配欧语/日语较长按钮文案）
    func applyScale() {
        let targetFont = OverlayScale.font(ofSize: 11, weight: isDestructive ? .semibold : .medium)
        font = targetFont
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: targetFont]).width)
        let adaptiveWidth = max(OverlayScale.s(baseWidth), textWidth + OverlayScale.s(14))
        widthConstraint?.constant = adaptiveWidth
        heightConstraint?.constant = OverlayScale.s(baseHeight)
        layer?.cornerRadius = OverlayScale.s(6)
        updateAppearance()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 保证在非激活悬浮面板中首次点击立即生效
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 更新悬停追踪区域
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

    /// 禁用时同步降低透明度并清除悬停状态，避免误导为可点击
    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isHovered = false
            }
            alphaValue = isEnabled ? 1.0 : 0.42
            updateAppearance()
        }
    }

    /// 鼠标移入高亮按钮
    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        updateAppearance()
    }

    /// 鼠标移出恢复按钮
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    /// 跟随亮暗主题刷新按钮底色、文字色与边框
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    /// 刷新按钮视觉样式
    private func updateAppearance() {
        let appearance = effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            let textColor: NSColor
            if isDestructive {
                let base = OverviewTheme.statusError(appearance)
                layer?.backgroundColor = base.withAlphaComponent(isHovered ? 1.0 : 0.88).cgColor
                layer?.borderColor = NSColor.clear.cgColor
                textColor = NSColor.white
            } else {
                let isDark = OverviewTheme.isDark(appearance)
                let bgAlpha: CGFloat = isHovered ? (isDark ? 0.14 : 0.10) : (isDark ? 0.06 : 0.04)
                layer?.backgroundColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(bgAlpha).cgColor
                layer?.borderColor = OverviewTheme.cardBorder(appearance).cgColor
                textColor = OverviewTheme.primaryText(appearance)
            }
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: font ?? NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: textColor,
                    .paragraphStyle: {
                        let ps = NSMutableParagraphStyle()
                        ps.alignment = .center
                        return ps
                    }(),
                ]
            )
        }
    }
}

/// 带指向小三角的轻量确认气泡（支持「确定 / 取消」、不抢焦点、点击外部或按 Esc 自动关闭）
final class ConfirmBubblePresenter: NSObject {
    /// 全局共享实例
    static let shared = ConfirmBubblePresenter()

    private let panel: NonActivatingPanel
    private let canvas: StatusBubbleCanvasView
    private let messageLabel: NSTextField
    private let cancelButton: BubbleActionButton
    private let confirmButton: BubbleActionButton
    private weak var currentAnchor: NSView?
    private var onConfirmHandler: (() -> Void)?
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?

    /// 初始化无焦点交互确认气泡面板
    private override init() {
        panel = NonActivatingPanel(contentRect: NSRect(x: 0, y: 0, width: 170, height: 68))
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = false
        panel.alphaValue = 0

        canvas = StatusBubbleCanvasView(frame: .zero)
        canvas.autoresizingMask = [.width, .height]

        messageLabel = NSTextField(labelWithString: "")
        messageLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingTail

        cancelButton = BubbleActionButton(title: L("common.cancel"), isDestructive: false)
        confirmButton = BubbleActionButton(title: L("common.confirm"), isDestructive: true)

        super.init()

        cancelButton.target = self
        cancelButton.action = #selector(handleCancelTap)
        confirmButton.target = self
        confirmButton.action = #selector(handleConfirmTap)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 6
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        let btnSpacer = NSView()
        btnSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        btnRow.addArrangedSubview(btnSpacer)
        btnRow.addArrangedSubview(cancelButton)
        btnRow.addArrangedSubview(confirmButton)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(messageLabel)
        stack.addArrangedSubview(btnRow)
        canvas.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -(canvas.arrowHeight + 9)),
            stack.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -11),
            btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        panel.contentView = canvas
    }

    /// 判断当前是否有任意确认气泡正在显示
    var isAnyVisible: Bool {
        panel.isVisible
    }

    /// 判断确认气泡当前是否正针对指定锚点展示
    /// - Parameter anchor: 锚点按钮视图
    /// - Returns: 正在显示且锚点匹配返回 true
    func isVisible(for anchor: NSView) -> Bool {
        panel.isVisible && currentAnchor === anchor
    }

    /// 在目标按钮正上方弹出带「确定 / 取消」的确认气泡
    /// - Parameters:
    ///   - message: 确认提示文案
    ///   - anchor: 触发气泡的锚点按钮
    ///   - topInset: 可选顶部透明留白内缩量（pt）；未传时自动读取可拖拽容器的 tooltipTopInsetProvider
    ///   - onConfirm: 点击「确定」后的回调
    func show(message: String, anchor: NSView, topInset: CGFloat? = nil, onConfirm: @escaping () -> Void) {
        guard let hostWindow = anchor.window, hostWindow.isVisible else {
            hide()
            return
        }

        FloatingTooltipPresenter.shared.hide()
        StatusBubblePresenter.shared.hide(animated: false)
        removeDismissMonitors()

        currentAnchor = anchor
        onConfirmHandler = onConfirm

        let appearance = hostWindow.effectiveAppearance
        messageLabel.font = OverlayScale.font(ofSize: 11.5, weight: .medium)
        messageLabel.stringValue = message
        messageLabel.textColor = OverviewTheme.primaryText(appearance)
        cancelButton.title = L("common.cancel")
        confirmButton.title = L("common.confirm")
        cancelButton.applyScale()
        confirmButton.applyScale()
        canvas.borderAccentColor = OverviewTheme.cardBorder(appearance)

        let textWidth = ceil(messageLabel.intrinsicContentSize.width)
        let btnFont = OverlayScale.font(ofSize: 11, weight: .semibold)
        let cancelW = max(OverlayScale.s(46), ceil((cancelButton.title as NSString).size(withAttributes: [.font: btnFont]).width) + OverlayScale.s(14))
        let confirmW = max(OverlayScale.s(46), ceil((confirmButton.title as NSString).size(withAttributes: [.font: btnFont]).width) + OverlayScale.s(14))
        let minButtonsWidth = cancelW + confirmW + OverlayScale.s(30)
        let width = max(OverlayScale.s(148), max(textWidth + OverlayScale.s(24), minButtonsWidth))
        let height: CGFloat = OverlayScale.s(64) + canvas.arrowHeight

        let anchorInWindow = anchor.convert(anchor.bounds, to: nil)
        let anchorOnScreen = hostWindow.convertToScreen(anchorInWindow)
        let center = NSPoint(x: anchorOnScreen.midX, y: anchorOnScreen.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? hostWindow.screen
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let resolvedTopInset = max(0, topInset ?? (anchor as? DraggableHeaderView)?.tooltipTopInsetProvider?() ?? 0)
        let gap: CGFloat = OverlayScale.s(3)
        var bubbleX = anchorOnScreen.midX - width / 2
        bubbleX = min(max(bubbleX, visible.minX + 8), max(visible.minX + 8, visible.maxX - width - 8))
        let bubbleY = min((anchorOnScreen.maxY - resolvedTopInset) + gap, visible.maxY - height - 6)

        canvas.pointerCenterX = anchorOnScreen.midX - bubbleX
        panel.setFrame(NSRect(x: bubbleX, y: bubbleY, width: width, height: height), display: true)
        canvas.needsDisplay = true

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1.0
        }

        installDismissMonitors()
    }

    /// 立即收起确认气泡并清理事件监听器
    func hide() {
        removeDismissMonitors()
        currentAnchor = nil
        onConfirmHandler = nil
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    /// 响应「取消」按钮点击
    @objc private func handleCancelTap() {
        hide()
    }

    /// 响应「确定」按钮点击，先收起气泡再执行确认回调
    @objc private func handleConfirmTap() {
        let handler = onConfirmHandler
        hide()
        handler?()
    }

    /// 注册全局与本地鼠标/键盘监听：点击气泡外区域或按下 Esc 时自动收起
    private func installDismissMonitors() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.panel.isVisible else { return }
            if !self.panel.frame.contains(NSEvent.mouseLocation) {
                self.hide()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self, self.panel.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.hide()
                    return nil
                }
                return event
            }
            let mouseLoc = NSEvent.mouseLocation
            if self.panel.frame.contains(mouseLoc) {
                return event
            }
            // 若点击落在当前锚点按钮自身，交给按钮的 toggle 逻辑收起，避免先关后又立刻重开
            if let anchor = self.currentAnchor, let hostWin = anchor.window {
                let anchorRect = hostWin.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                if anchorRect.contains(mouseLoc) {
                    return event
                }
            }
            self.hide()
            return event
        }
    }

    /// 注销全局与本地事件监听，防止气泡关闭后残留监听
    private func removeDismissMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
    }
}
