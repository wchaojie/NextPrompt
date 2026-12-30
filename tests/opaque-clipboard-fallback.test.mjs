/** 校验无 AX 自绘应用（如微信桌面端）快捷键无损剪贴板降级白名单、来源属性及禁止自动发送约束。 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import test from 'node:test';

/**
 * 从 Swift 源码中按起始正则提取匹配的完整花括号代码块。
 * @param {string} source Swift 源码文本
 * @param {RegExp} startPattern 声明起始正则
 * @returns {string} 提取出的完整代码块
 */
function extractSwiftBlock(source, startPattern) {
  const match = startPattern.exec(source);
  assert.ok(match, `未找到匹配声明: ${startPattern}`);
  const openIdx = source.indexOf('{', match.index);
  assert.notEqual(openIdx, -1, `未找到起始花括号: ${startPattern}`);
  let depth = 0;
  for (let i = openIdx; i < source.length; i += 1) {
    if (source[i] === '{') depth += 1;
    else if (source[i] === '}') {
      depth -= 1;
      if (depth === 0) return source.slice(match.index, i + 1);
    }
  }
  assert.fail(`花括号未闭合: ${startPattern}`);
}

/**
 * 从 Swift 源码中提取集合常量数组字面量定义。
 * @param {string} source Swift 源码文本
 * @param {RegExp} startPattern 常量声明起始正则
 * @returns {string} 完整集合声明语句
 */
function extractSwiftArrayConst(source, startPattern) {
  const match = startPattern.exec(source);
  assert.ok(match, `未找到常量声明: ${startPattern}`);
  const assignIdx = source.indexOf('= [', match.index);
  assert.notEqual(assignIdx, -1, `未找到数组赋值: ${startPattern}`);
  const closeIdx = source.indexOf(']', assignIdx);
  assert.notEqual(closeIdx, -1, `未找到数组闭合括号: ${startPattern}`);
  return source.slice(match.index, closeIdx + 1);
}

