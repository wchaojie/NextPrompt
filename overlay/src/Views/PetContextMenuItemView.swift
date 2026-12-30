import Cocoa
import Foundation

// MARK: - 像素桌宠右键菜单图标工厂与自定义菜单行视图

/// 像素桌宠右键菜单使用的图标与迷你像素头像工厂
enum PetMenuIconFactory {
    /// 已缓存的各物种迷你像素头像（键为 "kind_WxH"），避免重复构造位图
    private static var mascotIconCache: [String: NSImage] = [:]
    /// 已缓存的通用线性桌宠矢量模板图标
    private static var cachedGenericPetIcon: NSImage?

    /// 构造统一样式的单色模板 SF Symbol 图标（自动适配浅色/暗黑模式与选中反色）
    /// - Parameters:
    ///   - primary: 首选 SF Symbol 名称
    ///   - fallback: 低版本系统缺失首选图标时的回退名称
    ///   - pointSize: 符号字号（pt）
    ///   - weight: 符号字重
    /// - Returns: 配置完成的模板 NSImage，找不到时返回 nil
    static func symbolImage(
        _ primary: String,
        fallback: String? = nil,
        pointSize: CGFloat = 13.5,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        let baseImage: NSImage?
        if let img = NSImage(systemSymbolName: primary, accessibilityDescription: nil) {
            baseImage = img
        } else if let fb = fallback, let img = NSImage(systemSymbolName: fb, accessibilityDescription: nil) {
            baseImage = img
        } else {
            baseImage = nil
        }
        guard let image = baseImage else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(scale: .medium))
        let configured = image.withSymbolConfiguration(config) ?? image
        configured.isTemplate = true
        return configured
    }

    /// 构造固定 16×16 居中光学框的菜单主栏模板图标，确保原生 NSMenuItem 与自定义行图标列严格对齐
    /// - Parameters:
    ///   - primary: 首选 SF Symbol 名称
    ///   - fallback: 低版本系统回退图标名
    ///   - boxSize: 固定图标盒尺寸（默认 16pt）
    /// - Returns: 固定尺寸模板 NSImage
    static func menuSymbolImage(
        _ primary: String,
        fallback: String? = nil,
        boxSize: CGFloat = 16.0
    ) -> NSImage? {
        guard let symbol = symbolImage(primary, fallback: fallback, pointSize: 13.5, weight: .regular) else {
            return nil
        }
        // 将 SF Symbol 等比居中绘制到统一 16×16 模板画布，消除不同符号自然宽度差异导致的左缘偏差
        let boxed = NSImage(size: NSSize(width: boxSize, height: boxSize), flipped: false) { rect in
            let srcSize = symbol.size
            guard srcSize.width > 0, srcSize.height > 0 else { return true }
            let scale = min((rect.width - 1.0) / srcSize.width, (rect.height - 1.0) / srcSize.height, 1.0)
            let drawW = srcSize.width * scale
            let drawH = srcSize.height * scale
            let drawRect = NSRect(
                x: (rect.width - drawW) / 2.0,
                y: (rect.height - drawH) / 2.0,
                width: drawW,
                height: drawH
            )
            symbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        boxed.isTemplate = true
        return boxed
    }

    /// 生成通用单色线性矢量（SVG 风格）桌宠图标（16×16 模板图，自动适配明暗主题与高亮反色）
    /// - Parameter size: 图标逻辑边长（默认 16pt）
    /// - Returns: 16×16 通用线性桌宠模板 NSImage
    static func genericPetIcon(size: CGFloat = 16.0) -> NSImage {
        if size == 16.0, let cached = cachedGenericPetIcon {
            return cached
        }
        // 按 16×16 SVG 坐标系（y 向下）绘制通用线性电子桌宠轮廓：双触角 + 圆角机身 + 两侧小耳 + 双脚 + 双眼
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let s = min(rect.width, rect.height) / 16.0
            let strokeW = 1.35 * s
            NSColor.black.setStroke()
            NSColor.black.setFill()

            // 圆角主机身
            let bodyRect = NSRect(x: 2.6 * s, y: 4.1 * s, width: 10.8 * s, height: 8.1 * s)
            let body = NSBezierPath(roundedRect: bodyRect, xRadius: 2.3 * s, yRadius: 2.3 * s)
            body.lineWidth = strokeW
            body.stroke()

            // 顶部左右小触角、两侧小凸起与底部双脚
            let limbs = NSBezierPath()
            limbs.lineWidth = strokeW
            limbs.lineCapStyle = .round
            limbs.lineJoinStyle = .round
            // 左/右触角
            limbs.move(to: NSPoint(x: 5.5 * s, y: 4.1 * s))
            limbs.line(to: NSPoint(x: 4.3 * s, y: 2.0 * s))
            limbs.move(to: NSPoint(x: 10.5 * s, y: 4.1 * s))
            limbs.line(to: NSPoint(x: 11.7 * s, y: 2.0 * s))
            // 左/右侧小耳凸起
            limbs.move(to: NSPoint(x: 1.2 * s, y: 8.15 * s))
            limbs.line(to: NSPoint(x: 2.6 * s, y: 8.15 * s))
            limbs.move(to: NSPoint(x: 13.4 * s, y: 8.15 * s))
            limbs.line(to: NSPoint(x: 14.8 * s, y: 8.15 * s))
            // 左/右小脚
            limbs.move(to: NSPoint(x: 5.8 * s, y: 12.2 * s))
            limbs.line(to: NSPoint(x: 5.8 * s, y: 14.1 * s))
            limbs.move(to: NSPoint(x: 10.2 * s, y: 12.2 * s))
            limbs.line(to: NSPoint(x: 10.2 * s, y: 14.1 * s))
            limbs.stroke()

            // 脸部左右圆眼
            let eyeR = 0.95 * s
            let leftEye = NSBezierPath(ovalIn: NSRect(
                x: 6.1 * s - eyeR,
                y: 8.1 * s - eyeR,
                width: eyeR * 2.0,
                height: eyeR * 2.0
            ))
            let rightEye = NSBezierPath(ovalIn: NSRect(
                x: 9.9 * s - eyeR,
                y: 8.1 * s - eyeR,
                width: eyeR * 2.0,
                height: eyeR * 2.0
            ))
            leftEye.fill()
            rightEye.fill()
            return true
        }
        image.isTemplate = true
        if size == 16.0 {
            cachedGenericPetIcon = image
        }
        return image
    }

    /// 为指定桌宠物种生成放大且规格一致的无抗锯齿像素头像（过滤地面阴影并按物理像素边对齐，消除四宠大小不一）
    /// - Parameters:
    ///   - kind: 桌宠物种
    ///   - size: 头像逻辑尺寸（默认 24×20pt）
    /// - Returns: 清晰的彩色像素头像 NSImage
    static func mascotIcon(for kind: MascotKind, size: NSSize = NSSize(width: 24, height: 20)) -> NSImage {
        let cacheKey = "\(kind.rawValue)_\(Int(size.width))x\(Int(size.height))"
        if let cached = mascotIconCache[cacheKey] {
            return cached
        }

        let layers = ClawdPoseBuilder.buildLayers(
            kind: kind,
            poseKey: "idle",
            tickIdx: 0,
            clipTick: 0,
            eyeScan: 0,
            blinkStage: nil,
            breath: false,
            clawSnap: nil,
            earTwitch: nil,
            extraSymKey: nil
        )
        let palette = ClawdAtlas.palettes[kind.rawValue] ?? ClawdAtlas.palette

        // 计算主体可见像素的紧凑包围盒（过滤地面半透明阴影 'h'，防止拉小宠物本体）
        var minX = Int.max
        var maxX = Int.min
        var minY = Int.max
        var maxY = Int.min
        for layer in layers {
            for (ry, row) in layer.rows.enumerated() {
                for (rx, ch) in row.enumerated() {
                    if ch == "." || ch == " " || ch == "h" || palette[ch] == nil { continue }
                    let gx = layer.ox + rx
                    let gy = layer.oy + ry
                    minX = min(minX, gx)
                    maxX = max(maxX, gx)
                    minY = min(minY, gy)
                    maxY = max(maxY, gy)
                }
            }
        }

        // 离屏绘制放大且统一外轮廓比例的无抗锯齿像素头像（按 0.5pt 物理像素边对齐避免锯齿或白缝）
        let image = NSImage(size: size, flipped: false) { rect in
            guard minX <= maxX, minY <= maxY,
                  let ctx = NSGraphicsContext.current?.cgContext else {
                return true
            }
            let contentCols = CGFloat(maxX - minX + 1)
            let contentRows = CGFloat(maxY - minY + 1)
            let insetX: CGFloat = 1.0
            let insetY: CGFloat = 1.0
            let availW = max(1, rect.width - insetX * 2)
            let availH = max(1, rect.height - insetY * 2)
            // 使用连续缩放比保证四宠主体大小规格一致，再将每个像素格边缘吸附到 @2x 物理网格
            let px = min(availW / contentCols, availH / contentRows)
            let drawW = contentCols * px
            let drawH = contentRows * px
            let originX = (rect.width - drawW) / 2.0
            let originY = (rect.height - drawH) / 2.0

            /// 将浮点坐标吸附到 0.5pt（@2x 物理像素边界）以保持像素边缘锐利且无缝隙
            func snap(_ v: CGFloat) -> CGFloat {
                (v * 2.0).rounded() / 2.0
            }

            ctx.saveGState()
            ctx.setShouldAntialias(false)
            ctx.interpolationQuality = .none

            for layer in layers {
                for (ry, row) in layer.rows.enumerated() {
                    for (rx, ch) in row.enumerated() {
                        if ch == "." || ch == " " || ch == "h" { continue }
                        guard let color = palette[ch] else { continue }
                        let col = CGFloat((layer.ox + rx) - minX)
                        let rowFromTop = CGFloat((layer.oy + ry) - minY)
                        let x0 = snap(originX + col * px)
                        let x1 = snap(originX + (col + 1.0) * px)
                        let y0 = snap(originY + (contentRows - 1.0 - rowFromTop) * px)
                        let y1 = snap(originY + (contentRows - rowFromTop) * px)
                        ctx.setFillColor(color.cgColor)
                        ctx.fill(CGRect(x: x0, y: y0, width: max(0.5, x1 - x0), height: max(0.5, y1 - y0)))
                    }
                }
            }

            ctx.restoreGState()
            return true
        }
        image.isTemplate = false
        mascotIconCache[cacheKey] = image
        return image
    }
}

