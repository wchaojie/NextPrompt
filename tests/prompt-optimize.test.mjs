/**
 * 提示词优化引擎单元测试：覆盖配置校验、多行与路径安全清洗、轻量上下文、模型回退、用量账本及 CLI 子命令。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Readable, Writable } from 'node:stream';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_CONFIG,
  DEFAULT_OVERLAY_SHORTCUTS,
  loadConfig,
  saveConfigPatch,
  validateConfig,
} from '../src/config.mjs';
import { buildOptimizeContext } from '../src/transcript.mjs';
import {
  OPTIMIZE_MAX_DRAFT_CHARS,
  OPTIMIZE_MAX_PROMPT_CHARS,
  OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS,
  predictPromptOptimizations,
  sanitizeOptimizedPrompts,
  sanitizeSelectionContext,
} from '../src/predictor.mjs';
import { runCli, runOptimizeCommand } from '../src/cli.mjs';
import { usageReport } from '../src/usage-ledger.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');

/**
 * 创建测试用临时目录并在测试结束时自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @returns {string} 临时目录绝对路径
 */
function createTempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'next-prompt-opt-test-'));
  t.after(
    /** 清理临时测试目录 */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

/**
 * 创建内存可写流，用于捕获 CLI 标准输出或标准错误。
 * @returns {{ stream: Writable, read: () => string }} 内存写入流与读取器
 */
function createMemoryWriter() {
  const chunks = [];
  const stream = new Writable({
    /**
     * 收集写入字节块。
     * @param {Buffer | string} chunk 数据块
     * @param {BufferEncoding} _encoding 编码
     * @param {(error?: Error | null) => void} cb 完成回调
     */
    write(chunk, _encoding, cb) {
      chunks.push(typeof chunk === 'string' ? chunk : chunk.toString('utf8'));
      cb();
    },
  });
  return {
    stream,
    /**
     * 返回当前累计输出的完整字符串。
     * @returns {string} 累计输出文本
     */
    read: () => chunks.join(''),
  };
}

/**
 * 从字符串构造可读流（模拟非 TTY 标准输入）。
 * @param {string} text 输入内容
 * @returns {Readable} 可读流对象
 */
function createMemoryReader(text) {
  return Readable.from([text]);
}

test('提示词优化配置项与 optimizePrompt 快捷键校验、持久化与冲突拦截', (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'data');

  assert.equal(DEFAULT_CONFIG.optimizeWithContext, true);
  assert.equal(DEFAULT_CONFIG.optimizeModel, '');
  assert.equal(DEFAULT_CONFIG.overlayOptimizeAnchorEnabled, true);
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.optimizePrompt, 'rcmd+rcmd');
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.toggleOptimizePrompt, 'rcmd+o');
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.toggleSettings, 'rcmd+comma');

  const initial = loadConfig(dataDir, { detectClients: false });
  assert.equal(initial.optimizeWithContext, true);
  assert.equal(initial.optimizeModel, '');
  assert.equal(initial.overlayOptimizeAnchorEnabled, true);
  assert.equal(initial.overlayShortcuts.optimizePrompt, 'rcmd+rcmd');
  assert.equal(initial.overlayShortcuts.toggleOptimizePrompt, 'rcmd+o');
  assert.equal(initial.overlayShortcuts.toggleSettings, 'rcmd+comma');

  // 支持配置其他双击单修饰键，且不与 fillSuggestion(rcmd) 冲突
  const doubleOpt = saveConfigPatch(
    dataDir,
    { overlayShortcuts: { optimizePrompt: 'RCMD+RCMD' } },
    { detectClients: false },
  );
  assert.equal(doubleOpt.overlayShortcuts.optimizePrompt, 'rcmd+rcmd');

  // 非法双击（modifiersOnly 项或混合左右修饰键）应被拦截
  assert.throws(
    () => validateConfig({ overlayShortcuts: { fillSuggestion: 'rcmd+rcmd' } }),
    /fillSuggestion|shortcut|快捷键/i,
  );
  assert.throws(
    () => validateConfig({ overlayShortcuts: { optimizePrompt: 'lcmd+rcmd' } }),
    /optimizePrompt|shortcut|快捷键|Command/i,
  );

  const updated = saveConfigPatch(
    dataDir,
    {
      optimizeWithContext: false,
      optimizeModel: 'gemini-helium-medium',
      overlayOptimizeAnchorEnabled: false,
      overlayShortcuts: { optimizePrompt: 'ctrl+opt+e' },
    },
    { detectClients: false },
  );
  assert.equal(updated.optimizeWithContext, false);
  assert.equal(updated.optimizeModel, 'gemini-helium-medium');
  assert.equal(updated.overlayOptimizeAnchorEnabled, false);
  assert.equal(updated.overlayShortcuts.optimizePrompt, 'ctrl+opt+e');

  // 允许将 optimizeModel 重置为空串表示跟随预测模型，且允许置空快捷键禁用
  const reset = saveConfigPatch(
    dataDir,
    {
      optimizeModel: '',
      overlayShortcuts: { optimizePrompt: '' },
    },
    { detectClients: false },
  );
  assert.equal(reset.optimizeModel, '');
  assert.equal(reset.overlayShortcuts.optimizePrompt, '');

  // 非法模型标识应被拒绝
  assert.throws(
    () => validateConfig({ optimizeModel: 'bad model;rm -rf' }),
    /model/i,
  );

  // optimizePrompt 与其他快捷键冲突应被拦截
  assert.throws(
    () => validateConfig({ overlayShortcuts: { optimizePrompt: 'rcmd+r' } }),
    /overlayShortcuts/,
  );
});

