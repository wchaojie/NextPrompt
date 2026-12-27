import Cocoa

/// 面向非激活悬浮窗的轻量自定义 Hover Tooltip 浮层（解决原生 NSView.toolTip 在非激活面板下延迟或不显示的问题）
final class FloatingTooltipPresenter {
    /// 全局共享实例
    static let shared = FloatingTooltipPresenter()

    private let panel: NonActivatingPanel
    private let bgView: NSView
    private let label: NSTextField
    private var showTimer: Timer?
    private weak var currentAnchor: NSView?
    private var currentTopInset: CGFloat = 0
    private var currentMaxWidth: CGFloat? = nil

    /// 初始化无焦点、鼠标穿透、与 Overview 风格一致的圆角提示气泡面板
    private init() {
        panel = NonActivatingPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 24))
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true

        bgView = NSView(frame: .zero)
        bgView.wantsLayer = true
        bgView.layer?.cornerRadius = 6
        bgView.layer?.cornerCurve = .continuous
        bgView.layer?.borderWidth = 1
        bgView.autoresizingMask = [.width, .height]

        label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.usesSingleLineMode = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        bgView.addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: bgView.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bgView.bottomAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: bgView.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: bgView.trailingAnchor, constant: -8),
        ])

        panel.contentView = bgView
    }

    /// 计划在短防抖延迟后，于锚点视图正上方（空间不足时自动翻转至下方）弹出提示信息
    /// - Parameters:
    ///   - text: 提示文案
    ///   - anchor: 悬停中的锚点视图
    ///   - topInset: 可选顶部透明留白内缩量（pt，用于带大留白画布的桌宠让气泡贴近可见本体）
    ///   - maxWidth: 可选最大文本宽度（pt）；传入后按该宽度自动折行左对齐展示完整长文本
    func scheduleShow(text: String, anchor: NSView, topInset: CGFloat = 0, maxWidth: CGFloat? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ConfirmBubblePresenter.shared.isAnyVisible else {
            hide()
            return
        }
        StatusBubblePresenter.shared.hide(animated: false)
        showTimer?.invalidate()
        currentAnchor = anchor
        currentTopInset = max(0, topInset)
        currentMaxWidth = maxWidth
        showTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: false) { [weak self, weak anchor] _ in
            guard let self = self,
                  let anchor = anchor,
                  self.currentAnchor === anchor,
                  let hostWin = anchor.window,
                  hostWin.isVisible else {
                return
            }
            self.present(
                text: trimmed,
                anchor: anchor,
                hostWindow: hostWin,
                topInset: self.currentTopInset,
                maxWidth: self.currentMaxWidth
            )
        }
        if let timer = showTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// 立即收起提示浮层（若指定 anchor 则仅在匹配当前锚点时收起）
    /// - Parameter anchor: 可选锚点按钮
    func hide(for anchor: NSView? = nil) {
        if let anchor = anchor, currentAnchor !== anchor {
            return
        }
        showTimer?.invalidate()
        showTimer = nil
        currentAnchor = nil
        currentMaxWidth = nil
        panel.orderOut(nil)
    }

    /// 刷新颜色外观、计算屏幕安全坐标并显示提示气泡
    /// - Parameters:
    ///   - text: 提示文案
    ///   - anchor: 锚点视图
    ///   - hostWindow: 锚点所属悬浮窗
    ///   - topInset: 顶部透明留白内缩量（pt）
    ///   - maxWidth: 可选最大文本换行宽度（pt）
    private func present(text: String, anchor: NSView, hostWindow: NSWindow, topInset: CGFloat = 0, maxWidth: CGFloat? = nil) {
        let appearance = hostWindow.effectiveAppearance
        let isDark = OverviewTheme.isDark(appearance)
        appearance.performAsCurrentDrawingAppearance {
            bgView.layer?.backgroundColor = (isDark
                ? NSColor(srgbRed: 32.0 / 255.0, green: 36.0 / 255.0, blue: 52.0 / 255.0, alpha: 0.96)
                : NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.97)
            ).cgColor
            bgView.layer?.borderColor = OverviewTheme.cardBorder(appearance).cgColor
        }

        let anchorInWindow = anchor.convert(anchor.bounds, to: nil)
        let anchorOnScreen = hostWindow.convertToScreen(anchorInWindow)

        let center = NSPoint(x: anchorOnScreen.midX, y: anchorOnScreen.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? hostWindow.screen
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let width: CGFloat
        let height: CGFloat
        if let wrapLimit = maxWidth, wrapLimit > 40 {
            let safeWrapWidth = min(wrapLimit, max(160, visible.width - OverlayScale.s(40)))
            let textFont = OverlayScale.font(ofSize: 12.0, weight: .regular)
            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = OverlayScale.s(2.5)
            pStyle.lineBreakMode = .byWordWrapping
            let attrStr = NSAttributedString(
                string: text,
                attributes: [
                    .font: textFont,
                    .foregroundColor: OverviewTheme.primaryText(appearance),
                    .paragraphStyle: pStyle,
                ]
            )
            bgView.layer?.cornerRadius = OverlayScale.s(8)
            label.font = textFont
            label.textColor = OverviewTheme.primaryText(appearance)
            label.alignment = .left
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.cell?.truncatesLastVisibleLine = false
            label.preferredMaxLayoutWidth = safeWrapWidth
            label.attributedStringValue = attrStr

            let rect = attrStr.boundingRect(
                with: NSSize(width: safeWrapWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            width = ceil(min(safeWrapWidth, rect.width)) + OverlayScale.s(20)
            let maxPanelHeight = max(OverlayScale.s(80), visible.height - OverlayScale.s(32))
            height = min(maxPanelHeight, max(OverlayScale.s(28), ceil(rect.height) + OverlayScale.s(14)))
        } else {
            bgView.layer?.cornerRadius = OverlayScale.s(6)
            label.font = OverlayScale.font(ofSize: 11, weight: .medium)
            let isMultiline = text.contains("\n")
            label.textColor = OverviewTheme.primaryText(appearance)
            label.alignment = isMultiline ? .left : .center
            label.lineBreakMode = .byTruncatingTail
            label.preferredMaxLayoutWidth = 0
            label.stringValue = text

            let measuredSize: NSSize
            if isMultiline {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: label.font ?? OverlayScale.font(ofSize: 11, weight: .medium),
                ]
                let lines = text.components(separatedBy: "\n")
                var maxLineW: CGFloat = 0
                var totalH: CGFloat = 0
                for (idx, line) in lines.enumerated() {
                    let sz = (line as NSString).size(withAttributes: attrs)
                    maxLineW = max(maxLineW, sz.width)
                    totalH += sz.height + (idx > 0 ? OverlayScale.s(2) : 0)
                }
                measuredSize = NSSize(width: maxLineW, height: totalH)
            } else {
                measuredSize = label.intrinsicContentSize
            }
            width = ceil(measuredSize.width) + OverlayScale.s(20)
            height = max(OverlayScale.s(24), ceil(measuredSize.height) + OverlayScale.s(10))
        }

        let gap: CGFloat = OverlayScale.s(4)
        var x = anchorOnScreen.midX - width / 2
        x = min(max(x, visible.minX + 8), max(visible.minX + 8, visible.maxX - width - 8))

        // 默认显示在锚点可见顶部上方（扣除可选透明留白 topInset），若超出屏幕顶部则自动翻转至下方
        var y = (anchorOnScreen.maxY - topInset) + gap
        if y + height > visible.maxY - 6 {
            let belowY = anchorOnScreen.minY - height - gap
            if belowY >= visible.minY + 6 {
                y = belowY
            } else {
                y = max(visible.minY + 6, visible.maxY - height - 6)
            }
        }

        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }
}

