import Cocoa
import Foundation

// MARK: - 桌面独立四宠（火蟹 / 小紫猫 / 小白龙 / 小蓝鲸）像素精灵渲染视图

/// 基于 RMvdesi/obsidian-prism（GPL-3.0）四宠像素骨架的原生 CoreGraphics 渲染视图
/// 按 100ms（10 FPS）驱动帧循环，支持全彩像素、物种切换、idle 微动作、空闲彩蛋轮播、睡眠 Zzz 与拖拽扑腾
final class ClawdSpriteView: NSView {
    /// 每个逻辑像素的渲染点尺寸（原 100% 基准 2.5pt，随实际渲染倍率 effective 等比缩放）
    var pixelSize: CGFloat = 2.5 * OverlayScale.effective
    /// 16×10 基础本体在画布中的网格左上角偏移（留足左侧/右侧道具、水柱、喷火与顶部火苗空间）
    let gridOriginX: Int = 6
    let gridOriginY: Int = 14

    /// 当前启用的桌宠物种
    private var mascotKind: MascotKind = .clawd
    /// 当前业务状态对应的稳态基础姿态
    private var basePoseKey: String = "idle"
    /// 是否处于空闲自动彩蛋轮播模式
    private var allowIdleAmbient: Bool = false
    /// 上一次观察到的业务状态事件标识（用于识别新一轮 ready/error/skipped 到达）
    private var lastStatusToken: String? = nil
    /// 外部强制预览姿态（来自右键菜单）
    private var previewPoseKey: String? = nil
    /// 临时高优先级互动姿态（拖拽 dangle / 落地 squash / 点击 pet / 状态切入庆祝 happy 等）
    private var transientPoseKey: String? = nil
    private var transientRemainTicks: Int = 0
    /// 空闲随机插入的彩蛋姿态
    private var ambientPoseKey: String? = nil
    private var ambientRemainTicks: Int = 0
    private var nextAmbientCooldown: Int = 70

    /// 全局 100ms tick 与当前生效姿态内部 tick
    private var tickIdx: Int = 0
    private var clipTick: Int = 0
    private var lastRenderedPose: String = "idle"

    // idle 微动作状态（眨眼 / 呼吸 / 钳子或翅鳍咔嗒 / 猫龙抖耳或鲸尾 / 眼神扫视）
    private var blinkQueue: [String] = []
    private var nextBlinkTick: Int = 28
    private var breathActive: Bool = false
    private var breathTicksLeft: Int = 0
    private var nextBreathTick: Int = 24
    private var clawSnapSide: String? = nil
    private var clawSnapTicksLeft: Int = 0
    private var nextClawSnapTick: Int = 48
    private var earTwitchSide: String? = nil
    private var earTwitchTicksLeft: Int = 0
    private var nextEarTwitchTick: Int = 38
    private var eyeScanDir: Int = 0
    private var eyeScanTicksLeft: Int = 0
    private var nextEyeScanTick: Int = 36

    private var frameTimer: Timer?
    private var cachedLayers: [ClawdFrame] = []
    /// 空闲姿态只依赖微动作与三拍摆尾。其他姿态仍按各自的动画配方逐帧求值。
    private struct IdleFrame: Equatable {
        let kind: MascotKind
        let blink: String?
        let breath: Bool
        let claw: String?
        let ear: String?
        let gaze: Int
        let tail: Bool
    }
    private var lastIdleFrame: IdleFrame?

