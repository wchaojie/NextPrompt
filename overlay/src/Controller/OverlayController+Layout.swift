import Cocoa
import Foundation

/// 悬浮窗当前吸附的屏幕边缘集合（用于拖动时的轴向滑轨锁定）
struct SnapEdgeSet: OptionSet {
    let rawValue: Int
    static let left = SnapEdgeSet(rawValue: 1 << 0)
    static let right = SnapEdgeSet(rawValue: 1 << 1)
    static let bottom = SnapEdgeSet(rawValue: 1 << 2)
    static let top = SnapEdgeSet(rawValue: 1 << 3)
}

// MARK: - 窗口探测、双独立坐标定位与进程锁持久化

extension OverlayController {
    /// 定位并调整独立展开建议小窗口尺寸：首次按独立保存坐标落位，后续高度变化保持右边缘与底边锚点
    /// - Parameter targetSize: 目标窗口总尺寸（含四周透明阴影边距）
    func positionExpandedPanel(for targetSize: NSSize) {
        let candidateFrame: NSRect
        if !hasPositionedExpandedPanel {
            hasPositionedExpandedPanel = true
            let origin = savedOrDefaultOrigin(for: targetSize, collapsed: false)
            candidateFrame = NSRect(origin: origin, size: targetSize)
        } else {
            var frame = panel.frame
            let oldRight = frame.maxX
            let oldBottom = frame.minY
            frame.size = targetSize
            frame.origin.x = oldRight - targetSize.width
            frame.origin.y = oldBottom
            candidateFrame = frame
        }

        let clamped = clampFrameToVisibleScreen(candidateFrame, topClearance: dockedPetTopClearance)
        // 同尺寸的预测状态切换只更新内容，避免强制提交整窗和圆角渐变。
        if panel.frame != clamped {
            let resized = panel.frame.size != clamped.size
            panel.setFrame(clamped, display: true, animate: false)
            if resized {
                shadowCardView.needsLayout = true
                borderOverlayView.needsDisplay = true
            }
        }
        if petPanel != nil, windowState.petDockedToTop, !windowState.collapsed {
            syncDockedPetPosition(animated: false, persist: false)
        }
    }