/// 自绘带底部指向小三角的一体化圆角气泡视图，避免三角与圆角框接缝错位
final class StatusBubbleCanvasView: NSView {
    /// 小三角底边宽度
    let arrowWidth: CGFloat = 10
    /// 小三角高度
    let arrowHeight: CGFloat = 6
    /// 气泡圆角半径
    let cornerRadius: CGFloat = 8
    /// 小三角顶点相对本视图左边缘的水平中心位置
    var pointerCenterX: CGFloat = 60 {
        didSet { needsDisplay = true }
    }
    /// 边框强调色
    var borderAccentColor: NSColor? = nil {
        didSet { needsDisplay = true }
    }

    /// 使用单条连续 NSBezierPath 绘制带底部指针的气泡底色与 1px 细描边
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let isDark = OverviewTheme.isDark(effectiveAppearance)
        let bodyRect = NSRect(
            x: 0.5,
            y: arrowHeight + 0.5,
            width: max(20, bounds.width - 1),
            height: max(16, bounds.height - arrowHeight - 1)
        )
        let r = min(cornerRadius, bodyRect.height / 2, bodyRect.width / 2)
        let halfArrow = arrowWidth / 2
        let clampedCenter = min(
            max(pointerCenterX, bodyRect.minX + r + halfArrow + 2),
            bodyRect.maxX - r - halfArrow - 2
        )

