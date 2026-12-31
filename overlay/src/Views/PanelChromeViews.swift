import Cocoa

// MARK: - 自定义无焦点悬浮窗与视图组件

/// 永不抢占主应用焦点的无边框悬浮面板
final class NonActivatingPanel: NSPanel {
    /// 初始化无边框、不激活前台应用的浮动面板
    /// 显式关闭系统窗口级阴影（hasShadow = false），由内部圆角容器自绘圆角阴影，
    /// 彻底避免 macOS 深色模式在无边框窗口最外圈绘制 1px 直角 Window Rim。
    /// - Parameter contentRect: 初始窗口矩形
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isMovableByWindowBackground = false
        self.becomesKeyOnlyIfNeeded = true
    }

    /// 允许面板不抢夺其他应用的主窗口焦点
    override var canBecomeKey: Bool { false }

    /// 禁止成为主窗口，防止打断 Antigravity 聊天输入框光标
    override var canBecomeMain: Bool { false }
}

/// 负责承载柔和双层圆角阴影与连续圆角裁剪的卡片外容器，随亮暗外观自适应阴影浓度与漫射半径
final class RoundedShadowCardView: NSView {
    /// 近距贴边微影层（与主环境漫射影叠加形成自然过渡，避免单层重阴影生硬发灰）
    private let contactShadowLayer = CALayer()

    /// 当前圆角半径
    var cornerRadius: CGFloat = OverviewTheme.panelCornerRadius {
        didSet {
            needsLayout = true
            updateShadowPath()
        }
    }

    /// 初始化圆角阴影宿主视图
    /// - Parameter frameRect: 初始区域
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.layer?.masksToBounds = false

        contactShadowLayer.backgroundColor = nil
        contactShadowLayer.masksToBounds = false
        contactShadowLayer.zPosition = -1
        self.layer?.insertSublayer(contactShadowLayer, at: 0)

        updateShadowStyle()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 系统亮暗模式变化时同步更新双层柔和阴影参数
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadowStyle()
    }

    /// 按当前亮暗外观刷新双层柔和阴影参数（半径受限于 shadowInset = 28pt，确保四周自然衰减无裁切硬边）
    func updateShadowStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = OverviewTheme.isDark(effectiveAppearance)
            // 浅色模式使用微冷深灰蓝低透明漫射影避免发脏；深色模式适度加深保留层次
            let shadowColor = dark
                ? NSColor.black.cgColor
                : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 1.0).cgColor

            // 1. 远距大半径环境漫射影（2.1 * radius + offsetY <= 28pt，在窗口外缘前自然消散至透明）
            self.layer?.shadowColor = shadowColor
            self.layer?.shadowOpacity = dark ? 0.28 : 0.11
            self.layer?.shadowRadius = dark ? 11.5 : 10.5
            self.layer?.shadowOffset = CGSize(width: 0, height: -4)

            // 2. 近距极轻贴边接触微影，收紧轮廓层次
            contactShadowLayer.shadowColor = shadowColor
            contactShadowLayer.shadowOpacity = dark ? 0.12 : 0.04
            contactShadowLayer.shadowRadius = 2.5
            contactShadowLayer.shadowOffset = CGSize(width: 0, height: -1)
        }
    }

    /// 布局更新时同步最新圆角阴影路径
    override func layout() {
        super.layout()
        updateShadowPath()
    }

    /// 刷新与当前圆角严格贴合的双层阴影轮廓路径
    private func updateShadowPath() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contactShadowLayer.frame = bounds
        let path = CGPath(
            roundedRect: bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        layer?.shadowPath = path
        contactShadowLayer.shadowPath = path
        CATransaction.commit()
    }
}

/// 绘制与 Antigravity Overview 卡片一致的半透明靛灰表面底色，随亮暗外观自动切换
final class OverviewSurfaceTintView: NSView {
    /// 可选自定义表面不透明度（对应 config.json 的 overlayOpacity，变化时立即重刷背景色）
    var surfaceOpacity: CGFloat? = nil {
        didSet {
            if oldValue != surfaceOpacity {
                updateFill()
            }
        }
    }

    /// 初始化表面着色视图
    /// - Parameter frameRect: 初始区域
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        updateFill()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 系统亮暗模式变化时同步更新卡片表面底色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    /// 应用当前外观对应的 Overview 卡片表面底色
    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = OverviewTheme.cardSurface(effectiveAppearance, opacity: surfaceOpacity).cgColor
        }
    }
}

