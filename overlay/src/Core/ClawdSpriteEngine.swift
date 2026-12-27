import Cocoa
import Foundation

// MARK: - 四宠（火蟹 / 小紫猫 / 小白龙 / 小蓝鲸）姿态规则解析与图层合成引擎
//
// 逻辑移植自：https://github.com/RMvdesi/obsidian-prism (dual-mascot-rig.js)
// 许可协议：GPL-3.0

/// 可切换的主桌宠物种枚举（与 dual-mascot-rig.js 的 kind 字段对齐）
enum MascotKind: String, CaseIterable {
    case clawd
    case cat
    case dragon
    case whale

    /// 菜单与悬停提示使用的简体中文名称
    var displayName: String {
        switch self {
        case .clawd: return "火蟹（Clawd）"
        case .cat: return "小紫猫（Cat）"
        case .dragon: return "小白龙（Dragon）"
        case .whale: return "小蓝鲸（Whale）"
        }
    }

    /// 简短中文名（用于悬停提示栏）
    var shortName: String {
        switch self {
        case .clawd: return "火蟹"
        case .cat: return "小紫猫"
        case .dragon: return "小白龙"
        case .whale: return "小蓝鲸"
        }
    }

    /// 是否属于猫/龙/鲸共享的耳朵/爪子/尾巴骨架
    var isFelineRig: Bool {
        self != .clawd
    }

    /// 从可选持久化字符串安全解析物种，缺失或非法时回退为火蟹
    /// - Parameter raw: 持久化存储的物种标识
    /// - Returns: 合法的 MascotKind
    static func from(_ raw: String?) -> MascotKind {
        guard let raw = raw, let matched = MascotKind(rawValue: raw) else {
            return .clawd
        }
        return matched
    }

    /// 各物种空闲态随机穿插的彩蛋姿态池（包含物种专属招牌动作）
    var idleAmbientPool: [(key: String, ticks: Int)] {
        var pool: [(key: String, ticks: Int)] = [
            ("yawnStretch", 24),
            ("nightSip", 26),
            ("feedCoffee", 24),
            ("polish", 24),
            ("readAlong", 28),
            ("plant", 34),
            ("butterfly", 36),
            ("lookNod", 18),
            ("wave", 22),
            ("slashPlan", 24),
            ("slashLearnBook", 24),
            ("slashLearnBulb", 22),
            ("cheerSticks", 26),
        ]
        switch self {
        case .clawd:
            pool.append(("onFire", 38))
        case .cat:
            pool.append(("groom", 26))
            pool.append(("catStretch", 30))
            pool.append(("chaseDot", 28))
        case .dragon:
            pool.append(("dragonFlame", 30))
        case .whale:
            pool.append(("whaleSpout", 28))
        }
        return pool
    }
}

