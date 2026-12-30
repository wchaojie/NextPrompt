import Cocoa

/// 轻量逐字打字机文本动画器：逐字输出文案、末尾跟随自定义配色方块光标（结束后缓慢闪烁且保持宽度零抖动），并通过回调同步当前内容以驱动气泡宽度动态变化
final class TypewriterTextAnimator {
    /// 单字基准间隔（秒，约 31 字/秒，兼顾轻快节奏与清晰逐字观感）
    private let perCharInterval: TimeInterval
    /// 单次打字总时长上限（秒，避免较长提示过度拖沓）
    private let maxDuration: TimeInterval
    /// 极短文案的最短动画时长（秒）
    private let minDuration: TimeInterval
    /// 打字完成后末尾方块光标缓慢闪烁的半周期（秒，约 1.16s 完成一次亮暗循环）
    private let blinkInterval: TimeInterval
    /// 动画驱动刷新间隔（约 60 FPS）
    private let tickInterval: TimeInterval = 1.0 / 60.0

    private weak var targetLabel: NSTextField?
    private var timer: Timer?
    private var generation: Int = 0
    private var characters: [Character] = []
    private var baseAttributes: [NSAttributedString.Key: Any] = [:]
    private var visibleCursorAttachment: NSAttributedString?
    private var hiddenCursorAttachment: NSAttributedString?
    private var completedVisibleAttr: NSAttributedString?
    private var completedHiddenAttr: NSAttributedString?
    private var onUpdate: ((NSAttributedString) -> Void)?
    private var startTime: TimeInterval = 0
    private var typingDuration: TimeInterval = 0
    private var lastRevealedCount: Int = 0
    private var lastCursorVisible: Bool = false

    /// 初始化打字机文本动画器
    /// - Parameters:
    ///   - perCharInterval: 单字基准间隔（秒，默认 0.032s）
    ///   - maxDuration: 总时长封顶（秒，默认 1.15s）
    ///   - minDuration: 最短时长下限（秒，默认 0.16s）
    ///   - blinkInterval: 末尾光标缓慢闪烁半周期（秒，默认 0.58s）
    init(
        perCharInterval: TimeInterval = 0.032,
        maxDuration: TimeInterval = 1.15,
        minDuration: TimeInterval = 0.16,
        blinkInterval: TimeInterval = 0.58
    ) {
        self.perCharInterval = perCharInterval
        self.maxDuration = maxDuration
        self.minDuration = minDuration
        self.blinkInterval = blinkInterval
    }

    /// 销毁前确保释放定时器
    deinit {
        stop()
    }

    /// 在目标文本标签上启动逐字打字机动画（末尾跟随桌宠配色方块光标，打完后转为缓慢闪烁），每帧内容变化时回调外层同步气泡宽度
    /// - Parameters:
    ///   - label: 目标 NSTextField
    ///   - text: 完整展示文案
    ///   - baseAttributes: 文本对应的字体、前景色与段落排版属性
    ///   - cursorColor: 可选方块光标填充色（用于匹配桌宠主色；未传入时默认沿用文字前景色）
    ///   - onUpdate: 显示内容变化时的同步回调，用于在弹窗首帧及逐字推进时更新气泡宽度与位置
    /// - Returns: 本次打字动画的预计总时长（秒）；未开启动画时返回 0
    @discardableResult
    func start(
        on label: NSTextField,
        text: String,
        baseAttributes: [NSAttributedString.Key: Any],
        cursorColor: NSColor? = nil,
        onUpdate: ((NSAttributedString) -> Void)? = nil
    ) -> TimeInterval {
        stop()
        let chars = Array(text)
        let totalChars = chars.count
        let font = (baseAttributes[.font] as? NSFont) ?? label.font ?? NSFont.systemFont(ofSize: 11, weight: .medium)
        let resolvedCursorColor = cursorColor
            ?? (baseAttributes[.foregroundColor] as? NSColor)
            ?? label.textColor
            ?? NSColor.labelColor
        let visibleCursor = Self.makeBlockCursorString(
            font: font,
            color: resolvedCursorColor.withAlphaComponent(0.96),
            baseAttributes: baseAttributes
        )
        let hiddenCursor = Self.makeBlockCursorString(
            font: font,
            color: NSColor.clear,
            baseAttributes: baseAttributes
        )

        // 尊重系统「减少动态效果」设置：直接展示完整文案与常亮方块光标，不启用逐字与闪烁动画
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fullAttr = NSMutableAttributedString(string: text, attributes: baseAttributes)
            fullAttr.append(visibleCursor)
            label.attributedStringValue = fullAttr
            onUpdate?(fullAttr)
            return 0
        }

