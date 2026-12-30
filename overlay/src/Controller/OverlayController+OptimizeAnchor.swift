import ApplicationServices
import Cocoa
import Foundation

// MARK: - 输入框跟随优化小图标视图

/// 贴靠在任意合法文本输入框文字/选区末尾右上方的无边框半透明毛玻璃圆形优化浮标（白色星芒图标，点击不抢焦点）
final class OptimizeAnchorButtonView: NSView {
    /// 点击浮标触发的回调
    var onClick: (() -> Void)?
    /// 当前是否处于「选中部分文本」状态（驱动悬停提示区分「优化选中文本」与「优化全部文本」）
    var isSelectionMode: Bool = false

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

    /// 生成当前本地化悬停提示文案（按选区/全文区分文案，并包含动态快捷键）
    /// - Returns: 完整提示文案
    private func currentTooltipText() -> String {
        let sc = OverlayShortcutConfig.current.display(for: .optimizePrompt)
        let base = isSelectionMode ? L("overlay.tip.optimizeSelection") : L("overlay.tip.optimizeAllText")
        return ShortcutBinding.tooltip(base, shortcut: sc)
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

/// 隔离 Antigravity 与第三方应用的双通道后台探测队列及各自独立的在途/合并状态（主线程读写状态），
/// 确保浏览器等慢速第三方应用即使卡住也不会阻塞 Antigravity 浮标恢复
private enum AnchorProbeLanes {
    /// 通道类型
    enum Lane {
        case antigravity
        case generic
    }

    /// 单个通道的防重入合并状态
    struct LaneState {
        var inFlight: Bool = false
        var pending: Bool = false
        var pendingForceRescan: Bool = false
        var pendingAnimated: Bool = false
    }

    static let agyQueue = DispatchQueue(label: "local.agy.next-prompt.anchor-agy", qos: .userInitiated)
    static let genericQueue = DispatchQueue(label: "local.agy.next-prompt.anchor-generic", qos: .utility)
    private static var agyState = LaneState()
    private static var genericState = LaneState()

    /// 返回指定通道对应的后台串行队列
    /// - Parameter lane: 目标通道
    /// - Returns: 对应的串行 DispatchQueue
    static func queue(for lane: Lane) -> DispatchQueue {
        lane == .antigravity ? agyQueue : genericQueue
    }

    /// 尝试占用指定通道；若当前通道已在途，则合并为一次后续补跑并返回 false
    /// - Parameters:
    ///   - lane: 目标通道
    ///   - forceRescan: 本次请求是否需要强制重扫
    ///   - animated: 本次请求是否启用位移动画
    ///   - resetPendingIfSwitched: 刚切换前台应用时丢弃旧合并标记
    /// - Returns: true 表示成功取得执行权，false 表示已合并到 pending
    static func tryBegin(
        lane: Lane,
        forceRescan: Bool,
        animated: Bool,
        resetPendingIfSwitched: Bool
    ) -> Bool {
        if lane == .antigravity {
            if agyState.inFlight {
                agyState.pending = true
                agyState.pendingForceRescan = (resetPendingIfSwitched ? true : agyState.pendingForceRescan) || forceRescan
                agyState.pendingAnimated = resetPendingIfSwitched ? false : (agyState.pendingAnimated || animated)
                return false
            }
            agyState.inFlight = true
            return true
        }
        if genericState.inFlight {
            genericState.pending = true
            genericState.pendingForceRescan = (resetPendingIfSwitched ? true : genericState.pendingForceRescan) || forceRescan
            genericState.pendingAnimated = resetPendingIfSwitched ? false : (genericState.pendingAnimated || animated)
            return false
        }
        genericState.inFlight = true
        return true
    }

    /// 结束指定通道执行并取出合并后的待补跑参数（如有）
    /// - Parameter lane: 目标通道
    /// - Returns: 若存在 pending 补跑任务则返回其 (forceRescan, animated)，否则返回 nil
    static func finish(lane: Lane) -> (forceRescan: Bool, animated: Bool)? {
        if lane == .antigravity {
            agyState.inFlight = false
            guard agyState.pending else { return nil }
            let next = (agyState.pendingForceRescan, agyState.pendingAnimated)
            agyState.pending = false
            agyState.pendingForceRescan = false
            agyState.pendingAnimated = false
            return next
        }
        genericState.inFlight = false
        guard genericState.pending else { return nil }
        let next = (genericState.pendingForceRescan, genericState.pendingAnimated)
        genericState.pending = false
        genericState.pendingForceRescan = false
        genericState.pendingAnimated = false
        return next
    }

    /// 清空全部通道的 pending 标记（停止追踪时调用，不干扰已在途任务的自然收尾）
    static func clearPending() {
        agyState.pending = false
        agyState.pendingForceRescan = false
        agyState.pendingAnimated = false
        genericState.pending = false
        genericState.pendingForceRescan = false
        genericState.pendingAnimated = false
    }
}

/// 第三方慢应用耗时熔断器（仅在主线程读写）：单次探测耗时超过阈值时临时冷却该 PID，防止持续高 CPU
private enum GenericAppCircuitBreaker {
    private static var cooldownUntilByPid: [pid_t: Date] = [:]

    /// 判断目标第三方 PID 当前是否处于熔断冷却期
    /// - Parameters:
    ///   - pid: 第三方应用进程 ID
    ///   - now: 当前时间
    /// - Returns: 冷却期内返回 true
    static func isCoolingDown(pid: pid_t, now: Date = Date()) -> Bool {
        guard let until = cooldownUntilByPid[pid] else { return false }
        if now >= until {
            cooldownUntilByPid.removeValue(forKey: pid)
            return false
        }
        return true
    }

    /// 按单次探测实际耗时更新目标第三方 PID 的熔断截止时间（>500ms 冷却 20s，>200ms 冷却 10s）
    /// - Parameters:
    ///   - pid: 第三方应用进程 ID
    ///   - elapsed: 本次探测墙钟耗时（秒）
    static func record(pid: pid_t, elapsed: TimeInterval) {
        let now = Date()
        if cooldownUntilByPid.count > 64 {
            cooldownUntilByPid = cooldownUntilByPid.filter { $0.value > now }
        }
        if elapsed > 0.50 {
            cooldownUntilByPid[pid] = now.addingTimeInterval(20.0)
        } else if elapsed > 0.20 {
            cooldownUntilByPid[pid] = now.addingTimeInterval(10.0)
        }
    }
}

/// 记录当前 AXObserver 绑定的目标应用元素与已注册通知名，确保注销时成对执行 AXObserverRemoveNotification
private enum AnchorObserverRegistry {
    static var boundElement: AXUIElement? = nil
    static var boundNotifications: [String] = []
    static var isAntigravity = false

    /// 清空已记录绑定信息
    static func reset() {
        boundElement = nil
        boundNotifications = []
        isAntigravity = false
    }
}

/// 记录最近一次基于有效文末矩形放置的浮标锚点状态，用于单帧 endRect=nil 抖动时避免跳回输入框最右沿
private enum AnchorPlacementCache {
    static var pid: pid_t = 0
    static var inputRect: CGRect = .zero
    static var hasInlinePlacement: Bool = false

    /// 清空已记录的行内文末放置状态
    static func reset() {
        pid = 0
        inputRect = .zero
        hasInlinePlacement = false
    }
}

/// 线程安全的后台探测代次锁盒，供后台 AX 递归遍历瞬间识别过期请求并中断执行
private enum AnchorGenerationGate {
    private static let lock = NSLock()
    private static var latestGeneration: UInt64 = 0

    /// 发布最新有效代次号
    /// - Parameter generation: 主线程递增后的最新代次
    static func publish(_ generation: UInt64) {
        lock.lock()
        latestGeneration = generation
        lock.unlock()
    }

    /// 判断给定代次是否已过期（前台切换或追踪停用）
    /// - Parameter generation: 待检查的探测任务代次
    /// - Returns: 已过期返回 true
    static func isStale(_ generation: UInt64) -> Bool {
        lock.lock()
        let stale = (generation != latestGeneration)
        lock.unlock()
        return stale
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
        AnchorPlacementCache.reset()
        guard optimizeAnchorPanel?.isVisible == true else { return }
        if let btn = optimizeAnchorButton {
            FloatingTooltipPresenter.shared.hide(for: btn)
        }
        optimizeAnchorPanel?.orderOut(nil)
    }

    /// 停止前台轻检定时器、即时合并定时器、按键监听与 AXObserver 订阅，并清空缓存输入框引用
    private func stopOptimizeAnchorTracking() {
        anchorSyncGeneration &+= 1
        AnchorGenerationGate.publish(anchorSyncGeneration)
        AnchorProbeLanes.clearPending()
        anchorConsecutiveMissCount = 0
        lastAnchorFullScanTime = .distantPast
        hotkeyManager?.shouldNotifyPassthroughKeyDown = false
        optimizeAnchorTimer?.invalidate()
        optimizeAnchorTimer = nil
        optimizeAnchorDebounceTimer?.invalidate()
        optimizeAnchorDebounceTimer = nil
        detachOptimizeAnchorObserver()
        cachedAnchorInputElement = nil
        cachedAnchorInputPid = 0
        cachedAnchorBundleId = nil
        cachedAnchorIsAntigravity = false
        optimizeAnchorSelectionMode = false
    }

    /// 销毁当前挂载在目标应用上的 AXObserver，并成对移除全部已注册系统通知订阅
    private func detachOptimizeAnchorObserver() {
        if let obs = optimizeAnchorObserver {
            if let boundEl = AnchorObserverRegistry.boundElement {
                for name in AnchorObserverRegistry.boundNotifications {
                    AXObserverRemoveNotification(obs, boundEl, name as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            optimizeAnchorObserver = nil
        }
        AnchorObserverRegistry.reset()
        optimizeAnchorObservedPid = 0
    }

    /// 为指定前台进程挂载 AXObserver，实时响应窗口移动、缩放与焦点变化
    /// 仅对 Antigravity 挂载高频的 AXValueChanged / AXSelectedTextChanged / AXUIElementDestroyed，
    /// 避免浏览器等慢速第三方应用持续触发 AX 风暴并绕过退避节流
    /// - Parameters:
    ///   - pid: 目标应用进程 ID
    ///   - isAntigravity: 是否为 Antigravity 桌面端或 IDE
    private func attachOptimizeAnchorObserver(pid: pid_t, isAntigravity: Bool) {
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
        InputInjector.configureAXTimeout(axApp)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXFocusedWindowChangedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
        ]
        if isAntigravity {
            notifications.append(kAXUIElementDestroyedNotification)
            notifications.append(kAXValueChangedNotification)
            notifications.append(kAXSelectedTextChangedNotification)
        }
        var registeredNames: [String] = []
        for name in notifications {
            if AXObserverAddNotification(obs, axApp, name as CFString, refcon) == .success {
                registeredNames.append(name)
            }
        }
        AnchorObserverRegistry.boundElement = axApp
        AnchorObserverRegistry.boundNotifications = registeredNames
        AnchorObserverRegistry.isAntigravity = isAntigravity
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        optimizeAnchorObserver = obs
        optimizeAnchorObservedPid = pid
    }

    /// AXObserver 原生回调：切回主线程同步刷新浮标（打字/选区变动走单帧即时合并；第三方应用尊重退避冷却避免绕过节流）
    /// - Parameters:
    ///   - observer: AXObserver 句柄
    ///   - element: 触发通知的 AX 节点
    ///   - notification: 通知名称
    ///   - refcon: 传入的 OverlayController 非托管指针
    private static let optimizeAnchorAXCallback: AXObserverCallback = { observer, element, notification, refcon in
        guard let refcon = refcon else { return }
        let controller = Unmanaged<OverlayController>.fromOpaque(refcon).takeUnretainedValue()
        let name = notification as String
        let isTypingEvent = (name == kAXValueChangedNotification || name == kAXSelectedTextChangedNotification)
        let needRescanEvent = (name == kAXFocusedUIElementChangedNotification
            || name == kAXFocusedWindowChangedNotification
            || name == kAXUIElementDestroyedNotification
            || name == kAXWindowDeminiaturizedNotification)
        DispatchQueue.main.async {
            // 宿主销毁消息列表等无关节点时不必重新搜索整棵树。旧订阅的滞后消息直接丢弃。
            guard controller.optimizeAnchorObserver === observer else { return }
            if name == kAXUIElementDestroyedNotification {
                guard let cached = controller.cachedAnchorInputElement, CFEqual(cached, element) else { return }
            }
            if isTypingEvent {
                // 应用级通知也会覆盖滚动条等无关节点。保留子节点变化的补查，按键和输入框本身仍即时响应。
                if let cached = controller.cachedAnchorInputElement, !CFEqual(cached, element),
                   ProcessInfo.processInfo.systemUptime - controller.lastAnchorProbeUptime < 0.20 { return }
                controller.scheduleImmediateAnchorSync()
            } else if !needRescanEvent && name != kAXWindowMiniaturizedNotification {
                // 拖动或缩放时多个位置通知合并到同一帧，焦点切换仍立即处理。
                controller.scheduleImmediateAnchorSync()
            } else {
                // 仅 Antigravity 允许焦点/窗口事件立即强制重扫；第三方应用走 rescanInterval 退避防止浏览器占满队列
                let isTargetAntigravity = controller.resolveFrontmostAnchorTarget()?.isAntigravity ?? false
                let shouldForce = isTargetAntigravity && needRescanEvent
                controller.optimizeAnchorDebounceTimer?.invalidate()
                controller.optimizeAnchorDebounceTimer = nil
                controller.syncOptimizeAnchorVisibility(forceRescan: shouldForce, animated: false)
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

    /// 当前前台可跟随浮标的目标应用元信息
    private struct AnchorFrontmostTarget {
        let pid: pid_t
        let bundleId: String?
        let isAntigravity: Bool
        let isIde: Bool
    }

    /// 判断当前前台应用是否为允许显示输入框跟随浮标的目标应用（覆盖 Antigravity APP / IDE 及任意第三方应用；排除悬浮窗自身与终端）
    /// - Returns: 命中时返回目标元信息；悬浮窗自身或已知终端返回 nil
    private func resolveFrontmostAnchorTarget() -> AnchorFrontmostTarget? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let pid = front.processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier {
            return nil
        }
        if isAntigravityDesktopApp(front) {
            cachedAntigravityDesktopApp = front
            return AnchorFrontmostTarget(pid: pid, bundleId: front.bundleIdentifier, isAntigravity: true, isIde: false)
        }
        if isAntigravityIdeApp(front) {
            cachedAntigravityIdeApp = front
            return AnchorFrontmostTarget(pid: pid, bundleId: front.bundleIdentifier, isAntigravity: true, isIde: true)
        }
        // CLI 终端继续沿用现有「选区 + tmux」通道，不挂载普通文本输入框浮标
        if enableCli && isKnownOrTrackedTerminalApp(front) {
            return nil
        }
        return AnchorFrontmostTarget(pid: pid, bundleId: front.bundleIdentifier, isAntigravity: false, isIde: false)
    }

    /// 用与后台探测相同的间隔跳过尚未到期的空探测，保留应用切换、输入和焦点事件的独立入口。
    private static func anchorRescanInterval(isAntigravity: Bool, misses: Int) -> TimeInterval {
        switch misses {
        case 0: return isAntigravity ? 0.40 : 0.60
        case 1: return isAntigravity ? 0.80 : 1.50
        case 2: return isAntigravity ? 1.20 : 3.00
        default: return isAntigravity ? 1.50 : 5.00
        }
    }

    /// 启动前台 0.35s 轻量校准定时器（兜底同步窗口与 IME 状态；已有即时单帧调度时跳过）
    private func ensureOptimizeAnchorTimerRunning() {
        guard optimizeAnchorTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.optimizeAnchorDebounceTimer == nil else { return }
            if self.optimizeAnchorObserver != nil {
                if self.cachedAnchorInputElement == nil && self.anchorConsecutiveMissCount > 0 {
                    let interval = Self.anchorRescanInterval(
                        isAntigravity: AnchorObserverRegistry.isAntigravity,
                        misses: self.anchorConsecutiveMissCount
                    )
                    if Date().timeIntervalSince(self.lastAnchorFullScanTime) < interval { return }
                } else if self.cachedAnchorInputElement != nil && self.optimizeAnchorPanel?.isVisible != true
                            && AnchorObserverRegistry.boundNotifications.contains(kAXValueChangedNotification) {
                    // 空输入框有按键和内容变化通知，低频校准仅用于补救漏报。
                    if ProcessInfo.processInfo.systemUptime - self.lastAnchorProbeUptime < 1.35 { return }
                }
            }
            self.syncOptimizeAnchorVisibility(forceRescan: false, animated: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        optimizeAnchorTimer = timer
    }

    /// 后台 AX 探测请求的值类型快照（避免后台线程直接访问主线程可变状态或 UI 对象）
    private struct AnchorProbeRequest {
        let generation: UInt64
        let pid: pid_t
        let bundleId: String?
        let isAntigravity: Bool
        let isIde: Bool
        let forceRescan: Bool
        let animated: Bool
        let cachedElement: AXUIElement?
        let cachedPid: pid_t
        let cachedIsAntigravity: Bool
        let cachedStrict: Bool
        let lastFullScanTime: Date
        let consecutiveMissCount: Int
    }

    /// 后台 AX 探测完成后的值类型结果
    private struct AnchorProbeResult {
        let generation: UInt64
        let pid: pid_t
        let bundleId: String?
        let isAntigravity: Bool
        let isIde: Bool
        let animated: Bool
        let didFullScan: Bool
        let didTimeout: Bool
        let isStale: Bool
        let scanTime: Date
        let elapsed: TimeInterval
        let inputElement: AXUIElement?
        let quartzInputRect: CGRect?
        let hasSelection: Bool
        let hasText: Bool
        let quartzTextEndRect: CGRect?
    }

    /// 在后台串行队列执行跨进程 AX 探测与坐标读取（避免阻塞主线程事件循环）
    /// - Parameter req: 不可变探测请求快照
    /// - Returns: 探测结果（回到主线程后统一写入缓存、更新熔断器并刷新浮标窗口）
    private static func performAnchorProbe(_ req: AnchorProbeRequest) -> AnchorProbeResult {
        let probeStart = Date()

        /// 构造携带墙钟耗时的探测结果
        func makeResult(
            didFullScan: Bool = false,
            didTimeout: Bool = false,
            isStale: Bool = false,
            scanTime: Date = probeStart,
            inputElement: AXUIElement? = nil,
            quartzInputRect: CGRect? = nil,
            hasSelection: Bool = false,
            hasText: Bool = false,
            quartzTextEndRect: CGRect? = nil
        ) -> AnchorProbeResult {
            AnchorProbeResult(
                generation: req.generation,
                pid: req.pid,
                bundleId: req.bundleId,
                isAntigravity: req.isAntigravity,
                isIde: req.isIde,
                animated: req.animated,
                didFullScan: didFullScan,
                didTimeout: didTimeout,
                isStale: isStale,
                scanTime: scanTime,
                elapsed: Date().timeIntervalSince(probeStart),
                inputElement: inputElement,
                quartzInputRect: quartzInputRect,
                hasSelection: hasSelection,
                hasText: hasText,
                quartzTextEndRect: quartzTextEndRect
            )
        }

        if AnchorGenerationGate.isStale(req.generation) {
            return makeResult(isStale: true)
        }

        // 1. 快路径：优先直接读取已缓存合法输入框的当前位置与尺寸（瞬时超时不误判失效）
        var activeInputElement: AXUIElement? = nil
        var quartzInputRect: CGRect? = nil
        if !req.forceRescan,
           req.cachedPid == req.pid,
           req.cachedIsAntigravity == req.isAntigravity,
           req.cachedStrict == req.isIde,
           let cachedEl = req.cachedElement {
            if req.isAntigravity {
                switch InputInjector.cachedPromptInputRectStatus(cachedEl, strictChatOnly: req.isIde) {
                case .hit(let cachedRect):
                    activeInputElement = cachedEl
                    quartzInputRect = cachedRect
                case .transientTimeout:
                    return makeResult(didTimeout: true, inputElement: cachedEl)
                case .invalid:
                    break
                }
            } else {
                if let cachedRect = InputInjector.cachedGenericTextInputRect(cachedEl, bundleId: req.bundleId) {
                    activeInputElement = cachedEl
                    quartzInputRect = cachedRect
                }
            }
        }

        // 2. 缓存失效或强制重扫时，按连续空命中次数退避重定位目标输入框
        //    Antigravity 保留 10000 节点预算并收敛退避至 1.5s，第三方慢速应用（如 Chrome）拉长退避防止占满队列
        var didFullScan = false
        let scanTime = Date()
        if quartzInputRect == nil {
            let rescanInterval = anchorRescanInterval(isAntigravity: req.isAntigravity, misses: req.consecutiveMissCount)
            if req.forceRescan || scanTime.timeIntervalSince(req.lastFullScanTime) >= rescanInterval {
                didFullScan = true
                if req.isAntigravity {
                    if let found = InputInjector.findPromptInputElement(
                        pid: req.pid,
                        strictChatOnly: req.isIde,
                        maxVisited: 10000,
                        shouldCancel: { AnchorGenerationGate.isStale(req.generation) }
                    ),
                       let rect = InputInjector.axRectAttribute(found),
                       rect.width >= 120,
                       rect.height >= 20 {
                        activeInputElement = found
                        quartzInputRect = rect
                    }
                } else {
                    if AnchorGenerationGate.isStale(req.generation) {
                        return makeResult(isStale: true, scanTime: scanTime)
                    }
                    let lookup = InputInjector.findFocusedGenericTextInput(
                        pid: req.pid,
                        bundleId: req.bundleId,
                        shouldCancel: { AnchorGenerationGate.isStale(req.generation) }
                    )
                    if lookup.status == .allowed,
                       let found = lookup.element,
                       let rect = InputInjector.axRectAttribute(found),
                       rect.width >= 48,
                       rect.height >= 16 {
                        activeInputElement = found
                        quartzInputRect = rect
                    }
                }
            }
        }

        if AnchorGenerationGate.isStale(req.generation) {
            return makeResult(isStale: true, scanTime: scanTime)
        }

        guard let qRect = quartzInputRect,
              let inputEl = activeInputElement else {
            return makeResult(didFullScan: didFullScan, scanTime: scanTime)
        }

        // 3. 输入框没有输入内容时仅返回有效元素，由主线程隐藏浮标避免空框常驻
        let hasSelection = InputInjector.hasPartialSelection(in: inputEl)
        let hasText = hasSelection ? true : InputInjector.hasPromptText(in: inputEl)
        var quartzAnchorEndRect: CGRect? = nil
        if hasText {
            if hasSelection,
               let selRect = InputInjector.selectionEndRect(for: inputEl, containerRect: qRect) {
                quartzAnchorEndRect = selRect
            } else {
                quartzAnchorEndRect = InputInjector.promptTextEndRect(for: inputEl, containerRect: qRect)
            }
        }

        return makeResult(
            didFullScan: didFullScan,
            scanTime: scanTime,
            inputElement: inputEl,
            quartzInputRect: qRect,
            hasSelection: hasSelection,
            hasText: hasText,
            quartzTextEndRect: quartzAnchorEndRect
        )
    }

    /// 同步「输入框跟随优化图标」的显隐状态与屏幕坐标：
    /// 主线程仅做开关、前台目标与熔断检查，跨进程 AX 探测分流到 Antigravity / 第三方双独立串行队列执行，
    /// 确保浏览器等慢速第三方应用即使长时间阻塞也绝不会拖死 Antigravity 浮标。
    /// - Parameters:
    ///   - forceRescan: 是否忽略缓存节流强制重新定位输入框
    ///   - animated: 浮标已可见且仅发生位置微调时是否启用轻柔位移过渡动画
    func syncOptimizeAnchorVisibility(forceRescan: Bool = false, animated: Bool = false) {
        guard optimizeAnchorPanel != nil else { return }

        // 开关关闭、未授辅助功能权限或当前已展开优化视图时立即隐藏并停用追踪
        guard overlayOptimizeAnchorEnabled,
              !showingOptimize,
              InputInjector.isAccessibilityTrusted(prompt: false),
              let target = resolveFrontmostAnchorTarget() else {
            hideOptimizeAnchor()
            stopOptimizeAnchorTracking()
            return
        }

        // 前台应用切换时立即作废旧代次并清零退避计数，确保切回 Antigravity 零等待全扫
        let switchedApp = (optimizeAnchorObservedPid != target.pid)
        var effectiveForceRescan = forceRescan
        if switchedApp {
            anchorSyncGeneration &+= 1
            AnchorGenerationGate.publish(anchorSyncGeneration)
            anchorConsecutiveMissCount = 0
            lastAnchorFullScanTime = .distantPast
            cachedAnchorInputElement = nil
            hotkeyManager?.shouldNotifyPassthroughKeyDown = false
            effectiveForceRescan = true
            hideOptimizeAnchor()
        }

        attachOptimizeAnchorObserver(pid: target.pid, isAntigravity: target.isAntigravity)
        ensureOptimizeAnchorTimerRunning()

        // 第三方慢应用处于耗时熔断冷却期时跳过后台探测，避免持续烧 CPU
        if !target.isAntigravity && GenericAppCircuitBreaker.isCoolingDown(pid: target.pid) {
            return
        }

        let lane: AnchorProbeLanes.Lane = target.isAntigravity ? .antigravity : .generic
        // 仅在对应通道内合并请求，第三方通道阻塞不会挡住 Antigravity 通道
        guard AnchorProbeLanes.tryBegin(
            lane: lane,
            forceRescan: effectiveForceRescan,
            animated: animated,
            resetPendingIfSwitched: switchedApp
        ) else {
            return
        }

        lastAnchorProbeUptime = ProcessInfo.processInfo.systemUptime
        let req = AnchorProbeRequest(
            generation: anchorSyncGeneration,
            pid: target.pid,
            bundleId: target.bundleId,
            isAntigravity: target.isAntigravity,
            isIde: target.isIde,
            forceRescan: effectiveForceRescan,
            animated: animated,
            cachedElement: cachedAnchorInputElement,
            cachedPid: cachedAnchorInputPid,
            cachedIsAntigravity: cachedAnchorIsAntigravity,
            cachedStrict: cachedAnchorInputStrict,
            lastFullScanTime: lastAnchorFullScanTime,
            consecutiveMissCount: anchorConsecutiveMissCount
        )

        AnchorProbeLanes.queue(for: lane).async { [weak self] in
            let result = Self.performAnchorProbe(req)
            DispatchQueue.main.async { [weak self] in
                let nextPending = AnchorProbeLanes.finish(lane: lane)
                guard let self = self else { return }
                self.applyAnchorProbeResult(result)
                if let next = nextPending {
                    self.syncOptimizeAnchorVisibility(forceRescan: next.forceRescan, animated: next.animated)
                }
            }
        }
    }

    /// 在主线程应用后台 AX 探测结果：先更新第三方慢应用熔断器，再校验代次并同步浮标窗口显隐与坐标
    /// - Parameter result: 后台探测完成的结果快照
    private func applyAnchorProbeResult(_ result: AnchorProbeResult) {
        if !result.isAntigravity {
            GenericAppCircuitBreaker.record(pid: result.pid, elapsed: result.elapsed)
        }
        guard let anchorWin = optimizeAnchorPanel else { return }
        // 若追踪已停用、切换了前台应用或已进入优化视图，则丢弃过期结果
        guard !result.isStale,
              result.generation == anchorSyncGeneration,
              overlayOptimizeAnchorEnabled,
              !showingOptimize,
              let currentTarget = resolveFrontmostAnchorTarget(),
              currentTarget.pid == result.pid else {
            return
        }

        // 瞬时超时（.cannotComplete）保持当前缓存与浮标显隐不变，避免 Chromium 繁忙时闪烁或消失
        if result.didTimeout {
            return
        }

        if result.didFullScan {
            lastAnchorFullScanTime = result.scanTime
        }
        if let inputEl = result.inputElement, let qRect = result.quartzInputRect {
            anchorConsecutiveMissCount = 0
            cachedAnchorInputElement = inputEl
            cachedAnchorInputPid = result.pid
            cachedAnchorInputStrict = result.isIde
            cachedAnchorBundleId = result.bundleId
            cachedAnchorIsAntigravity = result.isAntigravity

            // 仅在确认焦点落在合法文本输入框内时启用即时按键跟随
            hotkeyManager?.shouldNotifyPassthroughKeyDown = true

            guard result.hasText else {
                hideOptimizeAnchor()
                return
            }

            // 打字/退格瞬间 Lexical 偶发 1 帧返回 endRect=nil：若当前已在同一输入框内按行内文末显示，
            // 暂留上一帧位置避免浮标突然跳到输入框最右外沿再跳回
            let isSameInputRect = AnchorPlacementCache.pid == result.pid
                && abs(AnchorPlacementCache.inputRect.origin.x - qRect.origin.x) < 2.0
                && abs(AnchorPlacementCache.inputRect.origin.y - qRect.origin.y) < 2.0
                && abs(AnchorPlacementCache.inputRect.width - qRect.width) < 2.0
                && abs(AnchorPlacementCache.inputRect.height - qRect.height) < 2.0
            if result.quartzTextEndRect == nil,
               anchorWin.isVisible,
               AnchorPlacementCache.hasInlinePlacement,
               isSameInputRect {
                optimizeAnchorSelectionMode = result.hasSelection
                optimizeAnchorButton?.isSelectionMode = result.hasSelection
                return
            }

            guard let targetFrame = computeAnchorWindowFrame(
                forQuartzInputRect: qRect,
                quartzTextEndRect: result.quartzTextEndRect
            ) else {
                hideOptimizeAnchor()
                return
            }

            if result.quartzTextEndRect != nil {
                AnchorPlacementCache.pid = result.pid
                AnchorPlacementCache.inputRect = qRect
                AnchorPlacementCache.hasInlinePlacement = true
            } else {
                AnchorPlacementCache.reset()
            }

            optimizeAnchorSelectionMode = result.hasSelection
            optimizeAnchorButton?.isSelectionMode = result.hasSelection

            let deltaX = abs(anchorWin.frame.origin.x - targetFrame.origin.x)
            let deltaY = abs(anchorWin.frame.origin.y - targetFrame.origin.y)
            if deltaX > 0.5 || deltaY > 0.5 {
                let shouldAnimate = result.animated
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
            if !anchorWin.isVisible {
                optimizeAnchorButton?.refreshVisualStyle()
                anchorWin.orderFrontRegardless()
            }
        } else {
            if result.didFullScan {
                cachedAnchorInputElement = nil
                anchorConsecutiveMissCount = min(anchorConsecutiveMissCount + 1, 6)
            }
            hotkeyManager?.shouldNotifyPassthroughKeyDown = false
            hideOptimizeAnchor()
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
