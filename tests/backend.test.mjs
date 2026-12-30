/**
 * agy-next-prompt 后端自动化测试套件。
 * 全部用例在临时目录中运行，不读写用户真实数据，不触发真实网络模型调用。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { execFileSync, spawnSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';
import { buildMcpBundle, buildMcpRelay } from '../overlay/build-mcp.mjs';
import {
  AVAILABLE_MODELS,
  DEFAULT_CONFIG,
  DEFAULT_MODEL,
  detectDefaultClientSwitches,
  isClientEnabled,
  loadConfig,
  resolveDataDir,
  saveConfigPatch,
  validateConfig,
  validateModelId,
} from '../src/config.mjs';
import {
  MAX_RECENT_CONVERSATIONS,
  buildPanelPayload,
  dismissThreadSuggestions,
  inspectHostConversationState,
  isPbtxtArchived,
  readIndex,
  readThreadState,
  resolveTargetConversationId,
  saveThreadState,
  titleStateFilePath,
  tryAcquireLockSync,
  validateConversationId,
  withFileLock,
  withWorkerSlot,
} from '../src/storage.mjs';
import {
  ensureOverlayRunning,
  getOverlayBinaryPath,
  getOverlayStatus,
  syncOverlayWithConfig,
} from '../src/overlay.mjs';
import {
  applyCombinedTitleResult,
  evaluateTitleEligibility,
  needsFormatMigration,
  normalizeTitleProjectPrefix,
  readTitleThreadState,
  replacePbtxtTitle,
  validateTitleCandidate,
} from '../src/title-sync.mjs';
import {
  buildPredictionContext,
  cleanAssistantText,
  detectClientKind,
  detectTerminalSource,
  extractUserText,
  isIdeWorkspaceConversation,
  parsePbtxtTitle,
  readConversationTitle,
  readTranscriptTurns,
  resolveHookAppDataDir,
} from '../src/transcript.mjs';
import {
  _workerEnv,
  extractJsonObject,
  predictSuggestions,
  runProcessAsync,
  sanitizeSuggestions,
} from '../src/predictor.mjs';
import { handleHookEvent, runWorker } from '../src/hook.mjs';
import {
  PANEL_MIME_TYPE,
  PANEL_RESOURCE_URI,
  createNextPromptServer,
  loadPanelHtml,
} from '../src/mcp-server.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');

/**
 * 创建隔离的临时测试目录，并在测试结束时自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @param {string} [prefix='agy-next-prompt-test-'] 目录前缀
 * @returns {string} 临时目录绝对路径
 */
function createTempDir(t, prefix = 'agy-next-prompt-test-') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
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

test('配置读写、默认模型与安全校验', (t) => {
  const dataDir = createTempDir(t);

  // 验证数据目录解析优先级：cli > AGY_NEXT_PROMPT_DATA > PLUGIN_DATA > 默认目录
  const cliDir = path.join(dataDir, 'cli-dir');
  const envDir = path.join(dataDir, 'env-dir');
  const pluginDir = path.join(dataDir, 'plugin-dir');
  assert.equal(resolveDataDir(cliDir, { AGY_NEXT_PROMPT_DATA: envDir, PLUGIN_DATA: pluginDir }), cliDir);
  assert.equal(resolveDataDir('', { AGY_NEXT_PROMPT_DATA: envDir, PLUGIN_DATA: pluginDir }), envDir);
  assert.equal(resolveDataDir(undefined, { PLUGIN_DATA: pluginDir }), pluginDir);
  assert.ok(resolveDataDir(undefined, {}).endsWith(path.join('.gemini', 'antigravity', 'plugin_data', 'next-prompt')));

  // 验证 CLI 私有 PLUGIN_DATA / --data-dir 会自动回落到共享的桌面端数据目录，避免双端分裂
  const cliPluginDataPosix = '/Users/demo/.gemini/antigravity-cli/plugin_data/next-prompt';
  const cliPluginDataWin = 'C:\\Users\\demo\\.gemini\\antigravity-cli\\plugin_data\\next-prompt';
  const expectedSharedDir = resolveDataDir(undefined, {});
  assert.equal(resolveDataDir(undefined, { PLUGIN_DATA: cliPluginDataPosix }), expectedSharedDir);
  assert.equal(resolveDataDir(cliPluginDataPosix, { PLUGIN_DATA: cliPluginDataPosix }), expectedSharedDir);
  assert.equal(resolveDataDir(undefined, { PLUGIN_DATA: cliPluginDataWin }), expectedSharedDir);
  assert.equal(resolveDataDir(cliPluginDataPosix, { AGY_NEXT_PROMPT_DATA: envDir }), envDir);

  // 验证默认配置，确认默认模型为 gemini-helium-low（使用 detectClients: false 验证静态基准）
  const initial = loadConfig(dataDir, { detectClients: false });
  assert.equal(initial.model, 'gemini-helium-low');
  assert.equal(DEFAULT_MODEL, 'gemini-helium-low');
  assert.deepEqual(initial, DEFAULT_CONFIG);
  assert.equal(initial.enableApp, true);
  assert.equal(initial.enableCli, false);
  assert.equal(initial.enableIde, false);
  assert.equal(initial.suggestionCount, 3);
  assert.equal(initial.overlayScale, 1.0);
  assert.equal(initial.overlaySyncFocusedConversation, true);
  assert.equal(initial.overlaySwitchTabWhileGenerating, false);
  assert.equal(initial.overlayShowSectionHeaders, true);
  assert.equal(initial.overlayVisibleSessions, 5);
  assert.equal(initial.overlayMaxSessions, 20);
  assert.ok(AVAILABLE_MODELS.some(
    /**
     * 校验可选模型列表中包含默认 helium-low 模型。
     * @param {{ id: string }} m 模型条目
     * @returns {boolean} 是否匹配
     */
    (m) => m.id === 'gemini-helium-low',
  ));

  // 验证补丁原子写入与重新读取（含三端开关持久化与全关校验）
  const updated = saveConfigPatch(dataDir, {
    enabled: false,
    enableCli: true,
    enableIde: false,
    overlaySwitchTabWhileGenerating: true,
    overlayShowSectionHeaders: false,
    overlayVisibleSessions: 4,
    overlayMaxSessions: 12,
    model: 'gemini-helium-medium',
    suggestionCount: 2,
  });
  assert.equal(updated.enabled, false);
  assert.equal(updated.enableApp, true);
  assert.equal(updated.enableCli, true);
  assert.equal(updated.enableIde, false);
  assert.equal(updated.overlaySwitchTabWhileGenerating, true);
  assert.equal(updated.overlayShowSectionHeaders, false);
  assert.equal(updated.overlayVisibleSessions, 4);
  assert.equal(updated.overlayMaxSessions, 12);
  assert.equal(updated.model, 'gemini-helium-medium');
  assert.equal(updated.suggestionCount, 2);
  assert.deepEqual(loadConfig(dataDir), updated);
  assert.throws(() => validateConfig({ overlaySwitchTabWhileGenerating: 'yes' }), /布尔值|boolean/i);
  assert.throws(() => validateConfig({ overlayShowSectionHeaders: 'no' }), /布尔值|boolean/i);
  assert.throws(() => validateConfig({ overlayVisibleSessions: 0 }));
  assert.throws(() => validateConfig({ overlayVisibleSessions: 21 }));
  assert.throws(() => validateConfig({ overlayMaxSessions: 0 }));
  assert.throws(() => validateConfig({ overlayMaxSessions: 21 }));
  assert.throws(() => validateConfig({ overlayVisibleSessions: 3.5 }));

  // 三端开关硬约束：不能同时关闭 APP / CLI / IDE
  assert.throws(
    /** 验证三端同时关闭被拒绝 */
    () => saveConfigPatch(dataDir, { enableApp: false, enableCli: false, enableIde: false }),
  );

  // 验证非法模型标识符与越界参数被严格拒绝
  assert.throws(
    /** 验证包含 shell 注入字符的模型名抛出异常 */
    () => validateModelId('gemini-helium-low; rm -rf /'),
  );
  assert.throws(
    /** 验证空字符串模型名抛出异常 */
    () => validateModelId(''),
  );
  assert.throws(
    /** 验证 suggestionCount 超出 1..3 抛出异常 */
    () => saveConfigPatch(dataDir, { suggestionCount: 5 }),
  );
  assert.throws(
    /** 验证 recentTurns 超出 2..8 抛出异常 */
    () => saveConfigPatch(dataDir, { recentTurns: 1 }),
  );
  // 验证 overlayScale 范围校验与正常更新（0.8～1.2）
  const scaled = saveConfigPatch(dataDir, { overlayScale: 1.2 });
  assert.equal(scaled.overlayScale, 1.2);
  assert.throws(
    /** 验证 overlayScale 低于 0.8 抛出异常 */
    () => saveConfigPatch(dataDir, { overlayScale: 0.7 }),
  );
  assert.throws(
    /** 验证 overlayScale 高于 1.2 抛出异常 */
    () => saveConfigPatch(dataDir, { overlayScale: 1.3 }),
  );
  // 验证 overlaySyncFocusedConversation 开关更新
  const syncOff = saveConfigPatch(dataDir, { overlaySyncFocusedConversation: false });
  assert.equal(syncOff.overlaySyncFocusedConversation, false);
  // 验证 overlayShortcuts 默认值、局部更新、规范化排序、清空禁用与冲突拦截
  assert.equal(syncOff.overlayShortcuts.fillSuggestion, 'rcmd');
  assert.equal(syncOff.overlayShortcuts.sendSuggestion, 'rcmd+ropt');
  assert.equal(syncOff.overlayShortcuts.regenerate, 'rcmd+r');
  const updatedShortcuts = saveConfigPatch(dataDir, {
    overlayShortcuts: {
      regenerate: 'RCMD+SHIFT+K',
      toggleCollapsed: '',
      sendSuggestion: 'opt+ctrl',
    },
  });
  assert.equal(updatedShortcuts.overlayShortcuts.regenerate, 'shift+rcmd+k');
  assert.equal(updatedShortcuts.overlayShortcuts.toggleCollapsed, '');
  assert.equal(updatedShortcuts.overlayShortcuts.sendSuggestion, 'ctrl+opt');
  // 未传入的快捷键应保留原值
  assert.equal(updatedShortcuts.overlayShortcuts.tabApp, 'rcmd+a');
  assert.throws(
    /** 验证普通快捷键缺少修饰键抛出异常 */
    () => saveConfigPatch(dataDir, { overlayShortcuts: { regenerate: 'r' } }),
  );
  assert.throws(
    /** 验证重复绑定相同快捷键抛出异常 */
    () => saveConfigPatch(dataDir, { overlayShortcuts: { togglePause: 'rcmd+a' } }),
  );
  assert.throws(
    /** 验证数字建议快捷键仅允许修饰键组合 */
    () => saveConfigPatch(dataDir, { overlayShortcuts: { fillSuggestion: 'cmd+1' } }),
  );
  assert.throws(
    /** 验证填入与发送建议修饰键重复时抛出异常 */
    () => saveConfigPatch(dataDir, { overlayShortcuts: { fillSuggestion: 'ctrl+opt' } }),
  );
});

