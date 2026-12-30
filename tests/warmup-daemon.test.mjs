/**
 * 单次消费型 agy stream-json 预热守护进程与纯 SQLite listExistingTitles 专项测试。
 */
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { DEFAULT_CONFIG, saveConfigPatch } from '../src/config.mjs';
import { predictionCommand, predictSuggestions } from '../src/predictor.mjs';
import { listExistingTitles } from '../src/title-sync.mjs';
import {
  DEFAULT_SLOT_TTL_MS,
  DEFAULT_IDLE_TTL_MS,
  WARMUP_BARE_AGENT_NAME,
  ensureWarmupDaemonRunning,
  getWarmupDaemonStatus,
  getWarmupStatePath,
  readWarmupDaemonState,
  startWarmupDaemonServer,
  stopWarmupDaemon,
} from '../src/warmup-daemon.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');

/**
 * 创建隔离临时目录并在测试结束时自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @returns {string} 临时目录绝对路径
 */
function createTempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'next-prompt-warmup-test-'));
  t.after(
    /** 清理临时目录 */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

/**
 * 等待异步条件在超时时间内成立。
 * @param {() => boolean | Promise<boolean>} predicate 条件检查函数
 * @param {number} [timeoutMs=4000] 最长等待毫秒数
 * @param {number} [intervalMs=30] 轮询间隔毫秒数
 * @returns {Promise<boolean>} 超时前满足返回 true
 */
async function waitUntil(predicate, timeoutMs = 4000, intervalMs = 30) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) {
      return true;
    }
    await new Promise(
      /** 轮询间隔休眠 */
      (resolve) => setTimeout(resolve, intervalMs),
    );
  }
  return false;
}

/**
 * 向本地预热服务发送原始 HTTP 请求（用于测试 Token 鉴权拒绝）。
 * @param {number} port 本地端口
 * @param {string} reqPath 请求路径
 * @param {Record<string, string>} headers 请求头
 * @returns {Promise<{ statusCode: number, body: string }>} 状态码与正文
 */
function rawHttpGet(port, reqPath, headers = {}) {
  return new Promise(
    /**
     * 发起 GET 请求并读取完整响应。
     * @param {(res: { statusCode: number, body: string }) => void} resolve 成功回调
     * @param {(err: Error) => void} reject 错误回调
     */
    (resolve, reject) => {
      const req = http.request(
        { host: '127.0.0.1', port, method: 'GET', path: reqPath, headers },
        /**
         * 接收响应数据。
         * @param {http.IncomingMessage} res 响应对象
         */
        (res) => {
          let body = '';
          res.setEncoding('utf8');
          res.on(
            'data',
            /**
             * 拼接响应片段。
             * @param {string} chunk 片段
             */
            (chunk) => { body += chunk; },
          );
          res.on(
            'end',
            /** 兑现响应结果 */
            () => resolve({ statusCode: res.statusCode || 0, body }),
          );
        },
      );
      req.on('error', reject);
      req.end();
    },
  );
}

/**
 * 在临时目录生成可执行的假 agy 脚本：
 * - 支持 stream-json 模式（启动延迟 initDelayMs 后吐 init，收到 user 行后延迟 turnDelayMs 吐 result，且禁止单进程跑第 2 轮）；
 * - 支持传统 -p 模式（延迟 coldDelayMs 后吐 JSON，标记 mode=cold）；
 * - 支持 conversations clean 记录被清理的会话 ID 到日志文件。
 * @param {string} dir 临时目录
 * @param {{ initDelayMs?: number, turnDelayMs?: number, coldDelayMs?: number }} [opts={}] 模拟延迟配置
 * @returns {{ binPath: string, logPath: string }} 假 agy 路径与事件日志路径
 */