        let path = NSBezierPath()
        // 从左下圆角终点顺底边向右画到底部小三角
        path.move(to: NSPoint(x: bodyRect.minX + r, y: bodyRect.minY))
        path.line(to: NSPoint(x: clampedCenter - halfArrow, y: bodyRect.minY))
        path.line(to: NSPoint(x: clampedCenter, y: 0.5))
        path.line(to: NSPoint(x: clampedCenter + halfArrow, y: bodyRect.minY))
        path.line(to: NSPoint(x: bodyRect.maxX - r, y: bodyRect.minY))

        // 右下圆角
        path.appendArc(
            withCenter: NSPoint(x: bodyRect.maxX - r, y: bodyRect.minY + r),
            radius: r,
            startAngle: 270,
            endAngle: 360,
            clockwise: false
        )
        // 右边 -> 右上圆角
        path.line(to: NSPoint(x: bodyRect.maxX, y: bodyRect.maxY - r))
        path.appendArc(
            withCenter: NSPoint(x: bodyRect.maxX - r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: 0,
            endAngle: 90,
            clockwise: false
        )
        // 顶边 -> 左上圆角
        path.line(to: NSPoint(x: bodyRect.minX + r, y: bodyRect.maxY))
        path.appendArc(
            withCenter: NSPoint(x: bodyRect.minX + r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: 90,
            endAngle: 180,
            clockwise: false
        )
        // 左边 -> 左下圆角
        path.line(to: NSPoint(x: bodyRect.minX, y: bodyRect.minY + r))
        path.appendArc(
            withCenter: NSPoint(x: bodyRect.minX + r, y: bodyRect.minY + r),
            radius: r,
            startAngle: 180,
            endAngle: 270,
            clockwise: false
        )
        path.close()

        let fillColor = isDark
            ? NSColor(srgbRed: 46.0 / 255.0, green: 50.0 / 255.0, blue: 68.0 / 255.0, alpha: 0.96)
            : NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.97)
        fillColor.setFill()
        path.fill()

        path.lineWidth = 1.0
        (borderAccentColor ?? OverviewTheme.cardBorder(effectiveAppearance)).setStroke()
        path.stroke()
    }
}

/// 最小化图标正上方的状态变化提示气泡控制器（状态改变时淡入展示，默认 3 秒后自动淡出消失）
final class StatusBubblePresenter {
    /// 全局共享实例
    static let shared = StatusBubblePresenter()