test('transcript 解析、pbtxt 标题、指纹去重与防递归目录过滤', async (t) => {
  const root = createTempDir(t);
  const cid = '11111111-2222-4333-8444-555555555555';
  const appDataDir = path.join(root, '.gemini', 'antigravity');
  const transcriptPath = path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);

  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });

  fs.writeFileSync(pbtxtPath, 'title:"🛠️ 后端｜实现下一步提示词" archived:false\n', 'utf8');
  assert.equal(parsePbtxtTitle('title:"Hello \\"World\\""'), 'Hello "World"');
  assert.equal(await readConversationTitle(cid, appDataDir, { useRpc: false }), '🛠️ 后端｜实现下一步提示词');

  // 验证用户输入标签清理与助手文本清理
  const rawUser = '<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA><USER_REQUEST>先帮我排查一下登录超时<SYSTEM_MESSAGE>hidden</SYSTEM_MESSAGE></USER_REQUEST>';
  assert.equal(extractUserText(rawUser), '先帮我排查一下登录超时');
  assert.equal(cleanAssistantText('已定位到原因。<SYSTEM_MESSAGE>sys</SYSTEM_MESSAGE>'), '已定位到原因。');

  const lines = [
    JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 1, content: rawUser }),
    JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 2, content: '正在调用工具', tool_calls: [{ name: 'read_file' }] }),
    JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 3, content: '根因是 token 刷新竞态，是否直接加锁修复？' }),
    JSON.stringify({ type: 'USER_INPUT', source: 'SYSTEM_INTERNAL', step_index: 4, content: '应忽略的内部事件' }),
    'not-a-json-line',
  ];
  fs.writeFileSync(transcriptPath, `${lines.join('\n')}\n`, 'utf8');

  const turns = readTranscriptTurns(transcriptPath);
  assert.equal(turns.length, 1);
  assert.equal(turns[0].messages.length, 2);
  assert.equal(turns[0].messages[0].text, '先帮我排查一下登录超时');
  assert.equal(turns[0].messages[1].text, '根因是 token 刷新竞态，是否直接加锁修复？');

  // 验证指纹稳定性与变更敏感性
  const snap1 = buildPredictionContext({ title: '登录超时', cwd: '/tmp/my-app', turns }, DEFAULT_CONFIG);
  const snap2 = buildPredictionContext({ title: '登录超时', cwd: '/tmp/my-app', turns }, DEFAULT_CONFIG);
  const snapCountChanged = buildPredictionContext(
    { title: '登录超时', cwd: '/tmp/my-app', turns },
    { ...DEFAULT_CONFIG, suggestionCount: 2 },
  );
  assert.equal(snap1.hasMessages, true);
  assert.equal(snap1.fingerprint, snap2.fingerprint);
  assert.notEqual(snap1.fingerprint, snapCountChanged.fingerprint);

  // 验证防递归目录过滤（agy-next-prompt- / agy-title- / oil-agy-title-）
  assert.equal(
    resolveHookAppDataDir({ cwd: '/tmp/agy-next-prompt-abc123', transcriptPath }, { enableCli: true }),
    null,
  );
  assert.equal(
    resolveHookAppDataDir({ cwd: '/tmp/agy-title-xyz789', transcriptPath }, { enableCli: true }),
    null,
  );
  assert.equal(
    resolveHookAppDataDir({ cwd: '/tmp/oil-agy-title-legacy', transcriptPath }, { enableCli: true }),
    null,
  );

  // 验证正确区分 desktop、cli 与 ide（cli 遵循 enableCli，ide 默认放开）
  const ideTranscript = '/Users/alice/.gemini/antigravity-ide/brain/11111111-2222-4333-8444-555555555555/transcript.jsonl';
  assert.equal(
    resolveHookAppDataDir({
      cwd: '/work/demo',
      transcriptPath: ideTranscript,
    }, { enableCli: true }),
    path.resolve('/Users/alice/.gemini/antigravity-ide'),
  );
  assert.equal(detectClientKind('/Users/alice/.gemini/antigravity-ide'), 'ide');
  assert.equal(detectClientKind('/Users/alice/.gemini/antigravity-cli'), 'cli');
  assert.equal(detectClientKind('/Users/alice/.gemini/antigravity'), 'desktop');
  const ideStateDir = path.join(root, 'ide-store');
  const savedIde = saveThreadState(ideStateDir, cid, { client: 'ide', status: 'ready', title: 'IDE 会话' });
  assert.equal(savedIde.client, 'ide');
  assert.equal(readThreadState(ideStateDir, cid)?.client, 'ide');
  assert.equal(readIndex(ideStateDir).conversations[cid]?.client, 'ide');

  // 共享 hub 场景：从 Antigravity IDE 的 workspaceStorage state.vscdb 精准识别 ide 会话，不误伤桌面端
  const wsStorageDir = path.join(root, 'ide-ws-storage');
  const wsMatched = path.join(wsStorageDir, 'ws-nvc');
  fs.mkdirSync(wsMatched, { recursive: true });
  fs.writeFileSync(
    path.join(wsMatched, 'workspace.json'),
    JSON.stringify({ folder: `file://${path.join(root, 'nvc')}` }),
    'utf8',
  );
  const { DatabaseSync } = createRequire(import.meta.url)('node:sqlite');
  const wsDb = new DatabaseSync(path.join(wsMatched, 'state.vscdb'));
  wsDb.exec('CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT)');
  const ideHubCid = 'e1a2f631-3454-4a6a-9486-8955d0494633';
  const desktopHubCid = '877e6dc7-042d-4eda-a752-258f546a9757';
  wsDb.prepare('INSERT INTO ItemTable (key, value) VALUES (?, ?)').run(
    'google.google-antigravity',
    JSON.stringify({ lastConversationId: ideHubCid }),
  );
  wsDb.close();
  const wsEnv = { ...process.env, AGY_NEXT_PROMPT_IDE_WORKSPACE_STORAGE_DIR: wsStorageDir };
  assert.equal(isIdeWorkspaceConversation(ideHubCid, { cwd: path.join(root, 'nvc'), env: wsEnv }), true);
  assert.equal(isIdeWorkspaceConversation(desktopHubCid, { cwd: path.join(root, 'nvc'), env: wsEnv }), false);
  assert.equal(
    resolveHookAppDataDir({ cwd: '/work/demo', transcriptPath }, { enableCli: false }),
    appDataDir,
  );
  const cliTranscript = path.join(root, '.gemini', 'antigravity-cli', 'brain', cid, 'transcript.jsonl');
  assert.equal(
    resolveHookAppDataDir({ cwd: '/work/demo', transcriptPath: cliTranscript }, { enableCli: false }),
    null,
  );
  assert.equal(
    resolveHookAppDataDir({ cwd: '/work/demo', transcriptPath: cliTranscript }, { enableCli: true }),
    path.join(root, '.gemini', 'antigravity-cli'),
  );
});

test('JSON 提取、建议清洗边界、隔离环境变量、模型 Fallback 与临时会话清理', async (t) => {
  // Markdown 代码块与混合噪声文本 JSON 提取
  const fenced = '```json\n{"suggestions":[{"tag":"测试","prompt":"跑一下单测看看"}]}\n```';
  assert.deepEqual(extractJsonObject(fenced), { suggestions: [{ tag: '测试', prompt: '跑一下单测看看' }] });

  const noisy = '分析完毕：{"ignore":true} 最终结果如下：{"suggestions":[{"tag":"执行","prompt":"直接按方案一实现"}]}';
  assert.deepEqual(extractJsonObject(noisy), { suggestions: [{ tag: '执行', prompt: '直接按方案一实现' }] });

  // 建议清洗：过滤空值、敏感密钥、绝对路径、去重、截断并分配稳定 s1/s2/s3
  const dirty = {
    suggestions: [
      { tag: '  直接修复  ', prompt: '“先加锁修复，然后跑单测验证”', reason: '承接上一轮方案确认' },
      { tag: '重复项', prompt: '先加锁修复，然后跑单测验证。', reason: '应被去重' },
      { tag: '泄露密钥', prompt: '用 sk-1234567890abcdefghijklmnop 测一下', reason: '应被过滤' },
      { tag: '泄露路径', prompt: '读取 /Users/secretuser/private.key', reason: '应被过滤' },
      { tag: '', prompt: '   ', reason: '空值应被过滤' },
      { tag: '补充边界测试超长标签内容裁剪', prompt: '补上并发竞态边界测试用例，确认不会死锁', reason: '覆盖并发场景的回归测试保护，这段理由故意写得很长用于验证截断逻辑是否生效' },
      { tag: '查看差异', prompt: '顺便把本次改动涉及的文件和影响范围列一下', reason: '方便核对修改面' },
      { tag: '超出数量', prompt: '第四条应该被 maxCount 截断', reason: '超过上限' },
    ],
  };
  const cleaned = sanitizeSuggestions(dirty, 3);
  assert.equal(cleaned.length, 3);
  assert.deepEqual(
    cleaned.map(
      /**
       * 提取清洗后建议的 ID 列表。
       * @param {{ id: string }} s 建议项
       * @returns {string} 建议 ID
       */
      (s) => s.id,
    ),
    ['s1', 's2', 's3'],
  );
  assert.equal(cleaned[0].tag, '直接修复');
  assert.equal(cleaned[0].prompt, '先加锁修复，然后跑单测验证');
  assert.ok(cleaned[1].tag.length <= 12);
  assert.ok(cleaned[1].reason.length <= 40);

  // 验证隔离环境变量
  const isolated = _workerEnv({
    PATH: '/usr/bin',
    ANTIGRAVITY_CONVERSATION_ID: 'host-cid',
    ANTIGRAVITY_TRAJECTORY_ID: 'traj',
    ANTIGRAVITY_PROJECT_ID: 'proj',
    ANTIGRAVITY_APP_DATA_DIR: '/host/app',
    ANTIGRAVITY_LS_ADDRESS: '127.0.0.1:9999',
    ANTIGRAVITY_CSRF_TOKEN: 'secret-token',
  });
  assert.equal(isolated.AGY_NEXT_PROMPT_WORKER, '1');
  assert.equal(isolated.AGY_TITLE_WORKER, '1');
  assert.equal(isolated.ANTIGRAVITY_CONVERSATION_ID, undefined);
  assert.equal(isolated.ANTIGRAVITY_LS_ADDRESS, undefined);
  assert.equal(isolated.ANTIGRAVITY_CSRF_TOKEN, undefined);

  // 验证模型不可识别时自动 fallback 到 gemini-helium-medium，并在 finally 清理临时会话与临时目录
  const calls = [];
  const tmpDirsObserved = [];
  const ephemeralCid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
  const hostCid = '11111111-2222-4333-8444-555555555555';

  /**
   * 模拟 agy 子进程执行，验证 fallback 顺序与 conversations clean 清理调用。
   * @param {string} binary 模拟二进制路径
   * @param {string[]} args 命令行参数
   * @param {{ cwd?: string, env?: NodeJS.ProcessEnv }} opts 执行选项
   * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟进程结果
   */
  const fakeRunner = async (binary, args, opts) => {
    calls.push({ binary, args, cwd: opts?.cwd, env: opts?.env });
    if (opts?.cwd) {
      tmpDirsObserved.push(opts.cwd);
    }
    if (args[0] === 'conversations' && args[1] === 'clean') {
      return { code: 0, stdout: 'cleaned', stderr: '', timedOut: false };
    }
    const modelIdx = args.indexOf('--model');
    const modelName = modelIdx >= 0 ? args[modelIdx + 1] : '';
    if (modelName === 'gemini-helium-low') {
      return {
        code: 1,
        stdout: JSON.stringify({
          status: 'ERROR',
          error: 'Invalid model selection: gemini-helium-low is not recognized as a known model',
        }),
        stderr: '',
        timedOut: false,
      };
    }
    return {
      code: 0,
      stdout: JSON.stringify({
        status: 'SUCCESS',
        conversation_id: ephemeralCid,
        response: JSON.stringify({
          suggestions: [
            { tag: '直接执行', prompt: '按这个方案继续实现并跑测试', reason: '承接当前上下文' },
          ],
        }),
      }),
      stderr: '',
      timedOut: false,
    };
  };

  const result = await predictSuggestions({
    conversationId: hostCid,
    context: { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '帮我写接口' }] }], suggestion_count: 3 },
    config: { ...DEFAULT_CONFIG },
    pluginRoot: PLUGIN_ROOT,
    binary: '/mock/bin/agy',
    runner: fakeRunner,
  });

  assert.equal(result.modelUsed, 'gemini-helium-medium');
  assert.equal(result.suggestions.length, 1);
  assert.equal(result.suggestions[0].id, 's1');
  assert.ok(calls.some(
    /**
     * 确认执行了 agy conversations clean --yes 清理临时会话。
     * @param {{ args: string[] }} c 调用记录
     * @returns {boolean} 是否为清理调用
     */
    (c) => c.args[0] === 'conversations' && c.args[1] === 'clean' && c.args.includes(ephemeralCid),
  ));
  for (const tmpDir of tmpDirsObserved) {
    assert.ok(path.basename(tmpDir).startsWith('next-prompt-'));
    assert.equal(fs.existsSync(tmpDir), false, '临时工作目录应在 finally 阶段被删除');
  }
});

