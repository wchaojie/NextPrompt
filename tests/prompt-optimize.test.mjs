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
  predictPromptOptimizations,
  sanitizeOptimizedPrompts,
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
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.optimizePrompt, 'rcmd+e');
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.toggleOptimizePrompt, 'rcmd+o');
  assert.equal(DEFAULT_OVERLAY_SHORTCUTS.toggleSettings, 'rcmd+comma');

  const initial = loadConfig(dataDir, { detectClients: false });
  assert.equal(initial.optimizeWithContext, true);
  assert.equal(initial.optimizeModel, '');
  assert.equal(initial.overlayOptimizeAnchorEnabled, true);
  assert.equal(initial.overlayShortcuts.optimizePrompt, 'rcmd+e');
  assert.equal(initial.overlayShortcuts.toggleOptimizePrompt, 'rcmd+o');
  assert.equal(initial.overlayShortcuts.toggleSettings, 'rcmd+comma');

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