/// 姿态菜单分组与全部四宠可用姿态目录
enum ClawdPoseCatalog {
    /// 供右键预览菜单使用的全量姿态列表（按分组排序，kinds 为空表示全部物种通用）
    static let entries: [ClawdPoseEntry] = [
        // 基础状态
        ClawdPoseEntry(key: "idle", label: "待机（微动作）", group: "基础", kinds: []),
        ClawdPoseEntry(key: "walk", label: "散步 / 游动", group: "基础", kinds: []),
        ClawdPoseEntry(key: "write", label: "执笔写字", group: "基础", kinds: []),
        ClawdPoseEntry(key: "happy", label: "开心欢呼", group: "基础", kinds: []),
        ClawdPoseEntry(key: "pet", label: "摸头开心", group: "基础", kinds: []),
        ClawdPoseEntry(key: "sleep", label: "睡觉打盹（Zzz）", group: "基础", kinds: []),
        ClawdPoseEntry(key: "loaf", label: "揣手 / 浮水小憩", group: "基础", kinds: ["cat", "whale"]),
        ClawdPoseEntry(key: "tilt", label: "歪头思考", group: "基础", kinds: []),
        ClawdPoseEntry(key: "squash", label: "压扁缓冲", group: "基础", kinds: []),
        ClawdPoseEntry(key: "flat", label: "摊平", group: "基础", kinds: []),
        ClawdPoseEntry(key: "dangle", label: "拖拽扑腾", group: "基础", kinds: []),
        ClawdPoseEntry(key: "jiggle", label: "原地抖动", group: "基础", kinds: []),
        ClawdPoseEntry(key: "peek", label: "探头偷看", group: "基础", kinds: []),

        // 物种招牌动作
        ClawdPoseEntry(key: "onFire", label: "着火端咖啡", group: "招牌", kinds: ["clawd"]),
        ClawdPoseEntry(key: "groom", label: "舔毛洗脸", group: "招牌", kinds: ["cat"]),
        ClawdPoseEntry(key: "catStretch", label: "猫咪伸懒腰", group: "招牌", kinds: ["cat"]),
        ClawdPoseEntry(key: "chaseDot", label: "追激光红点", group: "招牌", kinds: ["cat"]),
        ClawdPoseEntry(key: "dragonFlame", label: "小龙喷火", group: "招牌", kinds: ["dragon"]),
        ClawdPoseEntry(key: "whaleSpout", label: "蓝鲸喷水柱", group: "招牌", kinds: ["whale"]),

        // 情绪与互动
        ClawdPoseEntry(key: "wow", label: "惊讶", group: "互动", kinds: []),
        ClawdPoseEntry(key: "angry", label: "生气", group: "互动", kinds: []),
        ClawdPoseEntry(key: "worry", label: "担心冒汗", group: "互动", kinds: []),
        ClawdPoseEntry(key: "sulk", label: "闷闷不乐", group: "互动", kinds: []),
        ClawdPoseEntry(key: "salute", label: "敬礼", group: "互动", kinds: []),
        ClawdPoseEntry(key: "wave", label: "挥手打招呼", group: "互动", kinds: []),
        ClawdPoseEntry(key: "chatGreet", label: "聊天问候", group: "互动", kinds: []),
        ClawdPoseEntry(key: "lookNod", label: "张望点头", group: "互动", kinds: []),
        ClawdPoseEntry(key: "gaze", label: "凝视远方", group: "互动", kinds: []),
        ClawdPoseEntry(key: "balance", label: "保持平衡", group: "互动", kinds: []),
        ClawdPoseEntry(key: "spinHop", label: "转身跳", group: "互动", kinds: []),
        ClawdPoseEntry(key: "carry", label: "双手举起", group: "互动", kinds: []),

        // 日常与彩蛋
        ClawdPoseEntry(key: "yawnStretch", label: "打哈欠伸懒腰", group: "日常", kinds: []),
        ClawdPoseEntry(key: "yawn", label: "打哈欠", group: "日常", kinds: []),
        ClawdPoseEntry(key: "stretch", label: "伸懒腰", group: "日常", kinds: []),
        ClawdPoseEntry(key: "readAlong", label: "伴读", group: "日常", kinds: []),
        ClawdPoseEntry(key: "polish", label: "擦杯子", group: "日常", kinds: []),
        ClawdPoseEntry(key: "eat", label: "吃米饭", group: "日常", kinds: []),
        ClawdPoseEntry(key: "eatFish", label: "吃烤鱼", group: "日常", kinds: []),
        ClawdPoseEntry(key: "nightSip", label: "深夜喝热饮", group: "日常", kinds: []),
        ClawdPoseEntry(key: "feedCoffee", label: "喝咖啡", group: "日常", kinds: []),
        ClawdPoseEntry(key: "feedDonut", label: "吃甜甜圈", group: "日常", kinds: []),
        ClawdPoseEntry(key: "letter", label: "拆信件", group: "日常", kinds: []),
        ClawdPoseEntry(key: "plant", label: "种小植物", group: "日常", kinds: []),
        ClawdPoseEntry(key: "butterfly", label: "看蓝蝴蝶", group: "日常", kinds: []),

        // 高表现彩蛋
        ClawdPoseEntry(key: "siren", label: "红蓝警报灯", group: "彩蛋", kinds: []),
        ClawdPoseEntry(key: "cheerSticks", label: "挥荧光棒", group: "彩蛋", kinds: []),
        ClawdPoseEntry(key: "rickroll", label: "麦克风唱歌", group: "彩蛋", kinds: []),

        // 斜杠命令动作
        ClawdPoseEntry(key: "slashPlan", label: "/plan 蓝图规划", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashGoal", label: "/goal 头带冲刺", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashBoost", label: "/boost 护目镜冰晶", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashTeam", label: "/team 挥旗协作", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashBrowser", label: "/browser 墨镜冲浪", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashCompact", label: "/compact 压缩云朵", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashSchedule", label: "/schedule 沙漏计时", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashGrill", label: "/grill 聚光访谈", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashLearnBook", label: "/learn 翻书学习", group: "斜杠", kinds: []),
        ClawdPoseEntry(key: "slashLearnBulb", label: "/learn 灵光灯泡", group: "斜杠", kinds: []),
    ]