test('cleanupEphemeralSessions 异步触发不阻塞返回，生产路径 detached 不拖住短生命周期进程退出', async (t) => {
  const hostCid = '11111111-2222-4333-8444-555555555555';
  const ephemeralCid = 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff';
  let cleanupStarted = false;
  let releaseCleanup;
  const cleanupGate = new Promise(
    /**
     * 构造受控挂起的清理 Promise，验证预测结果不会等待其完成。
     * @param {() => void} resolve 放行函数
     */
    (resolve) => {
      releaseCleanup = resolve;
    },
  );

  /**
   * 模拟慢清理与清理失败的 runner，验证 predictSuggestions 立即返回且不抛未处理拒绝。
   * @param {string} _binary 二进制路径
   * @param {string[]} args 命令行参数
   * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟结果
   */
  const slowCleanupRunner = async (_binary, args) => {
    if (args[0] === 'conversations' && args[1] === 'clean') {
      cleanupStarted = true;
      await cleanupGate;
      throw new Error('simulated cleanup failure');
    }
    return {
      code: 0,
      stdout: JSON.stringify({
        status: 'SUCCESS',
        conversation_id: ephemeralCid,
        response: JSON.stringify({
          suggestions: [{ tag: '继续', prompt: '继续验证异步清理路径', reason: '非阻塞' }],
        }),
      }),
      stderr: '',
      timedOut: false,
    };
  };

  const startedAt = Date.now();
  const res = await predictSuggestions({
    conversationId: hostCid,
    context: { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '测试' }] }], suggestion_count: 1 },
    config: { ...DEFAULT_CONFIG },
    pluginRoot: PLUGIN_ROOT,
    binary: '/mock/bin/agy',
    runner: slowCleanupRunner,
  });
  const elapsedMs = Date.now() - startedAt;

  assert.equal(res.suggestions.length, 1);
  assert.equal(cleanupStarted, true, '应已异步触发清理调用');
  assert.ok(elapsedMs < 500, `预测返回不应被挂起的清理阻塞，实际耗时 ${elapsedMs}ms`);
  // 放行并触发清理内部异常，确保被静默吞掉不会引起未处理拒绝
  releaseCleanup();
  await new Promise(
    /** 等待微任务队列排空以确认无未处理拒绝 */
    (resolve) => setTimeout(resolve, 20),
  );

  // 真实子进程集成测试：短生命周期 Node 进程调用生产路径（不传 runner），
  // 假 agy 在 clean 时延迟 2500ms 写标记文件；验证父进程不必等 2500ms 即刻退出，且后台清理仍会完成。
  const tmpDir = createTempDir(t);
  const markerFile = path.join(tmpDir, 'cleaned.txt');
  const fakeAgyPath = path.join(tmpDir, 'fake-agy.mjs');
  const childDriverPath = path.join(tmpDir, 'driver.mjs');

  fs.writeFileSync(
    fakeAgyPath,
    [
      `#!${process.execPath}`,
      "import fs from 'node:fs';",
      'const args = process.argv.slice(2);',
      "if (args[0] === 'conversations' && args[1] === 'clean') {",
      '  setTimeout(() => {',
      `    fs.writeFileSync(${JSON.stringify(markerFile)}, args.join(' '), 'utf8');`,
      '  }, 2500);',
      '} else {',
      '  process.stdout.write(JSON.stringify({',
      "    status: 'SUCCESS',",
      `    conversation_id: ${JSON.stringify(ephemeralCid)},`,
      '    response: JSON.stringify({ suggestions: [{ tag: "验证", prompt: "后台清理验证通过", reason: "快速返回" }] }),',
      '  }));',
      '}',
      '',
    ].join('\n'),
    { mode: 0o755 },
  );

  const predictorModuleUrl = new URL('../src/predictor.mjs', import.meta.url).href;
  const configModuleUrl = new URL('../src/config.mjs', import.meta.url).href;
  fs.writeFileSync(
    childDriverPath,
    [
      `import { predictSuggestions } from ${JSON.stringify(predictorModuleUrl)};`,
      `import { DEFAULT_CONFIG } from ${JSON.stringify(configModuleUrl)};`,
      'const res = await predictSuggestions({',
      `  conversationId: ${JSON.stringify(hostCid)},`,
      '  context: { recent_turns: [{ id: "1", messages: [{ role: "user", text: "hi" }] }], suggestion_count: 1 },',
      '  config: { ...DEFAULT_CONFIG },',
      `  pluginRoot: ${JSON.stringify(PLUGIN_ROOT)},`,
      `  binary: ${JSON.stringify(fakeAgyPath)},`,
      '});',
      'process.stdout.write(JSON.stringify({ count: res.suggestions.length }));',
      '',
    ].join('\n'),
    'utf8',
  );

  const procStart = Date.now();
  const procRes = await runProcessAsync(process.execPath, [childDriverPath], { timeoutMs: 5000 });
  const procElapsedMs = Date.now() - procStart;

  assert.equal(procRes.code, 0, `driver 应正常退出，stderr=${procRes.stderr}`);
  assert.equal(JSON.parse(procRes.stdout).count, 1);
  assert.ok(procElapsedMs < 2000, `短生命周期父进程不应等待 2500ms 后台清理完成，实际耗时 ${procElapsedMs}ms`);
  assert.equal(fs.existsSync(markerFile), false, '父进程退出瞬间后台清理尚未完成，证明未阻塞等待');

  // 轮询等待后台 detached 清理子进程完成并写入标记文件
  const waitDeadline = Date.now() + 5000;
  while (!fs.existsSync(markerFile) && Date.now() < waitDeadline) {
    await new Promise(
      /** 轮询间隔 */
      (resolve) => setTimeout(resolve, 50),
    );
  }
  assert.equal(fs.existsSync(markerFile), true, '后台 detached 清理子进程应在父进程退出后完成清理');
  assert.ok(fs.readFileSync(markerFile, 'utf8').includes(ephemeralCid));
});

test('UUID 防穿越、文件锁互斥/过期清理、并发槽位与索引裁剪', async (t) => {
  const dataDir = createTempDir(t);

  // UUID 严格校验防路径穿越
  assert.equal(
    validateConversationId('11111111-2222-4333-8444-555555555555'),
    '11111111-2222-4333-8444-555555555555',
  );
  assert.throws(
    /** 拒绝路径穿越输入 */
    () => validateConversationId('../../../etc/passwd'),
  );
  assert.throws(
    /** 拒绝非 UUID 输入 */
    () => validateConversationId('not-a-uuid'),
  );

  // 文件锁互斥与释放
  const lock1 = tryAcquireLockSync(dataDir, 'unit-lock');
  assert.equal(lock1.acquired, true);
  const lock2 = tryAcquireLockSync(dataDir, 'unit-lock');
  assert.equal(lock2.acquired, false);
  lock1.release();
  const lock3 = tryAcquireLockSync(dataDir, 'unit-lock');
  assert.equal(lock3.acquired, true);
  lock3.release();

  // 过期锁自动清理恢复
  const staleLock = tryAcquireLockSync(dataDir, 'stale-lock');
  assert.equal(staleLock.acquired, true);
  const oldTime = new Date(Date.now() - 10_000);
  fs.utimesSync(staleLock.lockPath, oldTime, oldTime);
  const recovered = tryAcquireLockSync(dataDir, 'stale-lock', { staleMs: 1000 });
  assert.equal(recovered.acquired, true);
  recovered.release();

  // 并发槽位上限控制（limit = 2）
  const slotHolders = [
    tryAcquireLockSync(dataDir, 'slot-0'),
    tryAcquireLockSync(dataDir, 'slot-1'),
  ];
  assert.equal(slotHolders[0].acquired, true);
  assert.equal(slotHolders[1].acquired, true);
  const blockedSlot = await withWorkerSlot(
    dataDir,
    2,
    /** 不应执行到的占位回调 */
    () => 'should-not-run',
    { waitMs: 60, retryIntervalMs: 20 },
  );
  assert.equal(blockedSlot.acquired, false);
  slotHolders[0].release();
  const acquiredSlot = await withWorkerSlot(
    dataDir,
    2,
    /** 获取空闲槽位后执行的回调 */
    () => 'ok-slot',
    { waitMs: 200, retryIntervalMs: 20 },
  );
  assert.equal(acquiredSlot.acquired, true);
  assert.equal(acquiredSlot.value, 'ok-slot');
  slotHolders[1].release();

  // 异步等待锁序列化执行
  const order = [];
  await Promise.all([
    withFileLock(
      dataDir,
      'serial-test',
      /** 第一位持锁任务 */
      async () => {
        order.push('start-1');
        await new Promise(
          /**
           * 模拟短时间临界区耗时。
           * @param {() => void} resolve 定时器兑现回调
           */
          (resolve) => setTimeout(resolve, 40),
        );
        order.push('end-1');
      },
      { waitMs: 500, retryIntervalMs: 10 },
    ),
    withFileLock(
      dataDir,
      'serial-test',
      /** 第二位等待持锁任务 */
      async () => {
        order.push('start-2');
        order.push('end-2');
      },
      { waitMs: 500, retryIntervalMs: 10 },
    ),
  ]);
  assert.equal(order.length, 4);
  assert.ok(
    (order[0] === 'start-1' && order[1] === 'end-1') || (order[0] === 'start-2' && order[1] === 'end-2'),
    '并发任务必须互斥串行执行',
  );

  // 索引最多保留 20 条最近会话
  for (let i = 1; i <= 25; i += 1) {
    const suffix = String(i).padStart(12, '0');
    const cid = `11111111-2222-4333-8444-${suffix}`;
    saveThreadState(dataDir, cid, {
      title: `会话 ${i}`,
      status: 'ready',
      cwd: `/tmp/project-${i}`,
      suggestions: [{ id: 's1', tag: '继续', prompt: `第 ${i} 条提示词`, reason: '测试' }],
      updatedAt: 1700000000000 + i * 1000,
    });
  }
  const index = readIndex(dataDir);
  assert.equal(Object.keys(index.conversations).length, MAX_RECENT_CONVERSATIONS);
  assert.equal(index.latestConversationId, '11111111-2222-4333-8444-000000000025');
  assert.equal(index.conversations['11111111-2222-4333-8444-000000000025'].cwd, '/tmp/project-25');
});