test('sanitizeOptimizedPrompts 保留多行结构、长文本、字面 token 与原文自带路径，并拦截新增隐私路径与真实密钥', () => {
  const sourceDraft = '/plan 帮我排查 @src/config.mjs 和 /Users/alice/app/error.log 的报错';
  const longStructured = [
    '/plan 请按以下步骤排查 @src/config.mjs 与 /Users/alice/app/error.log 的报错：',
    '',
    '',
    '1. 复现错误并定位根因；',
    '2. 补充单元测试覆盖边界；',
    `3. 详情备注：${'a'.repeat(240)}`,
  ].join('\r\n');

  const rawPayload = {
    options: [
      {
        tag: '简洁直给',
        prompt: '/plan 排查 @src/config.mjs 与 /Users/alice/app/error.log 中的报错并修复。',
        reason: '保留斜杠命令、引用与原文路径',
      },
      {
        tag: '结构清晰',
        prompt: longStructured,
        reason: '保留多行分点且不受 120 字截断限制',
      },
      {
        tag: '越界路径',
        prompt: '请同时读取 /Users/bob/private/notes.txt 进行比对。',
        reason: '模型凭空引入原文未出现的本机路径，应被丢弃',
      },
      {
        tag: '同用户越界路径',
        prompt: '请顺便读取 /Users/alice/secrets/token.env 检查环境变量。',
        reason: '同用户名下原文未出现的子路径也必须被拦截',
      },
      {
        tag: '密钥泄露',
        prompt: '使用 sk-1234567890abcdef1234567890 测试接口',
        reason: '包含真实 API Key，应被丢弃',
      },
      {
        tag: '重复项',
        prompt: '/plan 排查 @src/config.mjs 与 /Users/alice/app/error.log 中的报错并修复',
        reason: '仅末尾标点差异，应去重',
      },
      {
        tag: '严谨完善',
        prompt: `超长截断校验：${'x'.repeat(OPTIMIZE_MAX_PROMPT_CHARS + 200)}`,
        reason: '验证 2000 字符截断上限',
      },
    ],
  };

  const cleaned = sanitizeOptimizedPrompts(rawPayload, {
    maxCount: 3,
    sourceText: sourceDraft,
  });

  assert.equal(cleaned.length, 3);
  assert.deepEqual(cleaned.map((x) => x.id), ['o1', 'o2', 'o3']);
  assert.ok(cleaned[0].prompt.includes('/Users/alice/app/error.log'));
  assert.ok(cleaned[1].prompt.includes('\n\n1. 复现错误'), '应规范换行并将 3+ 空行折叠为双换行');
  assert.ok(!cleaned[1].prompt.includes('\r'), '应清除 CR 回车符');
  assert.ok(cleaned[1].prompt.length > 200, '不应再被 120 字符强行截断');
  assert.equal(cleaned[2].prompt.length, OPTIMIZE_MAX_PROMPT_CHARS);
});