/// 单个快捷键键帽的渲染数据模型（支持修饰键左/右标识、SF Symbol 图标与文本主键）
struct ShortcutKeycapSpec {
    /// 可选前置方向标记（如「左」「右」或「L」「R」，仅左右区分修饰键使用）
    let sidePrefix: String?
    /// 可选 SF Symbol 图标名（如 command / option / control / shift / arrow.left / return）
    let symbolName: String?
    /// 无 SF Symbol 或图标加载失败时的回退文本（如 M / L / , / F5 / ⌘）
    let fallbackText: String

    /// 将 ShortcutBinding 拆分为有序键帽列表（组合键按 ⌃ → ⇧ → ⌘ → ⌥ → 主键；双击修饰键渲染为两个相同键帽）
    /// - Parameter binding: 已解析的快捷键模型
    /// - Returns: 键帽规格数组
    static func specs(from binding: ShortcutBinding) -> [ShortcutKeycapSpec] {
        if let doubleMod = binding.doubleTapModifier,
           let singleSpec = modifierSpec(for: doubleMod) {
            return [singleSpec, singleSpec]
        }
        var result: [ShortcutKeycapSpec] = []
        if binding.ctrl {
            result.append(ShortcutKeycapSpec(sidePrefix: nil, symbolName: "control", fallbackText: "⌃"))
        }
        if binding.shift {
            result.append(ShortcutKeycapSpec(sidePrefix: nil, symbolName: "shift", fallbackText: "⇧"))
        }
        if let cmdSpec = sideModifierSpec(binding.cmd, symbolName: "command", fallback: "⌘") {
            result.append(cmdSpec)
        }
        if let optSpec = sideModifierSpec(binding.opt, symbolName: "option", fallback: "⌥") {
            result.append(optSpec)
        }
        if let keyToken = binding.keyToken {
            result.append(mainKeySpec(for: keyToken))
        }
        return result
    }