test('Stop Hook 快速标记 generating、事件过滤与 Worker 状态流转', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'plugin-data');
  const appDataDir = path.join(root, '.gemini', 'antigravity');
  const cid = '22222222-3333-4444-8555-666666666666';
  const transcriptPath = path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);

  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });
  fs.writeFileSync(pbtxtPath, 'title:"⚙️ 插件｜测试 Hook 流转"\n', 'utf8');
  fs.writeFileSync(
    transcriptPath,
    [
      JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 1, content: '帮我写完后端接口' }),
      JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 2, content: '后端接口已写完，需要我运行测试吗？' }),
    ].join('\n'),
    'utf8',
  );

  const spawnedPayloads = [];
  /**
   * 拦截 detached 派生调用以便断言载荷而不实际起进程。
   * @param {Record<string, unknown>} payload 派生给 worker 的载荷
   */
  const mockSpawner = (payload) => {
    spawnedPayloads.push(payload);
  };

  // 防递归与无效事件过滤
  assert.equal(
    handleHookEvent({ hookEventName: 'Stop', conversationId: cid, transcriptPath }, {
      dataDir,
      env: { AGY_NEXT_PROMPT_WORKER: '1' },
      spawnWorker: mockSpawner,
      ensureOverlay: false,
    }).dispatched,
    false,
  );
  assert.equal(
    handleHookEvent({ hookEventName: 'Stop', conversationId: cid, transcriptPath, continuationActive: true }, {
      dataDir,
      env: {},
      spawnWorker: mockSpawner,
      ensureOverlay: false,
    }).dispatched,
    false,
  );
  assert.equal(
    handleHookEvent({ hookEventName: 'Stop', conversationId: cid, transcriptPath, fullyIdle: false }, {
      dataDir,
      env: {},
      spawnWorker: mockSpawner,
      ensureOverlay: false,
    }).dispatched,
    false,
  );
  assert.equal(
    handleHookEvent({ hookEventName: 'Stop', conversationId: cid, transcriptPath, terminationReason: 'USER_CANCELED' }, {
      dataDir,
      env: {},
      spawnWorker: mockSpawner,
      ensureOverlay: false,
    }).dispatched,
    false,
  );

  // 正常 Stop 事件应立即将状态标为 generating 并更新最新会话索引
  const dispatched = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/demo-app' },
    { dataDir, env: {}, spawnWorker: mockSpawner, ensureOverlay: false },
  );
  assert.equal(dispatched.dispatched, true);
  assert.equal(spawnedPayloads.length, 1);

  const generatingState = readThreadState(dataDir, cid);
  assert.equal(generatingState.status, 'generating');
  assert.equal(readIndex(dataDir).latestConversationId, cid);

  // 执行 Worker：使用 mock predictor 生成 ready 状态
  let predictCallCount = 0;
  /**
   * 模拟独立预测模型返回 2 条建议。
   * @returns {Promise<{ suggestions: Array<Record<string, string>>, modelUsed: string, durationMs: number, ephemeralConversationId: null }>} 模拟预测结果
   */
  const fakePredictor = async () => {
    predictCallCount += 1;
    return {
      suggestions: [
        { id: 's1', tag: '跑测试', prompt: '直接运行 npm test 验证所有用例', reason: '确认接口通过' },
        { id: 's2', tag: '查边界', prompt: '顺便检查下异常参数有没有遗漏', reason: '补充防御边界' },
      ],
      modelUsed: 'gemini-helium-low',
      durationMs: 320,
      ephemeralConversationId: null,
    };
  };

  const readyState = await runWorker(spawnedPayloads[0], {
    dataDir,
    pluginRoot: PLUGIN_ROOT,
    predictor: fakePredictor,
    settleDelayMs: 0,
    env: {},
  });
  assert.equal(readyState.status, 'ready');
  assert.equal(readyState.title, '⚙️ 插件｜测试 Hook 流转');
  assert.equal(readyState.suggestions.length, 2);
  assert.equal(predictCallCount, 1);

  // 相同 transcript 再次触发 Hook：Hook 交由后台 Worker 落盘稳定后再去重，Worker 应跳过模型调用并恢复 ready
  const secondDispatch = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/demo-app' },
    { dataDir, env: {}, spawnWorker: mockSpawner, ensureOverlay: false },
  );
  assert.equal(secondDispatch.dispatched, true);
  assert.equal(spawnedPayloads.length, 2);

  const dedupedState = await runWorker(spawnedPayloads[1], {
    dataDir,
    pluginRoot: PLUGIN_ROOT,
    predictor: fakePredictor,
    settleDelayMs: 0,
    env: {},
  });
  assert.equal(dedupedState.status, 'ready');
  assert.equal(dedupedState.suggestions.length, 2);
  assert.equal(predictCallCount, 1);
});

/** 同一组客户端请求分别验证源码入口与离线包的延迟加载及接管行为。 */
async function verifyStdio(t, bundled = false) {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'mcp-data');
  const htmlPath = path.join(root, 'panel.html');
  const cid = '33333333-4444-4555-8666-777777777777';

  fs.writeFileSync(htmlPath, '<!doctype html><html><body><div id="app">Next Prompt Panel</div></body></html>', 'utf8');
  saveThreadState(dataDir, cid, {
    title: '🚀 接口｜验证 MCP 握手',
    client: 'desktop',
    status: 'ready',
    model: 'gemini-helium-low',
    durationMs: 420,
    suggestions: [
      { id: 's1', tag: '直接运行', prompt: '现在跑一遍完整回归测试', reason: '验证无回归' },
      { id: 's2', tag: '补充文档', prompt: '顺便补充一下配置说明', reason: '便于后续维护' },
    ],
    updatedAt: 1700000100000,
  });

  const serverScript = bundled
    ? path.join(root, 'dist', 'mcp-server.mjs')
    : path.join(PLUGIN_ROOT, 'src', 'mcp-server.mjs');
  if (bundled) {
    await buildMcpBundle(serverScript);
    fs.cpSync(path.join(PLUGIN_ROOT, 'locales'), path.join(root, 'locales'), { recursive: true });
    // 错误的客户端能力必须在首次握手时就被 SDK 拒绝，不能等到调用工具时才断开。
    const invalid = spawnSync(process.execPath, [serverScript, `--data-dir=${dataDir}`], {
      env: { ...process.env, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' },
      input: JSON.stringify({
        jsonrpc: '2.0', method: 'initialize', id: 0,
        params: {
          protocolVersion: '2025-06-18',
          capabilities: { roots: { listChanged: 'invalid' } },
          clientInfo: { name: 'test', version: '1' },
        },
      }) + '\n',
      encoding: 'utf8',
      timeout: 5000,
    });
    assert.equal(invalid.status, 0, invalid.stderr);
    assert.ok(JSON.parse(invalid.stdout).error);
  }
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [serverScript, `--data-dir=${dataDir}`],
    env: {
      ...process.env,
      AGY_NEXT_PROMPT_PANEL_HTML: htmlPath,
      AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1',
    },
  });
  const client = new Client({
    name: 'backend-test-client',
    version: '0.1.0',
  });

  t.after(
    /**
     * 测试结束后关闭 MCP 客户端与子进程传输通道。
     */
    async () => {
      await client.close();
    },
  );

  await client.connect(transport);

  // 1. 验证 tools/list 契约与 _meta
  const toolsResult = await client.listTools();
  const toolMap = new Map(
    toolsResult.tools.map(
      /**
       * 以工具名为键映射工具定义对象。
       * @param {Record<string, unknown>} tool 工具定义
       * @returns {[string, Record<string, unknown>]} 键值对
       */
      (tool) => [tool.name, tool],
    ),
  );

  const openTool = toolMap.get('open_next_prompt');
  assert.ok(openTool, '应注册 open_next_prompt 工具');
  assert.equal(openTool._meta?.ui?.resourceUri, PANEL_RESOURCE_URI);
  assert.deepEqual(openTool._meta?.['com.google.antigravity/ui']?.entrypoints, [
    { type: 'aux_pane', title: 'Next Prompt' },
  ]);

  for (const appToolName of ['get_suggestions', 'regenerate_suggestions', 'update_settings', 'dismiss_suggestions']) {
    const appTool = toolMap.get(appToolName);
    assert.ok(appTool, `应注册 App-only 工具 ${appToolName}`);
    assert.deepEqual(appTool._meta?.ui?.visibility, ['app']);
  }

  // 2. 验证 resources/list 与 resources/read
  const resourcesResult = await client.listResources();
  const panelRes = resourcesResult.resources.find(
    /**
     * 查找面板资源条目。
     * @param {{ uri: string }} r 资源对象
     * @returns {boolean} 是否匹配面板 URI
     */
    (r) => r.uri === PANEL_RESOURCE_URI,
  );
  assert.ok(panelRes, '应列出 ui://next-prompt/panel.html 资源');
  assert.equal(panelRes.mimeType, PANEL_MIME_TYPE);
  assert.equal(panelRes._meta?.ui?.prefersBorder, false);

  const [readRes, afterTools, afterResources] = await Promise.all([
    client.readResource({ uri: PANEL_RESOURCE_URI }),
    client.listTools(),
    client.listResources(),
  ]);
  assert.deepEqual(afterTools, toolsResult, '接管后工具定义不得变化');
  assert.deepEqual(afterResources, resourcesResult, '接管后资源定义不得变化');
  assert.equal(readRes.contents.length, 1);
  assert.equal(readRes.contents[0].mimeType, PANEL_MIME_TYPE);
  assert.ok(readRes.contents[0].text.includes('Next Prompt Panel'));
  assert.equal(readRes.contents[0]._meta?.ui?.prefersBorder, false);

  // 3. 验证 open_next_prompt({}) 返回符合 PanelPayload 契约的 structuredContent
  const openRes = await client.callTool({ name: 'open_next_prompt', arguments: {} });
  assert.equal(openRes.isError, undefined);
  const openPayload = openRes.structuredContent;
  assert.equal(openPayload.latestConversationId, cid);
  assert.equal(openPayload.active.conversationId, cid);
  assert.equal(openPayload.active.title, '🚀 接口｜验证 MCP 握手');
  assert.equal(openPayload.active.status, 'ready');
  assert.equal(openPayload.active.suggestions.length, 2);
  assert.equal(openPayload.active.model, 'gemini-helium-low');
  assert.equal(openPayload.active.fingerprint, undefined, 'active 不应泄露内部 fingerprint 字段');
  assert.equal(openPayload.active.transcriptPath, undefined, 'active 不应泄露内部 transcriptPath 字段');
  assert.equal(openPayload.recentConversations.length, 1);
  assert.equal(openPayload.recentConversations[0].suggestionCount, 2);
  assert.equal(openPayload.settings.model, 'gemini-helium-low');
  assert.equal(openPayload.settings.availableModels.length, 5);
  assert.equal(typeof openPayload.serverTime, 'number');

  // 4. 验证 get_suggestions
  const getRes = await client.callTool({ name: 'get_suggestions', arguments: { conversationId: cid } });
  assert.equal(getRes.structuredContent.active.conversationId, cid);
  assert.equal(getRes.structuredContent.active.suggestions.length, 2);

  // 5. 验证 update_settings（含三端开关与 overlayShortcuts 同步与返回值校验）
  const updateRes = await client.callTool({
    name: 'update_settings',
    arguments: {
      enabled: true,
      enableApp: true,
      enableCli: true,
      enableIde: false,
      model: 'gemini-helium-high',
      suggestionCount: 2,
      overlayOptimizeAnchorEnabled: false,
      overlayShortcuts: { regenerate: 'ctrl+opt+r', toggleCollapsed: '' },
    },
  });
  assert.equal(updateRes.structuredContent.settings.enableApp, true);
  assert.equal(updateRes.structuredContent.settings.enableCli, true);
  assert.equal(updateRes.structuredContent.settings.enableIde, false);
  assert.equal(updateRes.structuredContent.settings.model, 'gemini-helium-high');
  assert.equal(updateRes.structuredContent.settings.suggestionCount, 2);
  assert.equal(updateRes.structuredContent.settings.overlayOptimizeAnchorEnabled, false);
  assert.equal(updateRes.structuredContent.settings.overlayShortcuts.regenerate, 'ctrl+opt+r');
  assert.equal(updateRes.structuredContent.settings.overlayShortcuts.toggleCollapsed, '');
  assert.equal(updateRes.structuredContent.settings.overlayShortcuts.tabApp, 'rcmd+a');
  assert.equal(updateRes.structuredContent.settings.defaultOverlayShortcuts.regenerate, 'rcmd+r');

  // 6. 验证 dismiss_suggestions
  const dismissRes = await client.callTool({
    name: 'dismiss_suggestions',
    arguments: { conversationId: cid },
  });
  assert.equal(dismissRes.structuredContent.active.status, 'idle');
  assert.deepEqual(dismissRes.structuredContent.active.suggestions, []);
  assert.equal(dismissRes.structuredContent.recentConversations[0].suggestionCount, 0);

  // 验证直接通过 buildPanelPayload 读取与 MCP 返回一致
  const directPayload = buildPanelPayload(dataDir, { conversationId: cid });
  assert.equal(directPayload.active.status, 'idle');
}