function createFakeAgyBinary(dir, opts = {}) {
  const initDelayMs = typeof opts.initDelayMs === 'number' ? opts.initDelayMs : 120;
  const turnDelayMs = typeof opts.turnDelayMs === 'number' ? opts.turnDelayMs : 20;
  const coldDelayMs = typeof opts.coldDelayMs === 'number' ? opts.coldDelayMs : 120;
  const binPath = path.join(dir, 'fake-agy.mjs');
  const logPath = path.join(dir, 'agy-events.jsonl');

  const script = [
    `#!${process.execPath}`,
    "import crypto from 'node:crypto';",
    "import fs from 'node:fs';",
    'const args = process.argv.slice(2);',
    `const logPath = ${JSON.stringify(logPath)};`,
    'const appendLog = (entry) => fs.appendFileSync(logPath, JSON.stringify({ pid: process.pid, ...entry }) + "\\n", "utf8");',
    'const modelIdx = args.indexOf("--model");',
    'const model = modelIdx >= 0 ? args[modelIdx + 1] : "";',
    'const agentIdx = args.indexOf("--agent");',
    'const agent = agentIdx >= 0 ? args[agentIdx + 1] : "";',
    'const bareAgentFile = `${process.cwd()}/.agents/agents/${agent}/agent.md`;',
    'const bareAgentContent = (agent && fs.existsSync(bareAgentFile)) ? fs.readFileSync(bareAgentFile, "utf8") : "";',
    'if (args[0] === "conversations" && args[1] === "clean") {',
    '  appendLog({ kind: "clean", cids: args.slice(3) });',
    '  process.exit(0);',
    '}',
    'const cid = crypto.randomUUID();',
    'if (process.env.NP_TEST_PLUGIN_ROOT) {',
    '  const dir = process.env.NP_TEST_PLUGIN_ROOT;',
    '  if (args.includes("stream-json")) {',
    '    /** 模拟推理进程收到终止信号后仍需短时间回收内存。 */',
    '    process.once("SIGTERM", () => {',
    '      /** 在进程真正退出前写入事件，供测试检查清理顺序。 */',
    '      setTimeout(() => { appendLog({ kind: "warm_exit", cid }); process.exit(0); }, 250);',
    '    });',
    '  }',
    '  let blocked = false;',
    '  try { fs.readFileSync(dir + "/mcp_config.json"); }',
    '  catch (err) { blocked = err.code === "EPERM" || err.code === "EACCES"; }',
    '  appendLog({ kind: "policy", blocked, sandbox: args.includes("--sandbox"), limit: process.env.GOMEMLIMIT,',
    '    hooks: fs.readFileSync(dir + "/hooks.json", "utf8"), global: fs.readFileSync(dir + "/../../mcp_config.json", "utf8") });',
    '}',
    'if (args.includes("stream-json")) {',
    '  let turnCount = 0;',
    '  appendLog({ kind: "warm_spawn", model, agent, hasBareConfig: bareAgentContent.includes("excludeDefaultComponents: true") && bareAgentContent.includes("tools: []"), cid });',
    `  setTimeout(() => {`,
    '    process.stdout.write(JSON.stringify({ event: "init", conversation_id: cid, init: { model } }) + "\\n");',
    `  }, ${initDelayMs});`,
    '  let buf = "";',
    '  process.stdin.setEncoding("utf8");',
    '  process.stdin.on("data", (chunk) => {',
    '    buf += chunk;',
    '    let idx;',
    '    while ((idx = buf.indexOf("\\n")) >= 0) {',
    '      const line = buf.slice(0, idx).trim();',
    '      buf = buf.slice(idx + 1);',
    '      if (!line) continue;',
    '      const msg = JSON.parse(line);',
    '      if (msg.event !== "user") continue;',
    '      turnCount += 1;',
    '      if (turnCount > 1) {',
    '        appendLog({ kind: "error_multi_turn", cid, turnCount });',
    '        process.stdout.write(JSON.stringify({ event: "result", result: { status: "ERROR", error: "reused_slot_forbidden" } }) + "\\n");',
    '        continue;',
    '      }',
    '      appendLog({ kind: "warm_turn", model, cid, turnCount });',
    `      setTimeout(() => {`,
    '        const suggestions = [{ tag: "热锅", prompt: `warm-${process.pid}-${model}`, reason: "单次消费" }];',
    '        process.stdout.write(JSON.stringify({',
    '          event: "result",',
    '          conversation_id: cid,',
    '          result: { status: "SUCCESS", conversation_id: cid, response: JSON.stringify({ suggestions }), usage: { total_tokens: 42 } },',
    '        }) + "\\n");',
    `      }, ${turnDelayMs});`,
    '    }',
    '  });',
    '} else {',
    '  appendLog({ kind: "cold_turn", model, cid });',
    `  setTimeout(() => {`,
    '    const suggestions = [{ tag: "冷启", prompt: `cold-${process.pid}-${model}`, reason: "无感回退" }];',
    '    process.stdout.write(JSON.stringify({',
    '      status: "SUCCESS",',
    '      conversation_id: cid,',
    '      response: JSON.stringify({ suggestions }),',
    '      usage: { total_tokens: 99 },',
    '    }));',
    `  }, ${coldDelayMs});`,
    '}',
    '',
  ].join('\n');

  fs.writeFileSync(binPath, script, { mode: 0o755 });
  return { binPath, logPath };
}

/**
 * 读取假 agy 记录的事件日志列表。
 * @param {string} logPath 日志路径
 * @returns {Array<Record<string, unknown>>} 事件对象数组
 */
function readFakeEvents(logPath) {
  if (!fs.existsSync(logPath)) {
    return [];
  }
  return fs.readFileSync(logPath, 'utf8')
    .trim()
    .split('\n')
    .filter(Boolean)
    .map(
      /**
       * 解析单行事件 JSON。
       * @param {string} line 单行文本
       * @returns {Record<string, unknown>} 事件对象
       */
      (line) => JSON.parse(line),
    );
}

