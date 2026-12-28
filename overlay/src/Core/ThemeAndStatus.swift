import Cocoa

// MARK: - 悬浮窗整体等比缩放工具

/// 悬浮窗整体 UI 与字体缩放管理（范围 80%～120%，步进 10%，共 5 档刻度；通过线性偏移使 100% 对应原 120%、80% 对应原 100%）
enum OverlayScale {
    /// 最小缩放比例（80%，对应实际渲染倍率 1.0）
    static let minValue: Double = 0.8
    /// 最大缩放比例（120%，对应实际渲染倍率 1.4）
    static let maxValue: Double = 1.2
    /// 刻度步进（10%）
    static let step: Double = 0.1
    /// 刻度总数（0.8, 0.9, 1.0, 1.1, 1.2）
    static let tickCount: Int = 5
    /// 逻辑显示比例到实际渲染倍率的线性偏移（使 100% 对应原 120%、80% 对应原 100%）
    static let visualOffset: CGFloat = 0.2
    /// 当前生效的全局缩放配置比例（0.8～1.2）
    static var current: CGFloat = 1.0

    /// 当前实际用于布局、字号与控件档位的渲染倍率（= current + 0.2）
    static var effective: CGFloat {
        effectiveScale(for: current)
    }

    /// 将逻辑显示比例（0.8～1.2）线性平移为实际渲染倍率（1.0～1.4）
    /// - Parameter scale: 逻辑显示比例
    /// - Returns: 实际渲染倍率
    static func effectiveScale(for scale: CGFloat) -> CGFloat {
        scale + visualOffset
    }

    /// 将原始数值夹紧到 [0.8, 1.2] 并四舍五入吸附到最近的 0.1 刻度
    /// - Parameter raw: 配置或滑块原始值
    /// - Returns: 规范化后的刻度比例（如 1.0）
    static func normalized(_ raw: Double) -> Double {
        let safe = raw.isFinite ? raw : 1.0
        let clamped = max(minValue, min(maxValue, safe))
        let snapped = (clamped / step).rounded() * step
        return max(minValue, min(maxValue, (snapped * 10.0).rounded() / 10.0))
    }

    /// 按当前缩放系数等比计算布局尺寸（保留 0.5pt 精度避免 Retina 屏发虚或抖动）
    /// - Parameters:
    ///   - value: 原 100% 基准尺寸（pt），内部按 scale + 0.2 换算
    ///   - scale: 可选逻辑缩放系数，默认读取 current
    /// - Returns: 缩放后的尺寸（pt）
    static func s(_ value: CGFloat, _ scale: CGFloat = current) -> CGFloat {
        (value * effectiveScale(for: scale) * 2.0).rounded() / 2.0
    }

    /// 按当前缩放系数等比计算字号
    /// - Parameters:
    ///   - size: 原 100% 基准字号（pt），内部按 scale + 0.2 换算
    ///   - scale: 可选逻辑缩放系数，默认读取 current
    /// - Returns: 缩放后的字号（pt）
    static func f(_ size: CGFloat, _ scale: CGFloat = current) -> CGFloat {
        (size * effectiveScale(for: scale) * 2.0).rounded() / 2.0
    }

    /// 构造缩放后的系统字体
    /// - Parameters:
    ///   - size: 原 100% 基准字号
    ///   - weight: 字重
    ///   - scale: 可选逻辑缩放系数
    /// - Returns: 缩放后的 NSFont
    static func font(ofSize size: CGFloat, weight: NSFont.Weight = .regular, scale: CGFloat = current) -> NSFont {
        NSFont.systemFont(ofSize: f(size, scale), weight: weight)
    }

    /// 构造缩放后的等宽数字系统字体
    /// - Parameters:
    ///   - size: 原 100% 基准字号
    ///   - weight: 字重
    ///   - scale: 可选逻辑缩放系数
    /// - Returns: 缩放后的等宽数字 NSFont
    static func monoDigitFont(ofSize size: CGFloat, weight: NSFont.Weight = .regular, scale: CGFloat = current) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: f(size, scale), weight: weight)
    }

    /// 为原生 AppKit 控件（开关、下拉框、分段、滑块）匹配合适的控件档位
    /// - Parameter scale: 可选逻辑缩放系数
    /// - Returns: 实际渲染倍率 >= 1.15（对应新 100% 及以上）使用 .regular，其余使用 .small
    static func controlSize(for scale: CGFloat = current) -> NSControl.ControlSize {
        effectiveScale(for: scale) >= 1.15 ? .regular : .small
    }
}

// MARK: - Overview 风格统一视觉色板