test('源码 MCP 端到端握手、资源与工具契约', verifyStdio);
test('离线 MCP 枚举后并发接管、资源与工具契约',
  /** 在临时目录构建真实单文件服务。 */
  async (t) => verifyStdio(t, true),
);

test('共享 MCP 并发选主、会话隔离、首客户端退出、故障恢复与回收', {
  skip: process.platform !== 'darwin' || typeof process.execve !== 'function', timeout: 30000,
},
/** 在临时目录启动真实转发器，所有测试连接都使用相同的初始请求编号。 */
async (t) => {
  const root = fs.realpathSync(createTempDir(t));
  const entry = path.join(root, 'dist', 'mcp-server.mjs');
  await buildMcpBundle(entry);
  buildMcpRelay(path.join(root, 'dist', 'mcp-relay'));
  fs.cpSync(path.join(PLUGIN_ROOT, 'locales'), path.join(root, 'locales'), { recursive: true });
  const clients = [];
  /** 核对指定测试目录的服务端进程，不依赖实现内部计数器。 */
  function daemons() {
    const pids = [];
    for (const line of execFileSync('/bin/ps', ['-axww', '-o', 'pid=,command='], { encoding: 'utf8' }).split('\n')) {
      if (line.includes(entry + ' --np-shared ')) pids.push(Number(line.trim().split(/\s+/)[0]));
    }
    return pids;
  }
  /** 每条连接使用不同面板内容，验证同编号并发请求不会串流或共享环境。 */
  async function open(id, dir = 'data', direct = false) {
    const html = path.join(root, id + '.html');
    const text = id + '界'.repeat(80000);
    fs.writeFileSync(html, text);
    const client = new Client({ name: id, version: '1' });
    clients.push(client);
    await client.connect(new StdioClientTransport({
      command: process.execPath, args: [entry, '--data-dir=' + path.join(root, dir)],
      env: {
        AGY_NEXT_PROMPT_DISABLE_SHARED: direct ? '1' : '0',
        AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1', AGY_NEXT_PROMPT_PANEL_HTML: html,
      },
    }));
    assert.ok((await client.listTools()).tools.length);
    assert.equal((await client.readResource({ uri: 'ui://next-prompt/panel.html' })).contents[0].text, text);
    return client;
  }
  try {
    const [first, second, third] = await Promise.all([open('A'), open('B'), open('C')]);
    const original = daemons();
    assert.equal(original.length, 1);
    await first.close();
    await Promise.all([second.ping(), third.ping()]);
    assert.deepEqual(daemons(), original);
    const direct = await open('D', 'data', true);
    assert.deepEqual(daemons(), original);
    await direct.close();
    const other = await open('E', 'other');
    assert.equal(daemons().length, 2);
    process.kill(original[0], 'SIGTERM');
    await delay(250);
    await other.ping();
    const replacement = await open('F');
    await replacement.ping();
    assert.equal(daemons().length, 2);
    assert.ok(!daemons().includes(original[0]));
  } finally {
    for (const client of clients) await client.close();
  }
  await delay(5500);
  assert.deepEqual(daemons(), []);
});

test('hook 子进程标准输入输出、面板降级 HTML 与 regenerate_suggestions 派生验证', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'regen-data');
  const cid = '44444444-5555-4666-8777-888888888888';

  // 1. 验证缺失 dist/panel.html 时降级返回最小提示 HTML 而不抛异常
  const fallbackHtml = loadPanelHtml(path.join(root, 'empty-plugin-root'), {});
  assert.ok(fallbackHtml.includes('<!doctype html>'));
  assert.ok(fallbackHtml.includes('npm run build:ui'));

  // 2. 验证 hook 子进程对被过滤事件快速返回 {} 且退出码为 0
  const hookScript = path.join(PLUGIN_ROOT, 'src', 'hook.mjs');
  const startedAt = Date.now();
  const proc = spawnSync(
    process.execPath,
    [hookScript, 'hook', `--data-dir=${dataDir}`],
    {
      input: JSON.stringify({
        hookEventName: 'Stop',
        conversationId: cid,
        cwd: '/tmp/agy-next-prompt-self-test',
        terminationReason: 'END_TURN',
      }),
      encoding: 'utf8',
      timeout: 5000,
    },
  );
  assert.equal(proc.status, 0);
  assert.equal(proc.stdout.trim(), '{}');
  assert.ok(Date.now() - startedAt < 2000, 'Hook 应快速返回避免阻塞对话');

  // 3. 通过 InMemoryTransport 验证 regenerate_suggestions 置为 generating 并异步派生 worker
  const spawned = [];
  const server = createNextPromptServer({
    dataDir,
    pluginRoot: PLUGIN_ROOT,
    /**
     * 记录后台派生参数而不真正启动子进程。
     * @param {Record<string, unknown>} payload 任务载荷
     */
    spawnWorker: (payload) => {
      spawned.push(payload);
    },
  });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'regen-test-client', version: '0.1.0' });
  t.after(
    /** 关闭内存 MCP 客户端与服务端连接 */
    async () => {
      await client.close();
      await server.close();
    },
  );
  await server.connect(serverTransport);
  await client.connect(clientTransport);

  // 无历史会话时调用 regenerate_suggestions 不报错
  const emptyRegen = await client.callTool({ name: 'regenerate_suggestions', arguments: {} });
  assert.equal(emptyRegen.isError, undefined);
  assert.equal(emptyRegen.structuredContent.active, null);
  assert.equal(spawned.length, 0);

  // 写入会话后调用 regenerate_suggestions 应立即返回 generating 并派生 force: true 任务
  saveThreadState(dataDir, cid, {
    title: '🔧 测试｜验证重新生成',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: '旧建议', reason: '旧' }],
  });
  const regenRes = await client.callTool({ name: 'regenerate_suggestions', arguments: {} });
  assert.equal(regenRes.isError, undefined);
  assert.equal(regenRes.structuredContent.active.conversationId, cid);
  assert.equal(regenRes.structuredContent.active.status, 'generating');
  assert.equal(spawned.length, 1);
  assert.equal(spawned[0].conversationId, cid);
  assert.equal(spawned[0].force, true);
});

test('桌面悬浮窗配置、未展开占位符防御与 overlay 同步逻辑验证', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'overlay-data');
  const fakePluginRoot = path.join(root, 'plugin');
  const fakeAppPath = path.join(root, 'Applications', 'NextPrompt.app');
  const testOverlayEnv = { OVERLAY_APP_PATH: fakeAppPath };
  const fakeBin = getOverlayBinaryPath(fakePluginRoot, testOverlayEnv);
  assert.equal(fakeBin, path.join(fakeAppPath, 'Contents', 'MacOS', 'NextPrompt'));
  fs.mkdirSync(path.dirname(fakeBin), { recursive: true });
  fs.writeFileSync(fakeBin, '#!/bin/sh\n', 'utf8');

  // 1a. 验证向后兼容旧版 NextPromptOverlay.app 包路径解析
  const legacyAppPath = path.join(root, 'Applications', 'NextPromptOverlay.app');
  const legacyBin = path.join(legacyAppPath, 'Contents', 'MacOS', 'NextPromptOverlay');
  fs.mkdirSync(path.dirname(legacyBin), { recursive: true });
  fs.writeFileSync(legacyBin, '#!/bin/sh\n', 'utf8');
  assert.equal(getOverlayBinaryPath(fakePluginRoot, { OVERLAY_APP_PATH: legacyAppPath }), legacyBin);

  // 1. 验证默认开启 overlayEnabled 且未展开占位符 ${PLUGIN_DATA} 会被安全跳过
  const cfg = loadConfig(dataDir);
  assert.equal(cfg.overlayEnabled, true);
  assert.equal(resolveDataDir('${PLUGIN_DATA}', { AGY_NEXT_PROMPT_DATA: dataDir }), dataDir);

  // 2. 验证环境变量 AGY_NEXT_PROMPT_DISABLE_OVERLAY=1 阻止自动拉起
  const disabledRes = ensureOverlayRunning(dataDir, fakePluginRoot, {
    env: { ...testOverlayEnv, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' },
  });
  assert.equal(disabledRes.started, false);
  assert.equal(disabledRes.reason, 'disabled_by_env');

  // 3. 验证 mock spawner 正常拉起悬浮窗并透传 --data-dir 与 --plugin-root
  const launched = [];
  const startRes = ensureOverlayRunning(dataDir, fakePluginRoot, {
    env: testOverlayEnv,
    nodeBin: '/usr/local/bin/node',
    /**
     * 模拟子进程启动并记录调用参数。
     * @param {string} bin 可执行路径
     * @param {string[]} args 参数列表
     * @returns {{ pid: number, unref: () => void }} 模拟子进程句柄
     */
    spawner: (bin, args) => {
      launched.push({ bin, args });
      return {
        pid: 999999,
        /** 模拟 unref 句柄 */
        unref: () => {},
      };
    },
  });
  if (process.platform === 'darwin') {
    assert.equal(startRes.started, true);
    assert.equal(launched.length, 1);
    assert.equal(launched[0].bin, fakeBin);
    assert.ok(launched[0].args.includes('--data-dir'));
    assert.ok(launched[0].args.includes(dataDir));

    // 3a. 存在完整 .app Bundle（含 Info.plist）时优先走 /usr/bin/open -g -n -a 避免继承宿主 TCC 责任进程
    fs.writeFileSync(path.join(fakeAppPath, 'Contents', 'Info.plist'), '<plist/>', 'utf8');
    const lsLaunched = [];
    const lsRes = ensureOverlayRunning(dataDir, fakePluginRoot, {
      env: testOverlayEnv,
      nodeBin: '/usr/local/bin/node',
      /**
       * 模拟 LaunchServices 启动并记录调用参数。
       * @param {string} bin 可执行路径
       * @param {string[]} args 参数列表
       * @returns {{ pid: number, unref: () => void }} 模拟句柄
       */
      spawner: (bin, args) => {
        lsLaunched.push({ bin, args });
        return {
          pid: 999998,
          /** 模拟 unref 句柄 */
          unref: () => {},
        };
      },
    });
    assert.equal(lsRes.started, true);
    assert.equal(lsRes.viaLaunchServices, true);
    assert.equal(lsLaunched.length, 1);
    assert.equal(lsLaunched[0].bin, '/usr/bin/open');
    assert.deepEqual(lsLaunched[0].args.slice(0, 5), ['-g', '-n', '-a', fakeAppPath, '--args']);
    assert.ok(lsLaunched[0].args.includes(dataDir));
  }

  // 4. 验证 update_settings 切换 overlayEnabled 会触发 syncOverlay 回调并保持选中会话
  const syncCalls = [];
  const cidA = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
  const cidB = 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff';
  saveThreadState(dataDir, cidA, { title: '历史会话 A', status: 'ready', updatedAt: 1000 });
  saveThreadState(dataDir, cidB, { title: '最新会话 B', status: 'ready', updatedAt: 2000 });

  const server = createNextPromptServer({
    dataDir,
    pluginRoot: fakePluginRoot,
    env: {},
    /**
     * 记录悬浮窗启停同步调用。
     * @param {string} dir 数据目录
     * @param {string} pRoot 插件根目录
     * @param {Record<string, unknown>} nextCfg 最新配置
     */
    syncOverlay: (dir, pRoot, nextCfg) => {
      syncCalls.push({ dir, pRoot, overlayEnabled: nextCfg.overlayEnabled });
    },
  });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'overlay-test-client', version: '0.1.0' });
  t.after(
    /** 关闭内存 MCP 连接 */
    async () => {
      await client.close();
      await server.close();
    },
  );
  await server.connect(serverTransport);
  await client.connect(clientTransport);

  const toggleOff = await client.callTool({
    name: 'update_settings',
    arguments: { overlayEnabled: false, conversationId: cidA },
  });
  assert.equal(toggleOff.isError, undefined);
  assert.equal(toggleOff.structuredContent.settings.overlayEnabled, false);
  assert.equal(toggleOff.structuredContent.active.conversationId, cidA);
  assert.equal(syncCalls.length, 1);
  assert.equal(syncCalls[0].overlayEnabled, false);

  const status = getOverlayStatus(dataDir, fakePluginRoot);
  assert.equal(status.running, false);
  assert.equal(syncOverlayWithConfig(dataDir, fakePluginRoot, { overlayEnabled: false }).action, 'stop');
});