    /// 将单个规范修饰键 token（如 rcmd / lopt / ctrl）映射为键帽规格
    /// - Parameter token: 规范修饰键 token
    /// - Returns: 对应键帽规格，非法 token 返回 nil
    private static func modifierSpec(for token: String) -> ShortcutKeycapSpec? {
        switch token {
        case "ctrl":
            return ShortcutKeycapSpec(sidePrefix: nil, symbolName: "control", fallbackText: "⌃")
        case "shift":
            return ShortcutKeycapSpec(sidePrefix: nil, symbolName: "shift", fallbackText: "⇧")
        case "cmd":
            return sideModifierSpec(.any, symbolName: "command", fallback: "⌘")
        case "lcmd":
            return sideModifierSpec(.left, symbolName: "command", fallback: "⌘")
        case "rcmd":
            return sideModifierSpec(.right, symbolName: "command", fallback: "⌘")
        case "opt":
            return sideModifierSpec(.any, symbolName: "option", fallback: "⌥")
        case "lopt":
            return sideModifierSpec(.left, symbolName: "option", fallback: "⌥")
        case "ropt":
            return sideModifierSpec(.right, symbolName: "option", fallback: "⌥")
        default:
            return nil
        }
    }

    /// 根据左右修饰键模式构造对应键帽规格（保留左/右本地化前缀）
    /// - Parameters:
    ///   - modifier: 左右修饰键匹配模式
    ///   - symbolName: 对应 SF Symbol 名称
    ///   - fallback: 符号回退字符
    /// - Returns: 键帽规格，.none 返回 nil
    private static func sideModifierSpec(
        _ modifier: SideModifier,
        symbolName: String,
        fallback: String
    ) -> ShortcutKeycapSpec? {
        switch modifier {
        case .none:
            return nil
        case .any:
            return ShortcutKeycapSpec(sidePrefix: nil, symbolName: symbolName, fallbackText: fallback)
        case .left:
            return ShortcutKeycapSpec(
                sidePrefix: L("common.shortcutLeft"),
                symbolName: symbolName,
                fallbackText: fallback
            )
        case .right:
            return ShortcutKeycapSpec(
                sidePrefix: L("common.shortcutRight"),
                symbolName: symbolName,
                fallbackText: fallback
            )
        }
    }