    /// 返回指定物种可用的全部姿态条目
    /// - Parameter kind: 当前桌宠物种
    /// - Returns: 过滤后的姿态列表
    static func entries(for kind: MascotKind) -> [ClawdPoseEntry] {
        entries.filter { $0.kinds.isEmpty || $0.kinds.contains(kind.rawValue) }
    }

    /// 检查给定姿态是否适用于目标物种
    /// - Parameters:
    ///   - key: 姿态键名
    ///   - kind: 目标物种
    /// - Returns: 支持返回 true
    static func supports(poseKey key: String, for kind: MascotKind) -> Bool {
        guard let item = entries.first(where: { $0.key == key }) else { return false }
        return item.kinds.isEmpty || item.kinds.contains(kind.rawValue)
    }

    /// 允许叠加眨眼动画的姿态集合
    static let blinkablePoses: Set<String> = ["idle", "walk", "lookNod", "readAlong", "gaze"]

    /// 猫/龙/鲸尾巴缓慢摇摆的姿态集合
    static let slowTailPoses: Set<String> = ["idle", "lookNod", "readAlong", "gaze"]
}

/// 单条解析后的姿态 DSL 规则（保留作用域标记供四宠动态筛选）
private struct PoseDslRule {
    enum Mode {
        case fixed
        case frameMod        // ~f
        case clipMod         // ~c
        case phase4          // ~4
        case mod3            // ~3
        case loop            // ~l
        case range(Int, Int) // ~a-b
    }

    /// 作用域："" 通用 / "C" 火蟹 / "K" 猫龙鲸 / "S" 仅猫 / "W" 仅鲸 / "N" 非鲸
    let scope: String
    let prop: String
    let mode: Mode
    let fixedValue: String?
    let fixedInt: Int?
    let listValues: [String?]
}

/// 负责将物种、姿态键名与动画时钟合成为有序像素图层数组
enum ClawdPoseBuilder {
    /// 延迟解析后的完整姿态 DSL 规则表
    private static let dslRules: [String: [PoseDslRule]] = parseAllDslRules()

    /// DSL 简写键名映射
    private static let keyMap: [String: String] = [
        "0": "backProp",
        "sh": "shadow",
        "b": "body",
        "e": "eyes",
        "l": "legs",
        "L": "clawL",
        "R": "clawR",
        "a": "ears",
        "w": "paws",
        "t": "tail",
        "m": "mouth",
        "1": "prop1",
        "2": "prop2",
        "y": "extraSym",
        "Y": "forceSym",
        "z": "sink",
    ]

    /// 火蟹植物成长阶段表
    private static let plantStagesClawd: [(limit: Int, key: String)] = [
        (5, "seed"), (9, "p1"), (13, "p2"), (17, "p3"), (23, "p4"), (27, "wilt1"), (31, "wilt2"),
    ]

    /// 猫/龙/鲸植物成长阶段表
    private static let plantStagesFeline: [(limit: Int, key: String)] = [
        (5, "seed"), (9, "p1"), (13, "p2"), (17, "p3"), (23, "p4"),
    ]