    /// 通用屏幕主窗口探测：查询指定进程（或回退进程名集合）面积最大的 layer == 0 窗口并换算为 AppKit 坐标系矩形
    /// - Parameters:
    ///   - targetApp: 运行中的目标应用实例
    ///   - fallbackOwnerNames: 进程未匹配时兜底比对的窗口归属名称（全小写）
    /// - Returns: AppKit 坐标系下的主窗口矩形，未找到返回 nil
    private func findMainWindowFrame(
        for targetApp: NSRunningApplication?,
        fallbackOwnerNames: Set<String>
    ) -> NSRect? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]],
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return nil
        }

        var bestRect: NSRect? = nil
        var bestArea: CGFloat = 0

        let selfPid = ProcessInfo.processInfo.processIdentifier
        let targetPid = targetApp?.processIdentifier
        for item in list {
            let ownerPid = item[kCGWindowOwnerPID as String] as? pid_t ?? -1
            if ownerPid == selfPid { continue }
            let layer = item[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            if let expectedPid = targetPid {
                guard ownerPid == expectedPid else { continue }
            } else {
                let owner = (item[kCGWindowOwnerName as String] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard fallbackOwnerNames.contains(owner) else { continue }
            }
            guard let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 300,
                  cgRect.height >= 200 else {
                continue
            }
            let area = cgRect.width * cgRect.height
            if area > bestArea {
                bestArea = area
                let appKitY = primaryHeight - (cgRect.origin.y + cgRect.height)
                bestRect = NSRect(x: cgRect.origin.x, y: appKitY, width: cgRect.width, height: cgRect.height)
            }
        }
        return bestRect
    }

    /// 查询当前屏幕上面积最大的 Antigravity 桌面端（APP）主窗口矩形
    /// - Returns: APP 主窗口在 AppKit 坐标系下的 frame，未找到时返回 nil
    func findAntigravityDesktopWindowFrame() -> NSRect? {
        findMainWindowFrame(for: findRunningAntigravityApp(), fallbackOwnerNames: ["antigravity"])
    }

    /// 查询当前屏幕上面积最大的 Antigravity IDE 主窗口矩形
    /// - Returns: IDE 主窗口在 AppKit 坐标系下的 frame，未找到时返回 nil
    func findAntigravityIdeWindowFrame() -> NSRect? {
        findMainWindowFrame(for: findRunningAntigravityIdeApp(), fallbackOwnerNames: ["antigravity ide"])
    }

    /// 查询用于定位锚点的主窗口矩形（按已开启客户端优先级探测 APP 或 IDE 主窗口）
    /// - Returns: 目标主窗口在 AppKit 坐标系下的 frame，未找到时返回 nil
    func findAntigravityMainWindowFrame() -> NSRect? {
        if enableApp, let desktopFrame = findAntigravityDesktopWindowFrame() {
            return desktopFrame
        }
        if enableIde, let ideFrame = findAntigravityIdeWindowFrame() {
            return ideFrame
        }
        return findAntigravityDesktopWindowFrame() ?? findAntigravityIdeWindowFrame()
    }

    /// 获取用于计算默认位置的基准矩形（优先 Antigravity 主窗口，否则主屏可见工作区）
    /// - Returns: 基准矩形
    func resolveAnchorBounds() -> NSRect {
        if let agFrame = findAntigravityMainWindowFrame() {
            return agFrame
        }
        let screen = NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// 获取用于计算首次默认位置的屏幕可见工作区（优先 Antigravity 主窗口所在屏幕，其次主屏幕）
    /// - Returns: 目标屏幕的 visibleFrame
    func resolveDefaultScreenVisibleFrame() -> NSRect {
        if let agFrame = findAntigravityMainWindowFrame(),
           let agScreen = resolveScreen(for: agFrame) {
            return agScreen.visibleFrame
        }
        let screen = NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// 按屏幕可用高度计算首次默认展开位置距屏幕底部的留白（pt），避开底部输入框与 Dock
    /// - Parameter visibleHeight: 屏幕可见工作区高度
    /// - Returns: 建议的底部留白高度（120～168pt）
    private func defaultExpandedBottomOffset(for visibleHeight: CGFloat) -> CGFloat {
        min(168.0, max(120.0, round(visibleHeight * 0.15)))
    }

    /// 计算首次安装展开态窗口默认坐标：紧贴目标屏幕最右侧吸附线，下方距离屏幕底部保留舒适空间
    /// - Parameter size: 含透明阴影边距的展开态窗口尺寸
    /// - Returns: 默认展开窗口原点
    func computeDefaultExpandedOrigin(for size: NSSize) -> NSPoint {
        let visible = resolveDefaultScreenVisibleFrame()
        let alignedX = visible.maxX - edgeSnapGap - size.width + shadowInset
        let alignedY = visible.minY + defaultExpandedBottomOffset(for: visible.height) - shadowInset
        return NSPoint(x: alignedX, y: alignedY)
    }

    /// 计算最小化图标默认坐标：与首次展开窗口保持一致，贴靠目标屏幕最右侧并距底留出空间
    /// - Parameter size: 含透明阴影边距的最小化图标窗口尺寸
    /// - Returns: 默认最小化图标原点
    func computeDefaultCollapsedOrigin(for size: NSSize) -> NSPoint {
        let visible = resolveDefaultScreenVisibleFrame()
        let alignedX = visible.maxX - edgeSnapGap - size.width + shadowInset
        let alignedY = visible.minY + defaultExpandedBottomOffset(for: visible.height) - shadowInset
        return NSPoint(x: alignedX, y: alignedY)
    }

    /// 读取指定模式各自保存的独立坐标，缺失时回退到对应模式的默认坐标
    /// - Parameters:
    ///   - size: 目标窗口尺寸
    ///   - collapsed: 是否为最小化图标模式
    /// - Returns: 窗口左下角原点
    func savedOrDefaultOrigin(for size: NSSize, collapsed: Bool) -> NSPoint {
        if collapsed {
            let fallback = computeDefaultCollapsedOrigin(for: size)
            return NSPoint(
                x: windowState.collapsedX.map { CGFloat($0) } ?? fallback.x,
                y: windowState.collapsedY.map { CGFloat($0) } ?? fallback.y
            )
        }
        let fallback = computeDefaultExpandedOrigin(for: size)
        return NSPoint(
            x: windowState.expandedX.map { CGFloat($0) } ?? fallback.x,
            y: windowState.expandedY.map { CGFloat($0) } ?? fallback.y
        )
    }

    /// 初始化建议小窗口到其独立保存位置（或首次默认右下角靠右位置）
    /// - Parameter size: 初始窗口尺寸
    func applySavedOrDefaultExpandedPosition(size: NSSize) {
        let origin = savedOrDefaultOrigin(for: size, collapsed: false)
        let clamped = clampFrameToVisibleScreen(NSRect(origin: origin, size: size), topClearance: dockedPetTopClearance)
        panel.setFrame(clamped, display: false)
    }

    /// 按「中心点包含 -> 交集面积最大 -> 中心距离最近」精确解析窗口归属的显示器（避免多屏拖出边缘后误回退 NSScreen.main）
    /// - Parameter frame: 目标窗口矩形
    /// - Returns: 归属显示器（无显示器时返回 nil）
    func resolveScreen(for frame: NSRect) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let containing = screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        var bestOverlapScreen: NSScreen? = nil
        var bestArea: CGFloat = 0
        for s in screens {
            let inter = s.frame.intersection(frame)
            if !inter.isNull && !inter.isEmpty {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestOverlapScreen = s
                }
            }
        }
        if let matched = bestOverlapScreen {
            return matched
        }
        return screens.min { lhs, rhs in
            let dl = hypot(center.x - lhs.frame.midX, center.y - lhs.frame.midY)
            let dr = hypot(center.x - rhs.frame.midX, center.y - rhs.frame.midY)
            return dl < dr
        }
    }

    /// 检查给定屏幕四个方向上是否存在相邻显示器覆盖窗口当前跨度（确保内侧接缝仍可自由跨屏）
    /// - Parameters:
    ///   - screen: 窗口当前归属屏幕
    ///   - frame: 当前窗口矩形
    /// - Returns: 存在相邻显示器的方向集合
    private func adjacentScreenEdges(for screen: NSScreen, frame: NSRect) -> SnapEdgeSet {
        let base = screen.frame
        let eps: CGFloat = 2.0
        var result: SnapEdgeSet = []
        for other in NSScreen.screens where other !== screen {
            let f = other.frame
            let verticalOverlap = f.maxY > frame.minY + shadowInset + eps && f.minY < frame.maxY - shadowInset - eps
            let horizontalOverlap = f.maxX > frame.minX + shadowInset + eps && f.minX < frame.maxX - shadowInset - eps
            if verticalOverlap {
                if abs(f.maxX - base.minX) <= eps || (f.minX < base.minX && f.maxX >= base.minX - eps) {
                    result.insert(.left)
                }
                if abs(f.minX - base.maxX) <= eps || (f.maxX > base.maxX && f.minX <= base.maxX + eps) {
                    result.insert(.right)
                }
            }
            if horizontalOverlap {
                if abs(f.maxY - base.minY) <= eps || (f.minY < base.minY && f.maxY >= base.minY - eps) {
                    result.insert(.bottom)
                }
                if abs(f.minY - base.maxY) <= eps || (f.maxY > base.maxY && f.minY <= base.maxY + eps) {
                    result.insert(.top)
                }
            }
        }
        return result
    }

    /// 按卡片视觉边缘将目标矩形限制在所属屏幕或主屏幕的可见工作区范围内，
    /// 允许四周透明阴影外边距贴近屏边，避免将右对齐位置强行向左挤偏
    /// - Parameters:
    ///   - frame: 候选窗口矩形
    ///   - topClearance: 可选顶部额外留白（如桌宠吸附在卡片上沿时的可视高度）
    /// - Returns: 安全可见的窗口矩形
    func clampFrameToVisibleScreen(_ frame: NSRect, topClearance: CGFloat = 0) -> NSRect {
        guard let visible = resolveScreen(for: frame)?.visibleFrame else {
            return frame
        }
        var next = frame
        let cardMargin: CGFloat = edgeSnapGap
        let minX = visible.minX + cardMargin - shadowInset
        let maxX = max(minX, visible.maxX - next.width + shadowInset - cardMargin)
        let minY = visible.minY + cardMargin - shadowInset
        let maxY = max(minY, visible.maxY - next.height + shadowInset - cardMargin - topClearance)
        next.origin.x = min(max(next.origin.x, minX), maxX)
        next.origin.y = min(max(next.origin.y, minY), maxY)
        return next
    }

    /// 像素宠物脚底像素底边相对 petPanel.frame.minY 的偏移量（shadowInset + 随缩放调整的底部留白）
    private var petFootBottomOffset: CGFloat { shadowInset + OverlayScale.s(4.0) }

    /// 计算像素宠物吸附在指定悬浮窗矩形上沿时的窗口原点（并夹紧到卡片圆角内与屏幕可见区）
    /// - Parameters:
    ///   - targetPanelFrame: 目标悬浮窗外框矩形（含四周透明阴影边距）
    ///   - preferredOffsetX: 期望的宠物水平中心相对卡片真实左边缘偏移；nil 时沿用已保存偏移或顶部偏左默认位置
    /// - Returns: 经夹紧后的 petPanel 目标左下角原点
    func computeDockedPetOrigin(for targetPanelFrame: NSRect, preferredOffsetX: CGFloat? = nil) -> NSPoint {
        let cardMinX = targetPanelFrame.minX + shadowInset
        let cardMaxX = targetPanelFrame.maxX - shadowInset
        let cardWidth = max(OverlayScale.s(64.0), cardMaxX - cardMinX)
        let cardTopY = targetPanelFrame.maxY - shadowInset
        let edgeInset: CGFloat = OverlayScale.s(32.0)
        let defaultDockOffsetX = OverlayScale.s(62.0)
        let rawOffset = preferredOffsetX
            ?? windowState.petDockOffsetX.map { CGFloat($0) }
            ?? defaultDockOffsetX
        let clampedOffset = min(max(rawOffset, edgeInset), max(edgeInset, cardWidth - edgeInset))
        let petWidth = petPanel.frame.width
        let targetOrigin = NSPoint(
            x: cardMinX + clampedOffset - petWidth / 2.0,
            y: cardTopY - petFootBottomOffset
        )
        // 仅在水平方向夹紧至屏幕可见区；垂直方向严格锚定卡片上沿，避免顶部透明留白被菜单栏压低而遮挡顶栏
        guard let visible = resolveScreen(for: targetPanelFrame)?.visibleFrame else {
            return targetOrigin
        }
        let cardMargin: CGFloat = 8
        let minX = visible.minX + cardMargin - shadowInset
        let maxX = max(minX, visible.maxX - petWidth + shadowInset - cardMargin)
        return NSPoint(
            x: min(max(targetOrigin.x, minX), maxX),
            y: targetOrigin.y
        )
    }

    /// 桌宠吸附在悬浮窗上沿时为顶部预留的本体可视高度（基准 44pt，随缩放调整），避免吸附到菜单栏下方时裁切桌宠或遮挡顶栏
    var dockedPetTopClearance: CGFloat {
        (windowState.petDockedToTop && !windowState.collapsed && petPanel != nil)
            ? OverlayScale.s(44.0)
            : 0.0
    }

    /// 将已吸附的像素宠物同步定位到悬浮窗当前上沿（同时确保宠物层级高于悬浮窗）
    /// - Parameters:
    ///   - animated: 是否使用短促缓出动画贴合
    ///   - persist: 是否将更新后的宠物坐标一并写入 overlay-state.json
    func syncDockedPetPosition(animated: Bool, persist: Bool) {
        guard petPanel != nil, windowState.petDockedToTop, !windowState.collapsed else { return }
        petDockAnimationGeneration += 1
        let targetOrigin = computeDockedPetOrigin(for: panel.frame)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                petPanel.animator().setFrameOrigin(targetOrigin)
            }
        } else {
            petPanel.setFrameOrigin(targetOrigin)
        }
        if shouldShowOverlay {
            petPanel.orderFrontRegardless()
        }
        if persist {
            windowState.collapsedX = Double(targetOrigin.x)
            windowState.collapsedY = Double(targetOrigin.y)
            saveWindowState()
        }
    }

    /// 悬浮窗四周边缘吸附后与屏幕可见工作区（visibleFrame）保持的间隔距离（pt）
    private var edgeSnapGap: CGFloat { 12.0 }
    /// 触发四周边缘吸附的距离阈值（卡片视觉边缘距屏幕可见边缘 <= 64pt 时自动吸至 12pt 间隔处）
    private var edgeSnapThreshold: CGFloat { 64.0 }
    /// 沿边缘滑轨拖动时，垂直于吸附边方向需要拉离的距离阈值（超过 48pt 脱离滑轨）
    private var edgeDetachThreshold: CGFloat { 48.0 }

    /// 识别当前悬浮窗是否贴合在屏幕四边的吸附线上，并在拖动开始时记录为滑轨锁
    func beginPanelEdgeDrag() {
        isPanelBeingDragged = true
        activeDragSnapEdges = detectSnappedEdges(for: panel.frame)
    }

    /// 检测给定窗口矩形当前贴合的屏幕可见边缘集合（误差 <= 3pt 视为已吸附）
    /// - Parameter frame: 目标窗口矩形（含四周透明阴影边距）
    /// - Returns: 当前命中的吸附边集合
    func detectSnappedEdges(for frame: NSRect) -> SnapEdgeSet {
        guard let visible = resolveScreen(for: frame)?.visibleFrame else {
            return []
        }

        let gap = edgeSnapGap
        let topClearance = dockedPetTopClearance
        let tolerance: CGFloat = 3.0

        let minOriginX = visible.minX + gap - shadowInset
        let maxOriginX = max(minOriginX, visible.maxX - frame.width + shadowInset - gap)
        let minOriginY = visible.minY + gap - shadowInset
        let maxOriginY = max(minOriginY, visible.maxY - frame.height + shadowInset - gap - topClearance)

        var edges: SnapEdgeSet = []
        if abs(frame.origin.x - minOriginX) <= tolerance {
            edges.insert(.left)
        } else if abs(frame.origin.x - maxOriginX) <= tolerance {
            edges.insert(.right)
        }
        if abs(frame.origin.y - minOriginY) <= tolerance {
            edges.insert(.bottom)
        } else if abs(frame.origin.y - maxOriginY) <= tolerance {
            edges.insert(.top)
        }
        return edges
    }

    /// 拖动过程中按当前边缘滑轨锁过滤目标原点：
    /// - 左/右侧吸附时自由上下移动，左右锁定直至拉离 >= 48pt；
    /// - 底/顶部吸附时自由左右移动，上下锁定直至拉离 >= 48pt；
    /// - 角落双边吸附时按初始主拖拽方向自动解锁正交边，斜向拉离超过阈值则同时脱开。
    /// - Parameters:
    ///   - proposed: 跟随鼠标的期望窗口原点
    ///   - startOrigin: 本次按下时的窗口原点
    ///   - dx: 水平总位移
    ///   - dy: 垂直总位移
    /// - Returns: 过滤后的实际窗口原点
    func filterPanelDragOrigin(proposed: NSPoint, startOrigin: NSPoint, dx: CGFloat, dy: CGFloat) -> NSPoint {
        var next = proposed
        var edges = activeDragSnapEdges
        if !edges.isEmpty {
            let hasHorizontal = edges.contains(.left) || edges.contains(.right)
            let hasVertical = edges.contains(.bottom) || edges.contains(.top)
            let detach = edgeDetachThreshold

            // 角落双边吸附时，按明显的主拖拽方向平滑切到单边滑轨（避免轻微手抖卡在角落不动）
            if hasHorizontal && hasVertical {
                if abs(dx) > 6 && abs(dx) >= abs(dy) * 1.4 {
                    edges.remove([.left, .right])
                } else if abs(dy) > 6 && abs(dy) >= abs(dx) * 1.4 {
                    edges.remove([.bottom, .top])
                }
            }

            if edges.contains(.left) && abs(dx) >= detach {
                edges.remove(.left)
            }
            if edges.contains(.right) && abs(dx) >= detach {
                edges.remove(.right)
            }
            if edges.contains(.bottom) && abs(dy) >= detach {
                edges.remove(.bottom)
            }
            if edges.contains(.top) && abs(dy) >= detach {
                edges.remove(.top)
            }

            activeDragSnapEdges = edges

            if edges.contains(.left) || edges.contains(.right) {
                next.x = startOrigin.x
            }
            if edges.contains(.bottom) || edges.contains(.top) {
                next.y = startOrigin.y
            }
        }

        // 实时阻止窗口被拖出无相邻显示器的外边界；相邻屏幕接缝处仍完全放行跨屏
        let candidateFrame = NSRect(origin: next, size: panel.frame.size)
        if let screen = resolveScreen(for: candidateFrame) {
            let visible = screen.visibleFrame
            let adjacent = adjacentScreenEdges(for: screen, frame: candidateFrame)
            let minX = visible.minX + edgeSnapGap - shadowInset
            let maxX = max(minX, visible.maxX - candidateFrame.width + shadowInset - edgeSnapGap)
            let minY = visible.minY + edgeSnapGap - shadowInset
            let maxY = max(minY, visible.maxY - candidateFrame.height + shadowInset - edgeSnapGap - dockedPetTopClearance)
            if !adjacent.contains(.left) {
                next.x = max(next.x, minX)
            }
            if !adjacent.contains(.right) {
                next.x = min(next.x, maxX)
            }
            if !adjacent.contains(.bottom) {
                next.y = max(next.y, minY)
            }
            if !adjacent.contains(.top) {
                next.y = min(next.y, maxY)
            }
        }
        return next
    }

    /// 判断给定窗口的卡片视觉边缘是否已超出任意屏幕可见工作区
    /// - Parameter frame: 目标窗口矩形（含四周透明阴影边距）
    /// - Returns: 任意一边跑出所在屏幕可见区返回 true
    func isFrameOutsideVisibleScreen(_ frame: NSRect) -> Bool {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else {
            // 窗口中心已不在任何显示器范围内，必然出屏
            return true
        }
        let visible = screen.visibleFrame
        let cardLeft = frame.minX + shadowInset
        let cardRight = frame.maxX - shadowInset
        let cardBottom = frame.minY + shadowInset
        let cardTop = frame.maxY - shadowInset
        let topLimit = visible.maxY - dockedPetTopClearance
        let tolerance: CGFloat = 1.0
        return cardLeft < visible.minX - tolerance
            || cardRight > visible.maxX + tolerance
            || cardBottom < visible.minY - tolerance
            || cardTop > topLimit + tolerance
    }

    /// 响应显示器插拔、分辨率变更或 Dock/菜单栏尺寸变化，自动将跑出屏幕的窗口吸回可见区
    @objc func handleScreenParametersChanged() {
        ensurePanelsOnVisibleScreen(animated: true)
        syncOptimizeAnchorVisibility(forceRescan: false)
    }

    /// 若主悬浮窗或独立桌宠跑出屏幕可见工作区，自动吸回屏幕内并保留 12pt 间隔
    /// - Parameter animated: 是否使用短促缓出动画吸回
    func ensurePanelsOnVisibleScreen(animated: Bool) {
        guard !isPanelBeingDragged, panel != nil else { return }

        if !windowState.collapsed && isFrameOutsideVisibleScreen(panel.frame) {
            let snapped = snapFrameToVisibleScreenEdges(panel.frame)
            let finalFrame = snapped.frame
            if finalFrame.origin != panel.frame.origin {
                windowState.expandedX = Double(finalFrame.origin.x)
                windowState.expandedY = Double(finalFrame.origin.y)
                let dockedOrigin: NSPoint? = (windowState.petDockedToTop && petPanel != nil)
                    ? computeDockedPetOrigin(for: finalFrame)
                    : nil
                if let docked = dockedOrigin {
                    windowState.collapsedX = Double(docked.x)
                    windowState.collapsedY = Double(docked.y)
                }
                saveWindowState()

                if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    petDockAnimationGeneration += 1
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.2
                        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                        panel.animator().setFrameOrigin(finalFrame.origin)
                        if let docked = dockedOrigin {
                            petPanel.animator().setFrameOrigin(docked)
                        }
                    }
                } else {
                    panel.setFrameOrigin(finalFrame.origin)
                    if let docked = dockedOrigin {
                        petPanel.setFrameOrigin(docked)
                    }
                }
            }
        }

        // 独立（未吸附）的桌宠若跑出屏幕外，也一并夹回安全区
        if petPanel != nil && !windowState.petDockedToTop && !isPetBeingDragged {
            let petClamped = clampFrameToVisibleScreen(petPanel.frame)
            if abs(petClamped.origin.x - petPanel.frame.origin.x) > 1.0
                || abs(petClamped.origin.y - petPanel.frame.origin.y) > 1.0 {
                windowState.collapsedX = Double(petClamped.origin.x)
                windowState.collapsedY = Double(petClamped.origin.y)
                saveWindowState()
                if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.2
                        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                        petPanel.animator().setFrameOrigin(petClamped.origin)
                    }
                } else {
                    petPanel.setFrameOrigin(petClamped.origin)
                }
            }
        }
    }

    /// 计算给定窗口矩形经屏幕四周边缘吸附后的目标矩形（X/Y 轴独立判断，支持单边与角落吸附）
    /// - Parameter frame: 候选窗口矩形（含四周透明阴影边距）
    /// - Returns: snappedFrame 为吸附/夹紧后的目标矩形，didSnap 表示是否命中边缘吸附
    func snapFrameToVisibleScreenEdges(_ frame: NSRect) -> (frame: NSRect, didSnap: Bool) {
        let clamped = clampFrameToVisibleScreen(frame)
        guard let visible = resolveScreen(for: clamped)?.visibleFrame else {
            return (clamped, false)
        }

        let gap = edgeSnapGap
        let threshold = edgeSnapThreshold
        let topClearance = dockedPetTopClearance
        let minOriginX = visible.minX + gap - shadowInset
        let maxOriginX = max(minOriginX, visible.maxX - clamped.width + shadowInset - gap)
        let minOriginY = visible.minY + gap - shadowInset
        let maxOriginY = max(minOriginY, visible.maxY - clamped.height + shadowInset - gap - topClearance)

        var next = clamped
        var didSnap = false

        // 水平方向：靠近左边或右边时分别吸附到距边缘 gap 处
        let distLeft = (clamped.minX + shadowInset) - visible.minX
        let distRight = visible.maxX - (clamped.maxX - shadowInset)
        if distLeft <= threshold && distLeft <= distRight {
            if abs(next.origin.x - minOriginX) > 0.5 {
                next.origin.x = minOriginX
                didSnap = true
            }
        } else if distRight <= threshold {
            if abs(next.origin.x - maxOriginX) > 0.5 {
                next.origin.x = maxOriginX
                didSnap = true
            }
        }

        // 垂直方向：靠近底边或顶边（菜单栏下方，已吸附桌宠时额外留出桌宠身高）时分别吸附到目标间隔处
        let distBottom = (clamped.minY + shadowInset) - visible.minY
        let distTop = (visible.maxY - topClearance) - (clamped.maxY - shadowInset)
        if distBottom <= threshold && distBottom <= distTop {
            if abs(next.origin.y - minOriginY) > 0.5 {
                next.origin.y = minOriginY
                didSnap = true
            }
        } else if distTop <= threshold {
            if abs(next.origin.y - maxOriginY) > 0.5 {
                next.origin.y = maxOriginY
                didSnap = true
            }
        }

        return (next, didSnap)
    }

    /// 持久化独立展开建议小窗口的坐标到 overlay-state.json：松手时命中四周边缘吸附则平滑贴合至 12pt 间隔处（已吸附宠物同步跟随）
    func persistExpandedOrigin() {
        isPanelBeingDragged = false
        activeDragSnapEdges = []
        // 用户手动拖动窗口后，不再在退出设置页时强行拉回旧的横向坐标
        preSettingsHorizontalOrigin = nil
        let currentFrame = panel.frame
        let snapped = snapFrameToVisibleScreenEdges(currentFrame)
        let finalFrame = snapped.frame

        windowState.expandedX = Double(finalFrame.origin.x)
        windowState.expandedY = Double(finalFrame.origin.y)

        let dockedOrigin: NSPoint?
        if windowState.petDockedToTop && !windowState.collapsed && petPanel != nil {
            let origin = computeDockedPetOrigin(for: finalFrame)
            dockedOrigin = origin
            windowState.collapsedX = Double(origin.x)
            windowState.collapsedY = Double(origin.y)
        } else {
            dockedOrigin = nil
        }
        saveWindowState()

        let shouldAnimate = (snapped.didSnap || finalFrame.origin != currentFrame.origin)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            // 与宠物吸附动画共享序号递增，打断可能残留的旧动画回调
            petDockAnimationGeneration += 1
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrameOrigin(finalFrame.origin)
                if let docked = dockedOrigin {
                    petPanel.animator().setFrameOrigin(docked)
                }
            }, completionHandler: { [weak self] in
                guard let self = self else { return }
                if dockedOrigin != nil && self.shouldShowOverlay {
                    self.petPanel.orderFrontRegardless()
                }
            })
        } else {
            if finalFrame.origin != currentFrame.origin {
                panel.setFrameOrigin(finalFrame.origin)
            }
            if let docked = dockedOrigin {
                petPanel.setFrameOrigin(docked)
                if shouldShowOverlay {
                    petPanel.orderFrontRegardless()
                }
            }
        }
    }

    /// 持久化常驻无边框小怪兽图标的坐标；松手时若靠近悬浮窗上沿则自动吸附并保持随窗联动，远离则解除吸附
    func persistPetOrigin() {
        let clamped = clampFrameToVisibleScreen(petPanel.frame)
        if clamped.origin != petPanel.frame.origin {
            petPanel.setFrameOrigin(clamped.origin)
        }

        let wasDocked = windowState.petDockedToTop
        let previousDockOrigin = wasDocked ? computeDockedPetOrigin(for: panel.frame) : nil

        // 悬浮窗展开可见时检测是否靠近卡片上沿（完整版与精简版共用）
        if !windowState.collapsed && shouldShowOverlay && panel.isVisible {
            let cardMinX = panel.frame.minX + shadowInset
            let cardMaxX = panel.frame.maxX - shadowInset
            let cardTopY = panel.frame.maxY - shadowInset
            let petCenterX = clamped.midX
            let petFootY = clamped.minY + petFootBottomOffset
            let verticalDistance = abs(petFootY - cardTopY)
            let horizontalInRange = (petCenterX >= cardMinX - 18.0 && petCenterX <= cardMaxX + 18.0)

            if verticalDistance <= 26.0 && horizontalInRange {
                let cardWidth = max(OverlayScale.s(64.0), cardMaxX - cardMinX)
                let edgeInset: CGFloat = OverlayScale.s(32.0)
                let dockOffsetX = min(max(petCenterX - cardMinX, edgeInset), max(edgeInset, cardWidth - edgeInset))
                windowState.petDockedToTop = true
                windowState.petDockOffsetX = Double(dockOffsetX)

                // 若浮窗当前贴近菜单栏导致桌宠没有足够站立空间，自动将浮窗下移避让
                var targetPanelFrame = panel.frame
                if let visible = resolveScreen(for: targetPanelFrame)?.visibleFrame {
                    let minOriginY = visible.minY + edgeSnapGap - shadowInset
                    let maxAllowedY = max(minOriginY, visible.maxY - targetPanelFrame.height + shadowInset - edgeSnapGap - dockedPetTopClearance)
                    if targetPanelFrame.origin.y > maxAllowedY {
                        targetPanelFrame.origin.y = maxAllowedY
                        windowState.expandedX = Double(targetPanelFrame.origin.x)
                        windowState.expandedY = Double(targetPanelFrame.origin.y)
                    }
                }
                let panelNeedsMove = abs(targetPanelFrame.origin.y - panel.frame.origin.y) > 0.5
                let dockedOrigin = computeDockedPetOrigin(for: targetPanelFrame, preferredOffsetX: dockOffsetX)
                windowState.collapsedX = Double(dockedOrigin.x)
                windowState.collapsedY = Double(dockedOrigin.y)
                saveWindowState()

                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    petDockAnimationGeneration += 1
                    let gen = petDockAnimationGeneration
                    let dipOrigin = NSPoint(x: dockedOrigin.x, y: dockedOrigin.y - 5.0)
                    let reboundOrigin = NSPoint(x: dockedOrigin.x, y: dockedOrigin.y + 2.0)
                    // 阶段一：0.11s 快速磁吸并下沉过冲 5pt，模拟落到上沿的冲击惯性（若浮窗贴顶则同步平滑下移避让）
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.11
                        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                        if panelNeedsMove {
                            panel.animator().setFrameOrigin(targetPanelFrame.origin)
                        }
                        petPanel.animator().setFrameOrigin(dipOrigin)
                    }, completionHandler: { [weak self] in
                        guard let self = self, self.petDockAnimationGeneration == gen else { return }
                        self.activePetView?.triggerTransientPose("squash", durationTicks: 5)
                        // 阶段二：0.08s 轻微弹起上越 2pt
                        NSAnimationContext.runAnimationGroup({ ctx in
                            ctx.duration = 0.08
                            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                            self.petPanel.animator().setFrameOrigin(reboundOrigin)
                        }, completionHandler: { [weak self] in
                            guard let self = self, self.petDockAnimationGeneration == gen else { return }
                            // 阶段三：0.07s 稳稳落回精准上沿坐标
                            NSAnimationContext.runAnimationGroup { ctx in
                                ctx.duration = 0.07
                                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                                self.petPanel.animator().setFrameOrigin(dockedOrigin)
                            }
                        })
                    })
                } else {
                    if panelNeedsMove {
                        panel.setFrameOrigin(targetPanelFrame.origin)
                    }
                    petPanel.setFrameOrigin(dockedOrigin)
                }
                petPanel.orderFrontRegardless()
                return
            }
        }

        // 未命中吸附范围时解除吸附并按自由坐标持久化
        windowState.petDockedToTop = false
        windowState.petDockOffsetX = nil
        windowState.collapsedX = Double(clamped.origin.x)
        windowState.collapsedY = Double(clamped.origin.y)
        saveWindowState()

        // 若刚刚从悬浮窗上沿拖开，播放轻快脱离惯性动画并触发原地抖动姿态
        if wasDocked,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let fromOrigin = previousDockOrigin {
            let dx = clamped.origin.x - fromOrigin.x
            let dy = clamped.origin.y - fromOrigin.y
            let dist = hypot(dx, dy)
            let ux: CGFloat = dist > 1.0 ? dx / dist : 0.0
            let uy: CGFloat = dist > 1.0 ? dy / dist : 1.0
            let rawRelease = NSPoint(x: clamped.origin.x + ux * 3.5, y: clamped.origin.y + uy * 3.5)
            let releaseOrigin = clampFrameToVisibleScreen(NSRect(origin: rawRelease, size: clamped.size)).origin

            petDockAnimationGeneration += 1
            let gen = petDockAnimationGeneration
            activePetView?.triggerTransientPose("jiggle", durationTicks: 6)
            // 阶段一：0.10s 沿脱离方向轻快外弹 3.5pt
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.10
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                petPanel.animator().setFrameOrigin(releaseOrigin)
            }, completionHandler: { [weak self] in
                guard let self = self, self.petDockAnimationGeneration == gen else { return }
                // 阶段二：0.11s 轻柔收回停稳到最终自由坐标
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.11
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.petPanel.animator().setFrameOrigin(clamped.origin)
                }
            })
        }
    }

    /// 从数据目录读取悬浮窗布局与偏好状态
    /// - Parameter dataDir: 插件数据目录
    /// - Returns: 读取到的状态或默认状态
    static func loadWindowState(dataDir: URL) -> OverlayWindowState {
        let url = dataDir.appendingPathComponent("overlay-state.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(OverlayWindowState.self, from: data) {
            return decoded
        }
        return OverlayWindowState()
    }

    /// 原子保存悬浮窗布局与偏好状态
    func saveWindowState() {
        let url = dataDir.appendingPathComponent("overlay-state.json")
        guard let data = try? JSONEncoder().encode(windowState) else { return }
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// 写入当前悬浮窗进程 PID 锁文件；若发现旧实例存活则先尝试温和结束，保持单实例
    func writePidFile() {
        let pidURL = dataDir.appendingPathComponent("overlay.pid")
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let oldText = try? String(contentsOf: pidURL, encoding: .utf8),
           let oldPid = Int32(oldText.trimmingCharacters(in: .whitespacesAndNewlines)),
           oldPid > 1,
           oldPid != myPid,
           kill(oldPid, 0) == 0 {
            _ = kill(oldPid, SIGTERM)
        }
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try? "\(myPid)\n".write(to: pidURL, atomically: true, encoding: .utf8)
    }

    /// 退出时仅当 overlay.pid 仍记录自身 PID 时清理该文件
    func cleanupPidFileIfOwned() {
        let pidURL = dataDir.appendingPathComponent("overlay.pid")
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let text = try? String(contentsOf: pidURL, encoding: .utf8),
           let recorded = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           recorded == myPid {
            try? FileManager.default.removeItem(at: pidURL)
        }
    }
}