/// 与 Antigravity 侧栏 Overview 卡片一致的语义化视觉色板（自动适配暗色/亮色系统外观）
enum OverviewTheme {
    /// 卡片外框圆角（与 Overview 卡片一致的 12pt）
    static let panelCornerRadius: CGFloat = 12
    /// 列表项悬停高亮圆角
    static let itemCornerRadius: CGFloat = 8

    /// 判断给定外观是否为深色模式
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 深色模式返回 true
    static func isDark(_ appearance: NSAppearance? = NSApp.effectiveAppearance) -> Bool {
        let best = (appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua])
        return best == .darkAqua
    }

    /// 悬浮窗主卡片表面叠色（叠加在 NSVisualEffectView 磨砂玻璃之上，支持 overlayOpacity 自定义透明度）
    /// - Parameters:
    ///   - appearance: 视图有效外观
    ///   - opacity: 可选自定义不透明度（自动夹紧到 0.3～1.0；nil 时暗色 0.85、亮色 0.95）
    /// - Returns: 主表面颜色
    static func cardSurface(_ appearance: NSAppearance? = nil, opacity: CGFloat? = nil) -> NSColor {
        let clampedAlpha: CGFloat? = opacity.map { max(0.3, min(1.0, $0)) }
        if isDark(appearance) {
            return NSColor(srgbRed: 38.0 / 255.0, green: 42.0 / 255.0, blue: 58.0 / 255.0, alpha: clampedAlpha ?? 0.85)
        }
        return NSColor(srgbRed: 248.0 / 255.0, green: 250.0 / 255.0, blue: 252.0 / 255.0, alpha: clampedAlpha ?? 0.95)
    }

    /// 悬浮窗外圈 1px 细描边颜色（贴近 Overview 卡片 #5A5C6E 柔和轮廓）
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 外边框颜色
    static func cardBorder(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 120.0 / 255.0, green: 126.0 / 255.0, blue: 156.0 / 255.0, alpha: 0.34)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.18)
    }

    /// 标题栏下方与列表项之间的极细分隔线颜色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 分隔线颜色
    static func divider(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.07)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.13)
    }

    /// 顶部弱对比标题色（呼应 Overview 头部灰紫标题）
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 顶部标题文字色
    static func headerTitle(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 186.0 / 255.0, green: 192.0 / 255.0, blue: 214.0 / 255.0, alpha: 0.92)
        }
        return NSColor(srgbRed: 23.0 / 255.0, green: 28.0 / 255.0, blue: 38.0 / 255.0, alpha: 1.0)
    }

    /// 建议正文主文字色（柔和冷白，避免纯白刺眼）
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 正文主色
    static func primaryText(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 224.0 / 255.0, green: 229.0 / 255.0, blue: 244.0 / 255.0, alpha: 0.96)
        }
        return NSColor(srgbRed: 9.0 / 255.0, green: 12.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
    }

    /// 次级标签、图标与辅助说明色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 次级文字/图标色
    static func secondaryText(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 148.0 / 255.0, green: 156.0 / 255.0, blue: 182.0 / 255.0, alpha: 0.88)
        }
        return NSColor(srgbRed: 55.0 / 255.0, green: 65.0 / 255.0, blue: 81.0 / 255.0, alpha: 0.96)
    }

    /// 克制的柔和强调蓝（用于首选序号、发送图标与激活图标）
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 强调色
    static func accent(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 122.0 / 255.0, green: 168.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.95)
        }
        return NSColor(srgbRed: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0, alpha: 0.95)
    }

    /// 建议项悬停时的柔和背景高亮色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 悬停背景色
    static func itemHoverBg(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.065)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.075)
    }

    /// 首选建议项默认极淡底色，克制区隔主推荐而不显得套娃
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 首选默认底色
    static func recommendedIdleBg(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.028)
        }
        return NSColor(srgbRed: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0, alpha: 0.065)
    }

    /// 建议项悬停时的极淡描边
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 悬停边框色
    static func itemHoverBorder(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.09)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.15)
    }

    /// 提示词卡片在点击、复制或发送后的整体置灰底色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 已使用卡片背景色
    static func usedItemBg(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 0.08)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.065)
    }

    /// 提示词卡片在已使用态下悬停时的略深灰底色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 已使用卡片悬停背景色
    static func usedItemHoverBg(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 0.12)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.095)
    }

    /// 提示词卡片在已使用态下的柔和灰色描边
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 已使用卡片边框色
    static func usedItemBorder(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 0.14)
        }
        return NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.12)
    }

    /// 提示词卡片在已使用态下的弱化文字色（动态跟随系统明暗主题）
    /// - Returns: 已使用卡片正文与标题灰色
    static func usedItemText() -> NSColor {
        NSColor(name: nil) { appearance in
            if isDark(appearance) {
                return NSColor(srgbRed: 148.0 / 255.0, green: 156.0 / 255.0, blue: 176.0 / 255.0, alpha: 0.72)
            }
            return NSColor(srgbRed: 100.0 / 255.0, green: 116.0 / 255.0, blue: 139.0 / 255.0, alpha: 0.92)
        }
    }

    /// 提示词卡片在已使用态下的中性灰强调色（用于序号圆标、推荐标签与发送/复制图标）
    /// - Returns: 已使用卡片图标与徽标灰色
    static func usedItemMuted() -> NSColor {
        NSColor(name: nil) { appearance in
            if isDark(appearance) {
                return NSColor(srgbRed: 132.0 / 255.0, green: 142.0 / 255.0, blue: 162.0 / 255.0, alpha: 0.68)
            }
            return NSColor(srgbRed: 120.0 / 255.0, green: 132.0 / 255.0, blue: 150.0 / 255.0, alpha: 0.88)
        }
    }

    /// 就绪状态翡翠绿色（有可用建议）
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 就绪状态色
    static func statusReady(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 0.96)
        }
        return NSColor(srgbRed: 16.0 / 255.0, green: 185.0 / 255.0, blue: 129.0 / 255.0, alpha: 0.96)
    }

    /// 预测中琥珀橙色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 预测中状态色
    static func statusGenerating(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 0.96)
        }
        return NSColor(srgbRed: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 0.96)
    }

    /// Claude Code 像素小怪兽官方原色（#D97757 温暖珊瑚橘）
    /// - Returns: 官方原色
    static func claudePetBrand() -> NSColor {
        NSColor(srgbRed: 217.0 / 255.0, green: 119.0 / 255.0, blue: 87.0 / 255.0, alpha: 1.0)
    }

    /// 预测失败珊瑚红色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 错误状态色
    static func statusError(_ appearance: NSAppearance? = nil) -> NSColor {
        if isDark(appearance) {
            return NSColor(srgbRed: 248.0 / 255.0, green: 113.0 / 255.0, blue: 113.0 / 255.0, alpha: 0.96)
        }
        return NSColor(srgbRed: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0, alpha: 0.96)
    }
}

