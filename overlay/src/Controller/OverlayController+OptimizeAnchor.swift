import ApplicationServices
import Cocoa
import Foundation

// MARK: - 输入框跟随优化小图标视图

/// 贴靠在 Antigravity APP / IDE 聊天输入框文字右上方的无边框半透明毛玻璃圆形优化浮标（白色星芒图标，点击不抢焦点）
final class OptimizeAnchorButtonView: NSView {
    /// 点击浮标触发的回调
    var onClick: (() -> Void)?

    private let effectView = NSVisualEffectView()
    private let tintView = NSView()
    private let iconView = NSImageView()
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    private var isPressed: Bool = false
    private var lastMaskSize: NSSize = .zero

    /// 初始化无边框半透明毛玻璃圆形优化浮标视图
    /// - Parameter frameRect: 初始尺寸
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .circular
        layer?.borderWidth = 0
        layer?.masksToBounds = true

        // 底层实时毛玻璃（自身与父层双重正圆裁剪 + 抗锯齿圆形 maskImage，彻底消除四个方角）
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerCurve = .circular
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        // 中间轻薄半透明柔光层，保证深浅背景下白色图标均清晰通透
        tintView.wantsLayer = true
        tintView.layer?.cornerCurve = .circular
        tintView.layer?.masksToBounds = true
        tintView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintView)

        // 顶层纯白星芒图标
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),

            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),
            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),

            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])

        refreshVisualStyle()
    }

    /// 销毁时清理可能残留的悬停提示气泡
    deinit {
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 视图移出窗口时收起悬停提示气泡
    /// - Parameter newWindow: 目标窗口（移出时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 首次点击立即触发，不要求先激活悬浮窗
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 生成抗锯齿正圆遮罩，用于 NSVisualEffectView 的圆形毛玻璃裁剪
    /// - Parameter size: 目标遮罩尺寸
    /// - Returns: 圆形遮罩 NSImage
    private static func makeCircleMaskImage(size: NSSize) -> NSImage {
        let w = max(2, size.width)
        let h = max(2, size.height)
        return NSImage(size: NSSize(width: w, height: h), flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.25, dy: 0.25)).fill()
            return true
        }
    }

    /// 保持圆形裁剪与毛玻璃遮罩随尺寸同步更新（三层同步圆角 + CAShapeLayer 正圆遮罩彻底消除方角）
    override func layout() {
        super.layout()
        let radius = min(bounds.width, bounds.height) / 2.0
        layer?.cornerRadius = radius
        effectView.layer?.cornerRadius = radius
        tintView.layer?.cornerRadius = radius
        if bounds.size.width > 1 && bounds.size.height > 1 && bounds.size != lastMaskSize {
            lastMaskSize = bounds.size
            effectView.maskImage = Self.makeCircleMaskImage(size: bounds.size)
            let circleMask = CAShapeLayer()
            circleMask.path = CGPath(ellipseIn: bounds, transform: nil)
            layer?.mask = circleMask
        }
    }

    /// 外观模式变化时立即同步毛玻璃外观与柔光底色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshVisualStyle()
    }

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

    /// 鼠标移入高亮浮标并弹出自定义无延迟提示气泡（含动态快捷键）
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshVisualStyle()
        FloatingTooltipPresenter.shared.scheduleShow(text: currentTooltipText(), anchor: self)
    }

    /// 鼠标移出恢复常态并立即收起提示气泡
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        refreshVisualStyle()
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 鼠标按下反馈并收起悬停气泡
    override func mouseDown(with event: NSEvent) {
        isPressed = true
        FloatingTooltipPresenter.shared.hide(for: self)
        refreshVisualStyle()
    }

    /// 鼠标在按钮范围内抬起时触发优化回调
    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let shouldFire = isPressed && bounds.contains(local)
        isPressed = false
        refreshVisualStyle()
        if shouldFire {
            onClick?()
        }
    }

    /// 生成当前本地化悬停提示文案（包含动态快捷键，例如「优化当前提示词（右⌘E）」）
    /// - Returns: 完整提示文案
    private func currentTooltipText() -> String {
        let sc = OverlayShortcutConfig.current.display(for: .optimizePrompt)
        return ShortcutBinding.tooltip(L("overlay.tip.optimizePrompt"), shortcut: sc)
    }

    /// 禁用原生延迟 toolTip，统一交由 FloatingTooltipPresenter 展示无延迟气泡
    func updateTooltip() {
        self.toolTip = nil
    }

    /// 根据当前明暗外观、悬停与按压态刷新无边框半透明毛玻璃柔光层与白色星芒图标
    func refreshVisualStyle() {
        updateTooltip()
        let symbolCfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: L("overlay.tip.optimizePrompt"))?
            .withSymbolConfiguration(symbolCfg)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = OverviewTheme.isDark(effectiveAppearance)
            let tintColor: NSColor
            let iconAlpha: CGFloat
            if isPressed {
                tintColor = isDark
                    ? NSColor.white.withAlphaComponent(0.24)
                    : NSColor.black.withAlphaComponent(0.42)
                iconAlpha = 1.0
            } else if isHovered {
                tintColor = isDark
                    ? NSColor.white.withAlphaComponent(0.16)
                    : NSColor.black.withAlphaComponent(0.32)
                iconAlpha = 1.0
            } else {
                tintColor = isDark
                    ? NSColor.white.withAlphaComponent(0.08)
                    : NSColor.black.withAlphaComponent(0.22)
                iconAlpha = 0.90
            }
            tintView.layer?.backgroundColor = tintColor.cgColor
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = NSColor.white.withAlphaComponent(iconAlpha)
        }
    }
}