test('精简推理可关闭，保留更低的内存目标、参数边界与宿主环境',
  /** 同时检查平台降级和环境变量隔离。 */
  () => {
    const args = ['-p', '含空格与 "引号" 的输入', '--sandbox'];
    const env = { HOME: '/tmp/test home', GOMEMLIMIT: '80MiB', ANTIGRAVITY_CONVERSATION_ID: 'host' };
    const binary = '/tmp/test home/bin/agy';
    const cmd = predictionCommand(binary, args, env);
    assert.equal(cmd.env.GOMEMLIMIT, '80MiB');
    for (const value of ['2GiB', '536870912', '536870912B', 'off', '65536KiB', '128MB']) {
      const limited = predictionCommand(binary, args, { GOMEMLIMIT: value });
      const shrink = process.platform === 'darwin' && ['2GiB', '536870912', '536870912B'].includes(value);
      assert.equal(limited.env.GOMEMLIMIT, shrink ? '112MiB' : value);
    }
    assert.equal(cmd.env.HOME, env.HOME);
    assert.equal(cmd.env.ANTIGRAVITY_CONVERSATION_ID, undefined);
    assert.equal(env.ANTIGRAVITY_CONVERSATION_ID, 'host');
    assert.deepEqual([cmd.binary, ...cmd.args].slice(-4), [binary, ...args]);
    if (process.platform !== 'darwin') assert.equal(cmd.binary, binary);
    const plain = predictionCommand(binary, args, { AGY_NEXT_PROMPT_DISABLE_LEAN_AGY: '1' });
    assert.equal(plain.binary, binary);
    assert.deepEqual(plain.args, args);
    assert.equal(plain.env.GOMEMLIMIT, undefined);
    assert.equal(plain.env.AGY_NEXT_PROMPT_WORKER, '1');
  },
);

test('macOS 附加沙盒不可用时直接沿用原始推理命令',
  { skip: process.platform !== 'darwin' },
  /** 独立导入以隔离能力探测缓存，不对系统文件做任何更改。 */
  async (t) => {
    const { predictionCommand: prepare } = await import('../src/predictor.mjs?no-sandbox');
    const stat = fs.statSync;
    t.mock.method(fs, 'statSync',
      /** 只模拟系统工具缺失，其他路径的判断沿用真实文件系统。 */
      (file, ...options) => {
        if (file === '/usr/bin/sandbox-exec') throw new Error('ENOENT');
        return stat(file, ...options);
      },
    );
    const args = ['--sandbox', '--input-format', 'stream-json'];
    const command = prepare('/bin/agy', args, {});
    assert.equal(command.binary, '/bin/agy');
    assert.deepEqual(command.args, args);
    assert.equal(command.env.AGY_NEXT_PROMPT_WORKER, '1');
  },
);

test('macOS 冷启动与预热均跳过插件 MCP 清单，保留 Hook、全局配置与原有沙盒',
  { skip: process.platform !== 'darwin' },
  /** 用实际文件读取验证沙盒边界，避免只检查启动参数。 */
  async (t) => {
    if (predictionCommand('/bin/agy', [], {}).binary !== '/usr/bin/sandbox-exec') {
      t.skip('当前环境无法创建附加沙盒，已单独验证降级路径');
      return;
    }
    const root = createTempDir(t);
    const dataDir = path.join(root, 'data');
    const plugin = path.join(root, '.gemini', 'config', 'plugins', 'test plugin');
    fs.mkdirSync(plugin, { recursive: true });
    fs.writeFileSync(path.join(plugin, 'mcp_config.json'), 'plugin');
    fs.writeFileSync(path.join(plugin, 'hooks.json'), 'hooks');
    fs.writeFileSync(path.join(plugin, '../../mcp_config.json'), 'global');
    const { binPath, logPath } = createFakeAgyBinary(root);
    const env = { ...process.env, NP_TEST_PLUGIN_ROOT: plugin, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };
    delete env.GOMEMLIMIT;
    delete env.AGY_NEXT_PROMPT_DISABLE_LEAN_AGY;
    const options = { dataDir, binary: binPath, env, model: 'gemini-helium-low' };
    const daemon = await startWarmupDaemonServer(options);
    try {
      for (const useWarmup of [true, false]) {
        const res = await predictSuggestions({
          ...options, useWarmup, conversationId: '11111111-2222-4333-8444-555555555555',
          context: { suggestion_count: 1 }, config: DEFAULT_CONFIG, pluginRoot: PLUGIN_ROOT,
        });
        assert.equal(res.suggestions[0].tag, useWarmup ? '热锅' : '冷启');
      }
      const checks = readFakeEvents(logPath).filter(
        /** 只检查模型进程的沙盒状态。 */
        (event) => event.kind === 'policy',
      );
      assert.equal(checks.length, 2);
      for (const check of checks) {
        assert.equal(check.blocked, true);
        assert.equal(check.sandbox, true);
        assert.equal(check.limit, '112MiB');
        assert.equal(check.hooks, 'hooks');
        assert.equal(check.global, 'global');
      }
      assert.equal(fs.readFileSync(path.join(plugin, 'mcp_config.json'), 'utf8'), 'plugin');
      assert.ok(await waitUntil(
        /** 两次清理仍由真实的原始命令入口执行。 */
        () => readFakeEvents(logPath).filter(/** 统计已完成的会话清理。 */ (e) => e.kind === 'clean').length === 2,
      ));
      const events = readFakeEvents(logPath);
      const exit = events.findIndex(/** 取预热进程退出事件。 */ (e) => e.kind === 'warm_exit');
      assert.ok(exit >= 0);
      const clean = events.findIndex(
        /** 同一会话的清理进程必须排在推理进程退出之后。 */
        (e) => e.kind === 'clean' && e.cids.includes(events[exit].cid),
      );
      assert.ok(clean > exit);
    } finally {
      await daemon.close();
    }
  },
);

