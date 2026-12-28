import Foundation

/// 底部用量栏重置倒计时的展示数据（短文本 + 悬停完整说明 + 是否周额度用尽）
struct QuotaResetDisplay: Equatable {
    /// 紧凑短文本（如 "15m"、"4h15m"、"1d9h"、"0m"）
    let shortText: String
    /// 悬停气泡展示的完整中文说明（含几月几日几时几分重置）
    let tooltipText: String
    /// 是否因周额度耗尽而切换为周重置倒计时
    let isWeeklyExhausted: Bool
    /// 用于跨分钟检测是否需要刷新的稳定键
    var cacheKey: String {
        "\(shortText)|\(tooltipText)|\(isWeeklyExhausted ? 1 : 0)"
    }
}

/// 从 usage-monitor 插件只读 CLI 解析出的 Gemini 与 Claude 配额快照
struct UsageQuotaSnapshot: Equatable {
    /// Gemini 5 小时配额剩余百分比（0..100）
    let gemini5hPct: Int?
    /// Gemini 周配额剩余百分比（0..100）
    let geminiWeeklyPct: Int?
    /// Gemini 5 小时配额重置时间
    let geminiReset5hAt: Date?
    /// Gemini 周配额重置时间
    let geminiResetWeeklyAt: Date?
    /// Claude（Claude & GPT 池）5 小时配额剩余百分比（0..100）
    let claude5hPct: Int?
    /// Claude（Claude & GPT 池）周配额剩余百分比（0..100）
    let claudeWeeklyPct: Int?
    /// Claude 5 小时配额重置时间
    let claudeReset5hAt: Date?
    /// Claude 周配额重置时间
    let claudeResetWeeklyAt: Date?
    /// 本次读取完成时间
    let updatedAt: Date
    /// 上游快照是否已过期
    let isStale: Bool