// MARK: - 输入框跟随浮标定位与 AXObserver 生命周期管理

extension OverlayController {
    /// 浮标圆形按钮基准边长（pt）
    private static let anchorButtonSize: CGFloat = 22.0
    /// 浮标窗口四周柔和阴影安全边距（pt）
    private static let anchorShadowPad: CGFloat = 4.0

    /// 初始化独立不抢焦点的输入框跟随浮标窗口（默认隐藏，仅前台命中合法聊天输入框时显露）
    func setupOptimizeAnchor() {
        let total = Self.anchorButtonSize + Self.anchorShadowPad * 2
        let rect = NSRect(x: 0, y: 0, width: total, height: total)
        let anchorWin = NonActivatingPanel(contentRect: rect)
        anchorWin.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        anchorWin.appearance = OverlayAppearanceMode.from(windowState.appearanceMode).nsAppearance

        let canvas = NSView(frame: rect)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.clear.cgColor
        canvas.autoresizingMask = [.width, .height]

        let btn = OptimizeAnchorButtonView(frame: NSRect(x: 0, y: 0, width: Self.anchorButtonSize, height: Self.anchorButtonSize))
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.onClick = { [weak self] in
            self?.handleOptimizePromptTap()
        }
        canvas.addSubview(btn)

        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: Self.anchorButtonSize),
            btn.heightAnchor.constraint(equalToConstant: Self.anchorButtonSize),
            btn.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            btn.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
        ])

        anchorWin.contentView = canvas
        anchorWin.orderOut(nil)

        self.optimizeAnchorPanel = anchorWin
        self.optimizeAnchorButton = btn
    }

    /// 退出应用时释放跟随浮标定时器、AXObserver 与缓存引用
    func teardownOptimizeAnchor() {
        stopOptimizeAnchorTracking()
        optimizeAnchorPanel?.orderOut(nil)
        optimizeAnchorPanel = nil
        optimizeAnchorButton = nil
    }

    /// 立即隐藏跟随浮标并收起其悬停提示气泡（不清空缓存，便于退出优化视图后秒级恢复）
    func hideOptimizeAnchor() {
        if let btn = optimizeAnchorButton {
            FloatingTooltipPresenter.shared.hide(for: btn)
        }
        optimizeAnchorPanel?.orderOut(nil)
    }

    /// 停止前台轻检定时器、即时合并定时器、按键监听与 AXObserver 订阅，并清空缓存输入框引用
    private func stopOptimizeAnchorTracking() {
        hotkeyManager?.shouldNotifyPassthroughKeyDown = false
        optimizeAnchorTimer?.invalidate()
        optimizeAnchorTimer = nil
        optimizeAnchorDebounceTimer?.invalidate()
        optimizeAnchorDebounceTimer = nil
        detachOptimizeAnchorObserver()
        cachedAnchorInputElement = nil
        cachedAnchorInputPid = 0
    }

    /// 销毁当前挂载在目标应用上的 AXObserver
    private func detachOptimizeAnchorObserver() {
        if let obs = optimizeAnchorObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            optimizeAnchorObserver = nil
        }
        optimizeAnchorObservedPid = 0
    }

    /// 为指定 Antigravity APP / IDE 进程挂载 AXObserver，实时响应窗口移动、缩放与焦点变化
    /// - Parameter pid: 目标应用进程 ID
    private func attachOptimizeAnchorObserver(pid: pid_t) {
        guard pid > 0 else { return }
        if optimizeAnchorObserver != nil && optimizeAnchorObservedPid == pid {
            return
        }
        detachOptimizeAnchorObserver()

        var observer: AXObserver?
        let err = AXObserverCreate(pid, Self.optimizeAnchorAXCallback, &observer)
        guard err == .success, let obs = observer else {
            return
        }

        let axApp = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXValueChangedNotification,
            kAXSelectedTextChangedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXFocusedWindowChangedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXUIElementDestroyedNotification,
        ]
        for name in notifications {
            AXObserverAddNotification(obs, axApp, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        optimizeAnchorObserver = obs
        optimizeAnchorObservedPid = pid
    }

    /// AXObserver 原生回调：切回主线程同步刷新浮标（打字/选区变动走单帧即时合并，窗口移动/缩放立即同步）
    /// - Parameters:
    ///   - observer: AXObserver 句柄
    ///   - element: 触发通知的 AX 节点
    ///   - notification: 通知名称
    ///   - refcon: 传入的 OverlayController 非托管指针
    private static let optimizeAnchorAXCallback: AXObserverCallback = { _, _, notification, refcon in
        guard let refcon = refcon else { return }
        let controller = Unmanaged<OverlayController>.fromOpaque(refcon).takeUnretainedValue()
        let name = notification as String
        let isTypingEvent = (name == kAXValueChangedNotification || name == kAXSelectedTextChangedNotification)
        let needRescan = (name == kAXFocusedWindowChangedNotification
            || name == kAXUIElementDestroyedNotification
            || name == kAXWindowDeminiaturizedNotification)
        DispatchQueue.main.async {
            if isTypingEvent {
                controller.scheduleImmediateAnchorSync()
            } else {
                controller.optimizeAnchorDebounceTimer?.invalidate()
                controller.optimizeAnchorDebounceTimer = nil
                controller.syncOptimizeAnchorVisibility(forceRescan: needRescan, animated: false)
            }
        }
    }

    /// 按键或选区变动时进行单帧合并（18ms 前缘触发，不推迟已有调度），让浮标在按下键盘的瞬间立刻跟手右移
    func scheduleImmediateAnchorSync() {
        // 已有待触发的单帧刷新时直接合并，避免连续按键无限重置延迟导致卡顿或不动
        guard optimizeAnchorDebounceTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.018, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.optimizeAnchorDebounceTimer = nil
            self.syncOptimizeAnchorVisibility(forceRescan: false, animated: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        optimizeAnchorDebounceTimer = timer
    }

    /// 判断当前前台应用是否为允许显示输入框跟随浮标的 Antigravity APP 或 IDE
    /// - Returns: 命中时返回 (pid, isIde)；否则返回 nil
    private func resolveFrontmostAnchorTarget() -> (pid: pid_t, isIde: Bool)? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let pid = front.processIdentifier
        if let app = findRunningAntigravityApp(), app.processIdentifier == pid {
            return (pid, false)
        }
        if let ide = findRunningAntigravityIdeApp(), ide.processIdentifier == pid {
            return (pid, true)
        }
        return nil
    }

    /// 启动前台 0.35s 轻量校准定时器（兜底同步窗口与 IME 状态；已有即时单帧调度时跳过）
    private func ensureOptimizeAnchorTimerRunning() {
        guard optimizeAnchorTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.optimizeAnchorDebounceTimer == nil else { return }
            self.syncOptimizeAnchorVisibility(forceRescan: false, animated: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        optimizeAnchorTimer = timer
    }

    /// 同步「输入框跟随优化图标」的显隐状态与屏幕坐标：
    /// 优先微秒级读取已缓存输入框矩形与最后一行文字末尾坐标；空框或无法获取文末时回退至输入框右侧外沿
    /// - Parameters:
    ///   - forceRescan: 是否忽略缓存节流强制重新定位输入框
    ///   - animated: 浮标已可见且仅发生位置微调时是否启用轻柔位移过渡动画
    func syncOptimizeAnchorVisibility(forceRescan: Bool = false, animated: Bool = false) {
        guard let anchorWin = optimizeAnchorPanel else { return }

        // 开关关闭、未授辅助功能权限或当前已展开优化视图时立即隐藏并停用追踪
        guard overlayOptimizeAnchorEnabled,
              !showingOptimize,
              InputInjector.isAccessibilityTrusted(prompt: false),
              let target = resolveFrontmostAnchorTarget() else {
            hideOptimizeAnchor()
            stopOptimizeAnchorTracking()
            return
        }

        attachOptimizeAnchorObserver(pid: target.pid)
        ensureOptimizeAnchorTimerRunning()
        hotkeyManager?.shouldNotifyPassthroughKeyDown = true

        // 1. 快路径：优先直接读取已缓存 AXTextArea 的当前位置与尺寸
        var activeInputElement: AXUIElement? = nil
        var quartzInputRect: CGRect? = nil
        if !forceRescan,
           cachedAnchorInputPid == target.pid,
           cachedAnchorInputStrict == target.isIde,
           let cachedEl = cachedAnchorInputElement,
           let cachedRect = InputInjector.cachedPromptInputRect(cachedEl, strictChatOnly: target.isIde) {
            activeInputElement = cachedEl
            quartzInputRect = cachedRect
        }

        // 2. 缓存失效或强制重扫时，节流重定位聊天输入框（IDE 开启 strictChatOnly 排除代码区/SCM/终端）
        if quartzInputRect == nil {
            let now = Date()
            if forceRescan || now.timeIntervalSince(lastAnchorFullScanTime) >= 0.45 {
                lastAnchorFullScanTime = now
                if let found = InputInjector.findPromptInputElement(pid: target.pid, strictChatOnly: target.isIde),
                   let rect = InputInjector.axRectAttribute(found),
                   rect.width >= 120,
                   rect.height >= 20 {
                    cachedAnchorInputElement = found
                    cachedAnchorInputPid = target.pid
                    cachedAnchorInputStrict = target.isIde
                    activeInputElement = found
                    quartzInputRect = rect
                } else {
                    cachedAnchorInputElement = nil
                }
            }
        }

        guard let qRect = quartzInputRect,
              let inputEl = activeInputElement else {
            hideOptimizeAnchor()
            return
        }

        // 3. 输入框没有输入内容时隐藏小图标，避免空框常驻打扰视线
        guard InputInjector.hasPromptText(in: inputEl) else {
            hideOptimizeAnchor()
            return
        }

        // 4. 读取最后一行文字末尾字符的屏幕矩形（仅在无法测得或满行时兜底贴靠输入框右侧外沿）
        let quartzTextEndRect = InputInjector.promptTextEndRect(for: inputEl, containerRect: qRect)

        guard let targetFrame = computeAnchorWindowFrame(
            forQuartzInputRect: qRect,
            quartzTextEndRect: quartzTextEndRect
        ) else {
            hideOptimizeAnchor()
            return
        }

        let deltaX = abs(anchorWin.frame.origin.x - targetFrame.origin.x)
        let deltaY = abs(anchorWin.frame.origin.y - targetFrame.origin.y)
        if deltaX > 0.5 || deltaY > 0.5 {
            let shouldAnimate = animated
                && anchorWin.isVisible
                && (deltaX + deltaY) < 900
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if shouldAnimate {
                // NSWindow.animator() 必须使用 setFrame(_:display:) 而非 setFrameOrigin，否则会被 AppKit 静默忽略
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    anchorWin.animator().setFrame(targetFrame, display: true)
                }
            } else {
                anchorWin.setFrame(targetFrame, display: true, animate: false)
            }
        }
        optimizeAnchorButton?.refreshVisualStyle()
        if !anchorWin.isVisible {
            anchorWin.orderFrontRegardless()
        }
    }

    /// 将 Quartz 坐标系下的输入框与文末矩形换算为 AppKit 屏幕坐标并计算浮标最优贴靠位置：
    /// 1) 输入框有文字且最后一行右侧框内有空间时，紧贴最后一行文字末尾（不遮挡句中文字）；
    /// 2) 空框、满行或无法读取字符边界时，自动回退贴靠输入框右侧外沿（超屏则内收至右上角内侧）。
    /// - Parameters:
    ///   - qRect: 输入框在 Quartz 坐标系（主屏左上原点）下的矩形
    ///   - quartzTextEndRect: 最后一行末尾字符的 Quartz 矩形（可选）
    /// - Returns: 浮标窗口目标 NSRect；输入框不在任何可见屏幕范围内时返回 nil
    private func computeAnchorWindowFrame(
        forQuartzInputRect qRect: CGRect,
        quartzTextEndRect: CGRect?
    ) -> NSRect? {
        guard let primaryScreen = NSScreen.screens.first else {
            return nil
        }
        let primaryHeight = primaryScreen.frame.height
        let cocoaInputRect = NSRect(
            x: qRect.origin.x,
            y: primaryHeight - qRect.maxY,
            width: qRect.width,
            height: qRect.height
        )

        // 找到包含输入框中心点的可见屏幕（支持多屏上下/左右排列）
        let inputCenter = NSPoint(x: cocoaInputRect.midX, y: cocoaInputRect.midY)
        guard let hostScreen = NSScreen.screens.first(where: { $0.frame.contains(inputCenter) })
                ?? NSScreen.screens.first(where: { $0.frame.intersects(cocoaInputRect) }) else {
            return nil
        }
        let visible = hostScreen.visibleFrame
        guard visible.intersects(cocoaInputRect) else {
            return nil
        }

        let btnSize = Self.anchorButtonSize
        let pad = Self.anchorShadowPad
        let winSize = btnSize + pad * 2

        let btnX: CGFloat
        let rawBtnY: CGFloat

        if let endQ = quartzTextEndRect {
            let cocoaEndRect = NSRect(
                x: endQ.origin.x,
                y: primaryHeight - endQ.maxY,
                width: endQ.width,
                height: endQ.height
            )
            // 定位在最后一行末尾文字的「右上方」：紧贴文字右侧 +4pt，按钮底部落在文字中上沿，呈现轻盈右上角标感
            let inlineBtnX = cocoaEndRect.maxX + 4.0
            let outsideBtnX = cocoaInputRect.maxX + 8.0
            if inlineBtnX + btnSize <= cocoaInputRect.maxX - 2.0 {
                btnX = inlineBtnX
            } else if outsideBtnX + btnSize <= visible.maxX - 4.0 {
                btnX = outsideBtnX
            } else {
                btnX = max(cocoaInputRect.minX + 6.0, cocoaInputRect.maxX - btnSize - 4.0)
            }
            rawBtnY = cocoaEndRect.maxY - btnSize * 0.42
        } else {
            // 有内容但无法测得文字末尾时，回退至输入框右上角外沿（右侧空间不足则内收右上角）
            let outsideBtnX = cocoaInputRect.maxX + 8.0
            if outsideBtnX + btnSize <= visible.maxX - 4.0 {
                btnX = outsideBtnX
            } else {
                btnX = max(cocoaInputRect.minX + 6.0, cocoaInputRect.maxX - btnSize - 4.0)
            }
            rawBtnY = cocoaInputRect.maxY - btnSize * 0.42
        }

        let btnY = max(visible.minY + 4.0, min(visible.maxY - btnSize - 4.0, rawBtnY))

        return NSRect(
            x: round(btnX - pad),
            y: round(btnY - pad),
            width: winSize,
            height: winSize
        )
    }
}