test('预热守护进程：Token 鉴权、0600 状态文件、单次消费不串味、并发与切模型无感回退及异步清理', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'data');
  const { binPath, logPath } = createFakeAgyBinary(root, {
    initDelayMs: 100,
    turnDelayMs: 250,
    coldDelayMs: 140,
  });

  const daemon = await startWarmupDaemonServer({
    dataDir,
    binary: binPath,
    model: 'gemini-helium-low',
    slotTtlMs: 30_000,
    idleTtlMs: 30_000,
    initTimeoutMs: 5000,
  });
  t.after(
    /** 关闭测试预热服务 */
    async () => {
      await daemon?.close();
    },
  );

  // 1. 校验状态文件权限为 0600 且未带正确 Token 的请求一律返回 401
  const stat = fs.statSync(getWarmupStatePath(dataDir));
  assert.equal(stat.mode & 0o777, 0o600, '状态文件权限必须为 0600');
  const unauthRes = await rawHttpGet(daemon.port, '/health');
  assert.equal(unauthRes.statusCode, 401);
  const badTokenRes = await rawHttpGet(daemon.port, '/health', { 'x-next-prompt-token': 'wrong-token' });
  assert.equal(badTokenRes.statusCode, 401);

  // 等待首口空锅进入 ready 状态
  const warmEnv = { ...process.env, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };
  const ready = await waitUntil(
    /** 检查首口空锅是否进入 ready 状态 */
    async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'ready',
    3000,
  );
  assert.equal(ready, true, '首口空锅应在超时前进入 ready 状态');

  const hostCid = '11111111-2222-4333-8444-555555555555';
  const baseCtx = { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '测试预热' }] }], suggestion_count: 1 };

  // 2. 连续两次串行预测：每次消费独立的空锅进程，绝不复用第 2 轮
  const firstTurn = predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  const busy = await waitUntil(
    /** 在首轮进入执行态后观察待命槽位。 */
    async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).activeTurns === 1,
  );
  assert.equal(busy, true);
  await new Promise(
    /** 覆盖旧实现的 20 毫秒补热窗口。 */
    (resolve) => setTimeout(resolve, 60),
  );
  const duringTurn = await getWarmupDaemonStatus(dataDir, { env: warmEnv });
  assert.equal(duringTurn.activeTurns, 1);
  assert.equal(duringTurn.slotState, 'empty', '执行中不得叠加启动下一组预热进程');
  const res1 = await firstTurn;
  assert.equal(res1.suggestions[0].tag, '热锅');

  await new Promise(
    /** 旧版会在 20 毫秒后再次启动 agy，等待足够时间观察是否误补热。 */
    (resolve) => setTimeout(resolve, 120),
  );
  assert.equal((await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState, 'empty');
  const demand = { dataDir, binary: binPath, model: 'gemini-helium-low', env: warmEnv };
  ensureWarmupDaemonRunning(demand);
  ensureWarmupDaemonRunning(demand);
  const rewarmed = await waitUntil(
    /** 等待后台补热的新空锅就绪 */
    async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'ready',
    3000,
  );
  assert.equal(rewarmed, true, '同模型再次收到提交或停止事件后应预热');

  const res2 = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  assert.equal(res2.suggestions[0].tag, '热锅');
  assert.notEqual(res1.suggestions[0].prompt, res2.suggestions[0].prompt, '两次调用必须由不同空锅 PID 处理，零串味');
  assert.notEqual(res1.ephemeralConversationId, res2.ephemeralConversationId);

  // 3. 并发双发：第 1 路领走热锅，第 2 路收到 NO_WARM_SLOT 无感回退冷启动，两者均成功
  ensureWarmupDaemonRunning(demand);
  await waitUntil(
    /** 等待显式预热就绪以测试并发 */
    async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'ready',
    3000,
  );
  const [concA, concB] = await Promise.all([
    predictSuggestions({
      conversationId: hostCid,
      context: baseCtx,
      config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
      pluginRoot: PLUGIN_ROOT,
      dataDir,
      binary: binPath,
      env: warmEnv,
    }),
    predictSuggestions({
      conversationId: hostCid,
      context: baseCtx,
      config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
      pluginRoot: PLUGIN_ROOT,
      dataDir,
      binary: binPath,
      env: warmEnv,
    }),
  ]);
  const concTags = [concA.suggestions[0].tag, concB.suggestions[0].tag].sort();
  assert.deepEqual(concTags, ['冷启', '热锅'], '并发超槽时应一路走热锅、另一路无感回退冷启');

  // 4. 切换模型：本次回退冷启动，保留现有槽位，显式请求后才切换
  ensureWarmupDaemonRunning(demand);
  await waitUntil(
    /** 等待旧模型进入 ready */
    async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'ready',
    3000,
  );
  const switchRes = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-medium' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  assert.equal(switchRes.suggestions[0].tag, '冷启');
  assert.ok(switchRes.suggestions[0].prompt.includes('gemini-helium-medium'));

  assert.equal((await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotModel, demand.model);
  ensureWarmupDaemonRunning({ ...demand, model: 'gemini-helium-medium' });
  const switchedReady = await waitUntil(
    /** 等待守护进程完成新模型空锅预热 */
    async () => {
      const st = await getWarmupDaemonStatus(dataDir, { env: warmEnv });
      return st.slotState === 'ready' && st.slotModel === 'gemini-helium-medium';
    },
    3000,
  );
  assert.equal(switchedReady, true, '切模型后守护进程应自动按新模型预热空锅');

  const hitNewModel = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-medium' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  assert.equal(hitNewModel.suggestions[0].tag, '热锅');
  assert.ok(hitNewModel.suggestions[0].prompt.includes('gemini-helium-medium'));

  // 5. 校验已消费空锅的临时会话已触发后台异步 clean 且未出现多轮复用报错
  const cleanedAll = await waitUntil(
    /** 等待后台异步 clean 写入日志 */
    () => {
      const evs = readFakeEvents(logPath);
      const cleanedIds = new Set(evs.filter((e) => e.kind === 'clean').flatMap((e) => e.cids || []));
      return cleanedIds.has(res1.ephemeralConversationId) && cleanedIds.has(res2.ephemeralConversationId);
    },
    3000,
  );
  assert.equal(cleanedAll, true, '已消费空锅的临时会话应通过异步 clean 清理');
  const multiTurnErrors = readFakeEvents(logPath).filter((e) => e.kind === 'error_multi_turn');
  assert.equal(multiTurnErrors.length, 0, '任何空锅均不得执行超过 1 轮推理');
  const warmSpawns = readFakeEvents(logPath).filter((e) => e.kind === 'warm_spawn');
  assert.equal(warmSpawns.length, 5, '仅显式预热会创建新进程，重复请求和未命中不得另起进程');
  assert.ok(
    warmSpawns.every((e) => e.agent === WARMUP_BARE_AGENT_NAME && e.hasBareConfig === true),
    '预热空锅应携带 --agent next-prompt-bare 并在临时目录生成 excludeDefaultComponents/tools:[] 配置',
  );
});