test('buildOptimizeContext 滑动窗口按逆序优先保留最近轮次，超出预算自动滑出更早轮次并在无历史时安全退化', () => {
  const emptyCtx = buildOptimizeContext({ title: '', cwd: '', turns: [] });
  assert.equal(emptyCtx.hasContext, false);
  assert.deepEqual(emptyCtx.recent_turns, []);
  assert.equal(emptyCtx.windowMeta.includedTurns, 0);

  const turns = Array.from({ length: 7 }, (_, idx) => ({
    id: `t${idx + 1}`,
    messages: [
      { role: 'user', text: `第 ${idx + 1} 轮用户问题 ${'u'.repeat(600)}` },
      { role: 'assistant', text: `第 ${idx + 1} 轮助手回复 ${'a'.repeat(1200)}` },
    ],
  }));

  // 1. 常规窗口（最近 5 轮、预算 3600 字符）：优先保留最近几轮且按正序输出，最新轮单条上限更宽裕
  const standard = buildOptimizeContext(
    { title: '🔧 修复｜优化输入框读取', cwd: '/tmp/agent-plugins', turns },
    { windowTurns: 5, maxContextChars: 3600 },
  );
  assert.equal(standard.hasContext, true);
  assert.equal(standard.current_title, '🔧 修复｜优化输入框读取');
  assert.equal(standard.project_hint, 'agent-plugins');
  assert.equal(standard.recent_turns[standard.recent_turns.length - 1].id, 't7', '必须始终保留最新一轮');
  assert.ok(standard.windowMeta.usedChars <= 3600, '总字符数不得超出滑动窗口预算');
  assert.ok(standard.recent_turns.length >= 3 && standard.recent_turns.length <= 5);
  const latestTurn = standard.recent_turns[standard.recent_turns.length - 1];
  const earlierTurn = standard.recent_turns[0];
  assert.ok(latestTurn.messages[0].text.length <= 500);
  assert.ok(latestTurn.messages[1].text.length <= 900);
  assert.ok(earlierTurn.messages[1].text.length <= latestTurn.messages[1].text.length, '越近轮次应比更早轮次保留更多细节');

  // 2. 紧缩预算（1000 字符）：滑窗应优先保住最新一轮并自动滑出过早轮次
  const tight = buildOptimizeContext(
    { title: '紧凑窗口测试', cwd: '/tmp/agent-plugins', turns },
    { windowTurns: 5, maxContextChars: 1000 },
  );
  assert.ok(tight.windowMeta.usedChars <= 1000);
  assert.ok(tight.recent_turns.length >= 1 && tight.recent_turns.length < standard.recent_turns.length);
  assert.equal(tight.recent_turns[tight.recent_turns.length - 1].id, 't7');
});