    /// 解析 ClawdAtlas.poseDslRaw 为包含作用域标记的强类型规则字典
    /// - Returns: 姿态名到规则数组映射
    private static func parseAllDslRules() -> [String: [PoseDslRule]] {
        var result: [String: [PoseDslRule]] = [:]
        for seg in ClawdAtlas.poseDslRaw.split(separator: "|") {
            guard let colonIdx = seg.firstIndex(of: ":") else { continue }
            let poseName = String(seg[..<colonIdx])
            let rhs = seg[seg.index(after: colonIdx)...]
            var rules: [PoseDslRule] = []
            for kvRaw in rhs.split(separator: ",") {
                var rest = String(kvRaw)
                var scope = ""
                if rest.count >= 2, rest[rest.index(after: rest.startIndex)] == ":" {
                    scope = String(rest.prefix(1))
                    rest = String(rest.dropFirst(2))
                }
                guard let eqIdx = rest.firstIndex(of: "=") else { continue }
                let rawKey = String(rest[..<eqIdx])
                let rawVal = String(rest[rest.index(after: eqIdx)...])
                guard let prop = keyMap[rawKey] else { continue }

                if rawVal == "~" {
                    rules.append(PoseDslRule(scope: scope, prop: prop, mode: .fixed, fixedValue: nil, fixedInt: nil, listValues: []))
                    continue
                }
                if let tildeIdx = rawVal.lastIndex(of: "~") {
                    let modeStr = String(rawVal[rawVal.index(after: tildeIdx)...])
                    let partsStr = String(rawVal[..<tildeIdx])
                    let parts: [String?] = partsStr.split(separator: "/", omittingEmptySubsequences: false).map { part in
                        let s = String(part)
                        return s == "~" ? nil : s
                    }
                    let mode: PoseDslRule.Mode
                    if let dashIdx = modeStr.firstIndex(of: "-") {
                        let start = Int(modeStr[..<dashIdx]) ?? 0
                        let endStr = String(modeStr[modeStr.index(after: dashIdx)...])
                        let end = endStr.isEmpty ? 1_000_000_000 : (Int(endStr) ?? 1_000_000_000)
                        mode = .range(start, end)
                    } else if modeStr == "f" {
                        mode = .frameMod
                    } else if modeStr == "c" {
                        mode = .clipMod
                    } else if modeStr == "4" {
                        mode = .phase4
                    } else if modeStr == "3" {
                        mode = .mod3
                    } else {
                        mode = .loop
                    }
                    rules.append(PoseDslRule(scope: scope, prop: prop, mode: mode, fixedValue: nil, fixedInt: nil, listValues: parts))
                } else if prop == "sink" {
                    rules.append(PoseDslRule(scope: scope, prop: prop, mode: .fixed, fixedValue: rawVal, fixedInt: Int(rawVal), listValues: []))
                } else {
                    rules.append(PoseDslRule(scope: scope, prop: prop, mode: .fixed, fixedValue: rawVal, fixedInt: nil, listValues: []))
                }
            }
            result[poseName] = rules
        }
        return result
    }

    /// 偏移单个像素帧的左上角坐标
    /// - Parameters:
    ///   - frame: 原始帧
    ///   - dx: 水平偏移格数
    ///   - dy: 垂直偏移格数
    /// - Returns: 偏移后的新帧
    static func shift(_ frame: ClawdFrame?, dx: Int, dy: Int) -> ClawdFrame? {
        guard let fr = frame else { return nil }
        if dx == 0 && dy == 0 { return fr }
        return ClawdFrame(ox: fr.ox + dx, oy: fr.oy + dy, grounded: fr.grounded, rows: fr.rows)
    }

    /// 按物种与部位名称解析像素帧字典
    /// - Parameters:
    ///   - kind: 桌宠物种
    ///   - part: 部位名（shadow/body/eyes/mouth/legs/clawL/clawR/ears/paws/tail）
    /// - Returns: 对应帧字典
    private static func partDict(kind: MascotKind, part: String) -> [String: ClawdFrame]? {
        switch kind {
        case .clawd:
            switch part {
            case "shadow": return ClawdAtlas.shadow
            case "body": return ClawdAtlas.body
            case "eyes": return ClawdAtlas.eyes
            case "mouth": return ClawdAtlas.mouth
            case "legs": return ClawdAtlas.legs
            case "clawL": return ClawdAtlas.clawL
            case "clawR": return ClawdAtlas.clawR
            default: return nil
            }
        case .cat:
            return ClawdAtlas.catParts[part]
        case .dragon:
            return ClawdAtlas.dragonParts[part]
        case .whale:
            return ClawdAtlas.whaleParts[part]
        }
    }

    /// 按作用域判断是否应跳过该条 DSL 规则（严格对齐 dual-mascot-rig.js 第 674 行）
    /// - Parameters:
    ///   - scope: 规则作用域字符
    ///   - kind: 当前物种
    /// - Returns: 需要跳过返回 true
    private static func shouldSkipScope(_ scope: String, for kind: MascotKind) -> Bool {
        if scope.isEmpty { return false }
        let isCat = (kind == .cat)
        let isWhale = (kind == .whale)
        let isFelineRig = kind.isFelineRig
        switch scope {
        case "C": return isFelineRig
        case "K": return !isFelineRig
        case "S": return !isCat
        case "W": return !isWhale
        default: return isWhale // "N" 非鲸规则
        }
    }