    /// 复用本地时区完整日期格式化器（例如：12/27 01:30）
    private static let fullResetDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale.autoupdatingCurrent
        fmt.timeZone = .current
        fmt.dateFormat = "M/d HH:mm"
        return fmt
    }()

    /// 格式化为 HH:mm 供兼容展示
    var updatedTimeText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: updatedAt)
    }

    /// 计算 Gemini 底部时间列要展示的重置倒计时：周额度耗尽时显示周重置剩余时间，否则显示 5h 重置剩余时间
    /// - Parameter now: 当前参照时间（默认当前系统时间）
    /// - Returns: 格式化后的短文本、悬停完整说明与周额度耗尽标记；无可用重置时间时返回 nil
    func geminiResetDisplay(now: Date = Date()) -> QuotaResetDisplay? {
        Self.buildResetDisplay(
            fiveHourPct: gemini5hPct,
            weeklyPct: geminiWeeklyPct,
            reset5hAt: geminiReset5hAt,
            resetWeeklyAt: geminiResetWeeklyAt,
            now: now
        )
    }

    /// 计算 Claude 底部时间列要展示的重置倒计时：周额度耗尽时显示周重置剩余时间，否则显示 5h 重置剩余时间
    /// - Parameter now: 当前参照时间（默认当前系统时间）
    /// - Returns: 格式化后的短文本、悬停完整说明与周额度耗尽标记；无可用重置时间时返回 nil
    func claudeResetDisplay(now: Date = Date()) -> QuotaResetDisplay? {
        Self.buildResetDisplay(
            fiveHourPct: claude5hPct,
            weeklyPct: claudeWeeklyPct,
            reset5hAt: claudeReset5hAt,
            resetWeeklyAt: claudeResetWeeklyAt,
            now: now
        )
    }

    /// 通用配额重置倒计时与双行悬停文案构造函数（悬停同时展示 5h 与周额度各自重置时间）
    /// - Parameters:
    ///   - fiveHourPct: 5 小时剩余百分比
    ///   - weeklyPct: 周配额剩余百分比
    ///   - reset5hAt: 5 小时重置时间
    ///   - resetWeeklyAt: 周配额重置时间
    ///   - now: 当前参照时间
    /// - Returns: 格式化后的短文本、多行悬停提示与周耗尽标记；均无重置时间时返回 nil
    private static func buildResetDisplay(
        fiveHourPct: Int?,
        weeklyPct: Int?,
        reset5hAt: Date?,
        resetWeeklyAt: Date?,
        now: Date
    ) -> QuotaResetDisplay? {
        let weeklyExhausted = (weeklyPct ?? 1) <= 0 && resetWeeklyAt != nil
        let primaryDate: Date?
        if weeklyExhausted {
            primaryDate = resetWeeklyAt
        } else {
            primaryDate = reset5hAt
        }

        // 构建悬停多行提示（同时包含 5h 与周额度各自的完整重置日期时间）
        var tooltipLines: [String] = []
        if let d5 = reset5hAt {
            tooltipLines.append(formatTooltipLine(label: L("overlay.quota.5hLabel"), targetDate: d5, now: now, exhausted: (fiveHourPct ?? 1) <= 0))
        }
        if let dw = resetWeeklyAt {
            tooltipLines.append(formatTooltipLine(label: L("overlay.quota.1wLabel"), targetDate: dw, now: now, exhausted: weeklyExhausted))
        }
        let tooltipText = tooltipLines.joined(separator: "\n")

        guard let targetDate = primaryDate else {
            // 若 5h 无倒计时但周额度存在重置时间，短文本显示占位符，悬停仍提示周重置信息
            guard !tooltipText.isEmpty else { return nil }
            return QuotaResetDisplay(
                shortText: "--",
                tooltipText: tooltipText,
                isWeeklyExhausted: weeklyExhausted
            )
        }

        let shortText = formatShortRemaining(targetDate: targetDate, now: now)
        return QuotaResetDisplay(
            shortText: shortText,
            tooltipText: tooltipText,
            isWeeklyExhausted: weeklyExhausted
        )
    }

    /// 格式化底部紧凑倒计时短文本（如 "16m"、"4h15m"、"2h"、"1d9h"、"0m"）
    /// - Parameters:
    ///   - targetDate: 目标重置时间
    ///   - now: 当前参照时间
    /// - Returns: 紧凑短文本
    private static func formatShortRemaining(targetDate: Date, now: Date) -> String {
        let remainingSec = targetDate.timeIntervalSince(now)
        guard remainingSec > 0 else { return "0m" }
        // 向上取整到分钟，避免倒计时最后几十秒提前跳为 0m
        let totalMinutes = Int(ceil(remainingSec / 60.0))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "\(days)d\(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h\(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    /// 格式化单行完整悬停重置说明（含几月几日几时几分与剩余时长）
    /// - Parameters:
    ///   - label: 配额名称（如 "5h额度"、"周额度"）
    ///   - targetDate: 目标重置时间
    ///   - now: 当前参照时间
    ///   - exhausted: 该项额度是否已耗尽
    /// - Returns: 单行中文说明
    private static func formatTooltipLine(label: String, targetDate: Date, now: Date, exhausted: Bool) -> String {
        let formattedDate = fullResetDateFormatter.string(from: targetDate)
        let prefix = exhausted ? L("overlay.quota.exhaustedSuffix", ["label": label]) : label
        let remainingSec = targetDate.timeIntervalSince(now)
        guard remainingSec > 0 else {
            return L("overlay.quota.resetWaiting", ["prefix": prefix, "date": formattedDate])
        }
        let totalMinutes = Int(ceil(remainingSec / 60.0))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        var detailParts: [String] = []
        if days > 0 { detailParts.append("\(days)d") }
        if hours > 0 { detailParts.append("\(hours)h") }
        if minutes > 0 { detailParts.append("\(minutes)m") }
        let detailText = detailParts.isEmpty ? "<1m" : detailParts.joined()
        return L("overlay.quota.resetRemaining", ["prefix": prefix, "date": formattedDate, "remaining": detailText])
    }

    /// 生成单行简洁文案（例如：Gemini  5h 65% · 周 31%）
    var summaryText: String {
        var parts: [String] = []
        if let h5 = gemini5hPct {
            parts.append("5h \(h5)%")
        }
        if let wk = geminiWeeklyPct {
            parts.append("\(L("overlay.quota.weekShort")) \(wk)%")
        }
        if parts.isEmpty {
            return L("overlay.quota.geminiNoData")
        }
        return "Gemini  " + parts.joined(separator: "  ·  ")
    }

    /// 取两项剩余百分比中的较小值用于指示灯健康度着色
    var minRemainingPct: Int? {
        switch (gemini5hPct, geminiWeeklyPct) {
        case let (a?, b?):
            return min(a, b)
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }
}

/// 异步调用已安装 usage-monitor 插件的只读 cli-usage.mjs，零配额消耗获取 Gemini 剩余额度
final class UsageQuotaLoader {
    /// usage-monitor 只读 CLI 脚本路径
    static var scriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .appendingPathComponent("config")
            .appendingPathComponent("plugins")
            .appendingPathComponent("usage-monitor")
            .appendingPathComponent("sidecars")
            .appendingPathComponent("panel")
            .appendingPathComponent("cli-usage.mjs")
    }

    /// 检查当前环境是否已安装 usage-monitor 只读 CLI
    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: scriptURL.path)
    }

    /// 在后台队列异步抓取配额 JSON 并回到主线程回调（带 10 秒超时保护）
    /// - Parameters:
    ///   - nodeBin: 稳定 Node 可执行路径
    ///   - completion: 主线程回调，失败或超时返回 nil
    static func fetch(nodeBin: String, completion: @escaping (UsageQuotaSnapshot?) -> Void) {
        let script = scriptURL
        guard FileManager.default.fileExists(atPath: script.path) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodeBin)
            proc.arguments = [script.path, "quota", "--json"]
            let stdoutPipe = Pipe()
            proc.standardOutput = stdoutPipe
            proc.standardError = FileHandle.nullDevice

            let timeoutWork = DispatchWorkItem {
                if proc.isRunning {
                    proc.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10.0, execute: timeoutWork)
            defer { timeoutWork.cancel() }

            do {
                try proc.run()
                // 先读空 stdout 管道再 waitUntilExit，避免输出超出管道缓冲区引发死锁
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0, !data.isEmpty else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let snapshot = parseSnapshot(from: data)
                DispatchQueue.main.async { completion(snapshot) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    /// 解析 cli-usage.mjs quota --json 返回的 Gemini 与 Claude 配额池数据
    /// - Parameter data: 命令标准输出 JSON 字节流
    /// - Returns: 解析成功返回快照，两个池均缺失时返回 nil
    private static func parseSnapshot(from data: Data) -> UsageQuotaSnapshot? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let quotas = root["quotas"] as? [String: Any],
              let pools = quotas["pools"] as? [[String: Any]] else {
            return nil
        }

        let isStale = (quotas["isStale"] as? Bool) ?? false
        let geminiPool = pools.first(where: { pool in
            let family = (pool["family"] as? String ?? "").lowercased()
            let key = (pool["poolKey"] as? String ?? "").lowercased()
            return family == "gemini" || key == "gemini"
        })
        let claudePool = pools.first(where: { pool in
            let family = (pool["family"] as? String ?? "").lowercased()
            let key = (pool["poolKey"] as? String ?? "").lowercased()
            return family.contains("claude") || key.contains("claude")
        })
        guard geminiPool != nil || claudePool != nil else {
            return nil
        }

        return UsageQuotaSnapshot(
            gemini5hPct: parseRoundedInt(geminiPool?["remaining5hPct"]),
            geminiWeeklyPct: parseRoundedInt(geminiPool?["remainingWeeklyPct"]),
            geminiReset5hAt: parseTimestampMs(geminiPool?["reset5hMs"]),
            geminiResetWeeklyAt: parseTimestampMs(geminiPool?["resetWeeklyMs"]),
            claude5hPct: parseRoundedInt(claudePool?["remaining5hPct"]),
            claudeWeeklyPct: parseRoundedInt(claudePool?["remainingWeeklyPct"]),
            claudeReset5hAt: parseTimestampMs(claudePool?["reset5hMs"]),
            claudeResetWeeklyAt: parseTimestampMs(claudePool?["resetWeeklyMs"]),
            updatedAt: Date(),
            isStale: isStale
        )
    }

    /// 安全将 JSON 毫秒时间戳转换为 Date
    /// - Parameter value: JSON 字段原始值
    /// - Returns: 有效正数时间戳对应的 Date，否则返回 nil
    private static func parseTimestampMs(_ value: Any?) -> Date? {
        let ms: Double?
        if let num = value as? Double {
            ms = num
        } else if let num = value as? Int {
            ms = Double(num)
        } else if let num = value as? NSNumber {
            ms = num.doubleValue
        } else {
            ms = nil
        }
        guard let validMs = ms, validMs.isFinite, validMs > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: validMs / 1000.0)
    }

    /// 安全将 JSON 数值（Int / Double / NSNumber）四舍五入转换为 Int
    /// - Parameter value: JSON 字段原始值
    /// - Returns: 整数百分比或 nil
    private static func parseRoundedInt(_ value: Any?) -> Int? {
        if let num = value as? Double {
            return Int(num.rounded())
        }
        if let num = value as? Int {
            return num
        }
        if let num = value as? NSNumber {
            return Int(num.doubleValue.rounded())
        }
        return nil
    }
}