test('单次合并调用（会话标题 + 下一步建议）校验、外部改名保护与 pbtxt 写回验证', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'next-data');
  const titleDataDir = path.join(root, 'title-data');
  const appDataDir = path.join(root, '.gemini', 'antigravity');
  const cid = '55555555-6666-4777-8888-999999999999';

  // 1. 标题格式校验与项目前缀去重（含无 \uFE0F 变体符归一化与旧开发图标迁移判定）
  assert.equal(validateTitleCandidate({ action: 'rename', title: '🛠️ 悬浮窗｜单次合并调用', reason: '主线' }, '')?.title, '🛠️ 悬浮窗｜单次合并调用');
  assert.equal(validateTitleCandidate({ action: 'rename', title: '🛠 悬浮窗｜无变体符兼容', reason: '兼容' }, '')?.title, '🛠️ 悬浮窗｜无变体符兼容');
  assert.equal(validateTitleCandidate({ action: 'rename', title: '⚙ 本地代理｜无变体符兼容', reason: '兼容' }, '')?.title, '⚙️ 本地代理｜无变体符兼容');
  assert.equal(validateTitleCandidate({ action: 'rename', title: `🛠 ${'a'.repeat(22)}｜${'b'.repeat(22)}`, reason: '补齐后超48字符' }, ''), null);
  assert.equal(needsFormatMigration('🧩 悬浮窗｜旧图标迁移'), true);
  assert.equal(needsFormatMigration('🛠️ 悬浮窗｜已迁移标题'), false);
  assert.equal(validateTitleCandidate({ action: 'rename', title: '缺少emoji｜结构', reason: '坏' }, ''), null);
  assert.equal(validateTitleCandidate({ action: 'rename', title: '🛠️ 含路径｜/Users/test', reason: '坏' }, ''), null);
  assert.equal(
    normalizeTitleProjectPrefix({ action: 'rename', title: '🛠️ Maple 邮箱登录｜修复过期', reason: '' }, 'Maple').title,
    '🛠️ 邮箱登录｜修复过期',
  );
  assert.equal(replacePbtxtTitle('pinned: true', '🛠️ 新标题｜目标'), 'title:"🛠️ 新标题｜目标" pinned: true');

  // 2. 准备 transcript 与初始 pbtxt，通过单次合并 worker 同时更新标题并生成建议
  const transcriptPath = path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });
  fs.writeFileSync(pbtxtPath, 'title:"旧标题"', 'utf8');
  fs.writeFileSync(
    transcriptPath,
    [
      JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 1, content: '<USER_REQUEST>把标题生成和提示词预测合并成一次调用</USER_REQUEST>' }),
      JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 2, content: '已设计好合并提示词方案，准备开始写入代码。' }),
    ].join('\n'),
    'utf8',
  );

  let modelCalls = 0;
  let capturedContext = null;
  /**
   * 模拟单次合并模型调用，同时返回 titleCandidate 与 suggestions。
   * @param {{ context: Record<string, unknown> }} params 预测入参
   * @returns {Promise<Record<string, unknown>>} 合并返回结果
   */
  const fakeCombinedPredictor = async (params) => {
    modelCalls += 1;
    capturedContext = params.context;
    return {
      titleCandidate: { action: 'rename', title: '🛠️ agy-next-prompt｜合并标题调用', reason: '单次合并维护' },
      suggestions: [
        { id: 's1', tag: '跑测试', prompt: '先运行 npm test 验证单次合并调用逻辑', reason: '验证合并主线' },
      ],
      modelUsed: 'gemini-helium-low',
      durationMs: 410,
      ephemeralConversationId: null,
      usage: { input_tokens: 5200, output_tokens: 320 },
    };
  };

  const res1 = await runWorker(
    { conversationId: cid, dataDir, appDataDir, transcriptPath, client: 'desktop', force: true, skipDelay: true },
    { dataDir, titleDataDir, pluginRoot: PLUGIN_ROOT, predictor: fakeCombinedPredictor, settleDelayMs: 0, env: {} },
  );
  assert.equal(modelCalls, 1, '合并模式应只触发 1 次模型调用');
  assert.equal(capturedContext.title_enabled, true);
  assert.equal(res1.status, 'ready');
  assert.equal(res1.title, '🛠️ agy-next-prompt｜合并标题调用');
  assert.equal(res1.suggestions.length, 1);
  assert.ok(fs.readFileSync(pbtxtPath, 'utf8').includes('title:"🛠️ agy-next-prompt｜合并标题调用"'));
  assert.equal(readTitleThreadState(titleDataDir, cid).last_generated_title, '🛠️ agy-next-prompt｜合并标题调用');

  // 3. 模拟用户外部手动改名：下次检查应自动加锁保护，不再覆盖用户标题
  fs.writeFileSync(pbtxtPath, 'title:"用户手工固定标题"', 'utf8');
  const eligibility = evaluateTitleEligibility({
    conversationId: cid,
    titleDataDir,
    meta: { title: '用户手工固定标题', archived: false, isSubagent: false },
    applyLockOnExternalRename: true,
  });
  assert.equal(eligibility.eligible, false);
  assert.equal(eligibility.reason, 'manual_title');
  assert.equal(readTitleThreadState(titleDataDir, cid).locked, true);
});

test('双插件自动互斥：combinedTitle 标记、同轮防重与并发防覆写', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'next-data');
  const titleDataDir = path.join(root, 'title-data');
  const appDataDir = path.join(root, '.gemini', 'antigravity');
  const cid = '77777777-8888-4999-8aaa-bbbbbbbbbbbb';
  const transcriptPath = path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });
  fs.writeFileSync(transcriptPath, '', 'utf8');
  fs.writeFileSync(pbtxtPath, 'title:"🛠️ 互斥保护｜自动让位"', 'utf8');

  // 1. handleHookEvent 开启 enableCombinedTitle 时在 generating 状态写入 combinedTitle: true
  const spawned = [];
  const resOn = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/demo' },
    {
      dataDir,
      env: {},
      ensureOverlay: false,
      /**
       * 模拟派生后台 worker，避免测试触发真实子进程。
       * @param {Record<string, unknown>} payload 任务载荷
       */
      spawnWorker: (payload) => { spawned.push(payload); },
    },
  );
  assert.equal(resOn.dispatched, true);
  assert.equal(spawned.length, 1);
  const stateOn = readThreadState(dataDir, cid);
  assert.equal(stateOn.status, 'generating');
  assert.equal(stateOn.combinedTitle, true);

  // 2. 关闭 enableCombinedTitle 时应写入 combinedTitle: false，让 agy-title 接管
  saveConfigPatch(dataDir, { enableCombinedTitle: false });
  saveThreadState(dataDir, cid, { status: 'ready', updatedAt: 0 });
  handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/demo' },
    {
      dataDir,
      env: {},
      ensureOverlay: false,
      /**
       * 模拟派生后台 worker。
       * @param {Record<string, unknown>} payload 任务载荷
       */
      spawnWorker: (payload) => { spawned.push(payload); },
    },
  );
  const stateOff = readThreadState(dataDir, cid);
  assert.equal(stateOff.status, 'generating');
  assert.equal(stateOff.combinedTitle, false);

  // 3. 同用户轮次已有合规标题时，fromHook 下 evaluateTitleEligibility 返回 same_user_turn
  const threadStatePath = path.join(titleDataDir, 'threads', `${cid}.json`);
  fs.mkdirSync(path.dirname(threadStatePath), { recursive: true });
  fs.writeFileSync(
    threadStatePath,
    JSON.stringify({
      last_seen_title: '🛠️ 互斥保护｜自动让位',
      last_generated_title: '🛠️ 互斥保护｜自动让位',
      last_turn_id: '12',
      policy_version: 1,
    }),
    'utf8',
  );
  const sameTurn = evaluateTitleEligibility({
    conversationId: cid,
    titleDataDir,
    meta: { title: '🛠️ 互斥保护｜自动让位', archived: false, isSubagent: false },
    latestTurnId: '12',
    fromHook: true,
  });
  assert.equal(sameTurn.eligible, false);
  assert.equal(sameTurn.reason, 'same_user_turn');

  // 4. applyCombinedTitleResult 在执行期间检测到外部标题变更或同轮已写入时拒绝覆写
  const staleRes = await applyCombinedTitleResult({
    conversationId: cid,
    rawTitleCandidate: { action: 'rename', title: '🛠️ 并发覆写｜不应生效', reason: '竞态' },
    currentTitle: '旧标题',
    projectHint: '',
    projectId: '',
    latestTurnId: '15',
    fromHook: true,
    appDataDir,
    titleDataDir,
    env: {},
  });
  assert.equal(staleRes.status, 'stale_title_skipped');
  assert.equal(staleRes.title, '🛠️ 互斥保护｜自动让位');
  assert.ok(fs.readFileSync(pbtxtPath, 'utf8').includes('🛠️ 互斥保护｜自动让位'));

  const sameTurnApply = await applyCombinedTitleResult({
    conversationId: cid,
    rawTitleCandidate: { action: 'rename', title: '🛠️ 并发覆写｜不应生效', reason: '竞态' },
    currentTitle: '🛠️ 互斥保护｜自动让位',
    projectHint: '',
    projectId: '',
    latestTurnId: '12',
    fromHook: true,
    appDataDir,
    titleDataDir,
    env: {},
  });
  assert.equal(sameTurnApply.status, 'same_user_turn_skipped');
  assert.ok(fs.readFileSync(pbtxtPath, 'utf8').includes('🛠️ 互斥保护｜自动让位'));
});

test('通过符号链接路径直接调用 hook.mjs 时应正常触发 CLI 入口', (t) => {
  const dir = createTempDir(t);
  const dataDir = path.join(dir, 'data');
  const linkedPluginDir = path.join(dir, 'linked-plugin');
  fs.symlinkSync(PLUGIN_ROOT, linkedPluginDir);
  const linkedHookPath = path.join(linkedPluginDir, 'src', 'hook.mjs');

  const res = spawnSync(process.execPath, [linkedHookPath, 'status', '--data-dir', dataDir], {
    encoding: 'utf8',
    env: { ...process.env, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' },
  });
  assert.equal(res.status, 0, `stderr=${res.stderr}`);
  const parsed = JSON.parse(res.stdout);
  assert.equal(parsed.dataDir, dataDir);
  assert.equal(parsed.trackedCount, 0);
});

test('CLI 来源终端应用识别与 Stop Hook 透传持久化', (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'data');
  const cliDir = path.join(root, '.gemini', 'antigravity-cli');
  const cid = '88888888-9999-4aaa-8bbb-cccccccccccc';
  const transcriptPath = path.join(cliDir, 'brain', cid, 'transcript.jsonl');
  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  fs.writeFileSync(transcriptPath, '', 'utf8');

  assert.deepEqual(detectTerminalSource({ __CFBundleIdentifier: 'com.googlecode.iterm2', TERM_PROGRAM: 'iTerm.app' }), {
    bundleId: 'com.googlecode.iterm2',
    name: 'iTerm',
  });
  assert.deepEqual(detectTerminalSource({ TERM_PROGRAM: 'ghostty' }), {
    bundleId: 'com.mitchellh.ghostty',
    name: 'Ghostty',
  });
  assert.deepEqual(detectTerminalSource({ TERM_SESSION_ID: 'w0t0p0:ABC' }), {
    bundleId: 'com.apple.Terminal',
    name: 'Terminal',
  });
  assert.deepEqual(detectTerminalSource({ __CFBundleIdentifier: 'bad id; rm -rf /' }), {
    bundleId: '',
    name: '',
  });

  // 显式开启 CLI 后验证 Stop Hook 透传持久化来源终端信息
  saveConfigPatch(dataDir, { enableCli: true });
  const dispatched = [];
  const res = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/cli-demo' },
    {
      dataDir,
      env: { __CFBundleIdentifier: 'com.mitchellh.ghostty', TERM_PROGRAM: 'ghostty' },
      ensureOverlay: false,
      /**
       * 模拟派生后台 worker 并捕获透传载荷。
       * @param {Record<string, unknown>} payload 任务载荷
       */
      spawnWorker: (payload) => { dispatched.push(payload); },
    },
  );
  assert.equal(res.dispatched, true);
  assert.equal(dispatched.length, 1);
  assert.equal(dispatched[0].sourceAppBundleId, 'com.mitchellh.ghostty');
  assert.equal(dispatched[0].sourceAppName, 'Ghostty');
  const saved = readThreadState(dataDir, cid);
  assert.equal(saved.sourceAppBundleId, 'com.mitchellh.ghostty');
  assert.equal(saved.sourceAppName, 'Ghostty');
});

