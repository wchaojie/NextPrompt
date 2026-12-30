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
