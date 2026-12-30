/** 模拟 Chromium/Lexical 退格后外层 AXValue 滞后场景，直接编译运行 InputInjector.swift 中的真实文本判空与读取函数。 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import test from 'node:test';

/**
 * 从 InputInjector.swift 提取指定声明起始行到首个对应缩进闭合花括号的完整源码片段。
 * @param {string} source Swift 源码全文
 * @param {RegExp} startPattern 函数或属性起始匹配正则
 * @returns {string} 提取出的 Swift 代码块
 */
function extractSwiftBlock(source, startPattern) {
  const match = startPattern.exec(source);
  assert.ok(match, `未在 InputInjector.swift 中找到匹配片段: ${startPattern}`);
  const startIdx = match.index;
  const openBraceIdx = source.indexOf('{', startIdx);
  assert.notEqual(openBraceIdx, -1, `未找到起始花括号: ${startPattern}`);
  let depth = 0;
  for (let i = openBraceIdx; i < source.length; i += 1) {
    const ch = source[i];
    if (ch === '{') depth += 1;
    else if (ch === '}') {
      depth -= 1;
      if (depth === 0) {
        return source.slice(startIdx, i + 1);
      }
    }
  }
  assert.fail(`花括号未闭合: ${startPattern}`);
}

/**
 * 按行正则提取匹配到的全部静态常量/函数片段（忽略不存在的可选辅助函数）。
 * @param {string} source Swift 源码全文
 * @returns {string} 拼接后的生产代码片段
 */