    private let panel: NonActivatingPanel
    private let canvas: StatusBubbleCanvasView
    private let dotView: NSView
    private let label: NSTextField
    private var dismissTimer: Timer?
    private var generation: Int = 0

    /// 初始化无焦点、鼠标穿透的顶部状态气泡面板
    private init() {
        panel = NonActivatingPanel(contentRect: NSRect(x: 0, y: 0, width: 140, height: 34))
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0

        canvas = StatusBubbleCanvasView(frame: .zero)
        canvas.autoresizingMask = [.width, .height]

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(row)

        dotView = NSView()
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),
        ])

        label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byTruncatingTail

        row.addArrangedSubview(dotView)
        row.addArrangedSubview(label)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -(canvas.arrowHeight + 6)),
            row.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -10),
        ])

        panel.contentView = canvas
    }

    /// 在最小化圆形图标正上方弹出状态变化气泡，并在 duration 秒后自动淡出消失
    /// - Parameters:
    ///   - message: 状态提示文案
    ///   - status: 目标视觉状态（决定状态圆点与细描边色）
    ///   - anchorWindow: 最小化图标所属悬浮窗
    ///   - shadowInset: 悬浮窗四周透明阴影边距
    ///   - topInset: 顶部透明留白内缩量（pt，用于让气泡贴近桌宠实际可见头部）
    ///   - duration: 自动消失时长（秒，默认 3.0）
    func show(
        message: String,
        status: OverlayVisualStatus,
        anchorWindow: NSWindow,
        shadowInset: CGFloat,
        topInset: CGFloat = 0,
        duration: TimeInterval = 3.0
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, anchorWindow.isVisible else {
            hide(animated: false)
            return
        }

        FloatingTooltipPresenter.shared.hide()
        dismissTimer?.invalidate()
        generation += 1
        let currentGen = generation

        let appearance = anchorWindow.effectiveAppearance
        let accent = status.iconColor(appearance)
        dotView.layer?.backgroundColor = accent.cgColor
        label.font = OverlayScale.font(ofSize: 11.5, weight: .medium)
        label.textColor = OverviewTheme.primaryText(appearance)
        label.stringValue = trimmed
        canvas.borderAccentColor = status.collapsedBorderColor(appearance) ?? OverviewTheme.cardBorder(appearance)

        let textSize = label.intrinsicContentSize
        let width = max(OverlayScale.s(72), ceil(textSize.width) + OverlayScale.s(34))
        let height = max(OverlayScale.s(32), ceil(textSize.height) + OverlayScale.s(12) + canvas.arrowHeight)

        // 计算圆形图标真实可见矩形（剥离四周 shadowInset 透明边距）
        let winFrame = anchorWindow.frame
        let iconRect = winFrame.insetBy(dx: shadowInset, dy: shadowInset)
        let center = NSPoint(x: iconRect.midX, y: iconRect.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? anchorWindow.screen
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let gap: CGFloat = OverlayScale.s(3)
        var bubbleX = iconRect.midX - width / 2
        bubbleX = min(max(bubbleX, visible.minX + 8), max(visible.minX + 8, visible.maxX - width - 8))
        let bubbleY = min((iconRect.maxY - max(0, topInset)) + gap, visible.maxY - height - 6)

        canvas.pointerCenterX = iconRect.midX - bubbleX
        panel.setFrame(NSRect(x: bubbleX, y: bubbleY, width: width, height: height), display: true)
        canvas.needsDisplay = true

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }

        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self = self, self.generation == currentGen else { return }
            self.hide(animated: true)
        }
        if let timer = dismissTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// 隐藏状态气泡（支持柔和淡出或立即收起）
    /// - Parameter animated: 是否使用淡出动画
    func hide(animated: Bool = false) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        generation += 1
        let hideGen = generation
        guard panel.isVisible else {
            panel.alphaValue = 0
            return
        }
        if !animated {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.generation == hideGen else { return }
            self.panel.orderOut(nil)
        })
    }
}