/// 顶部原点翻转视图，供 NSScrollView 内容区实现少内容时严格顶部对齐
final class FlippedDocumentView: NSView {
    /// 启用翻转坐标系使子视图从左上角开始排列
    override var isFlipped: Bool { true }
}

/// 自绘细胶囊覆盖式滚动指示条（穿透命中测试，避免遮挡或抢占行尾删除按钮点击）
private final class SlimScrollIndicatorView: NSView {
    /// 指示条显示与隐藏动画键名（用于取消或无缝衔接进行中的透明度动画）
    private static let opacityAnimationKey = "slimScrollIndicatorOpacity"
    /// 指示条目标可见状态（用于去重，避免重复启动动画打断淡入淡出）
    private var targetVisible: Bool = false

    /// 初始化细胶囊指示条视图
    /// - Parameter frameRect: 初始区域
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.cornerCurve = .circular
        self.layer?.masksToBounds = true
        self.alphaValue = 1.0
        self.layer?.opacity = 0.0
        updateColor()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 忽略所有鼠标命中测试，确保不阻挡下方行尾删除按钮等交互控件
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 系统亮暗外观变化时同步更新指示条填充色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    /// 按淡入淡出方式更新指示条透明度，从当前渲染层实际透明度无缝过渡，避免跳变或闪断
    /// - Parameters:
    ///   - visible: 目标是否可见
    ///   - animated: 是否启用透明度渐变动画
    func setVisible(_ visible: Bool, animated: Bool) {
        guard let targetLayer = self.layer else {
            self.isHidden = !visible
            self.targetVisible = visible
            return
        }
        let targetOpacity: Float = visible ? 1.0 : 0.0
        let hasActiveAnimation = targetLayer.animation(forKey: Self.opacityAnimationKey) != nil
        if self.targetVisible == visible && !hasActiveAnimation && abs(targetLayer.opacity - targetOpacity) < 0.01 {
            return
        }
        if self.targetVisible == visible && hasActiveAnimation {
            return
        }
        self.targetVisible = visible

        // 先读取当前屏幕上实际呈现的透明度，确保动画中途折返也能平滑衔接
        let currentOpacity = targetLayer.presentation()?.opacity ?? targetLayer.opacity
        targetLayer.removeAnimation(forKey: Self.opacityAnimationKey)

        if visible {
            self.isHidden = false
        }

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = currentOpacity
            fade.toValue = targetOpacity
            fade.duration = visible ? 0.20 : 0.32
            fade.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeInEaseOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.opacity = targetOpacity
            targetLayer.add(fade, forKey: Self.opacityAnimationKey)
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.opacity = targetOpacity
            CATransaction.commit()
        }
    }

    /// 立即重置为隐藏状态并取消未完成的透明度动画（用于视图销毁或内容不可滚动时）
    func resetHiddenImmediately() {
        self.targetVisible = false
        if let targetLayer = self.layer {
            targetLayer.removeAnimation(forKey: Self.opacityAnimationKey)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.opacity = 0.0
            CATransaction.commit()
        }
        self.isHidden = true
    }

    /// 按当前亮暗外观刷新低对比度半透明滑块颜色
    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor = OverviewTheme.isDark(effectiveAppearance)
                ? NSColor(white: 1.0, alpha: 0.30)
                : NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.24)
            self.layer?.backgroundColor = color.cgColor
        }
    }
}

/// 轻量透明滚动容器：禁用系统宽滚动条，改用 3pt 自绘细胶囊指示条；平时隐藏，仅在内容可滚动且鼠标移入或滚动时淡入，离开/静止后自动隐藏
final class HoverScrollView: NSScrollView {
    /// 纵向滚动偏移变化回调（供调用方在界面重建后恢复滚动位置）
    var onScrollOffsetChanged: ((CGFloat) -> Void)?
    /// 是否锁定横向滚动（用于竖向会话列表，强制文档宽度贴合可视区并忽略横向滚轮偏移）
    var locksHorizontalScroll: Bool = false
    /// 滚动指示条宽度（pt）
    var indicatorWidth: CGFloat = 3.0 {
        didSet { updateScrollIndicatorFrame() }
    }
    /// 滚动指示条距右边缘的留白（pt）
    var indicatorTrailingInset: CGFloat = 1.0 {
        didSet { updateScrollIndicatorFrame() }
    }
    /// 滚动指示条上下两端的安全留白（pt）
    var indicatorVerticalInset: CGFloat = 2.0 {
        didSet { updateScrollIndicatorFrame() }
    }