test(
  '微信桌面端命中无 AX 剪贴板降级白名单，全量模式放开发送而选区与其他第三方应用禁止自动发送',
  { skip: process.platform !== 'darwin' },
  /** 直接编译执行 InputInjector.swift 中的真实白名单判定与来源枚举。 */
  () => {
    const injectorSrc = fs.readFileSync(
      new URL('../overlay/src/Core/InputInjector.swift', import.meta.url),
      'utf8',
    );
    const modelsSrc = fs.readFileSync(
      new URL('../overlay/src/Core/Models.swift', import.meta.url),
      'utf8',
    );

    const readSourceEnum = extractSwiftBlock(injectorSrc, /    enum PromptReadSource: Equatable \{/);
    const excludedLaunchers = extractSwiftArrayConst(injectorSrc, /    private static let excludedLauncherBundleIds:/);
    const opaqueAllowList = extractSwiftArrayConst(injectorSrc, /    private static let opaqueClipboardFallbackBundleIds:/);
    const supportsFn = extractSwiftBlock(injectorSrc, /    static func supportsOpaqueClipboardFallback\(/);
    const isCliMatch = modelsSrc.match(/    var isCliTerminalTarget: Bool \{[\s\S]*?\n    \}/);
    assert.ok(isCliMatch, '未在 Models.swift 找到 isCliTerminalTarget 定义');
    const allowAutoSendMatch = modelsSrc.match(/    var allowAutoSend: Bool \{[\s\S]*?\n    \}/);
    assert.ok(allowAutoSendMatch, '未在 Models.swift 找到 allowAutoSend 定义');

    const program = `
import Foundation

enum ClientFilterTab { case app, cli, ide }

enum Probe {
${readSourceEnum}
${excludedLaunchers}
${opaqueAllowList}
${supportsFn}
}

struct MockOptimizeState {
    var isSelectionOptimize: Bool
    var isAntigravityTarget: Bool
    var targetClient: ClientFilterTab
    var readSource: Probe.PromptReadSource
${isCliMatch[0]}
${allowAutoSendMatch[0]}
}

/// 断言失败时输出诊断信息并退出。
func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("ASSERTION FAILED: \\(msg)\\n", stderr)
        exit(1)
    }
}

// 1. 微信 Bundle ID（大小写与首尾空格）均应命中白名单
expect(Probe.supportsOpaqueClipboardFallback(bundleId: "com.tencent.xinWeChat"), "标准微信 Bundle ID 应命中")
expect(Probe.supportsOpaqueClipboardFallback(bundleId: "  COM.TENCENT.XINWECHAT  "), "大小写/空白归一化后应命中")

// 2. 任意普通应用、启动器、空串与 nil 绝不应命中白名单
for bid in [nil, "", "   ", "com.apple.finder", "com.google.Chrome", "com.apple.spotlight", "com.raycast.macos", "com.tencent.flue.WeChatAppEx"] {
    expect(!Probe.supportsOpaqueClipboardFallback(bundleId: bid), "非白名单应用不应命中: \\(String(describing: bid))")
}

// 3. .opaqueInputBox 属于全量降级模式（非选区），仅微信全量模式放开发送，选区与其他第三方通用框继续禁止自动发送
expect(!Probe.PromptReadSource.opaqueInputBox.isSelection, ".opaqueInputBox 不应判定为局部选区")
expect(Probe.PromptReadSource.selectedText.isSelection, ".selectedText 应判定为局部选区")

let wechatFull = MockOptimizeState(
    isSelectionOptimize: false,
    isAntigravityTarget: false,
    targetClient: .app,
    readSource: .opaqueInputBox
)
expect(wechatFull.allowAutoSend, "微信全量降级模式应允许自动回车发送")

let wechatFullOnCliTab = MockOptimizeState(
    isSelectionOptimize: false,
    isAntigravityTarget: false,
    targetClient: .cli,
    readSource: .opaqueInputBox
)
expect(wechatFullOnCliTab.allowAutoSend, "微信全量降级模式在 CLI 页签下也应允许自动回车发送")

let genericThirdPartyOnCliTab = MockOptimizeState(
    isSelectionOptimize: false,
    isAntigravityTarget: false,
    targetClient: .cli,
    readSource: .genericInputBox
)
expect(!genericThirdPartyOnCliTab.allowAutoSend, "即使悬浮窗停留在 CLI 页签，其他第三方通用输入框也必须禁止自动发送回车")

let tmuxFull = MockOptimizeState(
    isSelectionOptimize: false,
    isAntigravityTarget: false,
    targetClient: .cli,
    readSource: .tmuxInput
)
expect(tmuxFull.allowAutoSend, "真实 CLI tmux 通道仍应允许自动发送")

let wechatSel = MockOptimizeState(
    isSelectionOptimize: true,
    isAntigravityTarget: false,
    targetClient: .app,
    readSource: .selectedText
)
expect(!wechatSel.allowAutoSend, "微信局部选区模式必须禁止自动发送回车")
`;

    const result = spawnSync('/usr/bin/swift', ['-'], {
      input: program,
      encoding: 'utf8',
      timeout: 30000,
    });
    assert.equal(result.status, 0, result.error?.message || result.stderr);
  },
);

test('silentReadOpaqueAppInput 全部退出分支均无损还原剪贴板且限制前台进程', () => {
  const injectorSrc = fs.readFileSync(
    new URL('../overlay/src/Core/InputInjector.swift', import.meta.url),
    'utf8',
  );
  const fnBody = extractSwiftBlock(injectorSrc, /    private static func silentReadOpaqueAppInput\(/);

  // 备份仅做一次，且选区命中、中途切走前台（3 处守卫）与全文读取结束全部退出路径都必须执行 restorePasteboardItems
  assert.equal((fnBody.match(/snapshotPasteboardItems\(pb\)/g) ?? []).length, 1);
  assert.equal((fnBody.match(/restorePasteboardItems\(backup, to: pb\)/g) ?? []).length, 5);
  assert.ok(fnBody.includes('frontmostApplication?.processIdentifier == pid'));
});