        self.targetLabel = label
        self.characters = chars
        self.baseAttributes = baseAttributes
        self.visibleCursorAttachment = visibleCursor
        self.hiddenCursorAttachment = hiddenCursor
        self.onUpdate = onUpdate
        self.generation += 1
        let activeGen = self.generation

        guard totalChars > 1 else {
            let fullAttr = NSMutableAttributedString(string: text, attributes: baseAttributes)
            fullAttr.append(visibleCursor)
            label.attributedStringValue = fullAttr
            onUpdate?(fullAttr)
            beginBlinking(expectedGeneration: activeGen)
            return 0
        }

        self.typingDuration = min(maxDuration, max(minDuration, Double(totalChars) * perCharInterval))
        self.startTime = ProcessInfo.processInfo.systemUptime
        self.lastRevealedCount = 0
        self.lastCursorVisible = false

        // 窗口弹出首帧即渲染第 1 个字与跟随方块光标，并同步气泡初始紧凑宽度
        applyTypingState(revealedCount: 1)

        // 按 60Hz 检查真实经过时间，仅在字符数变化时触发重排与宽度更新
        let nextTimer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            self?.handleTypingTick(expectedGeneration: activeGen)
        }
        RunLoop.main.add(nextTimer, forMode: .common)
        self.timer = nextTimer
        return typingDuration
    }

    /// 立即停止当前打字与光标闪烁定时器并释放内部引用
    func stop() {
        timer?.invalidate()
        timer = nil
        generation += 1
        targetLabel = nil
        characters = []
        baseAttributes = [:]
        visibleCursorAttachment = nil
        hiddenCursorAttachment = nil
        completedVisibleAttr = nil
        completedHiddenAttr = nil
        onUpdate = nil
        lastRevealedCount = 0
        lastCursorVisible = false
    }

    /// 打字阶段定时帧回调：按真实耗时推进已打出字数，末字完成后切入低频缓慢闪烁阶段
    /// - Parameter expectedGeneration: 启动本次动画时记录的代际编号，用于忽略过期回调
    private func handleTypingTick(expectedGeneration: Int) {
        guard expectedGeneration == generation else { return }
        guard let label = targetLabel, label.window?.isVisible == true else {
            stop()
            return
        }

        let totalChars = characters.count
        guard totalChars > 1 else {
            stop()
            return
        }

        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startTime)
        if elapsed < typingDuration {
            let progress = typingDuration > 0 ? min(1.0, elapsed / typingDuration) : 1.0
            let targetCount = min(totalChars, 1 + Int(floor(progress * Double(totalChars - 1))))
            if targetCount > lastRevealedCount {
                applyTypingState(revealedCount: targetCount)
            }
            return
        }

        // 打完最后一个字后确保完整文本与实心光标已落位，再切入低频闪烁循环
        if lastRevealedCount < totalChars {
            applyTypingState(revealedCount: totalChars)
        }
        beginBlinking(expectedGeneration: expectedGeneration)
    }

    /// 渲染打字阶段的当前前缀文字与跟随实心方块光标，并通知外层更新气泡宽度
    /// - Parameter revealedCount: 当前已显示的字符数
    private func applyTypingState(revealedCount: Int) {
        guard let label = targetLabel, !characters.isEmpty else { return }
        let totalChars = characters.count
        let clamped = min(max(1, revealedCount), totalChars)
        lastRevealedCount = clamped
        lastCursorVisible = true

        let prefix = String(characters.prefix(clamped))
        let attributed = NSMutableAttributedString(string: prefix, attributes: baseAttributes)
        if let cursorAttr = visibleCursorAttachment {
            attributed.append(cursorAttr)
        }
        label.attributedStringValue = attributed
        onUpdate?(attributed)
    }

    /// 停用高频打字定时器并切换为低频缓慢闪烁定时器（使用等宽透明占位光标确保气泡宽度零抖动）
    /// - Parameter expectedGeneration: 当前动画代际编号
    private func beginBlinking(expectedGeneration: Int) {
        guard expectedGeneration == generation,
              let visibleCursor = visibleCursorAttachment,
              let hiddenCursor = hiddenCursorAttachment,
              !characters.isEmpty else {
            stop()
            return
        }

        timer?.invalidate()
        timer = nil
        // 闪烁阶段气泡宽度不再变化，及时释放外层布局回调引用
        onUpdate = nil

        let fullText = String(characters)
        let visibleAttr = NSMutableAttributedString(string: fullText, attributes: baseAttributes)
        visibleAttr.append(visibleCursor)
        let hiddenAttr = NSMutableAttributedString(string: fullText, attributes: baseAttributes)
        hiddenAttr.append(hiddenCursor)

        completedVisibleAttr = visibleAttr
        completedHiddenAttr = hiddenAttr
        lastCursorVisible = true

        let blinkTimer = Timer.scheduledTimer(withTimeInterval: blinkInterval, repeats: true) { [weak self] _ in
            self?.handleBlinkTick(expectedGeneration: expectedGeneration)
        }
        RunLoop.main.add(blinkTimer, forMode: .common)
        self.timer = blinkTimer
    }

    /// 缓慢闪烁定时回调：在实心方块光标与等宽透明占位光标之间交替切换
    /// - Parameter expectedGeneration: 启动本次动画时记录的代际编号
    private func handleBlinkTick(expectedGeneration: Int) {
        guard expectedGeneration == generation else { return }
        guard let label = targetLabel, label.window?.isVisible == true else {
            stop()
            return
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if let visibleAttr = completedVisibleAttr {
                label.attributedStringValue = visibleAttr
            }
            stop()
            return
        }

        lastCursorVisible.toggle()
        if let nextAttr = lastCursorVisible ? completedVisibleAttr : completedHiddenAttr {
            label.attributedStringValue = nextAttr
        }
    }

    /// 构造分辨率无关的矢量实心方块光标附件，精确对齐字号基线避免撑高行高或产生字形回退抖动
    /// - Parameters:
    ///   - font: 当前正文使用的字体
    ///   - color: 方块光标填充色（可见态为桌宠主色，隐形占位态为透明色）
    ///   - baseAttributes: 段落对齐等基础属性
    /// - Returns: 可直接拼接到正文末尾的属性字符串
    private static func makeBlockCursorString(
        font: NSFont,
        color: NSColor,
        baseAttributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let leadGap = max(1.5, round(font.pointSize * 0.16 * 2.0) / 2.0)
        let blockW = max(5.0, round(font.pointSize * 0.52 * 2.0) / 2.0)
        let blockH = max(8.0, round(font.pointSize * 0.88 * 2.0) / 2.0)
        let totalW = leadGap + blockW

        let image = NSImage(size: NSSize(width: totalW, height: blockH), flipped: false) { _ in
            if color.alphaComponent > 0.001 {
                color.setFill()
                let rect = NSRect(x: leadGap, y: 0, width: blockW, height: blockH)
                let radius = min(1.0, blockW * 0.18)
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }
            return true
        }

        let attachment = NSTextAttachment()
        attachment.image = image
        // 以字体升部与降部的视觉中线对齐方块光标，确保垂直居中且不撑高行高
        let visualMidY = (font.ascender + font.descender) * 0.48
        let originY = round((visualMidY - blockH * 0.5) * 2.0) / 2.0
        attachment.bounds = CGRect(x: 0, y: originY, width: totalW, height: blockH)

        let result = NSMutableAttributedString(attachment: attachment)
        if let pStyle = baseAttributes[.paragraphStyle] {
            result.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: result.length))
        }
        return result
    }
}