    private let scrollIndicator = SlimScrollIndicatorView(frame: .zero)
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside: Bool = false
    private var isRecentlyScrolling: Bool = false
    private var hideAfterScrollTimer: Timer?

    /// 初始化透明无边框覆盖式滚动视图，关闭系统 NSScroller 并挂载自绘细胶囊指示条
    /// - Parameter frameRect: 初始区域
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.drawsBackground = false
        self.borderType = .noBorder
        // 禁用系统滚动条，避免 macOS 15 叠加态 NSScrollerImp 在悬停或闪显时绘制宽灰条遮挡行尾内容
        self.hasVerticalScroller = false
        self.hasHorizontalScroller = false
        self.autohidesScrollers = true
        self.scrollerStyle = .overlay
        self.scrollIndicator.autoresizingMask = []
        self.addSubview(self.scrollIndicator, positioned: .above, relativeTo: nil)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 销毁前清理滚动静止定时器
    deinit {
        hideAfterScrollTimer?.invalidate()
    }

    /// 移出窗口时清理定时器并重置状态
    /// - Parameter newWindow: 目标父窗口（销毁时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            hideAfterScrollTimer?.invalidate()
            hideAfterScrollTimer = nil
            isPointerInside = false
            isRecentlyScrolling = false
            scrollIndicator.resetHiddenImmediately()
        }
    }

    /// 注册鼠标悬停追踪区域（使用 activeAlways 以兼容非激活悬浮窗）
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = hoverTrackingArea {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    /// 布局或滚动内容变化后同步指示条位置与可见态，并在锁定横向滚动时强制文档宽度对齐可视区
    override func layout() {
        super.layout()
        enforceHorizontalLockIfNeeded()
        updateScrollIndicatorFrame()
        if !canScrollVertically {
            scrollIndicator.resetHiddenImmediately()
        } else {
            syncScrollerVisibility(animated: true)
        }
    }

    /// 滚动裁剪视图刷新时维持当前显隐策略、刷新细指示条位置、锁住横向原点为 0，并上报当前纵向偏移量
    /// - Parameter clipView: 内部裁剪视图
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        if locksHorizontalScroll && abs(clipView.bounds.origin.x) > 0.01 {
            clipView.scroll(to: NSPoint(x: 0, y: max(0, clipView.bounds.origin.y)))
        }
        super.reflectScrolledClipView(clipView)
        updateScrollIndicatorFrame()
        if !canScrollVertically {
            scrollIndicator.resetHiddenImmediately()
        } else {
            syncScrollerVisibility(animated: true)
        }
        onScrollOffsetChanged?(max(0, clipView.bounds.origin.y))
    }

    /// 锁定横向滚动时强制让 documentView 宽度贴合 clipView 并归零横向偏移
    private func enforceHorizontalLockIfNeeded() {
        guard locksHorizontalScroll else { return }
        let targetWidth = contentView.bounds.width
        if targetWidth > 1, let doc = documentView, abs(doc.frame.size.width - targetWidth) > 0.5 {
            var nextFrame = doc.frame
            nextFrame.origin.x = 0
            nextFrame.size.width = targetWidth
            doc.frame = nextFrame
        }
        if abs(contentView.bounds.origin.x) > 0.01 {
            contentView.scroll(to: NSPoint(x: 0, y: max(0, contentView.bounds.origin.y)))
        }
    }

    /// 鼠标移入列表区域时淡入显示滚动条
    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        updateScrollIndicatorFrame()
        syncScrollerVisibility(animated: true)
    }

    /// 鼠标移出列表区域后淡出隐藏滚动条
    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        syncScrollerVisibility(animated: true)
    }

    /// 滚轮滚动期间保持滚动条可见，静止 0.8s 且未悬停时自动淡出；锁横向时忽略纯横向手势
    override func scrollWheel(with event: NSEvent) {
        if locksHorizontalScroll {
            let absX = abs(event.scrollingDeltaX)
            let absY = abs(event.scrollingDeltaY)
            if absX > 0.1 && absY < 0.1 {
                return
            }
            if absX > absY && absY < 0.5 {
                return
            }
        }
        super.scrollWheel(with: event)
        if locksHorizontalScroll && abs(contentView.bounds.origin.x) > 0.01 {
            contentView.scroll(to: NSPoint(x: 0, y: max(0, contentView.bounds.origin.y)))
        }
        guard canScrollVertically else { return }
        isRecentlyScrolling = true
        updateScrollIndicatorFrame()
        syncScrollerVisibility(animated: true)
        hideAfterScrollTimer?.invalidate()
        hideAfterScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.isRecentlyScrolling = false
            self.syncScrollerVisibility(animated: true)
        }
    }

    /// 判断当前文档高度是否超过可视区域（不可滚动时不显示滚动条）
    private var canScrollVertically: Bool {
        guard let doc = documentView else { return false }
        let docHeight = doc.frame.height
        let viewHeight = contentView.bounds.height
        return docHeight.isFinite && viewHeight.isFinite && viewHeight > 0 && docHeight > viewHeight + 1.0
    }

    /// 按当前文档高度与滚动偏移实时计算细胶囊指示条的位置和长度（兼容顶部/底部弹性回弹缩放）
    private func updateScrollIndicatorFrame() {
        guard let doc = documentView,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }
        let docHeight = doc.frame.height
        let viewHeight = contentView.bounds.height
        let scrollable = docHeight - viewHeight
        guard docHeight.isFinite, viewHeight.isFinite, viewHeight > 0, scrollable > 1.0 else {
            scrollIndicator.resetHiddenImmediately()
            return
        }

        let barWidth = max(2.0, indicatorWidth)
        let vInset = max(0.0, indicatorVerticalInset)
        let trackHeight = max(0.0, bounds.height - vInset * 2.0)
        guard trackHeight > 2.0 else {
            scrollIndicator.resetHiddenImmediately()
            return
        }

        let visibleRatio = min(1.0, max(0.0, viewHeight / docHeight))
        let minThumbHeight = min(trackHeight, 20.0)
        let baseThumbHeight = max(minThumbHeight, trackHeight * visibleRatio)

        let rawOffset = contentView.bounds.origin.y
        let thumbHeight: CGFloat
        let thumbTop: CGFloat
        if rawOffset < 0 {
            let squeeze = min(baseThumbHeight * 0.4, -rawOffset * 0.5)
            thumbHeight = max(min(minThumbHeight, 8.0), baseThumbHeight - squeeze)
            thumbTop = vInset
        } else if rawOffset > scrollable {
            let overscroll = rawOffset - scrollable
            let squeeze = min(baseThumbHeight * 0.4, overscroll * 0.5)
            thumbHeight = max(min(minThumbHeight, 8.0), baseThumbHeight - squeeze)
            thumbTop = vInset + (trackHeight - thumbHeight)
        } else {
            thumbHeight = baseThumbHeight
            let progress = rawOffset / scrollable
            thumbTop = vInset + progress * (trackHeight - thumbHeight)
        }

        let x = max(0.0, bounds.width - barWidth - max(0.0, indicatorTrailingInset))
        let y = isFlipped ? thumbTop : (bounds.height - thumbTop - thumbHeight)

        if subviews.last !== scrollIndicator {
            addSubview(scrollIndicator, positioned: .above, relativeTo: nil)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollIndicator.isHidden = false
        scrollIndicator.frame = NSRect(x: x, y: y, width: barWidth, height: thumbHeight)
        scrollIndicator.layer?.cornerRadius = barWidth / 2.0
        CATransaction.commit()
    }

    /// 按悬停与滚动状态以淡入淡出动画更新纵向细胶囊指示条可见态
    /// - Parameter animated: 是否使用淡入淡出动画
    private func syncScrollerVisibility(animated: Bool) {
        let shouldShow = canScrollVertically && (isPointerInside || isRecentlyScrolling)
        scrollIndicator.setVisible(shouldShow, animated: animated)
    }
}