test('预热守护进程：单锅保鲜 TTL 过期后不主动续热，且整体空闲超时自动退出并清理状态文件', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'ttl-data');
  const { binPath, logPath } = createFakeAgyBinary(root, { initDelayMs: 60, turnDelayMs: 10 });
  const warmEnv = { ...process.env, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };

  const daemon = await startWarmupDaemonServer({
    dataDir,
    binary: binPath,
    model: 'gemini-helium-low',
    slotTtlMs: 250,
    idleTtlMs: 700,
    initTimeoutMs: 3000,
  });
  t.after(
    /** 兜底关闭测试服务 */
    async () => {
      await daemon?.close();
    },
  );

  // 等待首锅进入 ready
  assert.equal(
    await waitUntil(
      /** 等待首锅就绪 */
      async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'ready',
      2000,
    ),
    true,
  );

  assert.equal(DEFAULT_SLOT_TTL_MS, 45_000);
  assert.equal(DEFAULT_IDLE_TTL_MS, 70_000);
  // 等待单锅 TTL 过期（250ms）后变空，且不会主动续热第二口锅
  assert.equal(
    await waitUntil(
      /** 等待空锅因 TTL 过期变为 empty */
      async () => (await getWarmupDaemonStatus(dataDir, { env: warmEnv })).slotState === 'empty',
      2000,
    ),
    true,
    '单锅超过 slotTtlMs 后应自动销毁为 empty',
  );
  const spawnsAfterExpiry = readFakeEvents(logPath).filter((e) => e.kind === 'warm_spawn').length;
  assert.equal(spawnsAfterExpiry, 1, '单锅过期后绝不应主动续热造成死循环');

  // 等待整体 idleTtlMs（700ms）到期自动关闭并删除状态文件
  assert.equal(
    await waitUntil(
      /** 等待守护进程空闲自动退出并清理状态文件 */
      () => !fs.existsSync(getWarmupStatePath(dataDir)),
      3000,
    ),
    true,
    '守护进程空闲超过 idleTtlMs 后应自动退出并清理 warmup-daemon.json',
  );
  assert.equal(readWarmupDaemonState(dataDir), null);
});