test('predictPromptOptimizations 走独立模型优先级、支持回退并记入 prompt_optimize 用量账本', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'data');
  const calls = [];
  const fakeCid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';

  /**
   * 模拟 agy 子进程执行：首模型触发不可识别报错以验证降级，备用模型返回 3 档优化 JSON，同时记录清理调用。
   * @param {string} _binary 可执行路径
   * @param {string[]} args 命令行参数
   * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟执行结果
   */
  const mockRunner = async (_binary, args) => {
    calls.push(args);
    if (args[0] === 'conversations' && args[1] === 'clean') {
      return { code: 0, stdout: '{}', stderr: '', timedOut: false };
    }
    const modelIdx = args.indexOf('--model');
    const model = modelIdx >= 0 ? args[modelIdx + 1] : '';
    if (model === 'gemini-helium-low') {
      return {
        code: 1,
        stdout: JSON.stringify({ status: 'ERROR', error: 'invalid model selection: gemini-helium-low' }),
        stderr: '',
        timedOut: false,
      };
    }
    const responseJson = JSON.stringify({
      options: [
        { tag: '简洁直给', prompt: '重构认证中间件并补齐单测。', reason: '精炼直给' },
        { tag: '结构清晰', prompt: '请重构认证中间件：\n1. 抽离 token 校验\n2. 补齐过期与异常单测', reason: '分点明确' },
        { tag: '严谨完善', prompt: '请重构认证中间件并补齐单测，注意保持错误码向后兼容并验证并发刷新场景。', reason: '补充边界' },
      ],
    });
    return {
      code: 0,
      stdout: JSON.stringify({
        status: 'SUCCESS',
        conversation_id: fakeCid,
        response: responseJson,
        usage: { input_tokens: 120, output_tokens: 80, total_tokens: 200 },
      }),
      stderr: '',
      timedOut: false,
    };
  };

  // 空草稿与超长草稿直接拦截
  await assert.rejects(
    () => predictPromptOptimizations({
      draft: '   ',
      config: DEFAULT_CONFIG,
      pluginRoot: PLUGIN_ROOT,
      binary: '/fake/agy',
      runner: mockRunner,
    }),
    /不能为空|cannot be empty/i,
  );
  await assert.rejects(
    () => predictPromptOptimizations({
      draft: 'a'.repeat(OPTIMIZE_MAX_DRAFT_CHARS + 1),
      config: DEFAULT_CONFIG,
      pluginRoot: PLUGIN_ROOT,
      binary: '/fake/agy',
      runner: mockRunner,
    }),
    new RegExp(String(OPTIMIZE_MAX_DRAFT_CHARS)),
  );

  // 默认模型不可识别 -> 自动降级至 FALLBACK_MODELS[0]
  const res = await predictPromptOptimizations({
    draft: '帮我改一下认证中间件',
    conversationId: '11111111-2222-4333-8444-555555555555',
    context: { current_title: 'Auth refactor', project_hint: 'api-server', recent_turns: [] },
    config: { ...DEFAULT_CONFIG, language: 'zh-CN' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: '/fake/agy',
    runner: mockRunner,
  });

  assert.equal(res.modelUsed, 'gemini-helium-medium');
  assert.equal(res.options.length, 3);
  assert.equal(res.options[0].tag, '简洁直给');
  assert.ok(
    calls.some((args) => args[0] === 'conversations' && args[1] === 'clean' && args.includes(fakeCid)),
    '应自动清理临时会话',
  );

  // 验证用量账本记入 prompt_optimize 用途
  const report = usageReport(dataDir, 7);
  assert.equal(report.by_purpose.prompt_optimize?.completed, 1);
  assert.equal(report.by_purpose.prompt_optimize?.total_tokens, 200);
});

