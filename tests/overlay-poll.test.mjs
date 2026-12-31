import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import test from 'node:test';

test('悬浮窗轮询只响应文件变化、存活变化和异常重试', { skip: process.platform !== 'darwin' },
  /** 在独立临时路径上运行生产快照实现，不接触用户的会话目录。 */
  () => {
    const source = fs.readFileSync(new URL('../overlay/src/Core/OverlayPollSnapshot.swift', import.meta.url), 'utf8');
    const program = `
let fm = FileManager.default
let file = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let missing = OverlayPollSnapshot()
missing.watchFile(file.path)
missing.watchPresence(file.path)
precondition(!missing.needsRefresh())
try Data("aa".utf8).write(to: file)
precondition(missing.watchFile(file.path) == nil && missing.needsRefresh())

let replaced = OverlayPollSnapshot()
let fixed = Date(timeIntervalSince1970: 1700000000)
try fm.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
replaced.watchFile(file.path)
precondition(!replaced.needsRefresh())
try Data("bb".utf8).write(to: file, options: .atomic)
try fm.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
precondition(replaced.needsRefresh())

let content = OverlayPollSnapshot()
let database = OverlayPollSnapshot()
content.watchFile(file.path)
database.watchPresence(file.path)
let handle = try FileHandle(forWritingTo: file)
try handle.write(contentsOf: Data("ccc".utf8))
try handle.close()
precondition(content.needsRefresh() && !database.needsRefresh())
try fm.moveItem(at: file, to: file.appendingPathExtension("moved"))
database.watchPresence(file.path)
precondition(database.needsRefresh())
let failed = OverlayPollSnapshot()
failed.retry = true
precondition(failed.needsRefresh())
`;
    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: source + '\n' + program, encoding: 'utf8', timeout: 60000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);

test('浮标轮询在空闲期退避，可见、通知缺失或到期时及时探测', { skip: process.platform !== 'darwin' },
  /** 手动触发生产定时器，用探测次数验证退避和唤醒条件。 */
  () => {
    const source = fs.readFileSync(new URL('../overlay/src/Controller/OverlayController+OptimizeAnchor.swift', import.meta.url), 'utf8');
    const interval = source.match(/    private static func anchorRescanInterval\([\s\S]*?\n    \}/)?.[0];
    const timer = source.match(/    private func ensureOptimizeAnchorTimerRunning\([\s\S]*?\n    \}/)?.[0];
    assert.ok(interval && timer);
    const program = `
import Foundation
let kAXValueChangedNotification = "AXValueChanged"
enum AnchorObserverRegistry {
    static var boundNotifications = [kAXValueChangedNotification]
    static var isAntigravity = true
}
struct Panel { var isVisible = false }
final class Probe {
    var optimizeAnchorTimer: Timer?, optimizeAnchorDebounceTimer: Timer?
    var optimizeAnchorObserver: Int? = 1, cachedAnchorInputElement: Int? = 1
    var anchorConsecutiveMissCount = 0, calls = 0
    var optimizeAnchorPanel: Panel? = Panel()
    var lastAnchorFullScanTime = Date()
    var lastAnchorProbeUptime = ProcessInfo.processInfo.systemUptime
    /// 统计定时器真正发起的探测，不连接系统辅助功能。
    func syncOptimizeAnchorVisibility(forceRescan: Bool, animated: Bool) { calls += 1 }
${interval}
${timer}
    /// 无需真实等待，调整观察时钟覆盖不同状态。
    func verify() {
        ensureOptimizeAnchorTimerRunning()
        let timer = optimizeAnchorTimer!
        timer.fire()
        precondition(calls == 0)
        optimizeAnchorPanel?.isVisible = true
        timer.fire()
        precondition(calls == 1)
        optimizeAnchorPanel?.isVisible = false
        AnchorObserverRegistry.boundNotifications = []
        timer.fire()
        precondition(calls == 2)
        AnchorObserverRegistry.boundNotifications = [kAXValueChangedNotification]
        lastAnchorProbeUptime -= 2
        timer.fire()
        precondition(calls == 3)
        cachedAnchorInputElement = nil
        anchorConsecutiveMissCount = 3
        lastAnchorFullScanTime = Date(timeIntervalSinceNow: -2)
        AnchorObserverRegistry.isAntigravity = false
        timer.fire()
        precondition(calls == 3)
        AnchorObserverRegistry.isAntigravity = true
        timer.fire()
        precondition(calls == 4)
        timer.invalidate()
    }
}
Probe().verify()
`;
    const result = spawnSync('/usr/bin/swift', ['-'], { input: program, encoding: 'utf8', timeout: 60000 });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);

test('配额快照按更新时间选取，兼容旧字段并在异常时回退', { skip: process.platform !== 'darwin' },
  /** 在隔离目录验证生产读取逻辑，不启动外部用量服务。 */
  () => {
    const source = fs.readFileSync(new URL('../overlay/src/Core/UsageQuotaLoader.swift', import.meta.url), 'utf8');
    const program = `
import Foundation
/// 测试仅验证数据读取，无需加载界面词条。
func L(_ key: String, _ params: [String: String] = [:]) -> String { key }
let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let env = ["ANTIGRAVITY_GEMINI_DIR": base.path]
let now = Date(timeIntervalSince1970: 100000)
/// 写入一个宿主的独立配额文件，返回测试文件位置。
func fixture(_ client: String, _ stamp: Int, _ value: Double) throws -> URL {
    let dir = base.appendingPathComponent(client + "/sidecar_data/usage-monitor/panel/data")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("cli-status-snapshot.json")
    let pools: [[String: Any]] = [
        ["family": "gemini", "remainingPct": value, "remainingWeeklyPct": -1, "resetTime": "2026-12-31T00:00:00.123Z"],
        ["poolKey": "claude", "remainingPct": 105, "weeklyRemainingPct": 65, "resetWeekly": "2027-01-01T00:00:00Z"],
    ]
    let root: [String: Any] = ["updatedAtMs": stamp, "quotas": ["pools": pools]]
    try JSONSerialization.data(withJSONObject: root).write(to: url)
    return url
}
precondition(UsageQuotaLoader.cachedQuota(environment: env) == nil)
let old = try fixture("antigravity", 1000, 10)
let recent = try fixture("antigravity-cli", 100000000, 74.6)
let quota = UsageQuotaLoader.cachedQuota(environment: env, now: now)!
precondition(!quota.isStale && quota.gemini5hPct == 75 && quota.geminiWeeklyPct == 0)
precondition(quota.claude5hPct == 100 && quota.claudeWeeklyPct == 65)
precondition(quota.geminiReset5hAt != nil && quota.claudeResetWeeklyAt != nil)
let explicit = ["USAGE_MONITOR_DATA_DIR": old.deletingLastPathComponent().path]
precondition(UsageQuotaLoader.cachedQuota(environment: explicit, now: now)?.isStale == true)
try Data("{}".utf8).write(to: recent)
precondition(UsageQuotaLoader.cachedQuota(environment: env) == nil)
try Data(repeating: 32, count: 262145).write(to: recent)
precondition(UsageQuotaLoader.cachedQuota(environment: env) == nil)
`;
    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: source + '\n' + program, encoding: 'utf8', timeout: 60000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);

test('竖向面板五档缩放均容纳三条建议，生成前后不反复改变窗口高度', { skip: process.platform !== 'darwin' },
  /** 运行实际高度计算，独立按视图约束相加，覆盖分区、来源栏与配额栏组合。 */
  () => {
    const controller = fs.readFileSync(new URL('../overlay/src/Controller/OverlayController.swift', import.meta.url), 'utf8');
    const theme = fs.readFileSync(new URL('../overlay/src/Core/ThemeAndStatus.swift', import.meta.url), 'utf8');
    const scale = theme.match(/enum OverlayScale \{[\s\S]*?\n\}/)?.[0];
    const metrics = controller.match(/    var verticalBodyTopInset:[\s\S]*?var verticalPanelHeight:[\s\S]*?\n    \}/)?.[0];
    assert.ok(scale && metrics);
    const program = `
import Cocoa
${scale}
enum UsageQuotaLoader { static var isAvailable = false }
enum SuggestionCardView { static var fixedHeight: CGFloat { OverlayScale.s(72) } }
struct Panel {
    let overlayShowSectionHeaders: Bool
    let shouldShowClientTabBar: Bool
    let verticalTitleAreaHeight: CGFloat
    var usageFooterHeight: CGFloat { OverlayScale.s(overlayShowSectionHeaders ? 66 : 48) }
${metrics}
}
for scale in [0.8, 0.9, 1.0, 1.1, 1.2] {
    OverlayScale.current = CGFloat(scale)
    for mask in 0..<8 {
        let headers = mask & 1 != 0, tabs = mask & 2 != 0
        UsageQuotaLoader.isAvailable = mask & 4 != 0
        for rows in [1, 3, 5] {
            let s = OverlayScale.s
            let title = CGFloat(rows) * s(20, CGFloat(scale)) + CGFloat(rows - 1) * s(2, CGFloat(scale))
            let panel = Panel(overlayShowSectionHeaders: headers, shouldShowClientTabBar: tabs,
                              verticalTitleAreaHeight: title + 2 * OverlayScale.s(6) + 1)
            var height: CGFloat = 3 + panel.verticalTitleAreaHeight
            var parts: [CGFloat] = [12,24,8,8,72,3,3,72,3,3,72,9]
            if headers { parts += [14,4,14,4] }
            if tabs { parts += [24,8] }
            if UsageQuotaLoader.isAvailable { parts.append(headers ? 66 : 48) }
            for part in parts { height += OverlayScale.s(part) }
            precondition(panel.verticalPanelHeight >= height)
            precondition(panel.verticalPanelHeight == ceil(panel.verticalPanelHeight))
        }
    }
}
`;
    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: program, encoding: 'utf8', timeout: 60000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);