test('ensureWarmupDaemonRunning 并发调用防双起，且 stopWarmupDaemon 可优雅关闭独立子进程', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'spawn-data');
  const { binPath, logPath } = createFakeAgyBinary(root, { initDelayMs: 80, turnDelayMs: 10 });
  const warmEnv = { ...process.env, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };

  t.after(
    /** 清理子进程守护实例 */
    async () => {
      await stopWarmupDaemon(dataDir);
    },
  );

  const r1 = ensureWarmupDaemonRunning({ dataDir, binary: binPath, model: 'gemini-helium-low', env: warmEnv });
  const r2 = ensureWarmupDaemonRunning({ dataDir, binary: binPath, model: 'gemini-helium-low', env: warmEnv });
  const r3 = ensureWarmupDaemonRunning({ dataDir, binary: binPath, model: 'gemini-helium-low', env: warmEnv });

  const startedCount = [r1, r2, r3].filter((r) => r.started).length;
  assert.equal(startedCount, 1, '同一 dataDir 并发拉起时仅应派生 1 个守护进程');

  const ready = await waitUntil(
    /** 等待独立守护子进程上线并就绪 */
    async () => {
      const st = await getWarmupDaemonStatus(dataDir, { env: warmEnv });
      return st.running && st.slotState === 'ready';
    },
    4000,
  );
  assert.equal(ready, true, '独立后台预热守护进程应成功上线并预热就绪');

  const stopRes = await stopWarmupDaemon(dataDir);
  assert.equal(stopRes.stopped, true);
  // 状态文件可能先于独立清理进程消失，等最后一次日志写入完成再交还测试目录。
  assert.ok(await waitUntil(
    /** 确认模拟程序已处理本次预热会话的退出清理。 */
    () => {
      const events = readFakeEvents(logPath);
      const cid = events.find(/** 取首次预热的会话编号。 */ (event) => event.kind === 'warm_spawn')?.cid;
      return events.some(/** 排除其他会话的清理事件。 */ (event) => event.kind === 'clean' && event.cids.includes(cid));
    },
  ));
  assert.equal(
    await waitUntil(
      /** 等待状态文件清理完毕 */
      () => !fs.existsSync(getWarmupStatePath(dataDir)),
      3000,
    ),
    true,
  );
});