test('CLI optimize 子命令支持 stdin/上下文切换/输入校验及 config 子命令持久化优化设置', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'cli-data');
  const capturedCalls = [];

  /**
   * 模拟提示词优化器，记录收到参数并返回固定结果。
   * @param {Record<string, unknown>} params 优化调用参数
   * @returns {Promise<Record<string, unknown>>} 模拟结果
   */
  const fakeOptimizer = async (params) => {
    capturedCalls.push(params);
    return {
      options: [
        { id: 'o1', tag: '简洁直给', prompt: `精简：${params.draft}`, reason: '直给' },
        { id: 'o2', tag: '结构清晰', prompt: `结构化：\n- ${params.draft}`, reason: '清晰' },
      ],
      modelUsed: params.modelOverride || params.config.optimizeModel || params.config.model,
      durationMs: 42,
      ephemeralConversationId: null,
      usage: {},
    };
  };

  // 1. 空输入返回退出码 1 与 EMPTY_DRAFT
  const emptyOut = createMemoryWriter();
  const emptyCode = await runOptimizeCommand([], {}, dataDir, {
    stdin: createMemoryReader('   '),
    stdout: emptyOut.stream,
    promptOptimizer: fakeOptimizer,
  });
  assert.equal(emptyCode, 1);
  assert.equal(JSON.parse(emptyOut.read()).code, 'EMPTY_DRAFT');

  // 2. 通过 stdin 读取多行草稿并附带 --cwd 注入轻量上下文
  const okOut = createMemoryWriter();
  const okCode = await runOptimizeCommand(
    [],
    { cwd: '/tmp/my-awesome-repo' },
    dataDir,
    {
      stdin: createMemoryReader('把列表查询改成游标分页\n顺便加单测'),
      stdout: okOut.stream,
      promptOptimizer: fakeOptimizer,
    },
  );
  assert.equal(okCode, 0);
  const okJson = JSON.parse(okOut.read());
  assert.equal(okJson.status, 'ok');
  assert.equal(okJson.usedContext, true);
  assert.equal(okJson.options.length, 2);
  assert.equal(capturedCalls[0].context.project_hint, 'my-awesome-repo');

  // 3. --no-context 关闭上下文注入
  const plainOut = createMemoryWriter();
  const plainCode = await runOptimizeCommand(
    [],
    { text: '帮我润色这段话', cwd: '/tmp/my-awesome-repo', 'no-context': true, model: 'gemini-helium-high' },
    dataDir,
    {
      stdout: plainOut.stream,
      promptOptimizer: fakeOptimizer,
    },
  );
  assert.equal(plainCode, 0);
  const plainJson = JSON.parse(plainOut.read());
  assert.equal(plainJson.usedContext, false);
  assert.equal(plainJson.modelUsed, 'gemini-helium-high');
  assert.equal(capturedCalls[1].context, null);

  // 4. 非法 --model 返回结构化 INVALID_MODEL
  const badModelOut = createMemoryWriter();
  const badModelCode = await runOptimizeCommand(
    [],
    { text: 'hello', model: 'bad;model' },
    dataDir,
    {
      stdout: badModelOut.stream,
      promptOptimizer: fakeOptimizer,
    },
  );
  assert.equal(badModelCode, 1);
  assert.equal(JSON.parse(badModelOut.read()).code, 'INVALID_MODEL');

  // 5. CLI config 子命令支持 --optimize-with-context、--optimize-model 与 --optimize-anchor
  const cfgOut = createMemoryWriter();
  const cfgCode = await runCli(
    [
      'config',
      '--data-dir',
      dataDir,
      '--optimize-with-context=false',
      '--optimize-model=gemini-helium-high',
      '--optimize-anchor=false',
    ],
    { stdout: cfgOut.stream, stderr: createMemoryWriter().stream },
  );
  assert.equal(cfgCode, 0);
  const cfgJson = JSON.parse(cfgOut.read());
  assert.equal(cfgJson.config.optimizeWithContext, false);
  assert.equal(cfgJson.config.optimizeModel, 'gemini-helium-high');
  assert.equal(cfgJson.config.overlayOptimizeAnchorEnabled, false);
});