    /// 将主键 token 映射为优先使用 SF Symbol 图标（方向键、退格、回车、Tab、空格）或清晰大写字符的键帽规格
    /// - Parameter keyToken: ShortcutBinding 中的规范主键 token
    /// - Returns: 主键键帽规格
    private static func mainKeySpec(for keyToken: String) -> ShortcutKeycapSpec {
        let symbolMap: [String: String] = [
            "left": "arrow.left",
            "right": "arrow.right",
            "up": "arrow.up",
            "down": "arrow.down",
            "backspace": "delete.left",
            "delete": "delete.right",
            "enter": "return",
            "tab": "arrow.right.to.line",
            "space": "space",
        ]
        let display = ShortcutBinding.keyTokenDisplay[keyToken] ?? keyToken.uppercased()
        return ShortcutKeycapSpec(
            sidePrefix: nil,
            symbolName: symbolMap[keyToken],
            fallbackText: display
        )
    }
}

/// 单个轻量键帽徽章视图（用于菜单右侧展示修饰键与主键图标）
private final class ShortcutKeycapBadgeView: NSView {
    private let prefixLabel: NSTextField?
    private let symbolView: NSImageView?
    private let textLabel: NSTextField?

    /// 初始化单个键帽视图
    /// - Parameter spec: 键帽渲染规格
    init(spec: ShortcutKeycapSpec) {
        // 将可选 SF Symbol 名称解析为适配键帽尺寸的模板图标
        let resolvedSymbol: NSImage? = spec.symbolName.flatMap { name in
            PetMenuIconFactory.symbolImage(name, pointSize: 9.5, weight: .medium)
        }

        if let prefix = spec.sidePrefix, !prefix.isEmpty {
            let lbl = NSTextField(labelWithString: prefix)
            lbl.font = NSFont.systemFont(ofSize: 9.0, weight: .medium)
            lbl.lineBreakMode = .byClipping
            lbl.translatesAutoresizingMaskIntoConstraints = false
            self.prefixLabel = lbl
        } else {
            self.prefixLabel = nil
        }

        if let img = resolvedSymbol {
            let iv = NSImageView(image: img)
            iv.imageScaling = .scaleProportionallyDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            self.symbolView = iv
            self.textLabel = nil
        } else {
            let lbl = NSTextField(labelWithString: spec.fallbackText)
            lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
            lbl.alignment = .center
            lbl.lineBreakMode = .byClipping
            lbl.translatesAutoresizingMaskIntoConstraints = false
            self.symbolView = nil
            self.textLabel = lbl
        }

        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 4.0
        self.layer?.cornerCurve = .continuous
        self.layer?.borderWidth = 0.75

        let contentStack = NSStackView()
        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 1.0
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        if let prefixLabel = prefixLabel {
            contentStack.addArrangedSubview(prefixLabel)
        }
        if let symbolView = symbolView {
            contentStack.addArrangedSubview(symbolView)
        }
        if let textLabel = textLabel {
            contentStack.addArrangedSubview(textLabel)
        }
        addSubview(contentStack)

        let hPad: CGFloat = (prefixLabel != nil || (textLabel?.stringValue.count ?? 0) > 1) ? 5.0 : 4.0
        let minBadgeW: CGFloat = (prefixLabel != nil) ? 30.0 : 20.0
        contentStack.layoutSubtreeIfNeeded()
        let contentW = contentStack.fittingSize.width
        // 锁定键帽精确宽度，防止菜单拉伸时 NSStackView 把多余空间分配给某个键帽导致宽窄不一
        let fixedBadgeW = max(minBadgeW, ceil(contentW + hPad * 2.0))

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 17.0),
            widthAnchor.constraint(equalToConstant: fixedBadgeW),
            contentStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 按菜单项高亮态与当前明暗外观刷新键帽背景、描边与前景图标/文字颜色
    /// - Parameters:
    ///   - highlighted: 所属菜单项是否处于悬停/键盘选中高亮态
    ///   - appearance: 当前视图的有效外观
    func applyStyle(highlighted: Bool, appearance: NSAppearance) {
        let isDark = OverviewTheme.isDark(appearance)
        let fgColor: NSColor
        let bgColor: NSColor
        let borderColor: NSColor

        if highlighted {
            fgColor = NSColor.white.withAlphaComponent(0.96)
            bgColor = NSColor.white.withAlphaComponent(0.20)
            borderColor = NSColor.white.withAlphaComponent(0.42)
        } else if isDark {
            fgColor = NSColor.white.withAlphaComponent(0.76)
            bgColor = NSColor.white.withAlphaComponent(0.10)
            borderColor = NSColor.white.withAlphaComponent(0.22)
        } else {
            fgColor = NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.72)
            bgColor = NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.055)
            borderColor = NSColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.16)
        }

        prefixLabel?.textColor = fgColor
        textLabel?.textColor = fgColor
        symbolView?.contentTintColor = fgColor
        layer?.backgroundColor = bgColor.cgColor
        layer?.borderColor = borderColor.cgColor
    }
}