test('三端平等开关首次探测兜底、Stop Hook 彻底跳过与 PanelPayload 过滤恢复', async (t) => {
  const root = createTempDir(t);
  const fakeAppBundle = path.join(root, 'Antigravity.app');
  const fakeIdeBundle = path.join(root, 'Antigravity IDE.app');
  fs.mkdirSync(fakeAppBundle, { recursive: true });
  fs.mkdirSync(fakeIdeBundle, { recursive: true });

  // 1. 首次探测四类安装组合：APP 优先、无 APP 有 IDE 仅开 IDE、两者皆无仅开 CLI
  assert.deepEqual(
    detectDefaultClientSwitches({ appPaths: [fakeAppBundle], idePaths: [] }),
    { enableApp: true, enableCli: false, enableIde: false },
  );
  assert.deepEqual(
    detectDefaultClientSwitches({ appPaths: [fakeAppBundle], idePaths: [fakeIdeBundle] }),
    { enableApp: true, enableCli: false, enableIde: false },
  );
  assert.deepEqual(
    detectDefaultClientSwitches({ appPaths: [], idePaths: [fakeIdeBundle] }),
    { enableApp: false, enableCli: false, enableIde: true },
  );
  assert.deepEqual(
    detectDefaultClientSwitches({ appPaths: [], idePaths: [] }),
    { enableApp: false, enableCli: true, enableIde: false },
  );

  // 通过环境变量注入路径验证 loadConfig 在无 config.json 时的首次探测行为
  const ideOnlyDataDir = path.join(root, 'ide-only-data');
  const ideOnlyCfg = loadConfig(ideOnlyDataDir, {
    env: {
      AGY_NEXT_PROMPT_DETECT_APP_PATHS: '',
      AGY_NEXT_PROMPT_DETECT_IDE_PATHS: fakeIdeBundle,
    },
  });
  assert.equal(ideOnlyCfg.enableApp, false);
  assert.equal(ideOnlyCfg.enableCli, false);
  assert.equal(ideOnlyCfg.enableIde, true);

  const cliOnlyDataDir = path.join(root, 'cli-only-data');
  const cliOnlyCfg = loadConfig(cliOnlyDataDir, {
    env: {
      AGY_NEXT_PROMPT_DETECT_APP_PATHS: '',
      AGY_NEXT_PROMPT_DETECT_IDE_PATHS: '',
    },
  });
  assert.equal(cliOnlyCfg.enableApp, false);
  assert.equal(cliOnlyCfg.enableCli, true);
  assert.equal(cliOnlyCfg.enableIde, false);

  // 校验 isClientEnabled 与三端全关硬校验
  assert.equal(isClientEnabled('desktop', cliOnlyCfg), false);
  assert.equal(isClientEnabled('cli', cliOnlyCfg), true);
  assert.equal(isClientEnabled('ide', cliOnlyCfg), false);
  assert.throws(
    /** 验证 validateConfig 拒绝三端全关 */
    () => validateConfig({ enableApp: false, enableCli: false, enableIde: false }),
  );

  // 2. Stop Hook 与 Worker 在对应端关闭时彻底跳过（不写 threads/、不调模型、不污染 index.json）
  const dataDir = path.join(root, 'gate-data');
  saveConfigPatch(dataDir, { enableApp: true, enableCli: false, enableIde: false });
  const cliCid = '11111111-aaaa-4bbb-8ccc-000000000001';
  const ideCid = '22222222-aaaa-4bbb-8ccc-000000000002';
  const appCid = '33333333-aaaa-4bbb-8ccc-000000000003';
  const cliTranscript = path.join(root, '.gemini', 'antigravity-cli', 'brain', cliCid, 'transcript.jsonl');
  const ideTranscript = path.join(root, '.gemini', 'antigravity-ide', 'brain', ideCid, 'transcript.jsonl');
  fs.mkdirSync(path.dirname(cliTranscript), { recursive: true });
  fs.mkdirSync(path.dirname(ideTranscript), { recursive: true });
  fs.writeFileSync(cliTranscript, '', 'utf8');
  fs.writeFileSync(ideTranscript, '', 'utf8');

  let spawnCount = 0;
  /** 统计不应发生的 worker 派发次数。 */
  const failSpawner = () => { spawnCount += 1; };

  const cliSkipped = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cliCid, transcriptPath: cliTranscript, cwd: '/work/cli' },
    { dataDir, env: {}, spawnWorker: failSpawner, ensureOverlay: false },
  );
  assert.equal(cliSkipped.dispatched, false);

  const ideSkipped = handleHookEvent(
    { hookEventName: 'Stop', conversationId: ideCid, transcriptPath: ideTranscript, cwd: '/work/ide' },
    { dataDir, env: {}, spawnWorker: failSpawner, ensureOverlay: false },
  );
  assert.equal(ideSkipped.dispatched, false);
  assert.equal(ideSkipped.reason, 'client_disabled');
  assert.equal(spawnCount, 0);
  assert.equal(readThreadState(dataDir, cliCid), null);
  assert.equal(readThreadState(dataDir, ideCid), null);

  // Worker 侧复核：若禁用端任务进入后台 worker（fromHook=true），自动撤回占位记录且不调模型
  saveThreadState(dataDir, ideCid, { client: 'ide', status: 'generating' });
  const workerBlocked = await runWorker(
    {
      conversationId: ideCid,
      dataDir,
      appDataDir: path.join(root, '.gemini', 'antigravity-ide'),
      transcriptPath: ideTranscript,
      client: 'ide',
      mode: 'combined',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      /** 禁用端不应调用模型。 */
      predictor: async () => {
        throw new Error('禁用端不应触发预测模型');
      },
    },
  );
  assert.equal(workerBlocked.status, 'skipped');
  assert.equal(workerBlocked.skipReason, 'client_disabled');
  assert.equal(readThreadState(dataDir, ideCid), null);

  // 3. PanelPayload 按已启用端过滤历史列表与 active，但不删除磁盘数据，重开开关即恢复
  saveThreadState(dataDir, appCid, {
    title: 'APP 会话',
    client: 'desktop',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: 'APP 建议', reason: '' }],
    updatedAt: 1700000001000,
  });
  saveThreadState(dataDir, cliCid, {
    title: 'CLI 会话',
    client: 'cli',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: 'CLI 建议', reason: '' }],
    updatedAt: 1700000002000,
  });
  saveThreadState(dataDir, ideCid, {
    title: 'IDE 会话',
    client: 'ide',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: 'IDE 建议', reason: '' }],
    updatedAt: 1700000003000,
  });

  // 仅开 APP 时：CLI/IDE 从 PanelPayload 隐藏，即使显式请求 ideCid 也回退至 APP 最新会话
  const appOnlyPayload = buildPanelPayload(dataDir, { conversationId: ideCid });
  assert.deepEqual(appOnlyPayload.recentConversations.map((c) => c.conversationId), [appCid]);
  assert.equal(appOnlyPayload.latestConversationId, appCid);
  assert.equal(appOnlyPayload.active?.conversationId, appCid);
  // 磁盘数据完好保留
  assert.ok(readThreadState(dataDir, cliCid));
  assert.ok(readThreadState(dataDir, ideCid));

  // 重新开启 CLI 与 IDE 后，三条历史立即恢复且最新会话回到 ideCid
  saveConfigPatch(dataDir, { enableCli: true, enableIde: true });
  const allEnabledPayload = buildPanelPayload(dataDir);
  assert.equal(allEnabledPayload.recentConversations.length, 3);
  assert.equal(allEnabledPayload.latestConversationId, ideCid);
  assert.equal(allEnabledPayload.active?.conversationId, ideCid);

  // 4. 已有历史建议的会话进入新一轮 generating 后若关闭该端，应恢复为 ready 保留旧建议而不删历史
  saveThreadState(dataDir, cliCid, {
    title: 'CLI 会话',
    client: 'cli',
    status: 'generating',
    suggestions: [{ id: 's1', tag: '继续', prompt: 'CLI 建议', reason: '' }],
    updatedAt: 1700000002000,
  });
  saveConfigPatch(dataDir, { enableCli: false });
  const preserveRes = await runWorker(
    {
      conversationId: cliCid,
      dataDir,
      appDataDir: path.join(root, '.gemini', 'antigravity-cli'),
      transcriptPath: cliTranscript,
      client: 'cli',
      mode: 'combined',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      /** 禁用端不应调用模型。 */
      predictor: async () => {
        throw new Error('禁用端不应触发预测模型');
      },
    },
  );
  assert.equal(preserveRes.status, 'skipped');
  assert.equal(preserveRes.skipReason, 'client_disabled');
  const restoredCli = readThreadState(dataDir, cliCid);
  assert.ok(restoredCli, '已有历史建议的会话不应被删除');
  assert.equal(restoredCli.status, 'ready');
  assert.equal(restoredCli.suggestions.length, 1);
  assert.equal(restoredCli.suggestions[0].prompt, 'CLI 建议');

  // 5. 并发槽位排队等待期间关闭该端，槽位释放后不得调用模型
  saveConfigPatch(dataDir, { enableCli: true, maxParallelWorkers: 1 });
  fs.writeFileSync(
    cliTranscript,
    [
      JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 1, content: '请帮我查一下日志' }),
      JSON.stringify({ type: 'PLANNER_RESPONSE', step_index: 2, content: '已查完日志。' }),
    ].join('\n'),
    'utf8',
  );
  const slotHold = tryAcquireLockSync(dataDir, 'slot-0');
  assert.equal(slotHold.acquired, true);
  let queuedPredictCalls = 0;
  const queuedPromise = runWorker(
    {
      conversationId: cliCid,
      dataDir,
      appDataDir: path.join(root, '.gemini', 'antigravity-cli'),
      transcriptPath: cliTranscript,
      client: 'cli',
      mode: 'suggest_only',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      /** 排队期间关闭端后，此回调不应被调用。 */
      predictor: async () => {
        queuedPredictCalls += 1;
        return { suggestions: [], modelUsed: 'gemini-helium-low', durationMs: 10 };
      },
    },
  );
  // 留出短时间让 Worker 进入槽位等待，然后关闭 CLI 并释放槽位
  await new Promise(
    /**
     * 延迟关闭客户端并释放槽位。
     * @param {() => void} resolve 兑现回调
     */
    (resolve) => setTimeout(resolve, 60),
  );
  saveConfigPatch(dataDir, { enableCli: false });
  slotHold.release();

  const queuedRes = await queuedPromise;
  assert.equal(queuedRes.status, 'skipped');
  assert.equal(queuedRes.skipReason, 'client_disabled');
  assert.equal(queuedPredictCalls, 0);

  // 6. 空建议历史（如 skipped 状态）经新一轮 Stop Hook 标为 generating 后关闭该端，应恢复原状态而不删除历史
  const emptyHistoryCid = '44444444-aaaa-4bbb-8ccc-000000000004';
  const emptyHistoryTranscript = path.join(root, '.gemini', 'antigravity-cli', 'brain', emptyHistoryCid, 'transcript.jsonl');
  fs.mkdirSync(path.dirname(emptyHistoryTranscript), { recursive: true });
  fs.writeFileSync(emptyHistoryTranscript, '', 'utf8');
  saveConfigPatch(dataDir, { enableCli: true });
  saveThreadState(dataDir, emptyHistoryCid, {
    title: '空建议 CLI 历史',
    client: 'cli',
    status: 'skipped',
    skipReason: 'no_suggestions',
    suggestions: [],
    updatedAt: 1700000009000,
  });
  const emptyHookPayloads = [];
  const emptyHookRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: emptyHistoryCid, transcriptPath: emptyHistoryTranscript, cwd: '/work/cli' },
    {
      dataDir,
      env: {},
      ensureOverlay: false,
      /** 记录派发给 Worker 的载荷。 */
      spawnWorker: (p) => { emptyHookPayloads.push(p); },
    },
  );
  assert.equal(emptyHookRes.dispatched, true);
  assert.equal(emptyHookPayloads[0].createdPlaceholder, false);
  assert.equal(emptyHookPayloads[0].previousStatus, 'skipped');
  saveConfigPatch(dataDir, { enableCli: false });
  const emptyRestoreRes = await runWorker(emptyHookPayloads[0], {
    dataDir,
    env: {},
    settleDelayMs: 0,
    /** 禁用端不应调用模型。 */
    predictor: async () => {
      throw new Error('禁用端不应触发预测模型');
    },
  });
  assert.equal(emptyRestoreRes.status, 'skipped');
  assert.equal(emptyRestoreRes.skipReason, 'client_disabled');
  const restoredEmpty = readThreadState(dataDir, emptyHistoryCid);
  assert.ok(restoredEmpty, '原有无建议历史记录不应被删除');
  assert.equal(restoredEmpty.status, 'skipped');
  assert.equal(restoredEmpty.title, '空建议 CLI 历史');

  // 7. 主模型报错触发 fallback 准备切备用模型期间若关闭客户端，shouldAbort 应阻止备用模型调用
  let fallbackInvokeCount = 0;
  let abortFallback = false;
  const abortedFallbackRes = await predictSuggestions({
    conversationId: cliCid,
    context: { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '测试 fallback 中止' }] }], suggestion_count: 3 },
    config: { ...DEFAULT_CONFIG },
    pluginRoot: PLUGIN_ROOT,
    binary: '/mock/bin/agy',
    /**
     * 模拟第一轮主模型报错后外部关闭客户端，触发中止。
     * @returns {string | null} 中止原因或 null
     */
    shouldAbort: () => (abortFallback ? 'client_disabled' : null),
    /**
     * 模拟默认模型不识别，随后在 fallback 尝试前模拟用户关闭客户端。
     * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟进程结果
     */
    runner: async () => {
      fallbackInvokeCount += 1;
      abortFallback = true;
      return {
        code: 1,
        stdout: JSON.stringify({
          status: 'ERROR',
          error: 'Invalid model selection: gemini-helium-low is not recognized as a known model',
        }),
        stderr: '',
        timedOut: false,
      };
    },
  });
  assert.equal(fallbackInvokeCount, 1);
  assert.equal(abortedFallbackRes.__abortedReason, 'client_disabled');
});