/// 面向非激活悬浮窗的轻量自定义 Hover Tooltip 浮层（解决原生 NSView.toolTip 在非激活面板下延迟或不显示的问题）
final class FloatingTooltipPresenter {
    /// 全局共享实例
    static let shared = FloatingTooltipPresenter()

    private let panel: NonActivatingPanel
    private let bgView: NSView
    private let label: NSTextField
    private let typewriterAnimator = TypewriterTextAnimator()
    private var showTimer: Timer?
    private weak var currentAnchor: NSView?
    private var currentTopInset: CGFloat = 0
    private var currentMaxWidth: CGFloat? = nil
    private var currentFontSize: CGFloat? = nil
    private var currentTypewriter: Bool = false
    private var currentCursorColorProvider: ((NSAppearance?) -> NSColor)? = nil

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
    ///   - fontSize: 可选多行折行模式下的基准字号（未缩放，默认 nil 使用 12pt 正文预览样式；传入如 11pt 保持紧凑提示风格）
    ///   - typewriter: 是否启用快速逐字打字机特效（默认关闭，桌宠头顶气泡开启）
    ///   - cursorColorProvider: 可选方块光标颜色解析回调（用于跟随桌宠主题色与亮暗外观）
    func scheduleShow(
        text: String,
        anchor: NSView,
        topInset: CGFloat = 0,
        maxWidth: CGFloat? = nil,
        fontSize: CGFloat? = nil,
        typewriter: Bool = false,
        cursorColorProvider: ((NSAppearance?) -> NSColor)? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ConfirmBubblePresenter.shared.isAnyVisible else {
            hide()
            return
        }
        StatusBubblePresenter.shared.hide(animated: false)
        typewriterAnimator.stop()
        showTimer?.invalidate()
        currentAnchor = anchor
        currentTopInset = max(0, topInset)
        currentMaxWidth = maxWidth
        currentFontSize = fontSize
        currentTypewriter = typewriter
        currentCursorColorProvider = cursorColorProvider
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
                maxWidth: self.currentMaxWidth,
                fontSize: self.currentFontSize,
                typewriter: self.currentTypewriter,
                cursorColorProvider: self.currentCursorColorProvider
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
        typewriterAnimator.stop()
        showTimer?.invalidate()
        showTimer = nil
        currentAnchor = nil
        currentMaxWidth = nil
        currentFontSize = nil
        currentTypewriter = false
        currentCursorColorProvider = nil
        panel.orderOut(nil)
    }