/// 顶层穿透式抗锯齿圆角描边视图，采用与 Overview 一致的柔和细边框（支持最小化状态色覆盖）
final class RoundedBorderOverlayView: NSView {
    /// 当前圆角半径
    var cornerRadius: CGFloat = OverviewTheme.panelCornerRadius {
        didSet { needsDisplay = true }
    }
    /// 可选自定义状态描边色（为 nil 时使用默认 Overview 边框色）
    var customStrokeColor: NSColor? = nil {
        didSet { if oldValue != customStrokeColor { needsDisplay = true } }
    }

    /// 忽略所有鼠标命中测试，确保不阻挡下方按钮与拖拽事件
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 使用抗锯齿 1px 描边绘制圆角玻璃高光边框（顶部柔和泛光、底部微收；传入自定义状态色时回退为单色）
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard insetRect.width > 0, insetRect.height > 0 else { return }

        if let strokeColor = customStrokeColor {
            let path = NSBezierPath(roundedRect: insetRect, xRadius: cornerRadius, yRadius: cornerRadius)
            path.lineWidth = 1.0
            strokeColor.setStroke()
            path.stroke()
            return
        }

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = OverviewTheme.isDark(effectiveAppearance)
        let colors: [CGColor]
        if isDark {
            colors = [
                NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28).cgColor,
                NSColor(srgbRed: 0.85, green: 0.88, blue: 1.0, alpha: 0.14).cgColor,
                NSColor(srgbRed: 0.78, green: 0.82, blue: 0.96, alpha: 0.08).cgColor,
            ]
        } else {
            colors = [
                NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.78).cgColor,
                NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.10).cgColor,
                NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.14).cgColor,
            ]
        }
        let locations: [CGFloat] = [0.0, 0.45, 1.0]
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: locations
        ) else {
            let path = NSBezierPath(roundedRect: insetRect, xRadius: cornerRadius, yRadius: cornerRadius)
            path.lineWidth = 1.0
            OverviewTheme.cardBorder(effectiveAppearance).setStroke()
            path.stroke()
            return
        }

        let r = min(cornerRadius, insetRect.width / 2.0, insetRect.height / 2.0)
        let cgPath = CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.saveGState()
        ctx.addPath(cgPath)
        ctx.setLineWidth(1.0)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        // 从顶边（maxY）向底边（minY）绘制垂直线性高光渐变
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: bounds.midX, y: bounds.maxY),
            end: CGPoint(x: bounds.midX, y: bounds.minY),
            options: []
        )
        ctx.restoreGState()
    }

    /// 跟随系统亮暗主题自动重绘描边颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 支持鼠标拖拽整窗的头部或最小化图标容器，同时区分点击与拖拽，并可选支持悬停高亮与气泡提示