/// 已选择菜单项右侧的绿色对勾视图（无背景圆底；常态翡翠绿，蓝底高亮态切为纯白保持高对比度）
private final class SelectedCheckBadgeView: NSView {
    private static let iconSize: CGFloat = 13.0
    private let iconView: NSImageView

    /// 初始化无背景绿色对勾视图
    init() {
        let iv = NSImageView()
        iv.image = PetMenuIconFactory.symbolImage("checkmark", pointSize: 11.5, weight: .bold)
        iv.imageScaling = .scaleProportionallyDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        self.iconView = iv

        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iv)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.iconSize),
            heightAnchor.constraint(equalToConstant: Self.iconSize),
            iv.centerXAnchor.constraint(equalTo: centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: Self.iconSize),
            iv.heightAnchor.constraint(equalToConstant: Self.iconSize),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 按菜单项高亮态与明暗外观刷新对勾颜色（常态翡翠绿，高亮态纯白）
    /// - Parameters:
    ///   - highlighted: 所属菜单项是否处于蓝底选中高亮态
    ///   - appearance: 当前视图的有效外观
    func applyStyle(highlighted: Bool, appearance: NSAppearance) {
        iconView.contentTintColor = highlighted ? .white : OverviewTheme.statusReady(appearance)
    }
}