    /// 初始化像素精灵视图
    /// - Parameter frameRect: 视图矩形（推荐 72×64pt 容纳全部道具与头顶符号）
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.layer?.masksToBounds = false
        rebuildCurrentLayers()
    }

    /// 禁止从 storyboard 解码
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 视图销毁前清理定时器
    deinit {
        stopTimer()
    }

    /// 仅在视图挂载到窗口后启动 10 FPS 帧循环，卸载时自动释放
    /// - Parameter newWindow: 目标父窗口
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopTimer()
        }
    }

    /// 挂载到窗口后根据系统动画偏好启动定时器
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startTimerIfNeeded()
        }
    }

    /// 忽略自身点击命中，由父级 DraggableHeaderView 统一处理拖拽/点击/右键菜单
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 根据桌宠物种、业务视觉状态、状态事件标识与暂停状态更新动作策略
    /// - Parameters:
    ///   - kind: 目标桌宠物种
    ///   - status: 当前业务视觉状态
    ///   - isPaused: 自动预测是否已暂停
    ///   - manualPreview: 可选的右键菜单强制预览姿态
    ///   - statusToken: 状态事件标识（如 status|conversationId|updatedAt），用于在新回合到达时触发一次切入动作
    func applyVisualState(
        kind: MascotKind,
        status: OverlayVisualStatus,
        isPaused: Bool,
        manualPreview: String?,
        statusToken: String? = nil
    ) {
        let effectivePaused = isPaused && status != .generating
        let token = statusToken ?? "\(status.rawValue)|\(effectivePaused ? "paused" : "on")"
        let isInitialApply = (lastStatusToken == nil)
        let statusEventChanged = (!isInitialApply && lastStatusToken != token)
        lastStatusToken = token

        let nextBase: String
        let nextAllowAmbient: Bool

        if effectivePaused {
            nextBase = "sleep"
            nextAllowAmbient = false
        } else {
            switch status {
            case .generating:
                nextBase = "write"
                nextAllowAmbient = false
            case .ready:
                // 日常绝大多数时间处于 ready：切入时欢呼 2.5s，随后回到 idle 进行微动作与彩蛋轮播
                nextBase = "idle"
                nextAllowAmbient = true
            case .error:
                // 出错时先闪烁红蓝警报灯 3.2s，随后稳态转为担心冒汗
                nextBase = "worry"
                nextAllowAmbient = false
            case .skipped:
                // 跳过时短暂歪头 2s，随后回到 idle 进行微动作与彩蛋轮播
                nextBase = "idle"
                nextAllowAmbient = true
            case .idle:
                nextBase = "idle"
                nextAllowAmbient = true
            }
        }

        let kindChanged = (mascotKind != kind)
        let poseChanged = kindChanged || (basePoseKey != nextBase) || (previewPoseKey != manualPreview)
        mascotKind = kind
        basePoseKey = nextBase
        allowIdleAmbient = nextAllowAmbient
        previewPoseKey = manualPreview
        if !allowIdleAmbient || kindChanged {
            ambientPoseKey = nil
            ambientRemainTicks = 0
        }

        if kindChanged {
            // 切换物种时触发一次短促开心动作打招呼
            transientPoseKey = "happy"
            transientRemainTicks = 12
        } else if !effectivePaused && manualPreview == nil && statusEventChanged && transientPoseKey != "dangle" {
            // 新回合状态变化时播放一次性过渡提示动作
            switch status {
            case .ready:
                transientPoseKey = "happy"
                transientRemainTicks = 25
            case .error:
                transientPoseKey = "siren"
                transientRemainTicks = 32
            case .skipped:
                transientPoseKey = "tilt"
                transientRemainTicks = 20
            case .generating, .idle:
                break
            }
        }

        if poseChanged || statusEventChanged {
            clipTick = 0
        }
        rebuildCurrentLayers()
        needsDisplay = true
        startTimerIfNeeded()
    }

    /// 触发临时互动姿态（如点击 pet/happy、拖拽松开 squash）
    /// - Parameters:
    ///   - poseKey: 目标姿态名
    ///   - durationTicks: 持续 tick 数（每 tick 100ms）
    func triggerTransientPose(_ poseKey: String, durationTicks: Int) {
        transientPoseKey = poseKey
        transientRemainTicks = max(1, durationTicks)
        clipTick = 0
        rebuildCurrentLayers()
        needsDisplay = true
        startTimerIfNeeded()
    }

    /// 进入或退出持续拖拽悬空扑腾姿态
    /// - Parameter active: true 为开始拖拽（持续 dangle），false 为结束拖拽（自动播放 squash 缓冲）
    func setDragging(_ active: Bool) {
        if active {
            transientPoseKey = "dangle"
            transientRemainTicks = 100_000
            clipTick = 0
        } else if transientPoseKey == "dangle" {
            transientPoseKey = "squash"
            transientRemainTicks = 3
            clipTick = 0
        }
        rebuildCurrentLayers()
        needsDisplay = true
        startTimerIfNeeded()
    }

    /// 计算当前优先级最高的有效姿态键名
    private func resolveActivePoseKey() -> String {
        if let transient = transientPoseKey {
            return transient
        }
        if let preview = previewPoseKey, !preview.isEmpty {
            return preview
        }
        if let ambient = ambientPoseKey {
            return ambient
        }
        return basePoseKey
    }

    /// 按需启动 100ms（10 FPS）驱动定时器；开启「减少动态效果」时保持静态帧
    private func startTimerIfNeeded() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopTimer()
            return
        }
        guard frameTimer == nil, window != nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.stepFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    /// 停止并释放帧循环定时器
    private func stopTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    /// 推进一帧动画时钟（100ms）并刷新微动作状态机与彩蛋轮播
    private func stepFrame() {
        guard window != nil else {
            stopTimer()
            return
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopTimer()
            rebuildCurrentLayers()
            needsDisplay = true
            return
        }

        tickIdx += 1
        clipTick += 1

        // 1. 临时互动姿态倒计时（拖拽态持续不自动归零）
        if let tPose = transientPoseKey, tPose != "dangle" {
            transientRemainTicks -= 1
            if transientRemainTicks <= 0 {
                transientPoseKey = nil
                clipTick = 0
            }
        }

        // 2. 空闲彩蛋随机轮播（从当前物种专属彩蛋池中随机挑选）
        if allowIdleAmbient && previewPoseKey == nil && transientPoseKey == nil {
            if ambientPoseKey != nil {
                ambientRemainTicks -= 1
                if ambientRemainTicks <= 0 {
                    ambientPoseKey = nil
                    nextAmbientCooldown = Int.random(in: 60...120)
                    clipTick = 0
                }
            } else {
                nextAmbientCooldown -= 1
                if nextAmbientCooldown <= 0, let pick = mascotKind.idleAmbientPool.randomElement() {
                    ambientPoseKey = pick.key
                    ambientRemainTicks = pick.ticks
                    clipTick = 0
                }
            }
        }

        let activePose = resolveActivePoseKey()
        if activePose != lastRenderedPose {
            clipTick = 0
            lastRenderedPose = activePose
        }

        // 3. idle 微动作（眨眼 / 呼吸 / 钳子或翅鳍咔嗒 / 猫龙抖耳或鲸尾 / 眼神扫视）
        stepIdleMicroActions(activePose: activePose)
        // 动画时钟保持 10 FPS，只有像素内容变化才提交绘制。
        let previousLayers = cachedLayers
        rebuildCurrentLayers()
        if cachedLayers != previousLayers { needsDisplay = true }
    }

    /// 更新眨眼队列、呼吸起伏、钳子咔嗒、抖耳与眼神扫视
    /// - Parameter activePose: 当前生效姿态
    private func stepIdleMicroActions(activePose: String) {
        if !blinkQueue.isEmpty {
            blinkQueue.removeFirst()
        } else if tickIdx >= nextBlinkTick && ClawdPoseCatalog.blinkablePoses.contains(activePose) {
            blinkQueue = (Int.random(in: 0...4) == 0)
                ? ["half", "closed", "half", "closed", "half"]
                : ["half", "closed", "half"]
            nextBlinkTick = tickIdx + Int.random(in: 24...56)
        }

        if activePose != "idle" {
            breathActive = false
            clawSnapSide = nil
            earTwitchSide = nil
            eyeScanDir = 0
            return
        }

        if breathActive {
            breathTicksLeft -= 1
            if breathTicksLeft <= 0 {
                breathActive = false
                nextBreathTick = tickIdx + Int.random(in: 22...40)
            }
        } else if tickIdx >= nextBreathTick {
            breathActive = true
            breathTicksLeft = 4
        }

        if clawSnapSide != nil {
            clawSnapTicksLeft -= 1
            if clawSnapTicksLeft <= 0 {
                clawSnapSide = nil
                nextClawSnapTick = tickIdx + Int.random(in: 42...88)
            }
        } else if tickIdx >= nextClawSnapTick {
            clawSnapSide = Bool.random() ? "L" : "R"
            clawSnapTicksLeft = 3
        }

        if earTwitchSide != nil {
            earTwitchTicksLeft -= 1
            if earTwitchTicksLeft <= 0 {
                earTwitchSide = nil
                nextEarTwitchTick = tickIdx + Int.random(in: 30...70)
            }
        } else if mascotKind.isFelineRig && tickIdx >= nextEarTwitchTick {
            earTwitchSide = Bool.random() ? "L" : "R"
            earTwitchTicksLeft = 3
        }

        if eyeScanDir != 0 {
            eyeScanTicksLeft -= 1
            if eyeScanTicksLeft <= 0 {
                eyeScanDir = 0
                nextEyeScanTick = tickIdx + Int.random(in: 30...64)
            }
        } else if tickIdx >= nextEyeScanTick {
            eyeScanDir = Bool.random() ? -1 : 1
            eyeScanTicksLeft = 8
        }
    }

    /// 按当前物种、时钟与状态重新合成像素图层数组
    private func rebuildCurrentLayers() {
        let activePose = resolveActivePoseKey()
        if activePose == "idle" {
            let frame = IdleFrame(kind: mascotKind, blink: blinkQueue.first, breath: breathActive,
                                  claw: clawSnapSide, ear: earTwitchSide, gaze: eyeScanDir,
                                  tail: mascotKind.isFelineRig && (tickIdx / 3) % 2 == 1)
            if lastIdleFrame == frame { return }
            lastIdleFrame = frame
        } else {
            lastIdleFrame = nil
        }
        var extraSym: String? = nil
        if activePose == "sleep" || activePose == "loaf" {
            // 睡觉打盹循环叠加漂浮 Zzz 或呼吸泡泡符号
            let cycle = (clipTick / 4) % 8
            switch cycle {
            case 0, 1: extraSym = "dozeZ0"
            case 2, 3: extraSym = "dozeZ1"
            case 4, 5: extraSym = "dozeZ2"
            case 6: extraSym = "sleepBubble0"
            default: extraSym = "sleepBubble1"
            }
        }

        let blinkStage: String? = ClawdPoseCatalog.blinkablePoses.contains(activePose)
            ? blinkQueue.first
            : nil

        cachedLayers = ClawdPoseBuilder.buildLayers(
            kind: mascotKind,
            poseKey: activePose,
            tickIdx: tickIdx,
            clipTick: clipTick,
            eyeScan: (activePose == "idle") ? eyeScanDir : 0,
            blinkStage: blinkStage,
            breath: (activePose == "idle") && breathActive,
            clawSnap: (activePose == "idle") ? clawSnapSide : nil,
            earTwitch: (activePose == "idle") ? earTwitchSide : nil,
            extraSymKey: extraSym
        )
    }

    /// 使用 CoreGraphics 逐格无抗锯齿绘制当前物种的全彩像素帧
    /// - Parameter dirtyRect: 需要重绘的区域
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        let palette = ClawdAtlas.palettes[mascotKind.rawValue] ?? ClawdAtlas.palette
        ctx.saveGState()
        ctx.setShouldAntialias(false)
        ctx.interpolationQuality = .none

        let topY = bounds.height
        for layer in cachedLayers {
            for (ry, row) in layer.rows.enumerated() {
                let gridY = gridOriginY + layer.oy + ry
                let drawY = topY - CGFloat(gridY + 1) * pixelSize
                for (rx, ch) in row.enumerated() {
                    if ch == "." || ch == " " { continue }
                    guard let color = palette[ch] else { continue }
                    let gridX = gridOriginX + layer.ox + rx
                    let drawX = CGFloat(gridX) * pixelSize
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(CGRect(x: drawX, y: drawY, width: pixelSize, height: pixelSize))
                }
            }
        }

        ctx.restoreGState()
    }
}