    /// 刷新颜色外观、计算屏幕安全坐标并显示提示气泡
    /// - Parameters:
    ///   - text: 提示文案
    ///   - anchor: 锚点视图
    ///   - hostWindow: 锚点所属悬浮窗
    ///   - topInset: 顶部透明留白内缩量（pt）
    ///   - maxWidth: 可选最大文本换行宽度（pt）
    ///   - fontSize: 可选多行折行模式下的基准字号（未缩放）
    ///   - typewriter: 是否以打字机特效逐字展示文本
    ///   - cursorColorProvider: 可选方块光标颜色解析回调
    private func present(
        text: String,
        anchor: NSView,
        hostWindow: NSWindow,
        topInset: CGFloat = 0,
        maxWidth: CGFloat? = nil,
        fontSize: CGFloat? = nil,
        typewriter: Bool = false,
        cursorColorProvider: ((NSAppearance?) -> NSColor)? = nil
    ) {
        typewriterAnimator.stop()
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
        let typewriterAttrs: [NSAttributedString.Key: Any]
        let resolvedWrapWidth: CGFloat?
        if let wrapLimit = maxWidth, wrapLimit > 40 {
            let safeWrapWidth = min(wrapLimit, max(160, visible.width - OverlayScale.s(40)))
            resolvedWrapWidth = safeWrapWidth
            let isCompactTip = (fontSize != nil)
            let textFont = OverlayScale.font(ofSize: fontSize ?? 12.0, weight: isCompactTip ? .medium : .regular)
            let textColor = OverviewTheme.primaryText(appearance)
            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = OverlayScale.s(isCompactTip ? 2.0 : 2.5)
            pStyle.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: textFont,
                .foregroundColor: textColor,
                .paragraphStyle: pStyle,
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            typewriterAttrs = attrs
            bgView.layer?.cornerRadius = OverlayScale.s(isCompactTip ? 6 : 8)
            label.font = textFont
            label.textColor = textColor
            label.alignment = .left
            label.usesSingleLineMode = false
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.cell?.isScrollable = false
            label.cell?.truncatesLastVisibleLine = false
            label.preferredMaxLayoutWidth = safeWrapWidth
            label.attributedStringValue = attrStr

            // 使用 TextKit 配合 NSTextFieldCell 相同的 2pt 左右内边距测量真实折行宽高，防止长多行提示词底部被裁切
            let textStorage = NSTextStorage(attributedString: attrStr)
            let layoutManager = NSLayoutManager()
            let textContainer = NSTextContainer(size: NSSize(width: safeWrapWidth, height: .greatestFiniteMagnitude))
            textContainer.lineFragmentPadding = 2.0
            textContainer.maximumNumberOfLines = 0
            layoutManager.addTextContainer(textContainer)
            textStorage.addLayoutManager(layoutManager)
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)

            width = ceil(min(safeWrapWidth, usedRect.width)) + 16 + OverlayScale.s(4)
            let maxPanelHeight = max(OverlayScale.s(80), visible.height - OverlayScale.s(32))
            let verticalPad = 8 + OverlayScale.s(isCompactTip ? 4 : 6)
            height = min(maxPanelHeight, max(OverlayScale.s(isCompactTip ? 24 : 28), ceil(usedRect.height) + verticalPad))
        } else {
            resolvedWrapWidth = nil
            let textFont = OverlayScale.font(ofSize: 11, weight: .medium)
            let textColor = OverviewTheme.primaryText(appearance)
            let isMultiline = text.contains("\n")
            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = isMultiline ? .left : .center
            pStyle.lineBreakMode = .byTruncatingTail
            typewriterAttrs = [
                .font: textFont,
                .foregroundColor: textColor,
                .paragraphStyle: pStyle,
            ]
            bgView.layer?.cornerRadius = OverlayScale.s(6)
            label.font = textFont
            label.textColor = textColor
            label.alignment = isMultiline ? .left : .center
            label.lineBreakMode = .byTruncatingTail
            label.preferredMaxLayoutWidth = 0
            label.stringValue = text

            let measuredSize: NSSize
            if isMultiline {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: textFont,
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

        /// 按给定气泡宽度计算居中于锚点且不越界的窗口 frame 并立即刷新
        /// - Parameter targetWidth: 目标气泡宽度（pt）
        let applyBubbleWidth: (CGFloat) -> Void = { [weak self] targetWidth in
            guard let self = self else { return }
            let maxScreenWidth = max(OverlayScale.s(80), visible.width - 16)
            let clampedWidth = min(maxScreenWidth, max(OverlayScale.s(36), targetWidth))
            var x = anchorOnScreen.midX - clampedWidth / 2
            x = min(max(x, visible.minX + 8), max(visible.minX + 8, visible.maxX - clampedWidth - 8))
            self.panel.setFrame(NSRect(x: x, y: y, width: clampedWidth, height: height), display: true)
        }

        if typewriter {
            let horizontalPad = max(20.0, OverlayScale.s(22))
            let resolvedCursorColor = cursorColorProvider?(appearance)
            typewriterAnimator.start(
                on: label,
                text: text,
                baseAttributes: typewriterAttrs,
                cursorColor: resolvedCursorColor
            ) { [weak self] currentAttr in
                guard let self = self else { return }
                let measuredWidth: CGFloat
                if let wrapLimit = resolvedWrapWidth {
                    let rect = currentAttr.boundingRect(
                        with: NSSize(width: wrapLimit, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading]
                    )
                    measuredWidth = min(wrapLimit, ceil(rect.width))
                } else {
                    measuredWidth = max(ceil(currentAttr.size().width), ceil(self.label.intrinsicContentSize.width))
                }
                applyBubbleWidth(measuredWidth + horizontalPad)
            }
        } else {
            applyBubbleWidth(width)
        }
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
    private let typewriterAnimator = TypewriterTextAnimator()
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
    ///   - cursorColor: 可选打字机方块光标颜色（用于跟随当前桌宠配色）
    func show(
        message: String,
        status: OverlayVisualStatus,
        anchorWindow: NSWindow,
        shadowInset: CGFloat,
        topInset: CGFloat = 0,
        duration: TimeInterval = 3.0,
        cursorColor: NSColor? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, anchorWindow.isVisible else {
            hide(animated: false)
            return
        }

        FloatingTooltipPresenter.shared.hide()
        typewriterAnimator.stop()
        dismissTimer?.invalidate()
        generation += 1
        let currentGen = generation

        let appearance = anchorWindow.effectiveAppearance
        let accent = status.iconColor(appearance)
        let textFont = OverlayScale.font(ofSize: 11.5, weight: .medium)
        let textColor = OverviewTheme.primaryText(appearance)
        let pStyle = NSMutableParagraphStyle()
        pStyle.alignment = .left
        pStyle.lineBreakMode = .byTruncatingTail
        let typewriterAttrs: [NSAttributedString.Key: Any] = [
            .font: textFont,
            .foregroundColor: textColor,
            .paragraphStyle: pStyle,
        ]

        dotView.layer?.backgroundColor = accent.cgColor
        label.font = textFont
        label.textColor = textColor
        label.stringValue = trimmed
        canvas.borderAccentColor = status.collapsedBorderColor(appearance) ?? OverviewTheme.cardBorder(appearance)

        let textSize = label.intrinsicContentSize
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
        let bubbleY = min((iconRect.maxY - max(0, topInset)) + gap, visible.maxY - height - 6)
        let horizontalPad = max(38.0, OverlayScale.s(40))
        let minBubbleWidth = max(48.0, OverlayScale.s(54))
        let maxBubbleWidth = max(minBubbleWidth, visible.width - 16)

        // 气泡宽度随已打出文字与方块光标实时伸展，同时始终保持底部小三角精准指向桌宠中心
        let typingDuration = typewriterAnimator.start(
            on: label,
            text: trimmed,
            baseAttributes: typewriterAttrs,
            cursorColor: cursorColor
        ) { [weak self] currentAttr in
            guard let self = self else { return }
            let measuredTextW = max(ceil(currentAttr.size().width), ceil(self.label.intrinsicContentSize.width))
            let targetWidth = min(maxBubbleWidth, max(minBubbleWidth, measuredTextW + horizontalPad))
            var bubbleX = iconRect.midX - targetWidth / 2
            bubbleX = min(max(bubbleX, visible.minX + 8), max(visible.minX + 8, visible.maxX - targetWidth - 8))
            self.canvas.pointerCenterX = iconRect.midX - bubbleX
            self.panel.setFrame(NSRect(x: bubbleX, y: bubbleY, width: targetWidth, height: height), display: true)
            self.canvas.needsDisplay = true
        }

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }

        // 确保文字全部打出后至少留出 1.8 秒稳定阅读时间
        let effectiveDuration = max(duration, typingDuration + 1.8)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: effectiveDuration, repeats: false) { [weak self] _ in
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
        typewriterAnimator.stop()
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