/// 像素桌宠右键菜单自定义行视图：
/// 左侧图标/标题与右侧键帽/绿色对勾徽章采用严格对称的左右边距（14pt）
final class PetShortcutMenuItemView: NSView {
    /// 与 macOS 12~15 原生 NSMenuItem（showsStateColumn = false 且无 .on 状态列）对称的默认几何常量
    static let defaultRowHeight: CGFloat = 22.0
    private static let highlightInsetX: CGFloat = 5.0
    private static let highlightCornerRadius: CGFloat = 4.0
    /// 左侧图标/文字到左边框的边距，与右侧键帽/对勾到右边框的边距保持完全一致
    private static let edgePadding: CGFloat = 14.0
    private static let iconTitleSpacing: CGFloat = 6.0
    private static let trailingElementSpacing: CGFloat = 6.0
    private static let minGapTitleToTrailing: CGFloat = 18.0

    private let highlightView: NSVisualEffectView
    private let iconView: NSImageView?
    private let iconIsTemplate: Bool
    private let titleLabel: NSTextField
    private let trailingStack: NSStackView
    private let checkBadgeView: SelectedCheckBadgeView?
    private let keycapBadges: [ShortcutKeycapBadgeView]
    private var lastRenderedHighlighted: Bool?
    private var lastRenderedDark: Bool?