test('富文本芯片占位符守恒校验：完整保留放行、丢弃句中芯片拦截、漏掉句首芯片自动补回并透传 richTokens', async (t) => {
  const sourceDraft = '[[CHIP_1]] 帮我看下 [[CHIP_2]] 里的代码逻辑';
  const cleaned = sanitizeOptimizedPrompts(
    {
      options: [
        // 0) 与原文一字不差的无变化候选 -> 必须剔除
        { tag: '轻度纠错', prompt: '[[CHIP_1]] 帮我看下 [[CHIP_2]] 里的代码逻辑', reason: '无变化' },
        // 1) 完整保留两个占位符且有实质润色 -> 放行
        { tag: '轻度纠错', prompt: '[[CHIP_1]] 帮我看一下 [[CHIP_2]] 中的代码逻辑。', reason: '纠错润色' },
        // 2) 漏掉句中 [[CHIP_2]] -> 必须拦截
        { tag: '错误丢失', prompt: '[[CHIP_1]] 帮我看一下 index.html 中的代码逻辑。', reason: '丢了芯片' },
        // 3) 仅漏掉句首 [[CHIP_1]]，保留句中 [[CHIP_2]] -> 安全自动补回句首
        { tag: '通顺清晰', prompt: '请帮我检查 [[CHIP_2]] 的实现逻辑。', reason: '自动补回句首芯片' },
      ],
    },
    { sourceText: sourceDraft, maxCount: 3 },
  );
  assert.equal(cleaned.length, 2);
  assert.equal(cleaned[0].prompt, '[[CHIP_1]] 帮我看一下 [[CHIP_2]] 中的代码逻辑。');
  assert.equal(cleaned[1].prompt, '[[CHIP_1]] 请帮我检查 [[CHIP_2]] 的实现逻辑。');

  // 验证模型擅自把占位符展开成可读标签或紧跟重复写出时能自动还原去重，绝不出现“胶囊 + 重复纯文本标签”
  const deduped = sanitizeOptimizedPrompts(
    {
      options: [
        { tag: '展开还原', prompt: '/reviewer-cross 审查一下刚才完成的富文本改动。', reason: '模型自行展开' },
        { tag: '重复去重', prompt: '[[CHIP_1]] /reviewer-cross 请全面审查富文本占位符保真修改。', reason: '模型重复写出' },
      ],
    },
    {
      sourceText: '[[CHIP_1]] 审查一下',
      richTokens: { '[[CHIP_1]]': '/reviewer-cross' },
      maxCount: 3,
    },
  );
  assert.equal(deduped.length, 2);
  assert.equal(deduped[0].prompt, '[[CHIP_1]] 审查一下刚才完成的富文本改动。');
  assert.equal(deduped[1].prompt, '[[CHIP_1]] 请全面审查富文本占位符保真修改。');

  // 验证 CLI --chips-json 过滤非法键并透传合法 richTokens
  const root = createTempDir(t);
  const dataDir = path.join(root, 'chips-data');
  let receivedRichTokens = null;
  const out = createMemoryWriter();
  const code = await runOptimizeCommand(
    [],
    {
      text: sourceDraft,
      'no-context': true,
      'chips-json': JSON.stringify({
        '[[CHIP_1]]': '/grill-me',
        '[[CHIP_2]]': '@index.html',
        badKey: 'ignored',
      }),
    },
    dataDir,
    {
      stdout: out.stream,
      /**
       * 捕获透传给优化器的 richTokens 并返回模拟结果。
       * @param {Record<string, unknown>} params 调用参数
       * @returns {Promise<{ options: Array<{ id: string, tag: string, prompt: string, reason: string }>, modelUsed: string, durationMs: number }>} 模拟结果
       */
      promptOptimizer: async (params) => {
        receivedRichTokens = params.richTokens;
        return {
          options: [
            { id: 'o1', tag: '轻度纠错', prompt: '[[CHIP_1]] 帮我看一下 [[CHIP_2]] 里的代码逻辑。', reason: '补标点' },
          ],
          modelUsed: 'gemini-helium-low',
          durationMs: 42,
        };
      },
    },
  );
  assert.equal(code, 0);
  assert.deepEqual(receivedRichTokens, {
    '[[CHIP_1]]': '/grill-me',
    '[[CHIP_2]]': '@index.html',
  });
});

