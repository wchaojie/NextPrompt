/**
 * Linux/Debian tmux 伴生 TUI 与安全注入单元测试套件。
 * 全部用例使用临时目录与 mock runner，不依赖真实 tmux 进程或真实模型调用。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { loadConfig, saveConfigPatch } from '../src/config.mjs';
import {
  buildPanelPayload,
  readIndex,
  readThreadState,
  resolveTargetConversationId,
  saveThreadState,
} from '../src/storage.mjs';
import { detectTmuxContext } from '../src/transcript.mjs';
import { handleHookEvent, parseCliArgs, runInjectCommand, runWorker } from '../src/hook.mjs';
import {
  buildOsc52Sequence,
  injectOrFallbackCopy,
  injectTextToTmuxPane,
  inspectTmuxPane,
  isAllowedTmuxCommand,
  parseTmuxSocket,
} from '../src/tmux.mjs';
import {
  displayWidth,
  loadTuiSnapshot,
  parseTuiKey,
  renderTuiFrame,
  startTui,
  stripAnsi,
  truncateByWidth,
} from '../src/tui.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');
const HOOK_SCRIPT = path.join(PLUGIN_ROOT, 'src', 'hook.mjs');

/**
 * 创建用例隔离临时目录并在结束后自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @returns {string} 临时目录绝对路径
 */
function createTempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'np-tui-test-'));
  t.after(
    /**
     * 清理当前用例创建的临时目录。
     */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

/**
 * 创建支持写入记录的模拟 TTY 输出流，用于测试 OSC 52 与 TUI 交互。
 * @param {{ columns?: number, rows?: number }} [size={}] 虚拟终端尺寸
 * @returns {EventEmitter & { isTTY: boolean, columns: number, rows: number, chunks: string[], write: (chunk: string) => boolean }} 模拟 stdout
 */
function createMockTtyStdout(size = {}) {
  const out = new EventEmitter();
  out.isTTY = true;
  out.columns = size.columns || 84;
  out.rows = size.rows || 14;
  out.chunks = [];
  /**
   * 记录写入终端的输出内容。
   * @param {string} chunk 输出分片
   * @returns {boolean} 恒返回 true
   */
  out.write = (chunk) => {
    out.chunks.push(String(chunk));
    return true;
  };
  return out;
}

/**
 * 创建模拟 TTY 输入流，支持 setRawMode / resume / pause 与手动触发键盘事件。
 * @returns {EventEmitter & { isTTY: boolean, rawModeHistory: boolean[], setRawMode: (flag: boolean) => void, resume: () => void, pause: () => void }} 模拟 stdin
 */
function createMockTtyStdin() {
  const input = new EventEmitter();
  input.isTTY = true;
  input.rawModeHistory = [];
  /**
   * 记录 raw-mode 切换历史。
   * @param {boolean} flag 是否启用 raw mode
   */
  input.setRawMode = (flag) => {
    input.rawModeHistory.push(Boolean(flag));
  };
  /** 模拟恢复流读取 */
  input.resume = () => {};
  /** 模拟暂停流读取 */
  input.pause = () => {};
  return input;
}

test('detectTmuxContext 与 parseTmuxSocket 正确校验并过滤非法环境变量', () => {
  const valid = detectTmuxContext({
    TMUX_PANE: '%12',
    TMUX: '/tmp/tmux-1000/default,43210,0',
  });
  assert.deepEqual(valid, { pane: '%12', socket: '/tmp/tmux-1000/default' });

  assert.deepEqual(detectTmuxContext({ TMUX_PANE: '12', TMUX: '/tmp/tmux-1000/default,1,0' }), {
    pane: '',
    socket: '',
  });
  assert.deepEqual(detectTmuxContext({ TMUX_PANE: '%1;rm -rf /', TMUX: '/tmp/tmux-1000/default,1,0' }), {
    pane: '',
    socket: '',
  });
  assert.equal(parseTmuxSocket('relative/path,1,0'), '');
  assert.equal(parseTmuxSocket('/tmp/bad\npath,1,0'), '');
});

test('Stop Hook 与 Worker 透传持久化 tmuxPane/tmuxSocket，且面板输出不泄露本机 socket', async (t) => {
  const tempRoot = createTempDir(t);
  const dataDir = path.join(tempRoot, 'data');
  const cliAppDir = path.join(tempRoot, '.gemini', 'antigravity-cli');
  const cid = '11111111-2222-4333-8444-555555555555';
  const transcriptPath = path.join(cliAppDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.writeFileSync(
    transcriptPath,
    `${JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 0, content: '帮我检查 Debian 下的测试' })}\n`
      + `${JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 1, content: '已检查完毕，全部通过。' })}\n`,
    'utf8',
  );

  saveConfigPatch(dataDir, { enableCli: true, enableCombinedTitle: false });

  let capturedPayload = null;
  const hookEnv = {
    ...process.env,
    TMUX_PANE: '%7',
    TMUX: '/tmp/tmux-1000/default,999,1',
    AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1',
  };

  const dispatchRes = handleHookEvent(
    {
      hookEventName: 'Stop',
      conversationId: cid,
      transcriptPath,
      cwd: tempRoot,
      terminationReason: 'NO_TOOL_CALL',
      fullyIdle: true,
    },
    {
      dataDir,
      env: hookEnv,
      ensureOverlay: false,
      /**
       * 捕获派发给后台 worker 的载荷而不真正启动子进程。
       * @param {Record<string, unknown>} payload 载荷
       */
      spawnWorker: (payload) => {
        capturedPayload = payload;
      },
    },
  );

  assert.equal(dispatchRes.dispatched, true);
  assert.equal(capturedPayload?.tmuxPane, '%7');
  assert.equal(capturedPayload?.tmuxSocket, '/tmp/tmux-1000/default');

  const workerResult = await runWorker(capturedPayload, {
    dataDir,
    pluginRoot: PLUGIN_ROOT,
    settleDelayMs: 0,
    env: hookEnv,
    /**
     * 模拟独立预测模型直接返回两条中文建议。
     * @returns {Promise<Record<string, unknown>>} 预测结果
     */
    predictor: async () => ({
      suggestions: [
        { id: 's1', tag: '验证', prompt: '补充边界测试并运行 npm test', reason: '确认边界行为' },
        { id: 's2', tag: '提交', prompt: '生成中文 commit 并提交变更', reason: '收尾归档' },
      ],
      titleCandidate: null,
      modelUsed: 'gemini-helium-low',
      durationMs: 42,
    }),
  });

  assert.equal(workerResult.status, 'ready');
  assert.equal(workerResult.tmuxPane, '%7');
  assert.equal(workerResult.tmuxSocket, '/tmp/tmux-1000/default');

  const saved = readThreadState(dataDir, cid);
  assert.equal(saved.tmuxPane, '%7');
  assert.equal(saved.tmuxSocket, '/tmp/tmux-1000/default');

  const index = readIndex(dataDir);
  assert.equal(index.conversations[cid].tmuxPane, '%7');

  const publicPayload = buildPanelPayload(dataDir, { conversationId: cid });
  assert.equal('tmuxSocket' in publicPayload.active, false);
});

test('多 tmux pane 并发时 resolveTargetConversationId 按 pane 精准匹配并正确回退', (t) => {
  const dataDir = createTempDir(t);
  const cidPane1 = 'aaaaaaaa-1111-4111-8111-111111111111';
  const cidPane2 = 'bbbbbbbb-2222-4222-8222-222222222222';
  const cidDesktop = 'cccccccc-3333-4333-8333-333333333333';

  saveThreadState(dataDir, cidPane1, {
    client: 'cli',
    status: 'ready',
    tmuxPane: '%1',
    updatedAt: 1000,
    suggestions: [{ id: 's1', tag: 'A', prompt: '来自 pane 1', reason: '' }],
  });
  saveThreadState(dataDir, cidPane2, {
    client: 'cli',
    status: 'ready',
    tmuxPane: '%2',
    updatedAt: 2000,
    suggestions: [{ id: 's1', tag: 'B', prompt: '来自 pane 2', reason: '' }],
  });
  saveThreadState(dataDir, cidDesktop, {
    client: 'desktop',
    status: 'ready',
    updatedAt: 3000,
    suggestions: [{ id: 's1', tag: 'D', prompt: '来自桌面端', reason: '' }],
  });

  const m1 = resolveTargetConversationId(dataDir, { tmuxPane: '%1' });
  assert.equal(m1.conversationId, cidPane1);
  assert.equal(m1.matchedBy, 'pane');

  const m2 = resolveTargetConversationId(dataDir, { tmuxPane: '%2' });
  assert.equal(m2.conversationId, cidPane2);
  assert.equal(m2.matchedBy, 'pane');

  // 未绑定的 pane %9 应优先回退到最新的 CLI 会话（cidPane2），而不是桌面端会话
  const fallbackCli = resolveTargetConversationId(dataDir, { tmuxPane: '%9' });
  assert.equal(fallbackCli.conversationId, cidPane2);
  assert.equal(fallbackCli.matchedBy, 'latest_cli');
});

test('tmux 注入安全校验：仅放行白名单进程、支持中文多行 Bracketed Paste 与失败清理', () => {
  assert.equal(isAllowedTmuxCommand('agy'), true);
  assert.equal(isAllowedTmuxCommand('/usr/local/bin/agy'), true);
  assert.equal(isAllowedTmuxCommand('-zsh'), false);
  assert.equal(isAllowedTmuxCommand('bash'), false);

  // 1) 合法 agy 进程：填入 + 发送
  const calls = [];
  /**
   * 模拟 tmux 正常执行，记录每次调用参数与标准输入。
   * @param {string} bin 命令路径
   * @param {string[]} args 参数列表
   * @param {{ input?: string }} [opts={}] 选项
   * @returns {{ status: number, stdout: string, stderr: string }} 模拟结果
   */
  const okRunner = (bin, args, opts = {}) => {
    calls.push({ bin, args, input: opts.input });
    if (args.includes('display-message')) {
      return { status: 0, stdout: '0\tagy\n', stderr: '' };
    }
    return { status: 0, stdout: '', stderr: '' };
  };

  const multiLinePrompt = '请检查这两个点：\n1. tmux 粘贴中文\n2. 边界单测';
  const sendRes = injectTextToTmuxPane(multiLinePrompt, {
    pane: '%3',
    socket: '/tmp/tmux-1000/default',
    send: true,
    sendDelayMs: 0,
    tmuxBin: '/usr/bin/tmux',
    runner: okRunner,
  });

  assert.equal(sendRes.ok, true);
  assert.equal(sendRes.injected, true);
  assert.equal(sendRes.sent, true);
  assert.equal(calls.length, 4);
  assert.deepEqual(calls[0].args.slice(0, 5), ['-S', '/tmp/tmux-1000/default', 'display-message', '-p', '-t']);
  assert.equal(calls[1].args.includes('load-buffer'), true);
  assert.equal(calls[1].input, multiLinePrompt);
  assert.equal(calls[2].args.includes('paste-buffer'), true);
  assert.equal(calls[2].args.includes('-p'), true);
  assert.equal(calls[2].args.includes('-d'), true);
  assert.deepEqual(calls[3].args.slice(-3), ['-t', '%3', 'Enter']);

  // 2) 非白名单 bash 进程：必须拦截且绝不调用 load-buffer
  const blockedCalls = [];
  const blockedRes = injectTextToTmuxPane('rm -rf /tmp/demo', {
    pane: '%3',
    send: true,
    tmuxBin: '/usr/bin/tmux',
    /**
     * 模拟目标 pane 已退回 bash。
     * @param {string} _bin 命令路径
     * @param {string[]} args 参数列表
     * @returns {{ status: number, stdout: string, stderr: string }} 模拟结果
     */
    runner: (_bin, args) => {
      blockedCalls.push(args);
      return { status: 0, stdout: '0\tbash\n', stderr: '' };
    },
  });
  assert.equal(blockedRes.ok, false);
  assert.equal(blockedRes.reason, 'unsafe_pane_command');
  assert.equal(blockedCalls.length, 1);

  // 3) 即使开启 forcePane，pane_dead=1 时仍必须拒绝
  const deadInspect = inspectTmuxPane({
    pane: '%3',
    tmuxBin: '/usr/bin/tmux',
    /**
     * 模拟已死亡的 tmux pane。
     * @returns {{ status: number, stdout: string, stderr: string }} 模拟结果
     */
    runner: () => ({ status: 0, stdout: '1\tagy\n', stderr: '' }),
  });
  assert.equal(deadInspect.ok, false);
  assert.equal(deadInspect.dead, true);

  // 4) paste-buffer 失败时应主动清理临时 buffer
  const cleanupCalls = [];
  const pasteFailRes = injectTextToTmuxPane('继续下一步', {
    pane: '%3',
    tmuxBin: '/usr/bin/tmux',
    /**
     * 模拟 paste-buffer 报错并记录清理动作。
     * @param {string} _bin 命令路径
     * @param {string[]} args 参数列表
     * @returns {{ status: number, stdout: string, stderr: string }} 模拟结果
     */
    runner: (_bin, args) => {
      cleanupCalls.push(args);
      if (args.includes('display-message')) {
        return { status: 0, stdout: '0\tagy\n', stderr: '' };
      }
      if (args.includes('paste-buffer')) {
        return { status: 1, stdout: '', stderr: 'paste failed' };
      }
      return { status: 0, stdout: '', stderr: '' };
    },
  });
  assert.equal(pasteFailRes.ok, false);
  assert.equal(pasteFailRes.reason, 'paste_buffer_failed');
  assert.equal(
    cleanupCalls.some(
      /**
       * 检查是否调用了 delete-buffer 清理临时缓冲区。
       * @param {string[]} args tmux 参数列表
       * @returns {boolean} 是否包含 delete-buffer
       */
      (args) => args.includes('delete-buffer'),
    ),
    true,
  );
});

test('安全拦截时 injectOrFallbackCopy 自动通过 OSC 52 降级复制到剪贴板', () => {
  const osc = buildOsc52Sequence('你好 tmux');
  assert.equal(osc, `\x1b]52;c;${Buffer.from('你好 tmux', 'utf8').toString('base64')}\x07`);

  const mockOut = createMockTtyStdout();
  const res = injectOrFallbackCopy('检查边界用例', {
    pane: '%4',
    tmuxBin: '/usr/bin/tmux',
    env: { PATH: '' },
    platform: 'linux',
    stream: mockOut,
    /**
     * 模拟目标 pane 当前运行 zsh 触发安全拦截。
     * @returns {{ status: number, stdout: string, stderr: string }} 模拟结果
     */
    runner: () => ({ status: 0, stdout: '0\tzsh\n', stderr: '' }),
  });

  assert.equal(res.ok, true);
  assert.equal(res.action, 'copied');
  assert.equal(res.reason, 'unsafe_pane_command');
  assert.equal(res.method, 'osc52');
  assert.equal(mockOut.chunks.join(''), buildOsc52Sequence('检查边界用例'));
});

test('parseCliArgs、runInjectCommand 与 config/doctor CLI 子命令工作正常', (t) => {
  const dataDir = createTempDir(t);
  const parsed = parseCliArgs(['inject', '--send', '2', '--pane', '%5', '--force-pane']);
  assert.equal(parsed.command, 'inject');
  assert.deepEqual(parsed.positional, ['2']);
  assert.equal(parsed.flags.send, true);
  assert.equal(parsed.flags['force-pane'], true);
  assert.equal(parsed.flags.pane, '%5');

  const cid = 'dddddddd-4444-4444-8444-444444444444';
  saveThreadState(dataDir, cid, {
    client: 'cli',
    status: 'ready',
    tmuxPane: '%5',
    suggestions: [
      { id: 's1', tag: '测试', prompt: '先跑单测', reason: '' },
      { id: 's2', tag: '提交', prompt: '直接提交代码', reason: '' },
    ],
  });

  let injectedArgs = null;
  const injectOut = runInjectCommand(dataDir, {
    indexNum: 2,
    pane: '%5',
    send: true,
    /**
     * 捕获注入参数并返回成功结果。
     * @param {string} text 提示词
     * @param {Record<string, unknown>} opts 选项
     * @returns {{ ok: boolean, action: 'sent', pane: string }} 模拟结果
     */
    injector: (text, opts) => {
      injectedArgs = { text, opts };
      return { ok: true, action: 'sent', pane: String(opts.pane) };
    },
  });
  assert.equal(injectOut.ok, true);
  assert.equal(injectedArgs.text, '直接提交代码');
  assert.equal(injectedArgs.opts.send, true);
  assert.equal(injectedArgs.opts.pane, '%5');

  // 显式传入非法 --pane 时必须直接报错，不得静默回退到其他 pane
  const invalidPaneOut = runInjectCommand(dataDir, { indexNum: 1, pane: '5' });
  assert.equal(invalidPaneOut.ok, false);
  assert.match(String(invalidPaneOut.error), /非法/);

  // 通过子进程验证 config 与 doctor 子命令（含三端开关命令行参数）
  const cfgProc = spawnSync(
    process.execPath,
    [
      HOOK_SCRIPT,
      'config',
      '--data-dir', dataDir,
      '--enable-cli', 'true',
      '--enable-ide', 'true',
      '--overlay', 'false',
      '--suggestion-count', '2',
    ],
    { encoding: 'utf8', env: { ...process.env, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' } },
  );
  assert.equal(cfgProc.status, 0, cfgProc.stderr);
  const cfgOut = JSON.parse(cfgProc.stdout);
  assert.equal(cfgOut.config.enableApp, true);
  assert.equal(cfgOut.config.enableCli, true);
  assert.equal(cfgOut.config.enableIde, true);
  assert.equal(cfgOut.config.overlayEnabled, false);
  assert.equal(cfgOut.config.suggestionCount, 2);

  const docProc = spawnSync(
    process.execPath,
    [HOOK_SCRIPT, 'doctor', '--data-dir', dataDir],
    { encoding: 'utf8', env: { ...process.env, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' } },
  );
  assert.equal(docProc.status, 0, docProc.stderr);
  const docOut = JSON.parse(docProc.stdout);
  assert.equal(typeof docOut.tmux.installed, 'boolean');
  assert.equal(Array.isArray(docOut.tmux.allowedCommands), true);
});

test('TUI 中文宽度裁剪、按键解析、窄屏渲染与 popup 交互状态机', async (t) => {
  assert.equal(displayWidth('abc中文'), 7);
  assert.equal(displayWidth(truncateByWidth('这是一段非常长的中文提示词需要被准确截断', 12)) <= 12, true);
  assert.equal(parseTuiKey('\x1b[A').type, 'up');
  assert.equal(parseTuiKey('\x1b[B').type, 'down');
  assert.equal(parseTuiKey('\x1b[D').type, 'prev_conv');
  assert.equal(parseTuiKey('2').type, 'inject_index');
  assert.equal(parseTuiKey('2').index, 1);
  assert.equal(parseTuiKey('!').type, 'send_index');
  assert.equal(parseTuiKey('!').index, 0);

  const dataDir = createTempDir(t);
  const cid = 'eeeeeeee-5555-4555-8555-555555555555';
  saveThreadState(dataDir, cid, {
    client: 'cli',
    title: '🔧 Debian TUI 验证会话',
    status: 'ready',
    tmuxPane: '%8',
    suggestions: [
      { id: 's1', tag: '测试', prompt: '执行完整单测确认所有 tmux 注入边界通过', reason: '先验证核心路径' },
      { id: 's2', tag: '文档', prompt: '补充 Debian 下 tmux 快捷配置说明', reason: '方便上手' },
    ],
  });

  // 窄屏（60x8）渲染不应超宽超行
  const snap = loadTuiSnapshot(dataDir, { targetPane: '%8' });
  const frame = renderTuiFrame({
    snapshot: snap,
    selectedIndex: 0,
    columns: 60,
    rows: 8,
    popup: true,
  });
  const frameLines = frame.split('\n');
  assert.equal(frameLines.length <= 8, true);
  for (const line of frameLines) {
    assert.equal(displayWidth(stripAnsi(line)) <= 60, true, `超出窄屏宽度：${stripAnsi(line)}`);
  }

  // 模拟 popup 模式按键流：按 2 填入第 2 条并自动退出
  const stdin = createMockTtyStdin();
  const stdout = createMockTtyStdout({ columns: 88, rows: 14 });
  const injectedRecords = [];

  const tuiPromise = startTui({
    dataDir,
    targetPane: '%8',
    popup: true,
    stdin,
    stdout,
    /**
     * 模拟注入器记录传入的文本与 pane。
     * @param {string} text 提示词
     * @param {Record<string, unknown>} opts 注入选项
     * @returns {{ ok: boolean, action: 'injected', pane: string }} 模拟结果
     */
    injector: (text, opts) => {
      injectedRecords.push({ text, pane: opts.pane, send: opts.send });
      return { ok: true, action: 'injected', pane: String(opts.pane) };
    },
  });

  stdin.emit('data', '2');
  const exitCode = await tuiPromise;
  assert.equal(exitCode, 0);
  assert.equal(injectedRecords.length, 1);
  assert.equal(injectedRecords[0].text, '补充 Debian 下 tmux 快捷配置说明');
  assert.equal(injectedRecords[0].pane, '%8');
  assert.equal(injectedRecords[0].send, false);
  // 确认退出时恢复了 raw mode 与光标/备用屏
  assert.deepEqual(stdin.rawModeHistory, [true, false]);
  const fullOutput = stdout.chunks.join('');
  assert.equal(fullOutput.includes('\x1b[?1049l'), true);
  assert.equal(fullOutput.includes('\x1b[?25h'), true);
});