final class DraggableHeaderView: NSView {
    /// 单击回调（仅在未发生拖拽时触发）
    var onClick: (() -> Void)?
    /// 开始拖拽回调（仅在位移超过阈值时触发一次）
    var onDragBegan: (() -> Void)?
    /// 拖拽移动过程中每帧回调（用于让已吸附的像素宠物实时跟随悬浮窗）
    var onDragged: (() -> Void)?
    /// 可选拖动坐标过滤器（用于实现边缘滑轨锁定与脱离阈值）
    var dragOriginFilter: ((_ proposedOrigin: NSPoint, _ startOrigin: NSPoint, _ dx: CGFloat, _ dy: CGFloat) -> NSPoint)?
    /// 拖拽结束后回调，用于持久化窗口坐标
    var onDragFinished: (() -> Void)?
    /// 可选精准命中热区回调（返回 nil 时整视图可点；返回矩形时透明外框穿透给下方应用）
    var hitTestRectProvider: ((NSRect) -> NSRect?)?
    /// 可选右键菜单构建回调
    var contextMenuProvider: (() -> NSMenu?)?
    /// 可选悬停提示文案（用于最小化图标悬停说明）
    var hoverTooltipText: String? = nil
    /// 可选悬停提示顶部内缩计算回调（扣除画布顶部透明留白，随缩放实时计算）
    var tooltipTopInsetProvider: (() -> CGFloat)? = nil
    /// 是否为悬停提示文字启用快速逐字打字机特效（用于桌宠头顶气泡）
    var enableTooltipTypewriter: Bool = false
    /// 可选悬停打字机方块光标颜色提供回调（按气泡有效外观返回对应桌宠主题色）
    var tooltipCursorColorProvider: ((NSAppearance?) -> NSColor)? = nil
    /// 是否在悬停时轻亮背景（用于最小化图标）
    var enableHoverHighlight: Bool = false
    /// 是否拦截内部非按钮子视图的命中测试，使文本/圆点/进度条区域均可直接拖拽整窗
    var interceptNonButtonHits: Bool = false
    /// 是否允许通过拖拽此区域移动窗口（锁定位置时置为 false）
    var isDragEnabled: Bool = true