    /// 初始化像素桌宠菜单自定义行视图
    /// - Parameters:
    ///   - title: 菜单项标题（不含括号快捷键后缀）
    ///   - icon: 左侧图标（16×16 模板 SF Symbol 或彩色迷你像素头像），nil 时标题直接左对齐至 edgePadding
    ///   - isChecked: 是否在右侧显示绿色圆形对勾徽章
    ///   - shortcutBinding: 当前绑定的快捷键模型，nil 时不显示键帽
    ///   - iconSize: 左侧图标槽尺寸（默认 16×16；桌宠子菜单可传 24×20）
    ///   - rowHeight: 菜单行高度（默认 22pt；桌宠子菜单可传 28pt）
    ///   - minWidth: 菜单行最小初始宽度（默认 140pt，NSMenu 仍会按最宽项自动拉伸）
    init(
        title: String,
        icon: NSImage?,
        isChecked: Bool,
        shortcutBinding: ShortcutBinding?,
        iconSize: NSSize = NSSize(width: 16.0, height: 16.0),
        rowHeight: CGFloat = PetShortcutMenuItemView.defaultRowHeight,
        minWidth: CGFloat = 140.0
    ) {
        let hv = NSVisualEffectView()
        hv.material = .selection
        hv.blendingMode = .withinWindow
        hv.isEmphasized = true
        hv.state = .active
        hv.wantsLayer = true
        hv.layer?.cornerRadius = Self.highlightCornerRadius
        hv.layer?.cornerCurve = .continuous
        hv.isHidden = true
        hv.translatesAutoresizingMaskIntoConstraints = false
        self.highlightView = hv

        if let icon = icon {
            let iv = NSImageView(image: icon)
            iv.imageScaling = .scaleProportionallyDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            self.iconView = iv
            self.iconIsTemplate = icon.isTemplate
        } else {
            self.iconView = nil
            self.iconIsTemplate = false
        }

        let lbl = NSTextField(labelWithString: title)
        lbl.font = NSFont.menuFont(ofSize: 0)
        lbl.lineBreakMode = .byTruncatingTail
        lbl.translatesAutoresizingMaskIntoConstraints = false
        self.titleLabel = lbl

        let trailing = NSStackView()
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.spacing = Self.trailingElementSpacing
        trailing.translatesAutoresizingMaskIntoConstraints = false
        self.trailingStack = trailing

        if isChecked {
            let badge = SelectedCheckBadgeView()
            self.checkBadgeView = badge
            trailing.addArrangedSubview(badge)
        } else {
            self.checkBadgeView = nil
        }

        var badges: [ShortcutKeycapBadgeView] = []
        if let binding = shortcutBinding {
            let keycapRow = NSStackView()
            keycapRow.orientation = .horizontal
            keycapRow.alignment = .centerY
            keycapRow.spacing = 3.0
            keycapRow.translatesAutoresizingMaskIntoConstraints = false
            for spec in ShortcutKeycapSpec.specs(from: binding) {
                let badge = ShortcutKeycapBadgeView(spec: spec)
                badges.append(badge)
                keycapRow.addArrangedSubview(badge)
            }
            if !badges.isEmpty {
                keycapRow.setContentHuggingPriority(.required, for: .horizontal)
                keycapRow.setContentCompressionResistancePriority(.required, for: .horizontal)
                trailing.addArrangedSubview(keycapRow)
            }
        }
        self.keycapBadges = badges
        let hasTrailing = (self.checkBadgeView != nil) || !badges.isEmpty
        trailing.isHidden = !hasTrailing

        super.init(frame: NSRect(x: 0, y: 0, width: max(minWidth, 160.0), height: rowHeight))
        // 根视图保留 autoresizingMask = [.width]，以便 NSMenu 根据最宽项自动拉伸并保持右侧元素严格右对齐
        self.translatesAutoresizingMaskIntoConstraints = true
        self.autoresizingMask = [.width]

        addSubview(highlightView)
        if let iconView = iconView {
            addSubview(iconView)
        }
        addSubview(titleLabel)
        addSubview(trailingStack)

        let titleLeading = (iconView != nil)
            ? (Self.edgePadding + iconSize.width + Self.iconTitleSpacing)
            : Self.edgePadding

        var constraints: [NSLayoutConstraint] = [
            highlightView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.highlightInsetX),
            highlightView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.highlightInsetX),
            highlightView.topAnchor.constraint(equalTo: topAnchor),
            highlightView.bottomAnchor.constraint(equalTo: bottomAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: titleLeading),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.edgePadding),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]

        if let iconView = iconView {
            constraints.append(contentsOf: [
                iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.edgePadding),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: iconSize.width),
                iconView.heightAnchor.constraint(equalToConstant: iconSize.height),
            ])
        }

        if hasTrailing {
            constraints.append(
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -Self.minGapTitleToTrailing)
            )
        } else {
            constraints.append(
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.edgePadding)
            )
        }

        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        NSLayoutConstraint.activate(constraints)

        // 按标题与右侧对勾/键帽真实宽度计算初始最小宽度，确保菜单不会过窄导致重叠
        titleLabel.sizeToFit()
        trailingStack.layoutSubtreeIfNeeded()
        let trailingW = hasTrailing ? trailingStack.fittingSize.width : 0.0
        let gapW = hasTrailing ? Self.minGapTitleToTrailing : 0.0
        let requiredW = ceil(titleLeading + titleLabel.frame.width + gapW + trailingW + Self.edgePadding)
        self.frame = NSRect(x: 0, y: 0, width: max(minWidth, requiredW), height: rowHeight)

        applyVisualState(highlighted: false, force: true)
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 将整行区域的鼠标命中统一收口到当前菜单行视图，避免子视图截获点击或右键松手事件
    /// - Parameter point: 父视图坐标系下的命中点
    /// - Returns: 命中本行范围时返回 self，否则返回 nil
    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    /// 视图树即将合成前同步高亮状态，防止 layer-backed 模式下跳过 draw(_:) 导致高亮不同步
    override func viewWillDraw() {
        super.viewWillDraw()
        let highlighted = (enclosingMenuItem?.isHighlighted ?? false) && (enclosingMenuItem?.isEnabled ?? true)
        applyVisualState(highlighted: highlighted, force: false)
    }

    /// 系统在菜单项高亮状态变更时会触发重绘，在此兜底同步高亮条与前景色
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        let highlighted = (enclosingMenuItem?.isHighlighted ?? false) && (enclosingMenuItem?.isEnabled ?? true)
        applyVisualState(highlighted: highlighted, force: false)
        super.draw(dirtyRect)
    }

    /// 响应明暗外观变化，立即重算键帽配色、绿色对勾徽章与文字图标颜色
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let highlighted = (enclosingMenuItem?.isHighlighted ?? false) && (enclosingMenuItem?.isEnabled ?? true)
        applyVisualState(highlighted: highlighted, force: true)
    }

    /// 左键松手时触发绑定的菜单项动作并收起菜单
    /// - Parameter event: 鼠标抬起事件
    override func mouseUp(with event: NSEvent) {
        triggerActionIfNeeded(for: event)
    }

    /// 兼容 macOS 按住右键拖选到菜单项后松手的标准操作习惯
    /// - Parameter event: 右键抬起事件
    override func rightMouseUp(with event: NSEvent) {
        triggerActionIfNeeded(for: event)
    }

    /// 校验指针位于当前菜单行内且菜单项可用后，收起菜单并派发 action
    /// - Parameter event: 鼠标抬起事件
    private func triggerActionIfNeeded(for event: NSEvent) {
        guard let item = enclosingMenuItem, item.isEnabled else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint) else { return }
        let menu = item.menu
        let action = item.action
        let target = item.target
        menu?.cancelTracking()
        if let action = action {
            NSApp.sendAction(action, to: target, from: item)
        }
    }

    /// 按高亮状态与当前外观统一刷新背景、左侧图标、标题、右侧绿色对勾徽章及键帽配色
    /// - Parameters:
    ///   - highlighted: 当前菜单项是否处于高亮态
    ///   - force: 是否强制刷新（忽略缓存状态）
    private func applyVisualState(highlighted: Bool, force: Bool) {
        let dark = OverviewTheme.isDark(effectiveAppearance)
        if !force && lastRenderedHighlighted == highlighted && lastRenderedDark == dark {
            return
        }
        lastRenderedHighlighted = highlighted
        lastRenderedDark = dark

        let enabled = enclosingMenuItem?.isEnabled ?? true
        highlightView.isHidden = !highlighted

        let fgColor: NSColor
        if !enabled {
            fgColor = .disabledControlTextColor
        } else if highlighted {
            fgColor = .alternateSelectedControlTextColor
        } else {
            fgColor = .labelColor
        }

        titleLabel.textColor = fgColor
        if iconIsTemplate {
            iconView?.contentTintColor = fgColor
        }
        checkBadgeView?.applyStyle(highlighted: highlighted, appearance: effectiveAppearance)
        for badge in keycapBadges {
            badge.applyStyle(highlighted: highlighted, appearance: effectiveAppearance)
        }
    }
}