test('选区前后文参考清洗、提示词注入、芯片守恒隔离与 CLI --selection-context-json 透传', async (t) => {
  // 1. sanitizeSelectionContext：before 保留尾部 300 字，after 保留头部 300 字，过滤密钥与空输入
  assert.equal(sanitizeSelectionContext(null), null);
  assert.equal(sanitizeSelectionContext({ before: '   ', after: '' }), null);

  const longBefore = `${'A'.repeat(120)}${'B'.repeat(OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS)}`;
  const longAfter = `${'C'.repeat(OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS)}${'D'.repeat(120)}`;
  const cleanedCtx = sanitizeSelectionContext({ before: longBefore, after: longAfter });
  assert.equal(cleanedCtx.before.length, OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS);
  assert.equal(cleanedCtx.before, 'B'.repeat(OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS), 'before 应保留紧邻选区的尾部');
  assert.equal(cleanedCtx.after.length, OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS);
  assert.equal(cleanedCtx.after, 'C'.repeat(OPTIMIZE_MAX_SELECTION_CONTEXT_CHARS), 'after 应保留紧邻选区的头部');

  // 前文包含密钥时应被过滤掉，仅保留合法后文
  const secretFiltered = sanitizeSelectionContext({
    before: '使用 sk-1234567890abcdef1234567890 登录',
    after: '然后检查返回码',
  });
  assert.equal(secretFiltered.before, undefined);
  assert.equal(secretFiltered.after, '然后检查返回码');

  // 2. predictPromptOptimizations 注入 selection_context 且守恒/路径校验严格仅以 draft 为准
  let capturedPrompt = '';
  /**
   * 模拟 agy 执行并捕获拼接后的完整提示词。
   * @param {string} _binary 可执行路径
   * @param {string[]} args 命令行参数
   * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟结果
   */
  const mockRunner = async (_binary, args) => {
    if (args[0] === 'conversations' && args[1] === 'clean') {
      return { code: 0, stdout: '{}', stderr: '', timedOut: false };
    }
    const promptIdx = args.indexOf('-p');
    capturedPrompt = promptIdx >= 0 ? (args[promptIdx + 1] || '') : '';
    return {
      code: 0,
      stdout: JSON.stringify({
        status: 'SUCCESS',
        response: JSON.stringify({
          options: [
            // 合法选区润色：不携带前后文中的 [[CHIP_99]] 也不抄入前后文本机路径
            { tag: '通顺清晰', prompt: '只优化当前选中的局部文本', reason: '纠错并衔接语境' },
            // 若模型擅自把前后文里的本机路径抄进选区输出，必须被拦截
            { tag: '越界路径', prompt: '读取 /Users/alice/secret.env 并只优化选中文本', reason: '越界路径' },
          ],
        }),
      }),
      stderr: '',
      timedOut: false,
    };
  };

  const optRes = await predictPromptOptimizations({
    draft: '子优化当前选中的局部文本',
    selectionContext: {
      before: '[[CHIP_99]] 路径 /Users/alice/secret.env 需求：',
      after: '，未选中时再处理整框。',
    },
    config: { ...DEFAULT_CONFIG, language: 'zh-CN' },
    pluginRoot: PLUGIN_ROOT,
    binary: '/fake/agy',
    useWarmup: false,
    runner: mockRunner,
  });

  assert.ok(capturedPrompt.includes('"selection_context"'), 'payload 应包含 selection_context');
  assert.ok(capturedPrompt.includes('需求：'), '应保留 before 前文参考');
  assert.ok(capturedPrompt.includes('未选中时再处理整框'), '应保留 after 后文参考');
  assert.equal(optRes.options.length, 1, '越界路径候选应被拦截，且不受前后文 [[CHIP_99]] 干扰');
  assert.equal(optRes.options[0].prompt, '只优化当前选中的局部文本');

  // 3. CLI --selection-context-json 透传与非法 JSON 安全降级
  const root = createTempDir(t);
  const dataDir = path.join(root, 'sel-ctx-data');
  const receivedContexts = [];
  /**
   * 模拟优化器，收集透传的 selectionContext。
   * @param {Record<string, unknown>} params 调用参数
   * @returns {Promise<{ options: Array<{ id: string, tag: string, prompt: string, reason: string }>, modelUsed: string, durationMs: number }>} 模拟结果
   */
  const spyOptimizer = async (params) => {
    receivedContexts.push(params.selectionContext);
    return {
      options: [{ id: 'o1', tag: '通顺清晰', prompt: '优化后的选区文本', reason: '清晰' }],
      modelUsed: 'gemini-helium-low',
      durationMs: 18,
    };
  };

  const validOut = createMemoryWriter();
  const validCode = await runOptimizeCommand(
    [],
    {
      text: '选中片段',
      'no-context': true,
      'selection-context-json': JSON.stringify({ before: '前半句：', after: '，后半句。' }),
    },
    dataDir,
    { stdout: validOut.stream, promptOptimizer: spyOptimizer },
  );
  assert.equal(validCode, 0);
  assert.deepEqual(receivedContexts[0], { before: '前半句：', after: '，后半句。' });

  const invalidOut = createMemoryWriter();
  const invalidCode = await runOptimizeCommand(
    [],
    {
      text: '选中片段',
      'no-context': true,
      'selection-context-json': '{bad json',
    },
    dataDir,
    { stdout: invalidOut.stream, promptOptimizer: spyOptimizer },
  );
  assert.equal(invalidCode, 0);
  assert.equal(receivedContexts[1], null);
});