    /// 按物种、姿态、全局 tick、姿态内 tick 与微动作参数构造渲染图层列表
    /// - Parameters:
    ///   - kind: 当前桌宠物种
    ///   - poseKey: 姿态键名
    ///   - tickIdx: 全局 100ms 帧计数
    ///   - clipTick: 当前姿态开始后的帧计数
    ///   - eyeScan: 眼神水平扫视（-1 左 / 0 中 / 1 右）
    ///   - blinkStage: 眨眼阶段（"half" / "closed" / nil）
    ///   - breath: 是否处于呼吸下沉半拍
    ///   - clawSnap: 火蟹钳子咔嗒侧（"L" / "R" / nil）或龙/鲸交互标记
    ///   - earTwitch: 猫/龙抖耳侧（"L" / "R" / nil）或鲸尾 puff 触发
    ///   - extraSymKey: 外部强制叠加的符号键（如睡眠 Zzz / 气泡）
    ///   - dir: 朝向（"left" / "right"）
    ///   - noShadow: 是否隐藏底部阴影
    /// - Returns: 按绘制顺序排列的像素帧列表
    static func buildLayers(
        kind: MascotKind = .clawd,
        poseKey: String,
        tickIdx: Int,
        clipTick: Int,
        eyeScan: Int = 0,
        blinkStage: String? = nil,
        breath: Bool = false,
        clawSnap: String? = nil,
        earTwitch: String? = nil,
        extraSymKey: String? = nil,
        dir: String = "right",
        noShadow: Bool = false
    ) -> [ClawdFrame] {
        // 组合动作 yawnStretch：前 10 tick 打哈欠，之后伸懒腰
        if poseKey == "yawnStretch" {
            let split = 10
            let first = clipTick < split
            return buildLayers(
                kind: kind,
                poseKey: first ? "yawn" : "stretch",
                tickIdx: tickIdx,
                clipTick: first ? clipTick : clipTick - split,
                eyeScan: eyeScan,
                blinkStage: blinkStage,
                breath: breath,
                clawSnap: clawSnap,
                earTwitch: earTwitch,
                extraSymKey: extraSymKey,
                dir: dir,
                noShadow: noShadow
            )
        }

        let isCat = (kind == .cat)
        let isDragon = (kind == .dragon)
        let isWhale = (kind == .whale)
        let isFelineRig = kind.isFelineRig
        // happy / pet 等高频上下弹跳姿态适度放缓为 200ms 交替，避免 100ms 过于急促
        let frameMod = (poseKey == "happy" || poseKey == "pet") ? ((tickIdx / 2) % 2) : (tickIdx % 2)
        let clipMod = clipTick % 2
        let phase4 = tickIdx % 4

        var backPropKey: String? = nil
        var shadowKey: String? = noShadow ? nil : "w12"
        var bodyKey: String? = "stand"
        var eyesKey: String? = (eyeScan == -1 ? "openL" : (eyeScan == 1 ? "openR" : "open"))
        var eyesOverride: ClawdFrame? = nil
        var legsKey: String? = isWhale ? nil : "stand"
        var mouthKey: String? = nil
        var clawLKey: String? = isFelineRig ? nil : "stub"
        var clawRKey: String? = isFelineRig ? nil : "stub"
        var earsKey: String? = isFelineRig ? "stand" : nil
        var pawsKey: String? = isFelineRig ? "none" : nil
        var tailKey: String? = isFelineRig ? ["up", "sway", "curl", "up"][phase4] : nil
        var prop1Key: String? = nil
        var prop2Key: String? = nil
        var symFrame: ClawdFrame? = extraSymKey.flatMap { ClawdAtlas.syms[$0] }
        var sink = 0

        /// 将字符串键值应用到对应槽位
        func assign(prop: String, val: String?) {
            switch prop {
            case "backProp": backPropKey = val
            case "shadow": shadowKey = val
            case "body": bodyKey = val
            case "eyes": eyesKey = val; eyesOverride = nil
            case "legs": legsKey = val
            case "mouth": mouthKey = val
            case "clawL": clawLKey = val
            case "clawR": clawRKey = val
            case "ears": earsKey = val
            case "paws": pawsKey = val
            case "tail": tailKey = val
            case "prop1": prop1Key = val
            case "prop2": prop2Key = val
            case "sink": sink = val.flatMap(Int.init) ?? 0
            case "extraSym":
                if symFrame == nil, let v = val {
                    symFrame = ClawdAtlas.syms[v] ?? ClawdAtlas.props[v]
                }
            case "forceSym":
                symFrame = val.flatMap { ClawdAtlas.syms[$0] ?? ClawdAtlas.props[$0] }
            default:
                break
            }
        }

        // 1. 配方姿态（与 dual-mascot-rig.js 的 POSE_RECIPES 对齐）
        switch poseKey {
        case "idle":
            break
        case "squash":
            shadowKey = "w14"
            bodyKey = "squash"
            legsKey = isWhale ? nil : "crouch"
            if isFelineRig {
                earsKey = "nod"
                eyesKey = "half"
                if isWhale { pawsKey = "tuck" }
            } else {
                eyesOverride = shift(ClawdAtlas.eyes["squint"], dx: 0, dy: 1)
            }
        case "loaf":
            if isCat || isWhale {
                shadowKey = "w14"
                earsKey = "loaf"
                bodyKey = "loaf"
                legsKey = nil
                if isWhale { pawsKey = "tuck" }
                eyesKey = "loafShut"
                tailKey = isWhale ? "loaf" : (((tickIdx / 4) % 2 == 1) ? "loaf" : "curl")
            }
        case "sleep":
            if isCat || isWhale {
                shadowKey = "w14"
                earsKey = "loaf"
                bodyKey = "loaf"
                legsKey = nil
                if isWhale { pawsKey = "tuck" }
                eyesKey = "loafShut"
                tailKey = "loaf"
            } else if isDragon {
                shadowKey = "w14"
                bodyKey = "squash"
                earsKey = "loaf"
                eyesKey = "shut"
                legsKey = "tuck"
                pawsKey = "tuck"
                tailKey = "curl"
            } else {
                bodyKey = "squash"
                eyesKey = "shut"
                legsKey = "tuck"
            }
        case "walk":
            let b = (tickIdx / 2) % 4
            if isWhale {
                legsKey = nil
                if b % 2 == 0 { sink = -1 }
                bodyKey = (dir == "left") ? "turnL" : "turnR"
                pawsKey = (b < 2) ? "flap" : "none"
                tailKey = (b < 2) ? "puff" : "sway"
            } else {
                legsKey = ["walkA", "stand", "walkB", "stand"][b]
                if b % 2 == 0 { sink = 1 }
                if isCat {
                    tailKey = (b < 2) ? "up" : "sway"
                } else if isDragon {
                    bodyKey = (dir == "left") ? "turnL" : "turnR"
                    pawsKey = (b % 2 == 0) ? "cheer" : "none"
                    tailKey = (b < 2) ? "up" : "sway"
                } else {
                    bodyKey = (dir == "left") ? "turnL" : "turnR"
                }
            }
        case "plant":
            legsKey = (clipTick < 8) ? "crouch" : "stand"
            if isFelineRig {
                earsKey = "nod"
                bodyKey = (clipTick < 8) ? "squash" : "stand"
                eyesKey = (clipTick >= 16 && clipTick <= 24) ? "happy" : "open"
                prop1Key = plantStagesFeline.first(where: { clipTick < $0.limit })?.key ?? "wilt2"
                if clipTick >= 17 && clipTick < 21 { prop2Key = "d1" }
            } else {
                bodyKey = (clipTick < 8) ? "squash2" : "stand"
                clawRKey = (clipTick < 8) ? "low" : "stub"
                if clipTick < 8 {
                    eyesOverride = shift(ClawdAtlas.eyes["open"], dx: 0, dy: 3)
                } else if clipTick >= 16 && clipTick <= 24 {
                    eyesKey = "happy"
                } else if clipTick > 24 {
                    eyesKey = "half"
                } else {
                    eyesKey = "open"
                }
                prop1Key = plantStagesClawd.first(where: { clipTick < $0.limit })?.key ?? "wilt3"
                if clipTick >= 17 && clipTick < 21 { prop2Key = "d1" }
                else if clipTick >= 21 && clipTick < 23 { prop2Key = "d2" }
                if clipTick > 28 { symFrame = ClawdAtlas.syms["sweat"] }
            }
        case "butterfly":
            let lp = (clipTick % 16) >= 8
            let rest = clipTick >= 24 && clipTick <= 30
            eyesKey = rest ? "happy" : (lp ? "openL" : "openR")
            prop1Key = rest ? "bfRest" : (lp ? (clipMod == 0 ? "bfLeftUp" : "bfLeftDn") : (clipMod == 0 ? "bfUp" : "bfDn"))
            if rest { symFrame = ClawdAtlas.syms["spark"] }
            if isFelineRig {
                earsKey = rest ? "nod" : "stand"
                tailKey = (clipMod == 0) ? "sway" : "puff"
            } else {
                clawRKey = (clipTick % 10 < 5) ? "reach1" : "stub"
            }
        case "onFire":
            let cool = clipTick >= 30
            let level = clipTick < 5 ? 1 : (clipTick < 10 ? 2 : 3)
            backPropKey = cool ? nil : "fire\(level)\(clipTick % 4)"
            prop1Key = "mug"
            eyesKey = "open"
            symFrame = cool ? ClawdAtlas.props["smoke"] : ClawdAtlas.syms["fireSpark\(clipTick % 3)"]
        case "siren":
            let suffix = ((clipTick / 6) % 2 == 1) ? "B" : ""
            let idx = clipTick % 4
            let beamNames: [String?] = ["beamL", "beamF", "beamR", nil]
            let sirenNames = ["sirenL", "sirenF", "sirenR", "sirenDim"]
            bodyKey = (clipMod == 0) ? "squash" : "stand"
            eyesKey = "wide"
            prop1Key = sirenNames[idx] + suffix
            prop2Key = beamNames[idx].map { $0 + suffix }
            symFrame = ClawdAtlas.syms[(clipMod == 0) ? "bang" : "sweat"]
            if isFelineRig { earsKey = "airplane" }
        case "lookNod":
            let fL = (dir == "left")
            let at = isFelineRig ? 9 : 5
            let nod = clipTick >= at && clipTick < at + 2
            bodyKey = fL ? "turnL" : "turnR"
            eyesKey = nod ? "happy" : (fL ? "openL" : "openR")
            if nod {
                sink = 1
                legsKey = "crouch"
            }
            if symFrame == nil && clipTick >= at + 2 && clipTick < at + 8 {
                symFrame = ClawdAtlas.syms[isFelineRig ? "heart" : "note"]
            }
        case "gaze":
            let fL = (dir == "left")
            bodyKey = fL ? "turnL" : "turnR"
            eyesKey = fL ? "openL" : "openR"
            if (isCat || isDragon), (earTwitch == "L" || earTwitch == "R") {
                earsKey = "twitch" + (earTwitch ?? "")
            }
        default:
            // 2. DSL 规则驱动的姿态（覆盖全部四宠其余 ~45 种姿态）
            if let rules = dslRules[poseKey] {
                for rule in rules {
                    if shouldSkipScope(rule.scope, for: kind) { continue }
                    let chosen: String?
                    switch rule.mode {
                    case .fixed:
                        if rule.prop == "sink" {
                            sink = rule.fixedInt ?? 0
                            continue
                        }
                        chosen = rule.fixedValue
                    case .frameMod:
                        chosen = rule.listValues.count > 1 ? rule.listValues[frameMod == 0 ? 0 : 1] : rule.listValues.first ?? nil
                    case .clipMod:
                        chosen = rule.listValues.count > 1 ? rule.listValues[clipMod == 0 ? 0 : 1] : rule.listValues.first ?? nil
                    case .phase4:
                        chosen = rule.listValues[phase4 % max(1, rule.listValues.count)]
                    case .mod3:
                        chosen = rule.listValues[(tickIdx % 3) % max(1, rule.listValues.count)]
                    case .loop:
                        chosen = rule.listValues[clipTick % max(1, rule.listValues.count)]
                    case .range(let start, let end):
                        let idx = (clipTick >= start && clipTick < end) ? 0 : 1
                        if idx < rule.listValues.count {
                            let raw = rule.listValues[idx]
                            if raw == "" { continue }
                            chosen = raw
                        } else {
                            continue
                        }
                    }
                    assign(prop: rule.prop, val: chosen)
                }
            }
        }

        // 3. 物种专属收尾与微动作修正
        if isFelineRig && bodyKey == "squash" && earsKey == "stand" {
            earsKey = "nod"
        }
        if isDragon && (poseKey == "happy" || poseKey == "pet") {
            pawsKey = (frameMod == 0) ? "cheer" : "up"
        }
        if isDragon && poseKey == "peek" {
            pawsKey = "tuck"
        }
        if isWhale && (poseKey == "happy" || poseKey == "pet") && prop1Key == nil {
            prop1Key = (frameMod == 0) ? "whaleSpout0" : "whaleSpout1"
        }
        if isWhale && poseKey == "flat" {
            tailKey = "loaf"
        }
        if isFelineRig && ClawdPoseCatalog.slowTailPoses.contains(poseKey) {
            tailKey = (((tickIdx / 3) % 2) == 1) ? "sway" : "up"
        }

        if poseKey == "idle" {
            if isCat || isDragon {
                if earTwitch == "L" || earTwitch == "R" {
                    earsKey = "twitch" + (earTwitch ?? "")
                }
                if isDragon && clawSnap != nil {
                    pawsKey = "cheer"
                }
            } else if isWhale {
                if earTwitch != nil { tailKey = "puff" }
                if clawSnap != nil { pawsKey = "flap" }
            } else {
                if clawSnap == "L" { clawLKey = "open" }
                else if clawSnap == "R" { clawRKey = "open" }
            }
            if breath {
                sink = 1
                if !isWhale { legsKey = "crouch" }
                if shadowKey != nil { shadowKey = "w14" }
            }
        }
        if isWhale && sink > 0 {
            if bodyKey == "stand" { bodyKey = "squash" }
            sink = 0
        }

        // 4. 解析各图层像素帧
        let backProp = backPropKey.flatMap { ClawdAtlas.props[$0] }
        let shadow = shadowKey.flatMap { partDict(kind: kind, part: "shadow")?[$0] }
        let legs = legsKey.flatMap { partDict(kind: kind, part: "legs")?[$0] }
        let body = bodyKey.flatMap { partDict(kind: kind, part: "body")?[$0] }
        let mouth = mouthKey.flatMap { partDict(kind: kind, part: "mouth")?[$0] }
        var eyes = eyesOverride ?? eyesKey.flatMap { partDict(kind: kind, part: "eyes")?[$0] }
        let prop1 = prop1Key.flatMap { ClawdAtlas.props[$0] }
        let prop2 = prop2Key.flatMap { ClawdAtlas.props[$0] }

        // 5. 眨眼覆盖（仅对允许眨眼的姿态且眼睛处于睁开态时替换）
        if let stage = blinkStage, ClawdPoseCatalog.blinkablePoses.contains(poseKey) {
            let eyeDx: Int?
            if eyesKey == "open" { eyeDx = 0 }
            else if eyesKey == "openL" { eyeDx = -1 }
            else if eyesKey == "openR" { eyeDx = 1 }
            else { eyeDx = nil }
            if let dx = eyeDx {
                let targetKey = (stage == "half") ? "half" : "blink"
                eyes = shift(partDict(kind: kind, part: "eyes")?[targetKey], dx: dx, dy: 0)
            }
        }

        if !isFelineRig {
            var clawL = clawLKey.flatMap { partDict(kind: kind, part: "clawL")?[$0] }
            var clawR = clawRKey.flatMap { partDict(kind: kind, part: "clawR")?[$0] }
            if bodyKey == "squash" {
                if clawLKey == "up" { clawL = shift(clawL, dx: 0, dy: 2) }
                if clawRKey == "up" { clawR = shift(clawR, dx: 0, dy: 2) }
            }
            return [
                backProp,
                shadow,
                legs,
                shift(body, dx: 0, dy: sink),
                shift(mouth, dx: 0, dy: sink),
                shift(eyes, dx: 0, dy: sink),
                shift(clawL, dx: 0, dy: sink),
                shift(clawR, dx: 0, dy: sink),
                prop1,
                prop2,
                symFrame,
            ].compactMap { $0 }
        }

        let ears = earsKey.flatMap { partDict(kind: kind, part: "ears")?[$0] }
        let paws = pawsKey.flatMap { partDict(kind: kind, part: "paws")?[$0] }
        let tail = tailKey.flatMap { partDict(kind: kind, part: "tail")?[$0] }
        return [
            backProp,
            shadow,
            shift(tail, dx: 0, dy: sink),
            legs,
            shift(body, dx: 0, dy: sink),
            shift(mouth, dx: 0, dy: sink),
            shift(ears, dx: 0, dy: sink),
            shift(eyes, dx: 0, dy: sink),
            shift(paws, dx: 0, dy: sink),
            prop1,
            prop2,
            symFrame,
        ].compactMap { $0 }
    }
}