    private var dragStartScreenPoint: NSPoint = .zero
    private var windowStartOrigin: NSPoint = .zero
    private var didDrag: Bool = false
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false

    /// 接受首次鼠标按下，避免首次点击只激活窗口而不触发事件
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 按可选精准热区裁剪命中测试，使头顶道具留白区域可穿透点击下方窗口
    /// - Parameter point: 父视图坐标系命中点
    /// - Returns: 命中自身或 nil（穿透）
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let provider = hitTestRectProvider else {
            guard let hit = super.hitTest(point) else { return nil }
            guard interceptNonButtonHits else { return hit }
            var cursor: NSView? = hit
            while let current = cursor, current !== self {
                if current is NSButton || current is ClickableBannerView {
                    return current
                }
                cursor = current.superview
            }
            return self
        }
        let local = superview != nil ? convert(point, from: superview) : point
        guard let activeRect = provider(bounds) else {
            return super.hitTest(point)
        }
        return activeRect.contains(local) ? self : nil
    }

    /// 提供可选右键菜单（如 Clawd 全量姿态预览）
    /// - Parameter event: 右键事件
    /// - Returns: 原生 NSMenu 或 nil
    override func menu(for event: NSEvent) -> NSMenu? {
        FloatingTooltipPresenter.shared.hide()
        return contextMenuProvider?()
    }

    /// 从窗口移除时清理关联的悬停提示
    /// - Parameter newWindow: 目标父窗口
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
    }

    /// 当启用悬停高亮或提示文案时注册鼠标追踪区域
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking {
            removeTrackingArea(old)
            tracking = nil
        }
        guard enableHoverHighlight || (hoverTooltipText != nil && !hoverTooltipText!.isEmpty) else {
            return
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

    /// 鼠标移入时轻亮底色并调度显示悬停提示
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHoverHighlight()
        if let tip = hoverTooltipText, !tip.isEmpty {
            let inset = tooltipTopInsetProvider?() ?? 0
            FloatingTooltipPresenter.shared.scheduleShow(
                text: tip,
                anchor: self,
                topInset: inset,
                typewriter: enableTooltipTypewriter,
                cursorColorProvider: tooltipCursorColorProvider
            )
        }
    }

    /// 鼠标移出时恢复底色并收起悬停提示
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateHoverHighlight()
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 更新悬停微亮背景
    private func updateHoverHighlight() {
        guard enableHoverHighlight else { return }
        wantsLayer = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? OverviewTheme.itemHoverBg(effectiveAppearance).cgColor
                : NSColor.clear.cgColor
        }
    }

    /// 记录按下时的屏幕坐标与窗口原点，并收起当前悬停提示与状态气泡
    /// - Parameter event: 鼠标按下事件
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide()
        StatusBubblePresenter.shared.hide(animated: false)
        guard let win = self.window else { return }
        dragStartScreenPoint = NSEvent.mouseLocation
        windowStartOrigin = win.frame.origin
        didDrag = false
    }

    /// 跟随鼠标位移平滑移动悬浮窗
    /// - Parameter event: 鼠标拖拽事件
    override func mouseDragged(with event: NSEvent) {
        guard isDragEnabled, let win = self.window else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartScreenPoint.x
        let dy = current.y - dragStartScreenPoint.y
        if abs(dx) > 3 || abs(dy) > 3 {
            if !didDrag {
                didDrag = true
                onDragBegan?()
            }
        }
        if didDrag {
            let proposed = NSPoint(x: windowStartOrigin.x + dx, y: windowStartOrigin.y + dy)
            let nextOrigin = dragOriginFilter?(proposed, windowStartOrigin, dx, dy) ?? proposed
            win.setFrameOrigin(nextOrigin)
            onDragged?()
        }
    }

    /// 鼠标抬起时区分点击回调与拖拽落盘回调
    /// - Parameter event: 鼠标抬起事件
    override func mouseUp(with event: NSEvent) {
        if didDrag {
            onDragFinished?()
        } else {
            onClick?()
        }
    }
}