test('宿主归档动态隐藏（取消归档恢复）与删除自动同步清理', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'plugin-data');
  const appDataDir = path.join(root, '.gemini', 'antigravity');
  const cliAppDataDir = path.join(root, '.gemini', 'antigravity-cli');
  const convDir = path.join(appDataDir, 'conversations');
  const annoDir = path.join(appDataDir, 'annotations');
  const brainDir = path.join(appDataDir, 'brain');
  const cliConvDir = path.join(cliAppDataDir, 'conversations');
  const cliBrainDir = path.join(cliAppDataDir, 'brain');
  fs.mkdirSync(convDir, { recursive: true });
  fs.mkdirSync(annoDir, { recursive: true });
  fs.mkdirSync(brainDir, { recursive: true });
  fs.mkdirSync(cliConvDir, { recursive: true });
  fs.mkdirSync(cliBrainDir, { recursive: true });

  // 1. pbtxt 归档解析：识别顶层 archived:true，不误判标题引号中的 archived:true 或 archived:false
  assert.equal(isPbtxtArchived('title:"Demo" archived:true last_user_view_time:{seconds:1}'), true);
  assert.equal(isPbtxtArchived('archived:true'), true);
  assert.equal(isPbtxtArchived('title:"Demo" archived:false'), false);
  assert.equal(isPbtxtArchived('title:"🛠️ 悬浮窗｜支持 archived:true 同步" last_user_view_time:{seconds:1}'), false);

  saveConfigPatch(dataDir, { enableApp: true, enableCli: true, enableIde: false });
  const activeCid = 'aaaa1111-1111-4111-8111-111111111111';
  const archiveCid = 'bbbb2222-2222-4222-8222-222222222222';
  const deleteCid = 'cccc3333-3333-4333-8333-333333333333';
  const cliDeleteCid = 'dddd4444-4444-4444-8444-444444444444';

  // 创建宿主会话文件
  fs.writeFileSync(path.join(convDir, `${activeCid}.db`), 'db');
  fs.writeFileSync(path.join(annoDir, `${activeCid}.pbtxt`), 'title:"🛠️ 标题含 archived:true 字符"');
  fs.writeFileSync(path.join(convDir, `${archiveCid}.db`), 'db');
  fs.writeFileSync(path.join(annoDir, `${archiveCid}.pbtxt`), 'title:"待归档会话" archived:false');
  fs.writeFileSync(path.join(convDir, `${deleteCid}.db`), 'db');
  fs.writeFileSync(path.join(cliConvDir, `${cliDeleteCid}.db`), 'db');
  fs.mkdirSync(path.join(cliBrainDir, cliDeleteCid), { recursive: true });

  // 预写入 title_states 验证删除同步绝不误伤标题锁仓
  const deletedTitleStatePath = titleStateFilePath(dataDir, deleteCid);
  fs.mkdirSync(path.dirname(deletedTitleStatePath), { recursive: true });
  fs.writeFileSync(deletedTitleStatePath, JSON.stringify({ locked: true }));

  saveThreadState(dataDir, activeCid, {
    title: '活跃会话',
    client: 'desktop',
    status: 'ready',
    appDataDir,
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续活跃会话', reason: '' }],
    updatedAt: 1700000001000,
  });
  saveThreadState(dataDir, archiveCid, {
    title: '待归档会话',
    client: 'desktop',
    status: 'ready',
    appDataDir,
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续待归档会话', reason: '' }],
    updatedAt: 1700000002000,
  });
  saveThreadState(dataDir, deleteCid, {
    title: '待删除桌面会话',
    client: 'desktop',
    status: 'ready',
    appDataDir,
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续待删除会话', reason: '' }],
    updatedAt: 1700000003000,
  });
  saveThreadState(dataDir, cliDeleteCid, {
    title: '待删除 CLI 会话',
    client: 'cli',
    status: 'ready',
    appDataDir: cliAppDataDir,
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续 CLI 会话', reason: '' }],
    updatedAt: 1700000004000,
  });

  // 初始全部活跃
  const initialPayload = buildPanelPayload(dataDir);
  assert.equal(initialPayload.recentConversations.length, 4);
  assert.equal(initialPayload.latestConversationId, cliDeleteCid);

  // 2. 归档 archiveCid：动态隐藏但保留 threads/<cid>.json；显式请求 archiveCid 自动回退
  fs.writeFileSync(path.join(annoDir, `${archiveCid}.pbtxt`), 'title:"待归档会话" archived:true');
  assert.equal(inspectHostConversationState(archiveCid, readThreadState(dataDir, archiveCid)), 'archived');
  const afterArchive = buildPanelPayload(dataDir, { conversationId: archiveCid });
  assert.equal(afterArchive.recentConversations.some((c) => c.conversationId === archiveCid), false);
  assert.equal(afterArchive.active?.conversationId, cliDeleteCid);
  assert.ok(readThreadState(dataDir, archiveCid));

  // 3. 取消归档 archiveCid：自动恢复显示
  fs.writeFileSync(path.join(annoDir, `${archiveCid}.pbtxt`), 'title:"待归档会话" archived:false');
  const afterUnarchive = buildPanelPayload(dataDir);
  assert.equal(afterUnarchive.recentConversations.some((c) => c.conversationId === archiveCid), true);

  // 4. 删除 deleteCid 与 cliDeleteCid（CLI 即使残留 brain/<cid> 但 .db 已删除也应同步清理）
  fs.unlinkSync(path.join(convDir, `${deleteCid}.db`));
  fs.unlinkSync(path.join(cliConvDir, `${cliDeleteCid}.db`));
  // 再次归档 archiveCid，验证 latest 回退到 activeCid，且 CLI resolveTargetConversationId 跳过已删会话
  fs.writeFileSync(path.join(annoDir, `${archiveCid}.pbtxt`), 'title:"待归档会话" archived:true');

  const afterDelete = buildPanelPayload(dataDir, { conversationId: deleteCid });
  assert.deepEqual(afterDelete.recentConversations.map((c) => c.conversationId), [activeCid]);
  assert.equal(afterDelete.latestConversationId, activeCid);
  assert.equal(afterDelete.active?.conversationId, activeCid);
  assert.equal(readThreadState(dataDir, deleteCid), null);
  assert.equal(readThreadState(dataDir, cliDeleteCid), null);
  assert.equal(Boolean(readIndex(dataDir).conversations[deleteCid]), false);
  assert.equal(Boolean(readIndex(dataDir).conversations[cliDeleteCid]), false);
  assert.equal(fs.existsSync(deletedTitleStatePath), true);

  const resolvedTarget = resolveTargetConversationId(dataDir, { preferCli: true });
  assert.equal(resolvedTarget.conversationId, activeCid);

  // 5. generating 状态下即使宿主文件暂未落盘也不误删
  const generatingCid = 'eeee5555-5555-4555-8555-555555555555';
  assert.equal(
    inspectHostConversationState(generatingCid, { appDataDir, status: 'generating' }),
    'active',
  );
  // appDataDir 为空时安全返回 active
  assert.equal(
    inspectHostConversationState(generatingCid, { appDataDir: '', status: 'ready' }),
    'active',
  );

  // 6. 将全部剩余会话归档后，MCP regenerate_suggestions({}) 不应命中隐藏归档会话并派发 Worker
  fs.writeFileSync(path.join(annoDir, `${activeCid}.pbtxt`), 'title:"活跃会话" archived:true');
  let spawnedOnArchived = 0;
  const server = createNextPromptServer({
    dataDir,
    pluginRoot: PLUGIN_ROOT,
    env: { ...process.env, AGY_NEXT_PROMPT_DISABLE_OVERLAY: '1' },
    /** 记录是否误派发归档会话重算。 */
    spawnWorker: () => {
      spawnedOnArchived += 1;
    },
  });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const mcpClient = new Client({ name: 'archive-regen-test', version: '0.1.0' });
  await Promise.all([server.connect(serverTransport), mcpClient.connect(clientTransport)]);
  try {
    const regenRes = await mcpClient.callTool({ name: 'regenerate_suggestions', arguments: {} });
    assert.equal(spawnedOnArchived, 0);
    assert.equal(regenRes.structuredContent.recentConversations.length, 0);
    assert.equal(regenRes.structuredContent.active, null);
  } finally {
    await Promise.all([mcpClient.close(), server.close()]);
  }
});