test('listExistingTitles 仅读本地 SQLite 与 title_states，不发 ListConversations RPC', async (t) => {
  const root = createTempDir(t);
  const appDataDir = path.join(root, 'app-data');
  const titleDataDir = path.join(root, 'title-data');
  fs.mkdirSync(appDataDir, { recursive: true });
  fs.mkdirSync(path.join(titleDataDir, 'title_states'), { recursive: true });

  const sqlite = await import('node:sqlite');
  const dbPath = path.join(appDataDir, 'conversation_summaries.db');
  const db = new sqlite.DatabaseSync(dbPath);
  try {
    db.exec(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        project_id TEXT,
        title TEXT,
        nesting_depth INTEGER DEFAULT 0,
        non_top_level INTEGER DEFAULT 0,
        last_modified_time INTEGER DEFAULT 0
      );
    `);
    db.prepare(
      'INSERT INTO conversation_summaries (conversation_id, project_id, title, nesting_depth, non_top_level) VALUES (?, ?, ?, 0, 0)',
    ).run('aaaaaaaa-1111-4222-8333-444444444444', 'proj-1', '本地 SQLite 标题');
    db.prepare(
      'INSERT INTO conversation_summaries (conversation_id, project_id, title, nesting_depth, non_top_level) VALUES (?, ?, ?, 1, 0)',
    ).run('bbbbbbbb-1111-4222-8333-444444444444', 'proj-1', '子代理应排除');
  } finally {
    db.close();
  }

  fs.writeFileSync(
    path.join(titleDataDir, 'title_states', 'cccccccc-1111-4222-8333-444444444444.json'),
    JSON.stringify({ scope_key: 'scope-a', last_seen_title: '本地状态标题' }),
    'utf8',
  );

  // 即使环境变量中配置了故意不可达的假 LS 地址，也不应尝试联网请求或耗时等待
  const startedAt = Date.now();
  const titles = await listExistingTitles(appDataDir, 'proj-1', 'dddddddd-1111-4222-8333-444444444444', {
    dataDir: titleDataDir,
    scopeKey: 'scope-a',
    env: {
      ANTIGRAVITY_LS_ADDRESS: '192.0.2.1:1',
      ANTIGRAVITY_CSRF_TOKEN: 'fake-token',
    },
  });
  const elapsedMs = Date.now() - startedAt;

  assert.ok(elapsedMs < 200, `纯本地 SQLite 查询应在毫秒级完成，实际耗时 ${elapsedMs}ms`);
  assert.equal(titles.has('本地 SQLite 标题'), true);
  assert.equal(titles.has('本地状态标题'), true);
  assert.equal(titles.has('子代理应排除'), false);
});

test('降级链路 1：守护进程未启动或状态文件残留不可达端口时无感回退冷启动，不叠加启动预热进程', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'cold-fallback-data');
  fs.mkdirSync(dataDir, { recursive: true });
  const { binPath } = createFakeAgyBinary(root, { initDelayMs: 60, turnDelayMs: 15, coldDelayMs: 50 });
  const warmEnv = { ...process.env, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };
  const hostCid = '11111111-2222-4333-8444-555555555555';
  const baseCtx = { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '测试未启动回退' }] }], suggestion_count: 1 };

  t.after(
    /** 清理提交事件启动的守护进程 */
    async () => {
      await stopWarmupDaemon(dataDir);
    },
  );

  // 1. 守护进程未启动：本次直接无感回退冷启动成功返回，不另起守护进程
  assert.equal(readWarmupDaemonState(dataDir), null);
  const firstRes = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  assert.equal(firstRes.suggestions[0].tag, '冷启', '守护进程未启动时应无感回退至冷启动路径');

  assert.equal(readWarmupDaemonState(dataDir), null);
  saveConfigPatch(dataDir, { enabled: true, enableApp: true, model: 'gemini-helium-low' });
  const fakeAgy = path.join(root, 'agy');
  fs.copyFileSync(binPath, fakeAgy);
  const submit = JSON.stringify({
    conversationId: hostCid, fullyIdle: false, invocationNum: 0,
    transcriptPath: path.join(root, '.gemini', 'antigravity', 'brain', hostCid, 'transcript.jsonl'),
  });
  const hookArgs = [path.join(PLUGIN_ROOT, 'src/hook.mjs'), 'prewarm', '--data-dir', dataDir];
  const hookEnv = { ...warmEnv, PATH: root + path.delimiter + process.env.PATH };
  execFileSync(process.execPath, hookArgs, { input: submit, env: { ...hookEnv, AGY_NEXT_PROMPT_WORKER: '1' } });
  assert.equal(readWarmupDaemonState(dataDir), null, '预测子进程不能递归预热');
  for (const extra of [{ invocationNum: 1 }, { workspacePaths: ['/tmp/next-prompt-warm-abc'] }]) {
    const input = JSON.stringify({ ...JSON.parse(submit), ...extra });
    execFileSync(process.execPath, hookArgs, { input, env: hookEnv });
    assert.equal(readWarmupDaemonState(dataDir), null, '同轮后续调用和预测工作区必须跳过');
  }
  const output = execFileSync(process.execPath, hookArgs, { input: submit, env: hookEnv });
  assert.deepEqual(JSON.parse(output), {});
  assert.equal(fs.existsSync(path.join(dataDir, 'index.json')), false);
  assert.equal(fs.existsSync(path.join(dataDir, 'threads', hostCid + '.json')), false);
  // 宿主省略事件名时提交命令仍只预热，等待其完成初始化。
  const warmed = await waitUntil(
    /** 等待提交事件触发预热 */
    async () => {
      const st = await getWarmupDaemonStatus(dataDir, { env: warmEnv });
      return st.running && st.slotState === 'ready';
    },
    4000,
  );
  assert.equal(warmed, true, '提交后应预热就绪');

  // 2. 第二次调用自动无缝命中热锅
  const secondRes = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: fakeAgy,
    env: warmEnv,
  });
  assert.equal(secondRes.suggestions[0].tag, '热锅', '守护进程就绪后后续请求应自动命中预热空锅');

  // 3. 模拟状态文件残留但端口不可达（如守护进程异常崩溃、PID 恰好仍被当前进程占位）：仍应毫秒级回退冷启动
  await stopWarmupDaemon(dataDir);
  await waitUntil(
    /** 等待原守护进程完全退出 */
    () => !fs.existsSync(getWarmupStatePath(dataDir)),
    3000,
  );
  fs.writeFileSync(
    getWarmupStatePath(dataDir),
    JSON.stringify({
      pid: process.pid,
      port: 1,
      token: 'stale-token',
      model: 'gemini-helium-low',
      binary: binPath,
      startedAt: Date.now(),
    }),
    { mode: 0o600 },
  );
  const staleRes = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: binPath,
    env: warmEnv,
  });
  assert.equal(staleRes.suggestions[0].tag, '冷启', '连接拒绝时应立即回退冷启动，绝不报错中断');
});

test('降级链路 2：旧版 agy 不支持 --agent 参数时自动降级重热标准 stream-json 空锅，且中途领用回退冷启动', async (t) => {
  const root = createTempDir(t);
  const dataDir = path.join(root, 'legacy-agy-data');
  const logPath = path.join(root, 'legacy-agy.jsonl');
  const legacyBinPath = path.join(root, 'legacy-agy.mjs');
  const warmEnv = { ...process.env, AGY_NEXT_PROMPT_DISABLE_WARMUP: '0' };
  const hostCid = '11111111-2222-4333-8444-555555555555';
  const baseCtx = { recent_turns: [{ id: '1', messages: [{ role: 'user', text: '旧版 agy 兼容测试' }] }], suggestion_count: 1 };

  // 生成模拟旧版 agy：遇到 --agent 参数立即按 Go flag 包格式报错退出；不带 --agent 时正常支持 stream-json 与 -p
  fs.writeFileSync(
    legacyBinPath,
    [
      `#!${process.execPath}`,
      "import crypto from 'node:crypto';",
      "import fs from 'node:fs';",
      'const args = process.argv.slice(2);',
      `const logPath = ${JSON.stringify(logPath)};`,
      'const appendLog = (entry) => fs.appendFileSync(logPath, JSON.stringify(entry) + "\\n", "utf8");',
      'if (args[0] === "conversations" && args[1] === "clean") { process.exit(0); }',
      'if (args.includes("--agent")) {',
      '  appendLog({ kind: "rejected_agent_flag" });',
      '  process.stderr.write("flag provided but not defined: -agent\\n");',
      '  process.exit(2);',
      '}',
      'const cid = crypto.randomUUID();',
      'if (args.includes("stream-json")) {',
      '  appendLog({ kind: "standard_warm_spawn", cid });',
      '  setTimeout(() => {',
      '    process.stdout.write(JSON.stringify({ event: "init", conversation_id: cid, init: {} }) + "\\n");',
      '  }, 50);',
      '  let buf = "";',
      '  process.stdin.setEncoding("utf8");',
      '  process.stdin.on("data", (chunk) => {',
      '    buf += chunk;',
      '    let idx;',
      '    while ((idx = buf.indexOf("\\n")) >= 0) {',
      '      const line = buf.slice(0, idx).trim();',
      '      buf = buf.slice(idx + 1);',
      '      if (!line) continue;',
      '      const msg = JSON.parse(line);',
      '      if (msg.event !== "user") continue;',
      '      process.stdout.write(JSON.stringify({',
      '        event: "result",',
      '        conversation_id: cid,',
      '        result: { status: "SUCCESS", conversation_id: cid, response: JSON.stringify({ suggestions: [{ tag: "降级热锅", prompt: "标准 stream-json 正常命中", reason: "自动降级" }] }), usage: { total_tokens: 33 } },',
      '      }) + "\\n");',
      '    }',
      '  });',
      '} else {',
      '  appendLog({ kind: "cold_fallback", cid });',
      '  process.stdout.write(JSON.stringify({',
      '    status: "SUCCESS",',
      '    conversation_id: cid,',
      '    response: JSON.stringify({ suggestions: [{ tag: "冷启兜底", prompt: "冷启成功", reason: "兜底" }] }),',
      '  }));',
      '}',
      '',
    ].join('\n'),
    { mode: 0o755 },
  );

  const daemon = await startWarmupDaemonServer({
    dataDir,
    binary: legacyBinPath,
    model: 'gemini-helium-low',
    useBareAgent: true,
    slotTtlMs: 30_000,
    idleTtlMs: 30_000,
    initTimeoutMs: 3000,
  });
  t.after(
    /** 关闭测试守护进程 */
    async () => {
      await daemon?.close();
    },
  );

  // 守护进程应在首锅报 -agent 错误后自动关闭 bareAgent 并立即重热标准 stream-json 空锅进入 ready
  const degradedReady = await waitUntil(
    /** 等待降级重热的标准空锅就绪 */
    async () => {
      const st = await getWarmupDaemonStatus(dataDir, { env: warmEnv });
      return st.running && st.bareAgent === false && st.slotState === 'ready';
    },
    3000,
  );
  assert.equal(degradedReady, true, '遇到旧版 agy 不支持 --agent 时应自动降级并重热标准空锅进入 ready');

  const res = await predictSuggestions({
    conversationId: hostCid,
    context: baseCtx,
    config: { ...DEFAULT_CONFIG, model: 'gemini-helium-low' },
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: legacyBinPath,
    env: warmEnv,
  });
  assert.equal(res.suggestions[0].tag, '降级热锅', '降级后的标准空锅应正常承接后续预测请求');

  const evs = readFakeEvents(logPath);
  assert.equal(evs.filter((e) => e.kind === 'rejected_agent_flag').length, 1, '仅首锅探测一次不兼容，后续不再重复尝试 --agent');
  assert.ok(evs.some((e) => e.kind === 'standard_warm_spawn'), '降级后应成功派生标准 stream-json 空锅');
});