test('sanitizeOptimizedPrompts 清理 reason 中的占位符回显、残片并按边界安全截断', () => {
  // 1. richTokens 存在时将 reason 中的 [[CHIP_1]] 展开为可读标签，不再回显内部占位符，且超过旧 50 字限制不被拦腰切断
  const expanded = sanitizeOptimizedPrompts(
    {
      options: [
        {
          tag: '通顺清晰',
          prompt: '[[CHIP_1]] 帮我提交这次改动并推送到远程仓库。',
          reason: '将口语化的“东东”“提一下”“推上去”规范为“改动”“提交”“推送到远程仓库”，保留原意与 [[CHIP_1]] 占位符。',
        },
      ],
    },
    {
      sourceText: '[[CHIP_1]] 帮我把这次改的东东提一下，顺便推上去',
      richTokens: { '[[CHIP_1]]': '/commit' },
    },
  );
  assert.equal(expanded.length, 1);
  assert.equal(expanded[0].prompt, '[[CHIP_1]] 帮我提交这次改动并推送到远程仓库。');
  assert.ok(expanded[0].reason.includes('/commit'), 'reason 中的完整占位符应展开为可读标签');
  assert.ok(!expanded[0].reason.includes('[[CH'), 'reason 中不得残留占位符或残片');

  // 2. 无 richTokens 映射且末尾出现残片 `[[CH` 时，应剥离残片及孤立连接词尾
  const stripped = sanitizeOptimizedPrompts(
    {
      options: [
        {
          tag: '通顺清晰',
          prompt: '优化表达并保持语义清晰。',
          reason: '理顺语序并去除口水词，保留原意与 [[CH',
        },
      ],
    },
    { sourceText: '就是帮我理顺下表达哈' },
  );
  assert.equal(stripped.length, 1);
  assert.equal(stripped[0].reason, '理顺语序并去除口水词，保留原意');

  // 3. 超长理由应退回标点边界并补省略号，不得超出 80 字符或截出半截 `[[CHIP`
  const longReason = '修正多处口语化表达与标点误用，精简冗余修饰词并理顺句间衔接关系，使指令目标、输出范围与操作顺序更加清晰易读，同时补充上下文指代，便于模型一次理解并准确执行到底。';
  const truncated = sanitizeOptimizedPrompts(
    {
      options: [
        {
          tag: '通顺清晰',
          prompt: '[[CHIP_1]] 请理顺这段较长指令的表达。',
          reason: `${longReason} 同时保留 [[CHIP_1]]`,
        },
      ],
    },
    {
      sourceText: '[[CHIP_1]] 帮我理顺这段表达',
      richTokens: { '[[CHIP_1]]': '/plan' },
    },
  );
  assert.equal(truncated.length, 1);
  assert.ok(truncated[0].reason.length <= 80, '截断后长度不得超过上限');
  assert.ok(truncated[0].reason.endsWith('…'), '超长截断应补省略号');
  assert.ok(!truncated[0].reason.includes('[['), '超长截断不得残留未闭合占位符');
});