/// 最小化悬浮图标与状态气泡的统一视觉状态枚举
enum OverlayVisualStatus: String {
    case generating
    case ready
    case error
    case skipped
    case idle

    /// 根据当前会话状态解析视觉状态枚举
    /// - Parameter thread: 当前最新会话状态
    /// - Returns: 对应的视觉状态
    static func resolve(from thread: ThreadState?) -> OverlayVisualStatus {
        guard let t = thread else { return .idle }
        switch t.status {
        case "generating":
            return .generating
        case "ready":
            return (t.suggestions?.isEmpty == false) ? .ready : .idle
        case "error":
            return .error
        case "skipped":
            return .skipped
        default:
            return .idle
        }
    }

    /// 返回当前状态对应的图标主色：默认使用官方原色 #D97757，运行中（generating）变为翡翠绿，错误为珊瑚红
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 图标配色
    func iconColor(_ appearance: NSAppearance? = nil) -> NSColor {
        switch self {
        case .generating:
            return OverviewTheme.statusReady(appearance)
        case .error:
            return OverviewTheme.statusError(appearance)
        case .ready, .skipped, .idle:
            return OverviewTheme.claudePetBrand()
        }
    }

    /// 返回状态气泡对应的柔和细描边色
    /// - Parameter appearance: 视图有效外观
    /// - Returns: 状态描边色或 nil（使用默认边框）
    func collapsedBorderColor(_ appearance: NSAppearance? = nil) -> NSColor? {
        switch self {
        case .generating:
            return OverviewTheme.statusReady(appearance).withAlphaComponent(0.50)
        case .error:
            return OverviewTheme.statusError(appearance).withAlphaComponent(0.55)
        case .ready:
            return OverviewTheme.claudePetBrand().withAlphaComponent(0.45)
        case .skipped, .idle:
            return nil
        }
    }

    /// 生成状态切换时在上方气泡展示的本地化提示文案
    /// - Parameter suggestionCount: 当前建议条数
    /// - Returns: 气泡文案
    func bubbleMessage(suggestionCount: Int) -> String {
        switch self {
        case .generating:
            return L("overlay.bubble.generating")
        case .ready:
            return suggestionCount > 0
                ? L("overlay.bubble.readyCount", ["count": "\(suggestionCount)"])
                : L("overlay.bubble.ready")
        case .error:
            return L("overlay.bubble.error")
        case .skipped:
            return L("overlay.bubble.skipped")
        case .idle:
            return L("overlay.bubble.idle")
        }
    }
}