/// 支持首次点击直响、悬停微亮圆角底色、手型光标与悬浮提示的可点击横条容器（用于复制会话链接）
final class ClickableBannerView: NSView {
    /// 左键单击回调
    var onClick: (() -> Void)?
    /// 悬停提示文案
    var hoverTooltipText: String = ""
    /// 悬停提示气泡最大宽度（pt）；传入后自动折行展示完整长文本
    var hoverTooltipMaxWidth: CGFloat? = nil
    /// 鼠标悬停状态变化回调（不受 isInteractive 限制，用于控制行内操作按钮显隐）
    var onHoverChanged: ((Bool) -> Void)?
    /// 未悬停时的默认底色（如选中标题行的柔和强调背景）；为 nil 时保持透明
    var defaultBackgroundColor: NSColor? = nil {
        didSet { updateHoverBackground() }
    }
    /// 是否启用点击与悬停高亮
    var isInteractive: Bool = true {
        didSet {
            if !isInteractive {
                isHovered = false
            }
            updateHoverBackground()
            window?.invalidateCursorRects(for: self)
        }
    }

    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false

    /// 初始化可点击横条容器
    /// - Parameter frameRect: 初始区域
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.cornerRadius = OverlayScale.s(5)
        self.layer?.cornerCurve = .continuous
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 保证非激活悬浮窗中首次点击即可直接触发复制
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 启用交互时接管非按钮子视图的命中测试，确保点击文字任意位置都可触发复制
    /// - Parameter point: 父坐标系命中点
    /// - Returns: 实际响应事件的视图
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if isInteractive && !(hit is NSButton) {
            return self
        }
        return hit
    }

    /// 系统亮暗模式切换时刷新悬停背景色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverBackground()
    }

    /// 可点击时将光标切换为手型，直观提示可交互
    override func resetCursorRects() {
        discardCursorRects()
        if isInteractive {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    /// 视图移出窗口时收起关联的悬停气泡
    /// - Parameter newWindow: 目标窗口（销毁时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
    }

    /// 更新鼠标悬停追踪区域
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

    /// 鼠标移入时触发悬停回调：允许交互时轻亮底色；只要提示文案非空即调度展示（覆盖无来源终端的不可点击会话行）
    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        if isInteractive {
            isHovered = true
            updateHoverBackground()
        }
        if !hoverTooltipText.isEmpty {
            FloatingTooltipPresenter.shared.scheduleShow(
                text: hoverTooltipText,
                anchor: self,
                maxWidth: hoverTooltipMaxWidth
            )
        }
    }

    /// 鼠标移出时触发悬停回调、恢复透明背景并收起提示
    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        isHovered = false
        updateHoverBackground()
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 按下时收起提示并仅在允许交互时触发回调
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        guard isInteractive else {
            super.mouseDown(with: event)
            return
        }
        onClick?()
    }

    /// 刷新悬停微亮背景色（未悬停时保留可选 defaultBackgroundColor）
    private func updateHoverBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isInteractive && isHovered)
                ? OverviewTheme.itemHoverBg(effectiveAppearance).cgColor
                : (defaultBackgroundColor ?? NSColor.clear).cgColor
        }
    }
}

/// 支持自定义悬停气泡且不阻塞父级拖拽条的整行内容容器（用于底部 Gemini / Claude 配额行整行悬停提示）
final class HoverTooltipContainerView: NSView {
    private var tracking: NSTrackingArea?

    /// 悬停时展示的完整说明文案（为空时不触发气泡）
    var tooltipText: String = "" {
        didSet {
            if tooltipText.isEmpty {
                FloatingTooltipPresenter.shared.hide(for: self)
            }
        }
    }

    /// 可选悬停气泡最大文本换行宽度（pt）；传入后自动折行展示，避免单行过长溢出卡片
    var tooltipMaxWidth: CGFloat? = nil

    /// 可选折行气泡的基准字号（未缩放，nil 时使用默认预览字号）
    var tooltipFontSize: CGFloat? = nil

    /// 初始化整行悬停提示容器并内嵌内容视图
    /// - Parameter contentView: 内部实际展示的布局视图
    init(contentView: NSView) {
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 销毁时清理可能残留的悬停气泡
    deinit {
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 从窗口移除时清理关联的悬停提示
    /// - Parameter newWindow: 目标父窗口（销毁时为 nil）
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            FloatingTooltipPresenter.shared.hide(for: self)
        }
    }

    /// 更新悬停追踪区域（使用 activeAlways 以兼容非激活悬浮窗，且不依赖 hitTest，不干扰父级拖拽）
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