function extractPromptTextSnippets(source) {
  const required = [
    /    private static func findLastNonEmptyStaticText\(/,
    /    private static func trimmingInvisibleAndWhitespace\(/,
    /    static func hasPromptText\(/,
    /    private static func readElementText\(/,
  ];
  const optional = [
    /    private static let structuredTextChildRoles:/,
    /    private static let richInlineContentRoles:/,
    /    private static let richInlineClassTokens:/,
    /    private static func hasStructuredTextChildren\(/,
    /    private static func hasStructuredSubtreeContent\(/,
    /    private static func collectStructuredText\(/,
  ];

  const blocks = [];
  for (const pattern of optional) {
    if (pattern.test(source)) {
      const m = pattern.exec(source);
      const lineEnd = source.indexOf('\n', m.index);
      const line = source.slice(m.index, lineEnd === -1 ? source.length : lineEnd);
      if (line.includes('{') && !line.includes('}')) {
        blocks.push(extractSwiftBlock(source, pattern));
      } else if (line.includes('= [')) {
        const assignIdx = source.indexOf('= [', m.index);
        const closeBracket = source.indexOf(']', assignIdx);
        blocks.push(source.slice(m.index, closeBracket + 1));
      } else {
        blocks.push(line);
      }
    }
  }
  for (const pattern of required) {
    blocks.push(extractSwiftBlock(source, pattern));
  }
  return blocks.join('\n\n');
}

test(
  'Chromium 退格后外层 AXValue 滞留旧值时，hasPromptText 与 readElementText 必须以实时子树为准',
  { skip: process.platform !== 'darwin' },
  /** 在模拟 AX 树上验证退格删空、退格滞后、零宽字符、富文本芯片与原生文本框等全部边界。 */
  () => {
    const source = fs.readFileSync(
      new URL('../overlay/src/Core/InputInjector.swift', import.meta.url),
      'utf8',
    );
    const snippets = extractPromptTextSnippets(source);

    const program = `
import Foundation

typealias AXUIElement = Int
let kAXRoleAttribute = "role"
let kAXValueAttribute = "value"
let kAXTitleAttribute = "title"
let kAXChildrenAttribute = "children"

struct MockNode {
    let role: String
    let value: String
    let title: String
    let classes: [String]
    let children: [Int]
}

enum Probe {
    static var nodes: [MockNode] = []

    /// 测试环境默认已取得辅助功能授权。
    static func isAccessibilityTrusted(prompt: Bool) -> Bool { true }

    /// 读取模拟节点的字符串属性。
    static func axStringAttribute(_ node: Int, _ key: String) -> String {
        guard node >= 0 && node < nodes.count else { return "" }
        let n = nodes[node]
        switch key {
        case kAXRoleAttribute: return n.role
        case kAXValueAttribute: return n.value
        case kAXTitleAttribute: return n.title
        default: return ""
        }
    }

    /// 读取模拟节点的子节点索引数组。
    static func axElementsAttribute(_ node: Int, _ key: String) -> [Int] {
        guard key == kAXChildrenAttribute, node >= 0 && node < nodes.count else { return [] }
        return nodes[node].children
    }

    /// 读取模拟节点的 DOM class 列表。
    static func axDomClassList(_ node: Int) -> [String] {
        guard node >= 0 && node < nodes.count else { return [] }
        return nodes[node].classes
    }

${snippets}

    /// 断言失败时输出清晰诊断信息并终止。
    static func expect(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("ASSERTION FAILED: \\(msg)\\n", stderr)
            exit(1)
        }
    }

    /// 运行全部回归用例。
    static func runAll() {
        // 1. 核心复现：删掉最后一个字后，外层 AXTextArea.AXValue 仍滞留 "测"，子 AXGroup 已无 AXStaticText
        nodes = [
            MockNode(role: "AXTextArea", value: "测", title: "", classes: [], children: [1]),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: []),
        ]
        expect(hasPromptText(in: 0) == false, "外层 AXValue 滞留但子 AXGroup 已空时应判为空")
        expect(readElementText(0) == "", "外层 AXValue 滞留但子 AXGroup 已空时读取文本应为空串")

        // 2. 退格中间态滞后：外层 AXValue 仍滞留 "测试输"，子 AXStaticText 已实时更新为 "测"
        nodes = [
            MockNode(role: "AXTextArea", value: "测试输", title: "", classes: [], children: [1]),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: [2]),
            MockNode(role: "AXStaticText", value: "测", title: "", classes: [], children: []),
        ]
        expect(hasPromptText(in: 0) == true, "子 AXStaticText 仍有字时应判为非空")
        expect(readElementText(0) == "测", "应返回实时子 AXStaticText 文本而非过期 AXValue，实际=\\(readElementText(0))")

        // 3. IME 取消/零宽字符残留：外层 AXValue 滞留 "d\\u{200B}"，子节点仅剩零宽字符
        nodes = [
            MockNode(role: "AXTextArea", value: "d\\u{200B}", title: "", classes: [], children: [1]),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: [2]),
            MockNode(role: "AXStaticText", value: "\\u{200B} ", title: "", classes: [], children: []),
        ]
        expect(hasPromptText(in: 0) == false, "子节点仅含零宽与空白时应判为空")

        // 4. 多段落与行内多片段聚合：保留段落换行、同一段落内联片段不拆行
        nodes = [
            MockNode(role: "AXTextArea", value: "过期旧值", title: "", classes: [], children: [1, 3]),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: [2]),
            MockNode(role: "AXStaticText", value: "第一行", title: "", classes: [], children: []),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: [4, 5]),
            MockNode(role: "AXStaticText", value: "第二", title: "", classes: [], children: []),
            MockNode(role: "AXStaticText", value: "行", title: "", classes: [], children: []),
        ]
        expect(readElementText(0) == "第一行\\n第二行", "多段落聚合应保留段落换行且行内拼接，实际=\\(readElementText(0).debugDescription)")

        // 5. 仅含富文本芯片节点（如无文字的图标/胶囊按钮），不应被误判为空
        nodes = [
            MockNode(role: "AXTextArea", value: "", title: "", classes: [], children: [1]),
            MockNode(role: "AXGroup", value: "", title: "", classes: [], children: [2]),
            MockNode(role: "AXButton", value: "", title: "", classes: ["mention-chip"], children: []),
        ]
        expect(hasPromptText(in: 0) == true, "包含富文本芯片节点时应判为非空")

        // 6. 原生文本框/普通 <textarea>（无结构内容子节点，或仅有滚动条）：回退使用外层 AXValue
        nodes = [
            MockNode(role: "AXTextArea", value: "native text", title: "", classes: [], children: [1]),
            MockNode(role: "AXScrollBar", value: "", title: "", classes: [], children: []),
        ]
        expect(hasPromptText(in: 0) == true, "原生文本框应读取外层 AXValue")
        expect(readElementText(0) == "native text", "原生文本框应返回外层 AXValue")

        // 7. 初始从未输入过的空框（无子节点且 AXValue 为空）
        nodes = [
            MockNode(role: "AXTextArea", value: "", title: "", classes: [], children: []),
        ]
        expect(hasPromptText(in: 0) == false, "初始空框应判为空")
        expect(readElementText(0) == "", "初始空框读取应为空串")

        // 8. 列表结构与前置文本混排：保持顺序与换行
        nodes = [
            MockNode(role: "AXTextArea", value: "旧列表值", title: "", classes: [], children: [1, 2]),
            MockNode(role: "AXStaticText", value: "标题", title: "", classes: [], children: []),
            MockNode(role: "AXList", value: "", title: "", classes: [], children: [3, 5]),
            MockNode(role: "AXListItem", value: "", title: "", classes: [], children: [4]),
            MockNode(role: "AXStaticText", value: "条目一", title: "", classes: [], children: []),
            MockNode(role: "AXListItem", value: "", title: "", classes: [], children: [6]),
            MockNode(role: "AXStaticText", value: "条目二", title: "", classes: [], children: []),
        ]
        expect(readElementText(0) == "标题\\n条目一\\n条目二", "列表混排聚合顺序应正确，实际=\\(readElementText(0).debugDescription)")

        // 9. 空段落容器自带 Tailwind 复合类（如 [&_.mention]:text-blue）或空换行值，不应误判非空
        nodes = [
            MockNode(role: "AXTextArea", value: "滞留旧值", title: "", classes: [], children: [1]),
            MockNode(role: "AXGroup", value: "\\n", title: "", classes: ["[&_.mention]:text-blue", "mention-paragraph"], children: []),
        ]
        expect(hasPromptText(in: 0) == false, "空段落容器自身 class 不应被误判为芯片内容")
        expect(readElementText(0) == "", "空段落容器即使带换行值也不应返回非空内容")
    }
}

Probe.runAll()
`;

    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: program,
      encoding: 'utf8',
      timeout: 30000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);
