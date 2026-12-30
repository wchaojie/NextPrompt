/** 在无辅助功能授权的测试环境，以模拟节点运行实际 Swift 查找函数，限制调用次数以捕获死循环。 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import test from 'node:test';

test('输入框查找在容器边界、父节点自引用和取消时有界退出', { skip: process.platform !== 'darwin' },
  /** 替换系统 AX 读操作，保留生产代码的遍历、退出与结果处理。 */
  () => {
    const source = fs.readFileSync(new URL('../overlay/src/Core/InputInjector.swift', import.meta.url), 'utf8');
    const lookup = source.match(/    static func findFocusedGenericTextInput\([\s\S]*?\n    \}/)?.[0];
    assert.ok(lookup);
    const program = `
import Foundation
typealias AXUIElement = Int
let kAXFocusedUIElementAttribute = "focus", kAXParentAttribute = "parent", kAXRoleAttribute = "role"
enum GenericInputStatus { case allowed, excluded, notTextInput }
struct GenericInputLookup {
    let element: Int?
    let status: GenericInputStatus
    let isRichTextContainer: Bool
    let isSingleLine: Bool
}
enum Probe {
    static var roles = [String]()
    static var visits = 0
    /// 测试环境默认已取得系统授权。
    static func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    /// 返回模拟应用节点。
    static func makeAppElement(pid: pid_t, enableManualAccessibility: Bool) -> Int { -1 }
    /// 到达末尾后让父节点指向自身，模拟错误的辅助功能树。
    static func axElementAttribute(_ node: Int, _ key: String) -> Int? { min(node + 1, roles.count - 1) }
    /// 读取节点角色。
    static func axStringAttribute(_ node: Int, _ key: String) -> String { roles[node] }
    /// 统计探测次数，超过焦点加四层父节点时立即报错。
    static func assessGenericTextInput(_ node: Int, bundleId: String?) -> GenericInputLookup {
        visits += 1
        precondition(visits <= 5)
        let status: GenericInputStatus = roles[node] == "input" ? .allowed : roles[node] == "secure" ? .excluded : .notTextInput
        return GenericInputLookup(element: node, status: status, isRichTextContainer: false, isSingleLine: false)
    }
${lookup}
    /// 验证访问上界与命中结果，禁止越过边界查找输入框。
    static func check(_ nodes: [String], _ status: GenericInputStatus, _ count: Int) {
        roles = nodes
        visits = 0
        let result = findFocusedGenericTextInput(pid: 1)
        precondition(result.status == status && visits == count)
        precondition(result.element == (status == .allowed ? count - 1 : nil))
    }
}
for boundary in ["AXWindow", "AXApplication", "AXScrollArea", "AXWebArea"] {
    Probe.check([boundary, "input"], .notTextInput, 1)
}
Probe.check(["child", "secure", "input"], .excluded, 2)
Probe.check(["child"], .notTextInput, 5)
Probe.check(["child", "child", "child", "child", "input"], .allowed, 5)
Probe.check(["child", "child", "child", "child", "child", "input"], .notTextInput, 5)
Probe.visits = 0
// 模拟焦点切换后取消探测。
let cancelled = Probe.findFocusedGenericTextInput(pid: 1, shouldCancel: { true })
precondition(cancelled.status == .notTextInput && Probe.visits == 0)
`;
    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: program, encoding: 'utf8', timeout: 30000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);