    /// 鼠标移入整行内容区任意位置时调度显示悬停说明气泡
    override func mouseEntered(with event: NSEvent) {
        let tip = tooltipText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tip.isEmpty else { return }
        FloatingTooltipPresenter.shared.scheduleShow(
            text: tip,
            anchor: self,
            maxWidth: tooltipMaxWidth,
            fontSize: tooltipFontSize
        )
    }

    /// 鼠标移出整行内容区时隐藏气泡
    override func mouseExited(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
    }

    /// 按下时收起气泡并透传事件给父级拖拽条，避免影响拖拽整窗
    override func mouseDown(with event: NSEvent) {
        FloatingTooltipPresenter.shared.hide(for: self)
        super.mouseDown(with: event)
    }
}

/// 轻量圆形弧线旋转加载图标（用于状态提示栏预测中态，纯 CoreAnimation 驱动且鼠标穿透）
final class GeneratingSpinnerView: NSView {
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let spinnerColor: NSColor
    private let spinnerSize: CGFloat
    private let lineWidth: CGFloat

    /// 初始化圆形加载旋转指示器
    /// - Parameters:
    ///   - size: 图标外接正方形边长（pt）
    ///   - color: 弧线主色（轨道自动使用同色低透明度）
    ///   - lineWidth: 圆环描边宽度（pt）
    init(size: CGFloat = 12, color: NSColor = NSColor.systemOrange, lineWidth: CGFloat = 1.6) {
        self.spinnerSize = size
        self.spinnerColor = color
        self.lineWidth = lineWidth
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        self.wantsLayer = true
        self.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: size),
            self.heightAnchor.constraint(equalToConstant: size),
        ])

        trackLayer.fillColor = NSColor.clear.cgColor
        trackLayer.lineWidth = lineWidth
        trackLayer.lineCap = .round

        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.lineWidth = lineWidth
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0.0
        arcLayer.strokeEnd = 0.28

        self.layer?.addSublayer(trackLayer)
        self.layer?.addSublayer(arcLayer)
        updateStrokeColors()
        updateCircleGeometry()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 鼠标穿透，避免阻挡下方状态横条点击聚焦
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 布局变化时同步圆环中心与旋转锚点
    override func layout() {
        super.layout()
        updateCircleGeometry()
    }

    /// 挂载到窗口时同步 Retina 缩放比并启动顺时针旋转动画，移除时自动清理
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateContentsScale()
            startSpinning()
        } else {
            arcLayer.removeAnimation(forKey: "spin")
        }
    }

    /// 跨不同缩放比显示器拖移窗口时同步更新图层缩放比，防止圆环发虚
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    /// 系统外观变化时刷新轨道与弧线颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStrokeColors()
    }

    /// 同步轨道与弧线图层的 Retina 渲染倍率
    private func updateContentsScale() {
        guard let scale = window?.backingScaleFactor, scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.contentsScale = scale
        arcLayer.contentsScale = scale
        CATransaction.commit()
    }

    /// 按当前尺寸重算圆环路径与居中锚点（禁用隐式动画防止重建时跳变）
    private func updateCircleGeometry() {
        let side = min(bounds.width, bounds.height) > 0 ? min(bounds.width, bounds.height) : spinnerSize
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let inset = lineWidth / 2.0 + 0.5
        let ovalRect = rect.insetBy(dx: inset, dy: inset)
        let circlePath = CGPath(ellipseIn: ovalRect, transform: nil)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = rect
        trackLayer.path = circlePath

        arcLayer.frame = rect
        arcLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        arcLayer.position = CGPoint(x: rect.midX, y: rect.midY)
        arcLayer.path = circlePath
        CATransaction.commit()
    }

    /// 刷新轨道与前景旋转弧线颜色
    private func updateStrokeColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackLayer.strokeColor = spinnerColor.withAlphaComponent(0.22).cgColor
            arcLayer.strokeColor = spinnerColor.cgColor
        }
    }

    /// 启动无限顺时针旋转动画（macOS 默认非翻转坐标下负角速度为顺时针）
    private func startSpinning() {
        guard arcLayer.animation(forKey: "spin") == nil else { return }
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0.0
        anim.toValue = -Double.pi * 2.0
        anim.duration = 0.85
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.isRemovedOnCompletion = false
        arcLayer.add(anim, forKey: "spin")
    }
}
