/**
 * 统一插件标题引擎、三态主从门控路由、安全懒迁移、过渡期精确退让与统一 CLI 回归测试。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import {
  DEFAULT_TITLE_MODEL,
  loadConfig,
  saveConfigPatch,
} from '../src/config.mjs';
import {
  computeDynamicLockStaleMs,
  readIndex,
  readThreadState,
  saveThreadState,
  titleStateFilePath,
} from '../src/storage.mjs';
import {
  isHeadlessCliCommandArgs,
  isHeadlessCliProcess,
  isNestedAgentCliEnv,
  loadDatabaseSync,
} from '../src/transcript.mjs';
import {
  detectLegacyTitleConflict,
  inspectLegacyPlugins,
  mergeLegacyConfigs,
  migrateLegacyDataIfNeeded,
} from '../src/migration.mjs';
import {
  handleHookEvent,
  isExplicitSkipEnv,
  resolveExecutionMode,
  runWorker,
} from '../src/hook.mjs';
import {
  buildTitleSnapshot,
  countConfirmationOnlyTurns,
  isGreetingOnlyContext,
  listExistingTitles,
  processTitleOnlyConversation,
  readRecentTitleAuditLogs,
  readTitleThreadState,
  setTitleLockState,
  titleThreadStatePath,
} from '../src/title-sync.mjs';
import { runCli } from '../src/cli.mjs';

/**
 * 创建隔离的临时测试目录并在测试结束时自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @returns {string} 临时目录绝对路径
 */
function makeTempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agy-title-engine-test-'));
  t.after(
    /** 清理临时测试目录。 */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

/**
 * 在模拟 App 数据目录中写入 transcript.jsonl 与可选 annotations pbtxt。
 * @param {string} appDataDir 模拟数据目录
 * @param {string} cid 会话 UUID
 * @param {Array<{ user: string, assistant?: string, hasAttachments?: boolean }>} turns 对话轮次
 * @param {string} [title=''] 初始标题
 * @returns {string} transcript.jsonl 路径
 */
function writeConversationFixtures(appDataDir, cid, turns, title = '') {
  const transcriptPath = path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
  fs.mkdirSync(path.dirname(transcriptPath), { recursive: true });
  const lines = [];
  let step = 1;
  for (const turn of turns) {
    const content = turn.hasAttachments
      ? `<USER_REQUEST>${turn.user}<attached_file>a.png</attached_file></USER_REQUEST>`
      : `<USER_REQUEST>${turn.user}</USER_REQUEST>`;
    lines.push(JSON.stringify({
      type: 'USER_INPUT',
      source: 'USER_EXPLICIT',
      step_index: step,
      content,
    }));
    step += 1;
    if (turn.assistant) {
      lines.push(JSON.stringify({
        type: 'PLANNER_RESPONSE',
        step_index: step,
        content: turn.assistant,
      }));
      step += 1;
    }
  }
  fs.writeFileSync(transcriptPath, `${lines.join('\n')}\n`, 'utf8');

  if (title) {
    const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
    fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });
    fs.writeFileSync(pbtxtPath, `title:"${title.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"\n`, 'utf8');
  }
  return transcriptPath;
}

/**
 * 创建模拟的内存可写流收集 CLI 输出。
 * @returns {{ stream: { write: (chunk: string) => boolean }, read: () => string }} 输出捕获器
 */
function createBufferStream() {
  let buf = '';
  return {
    stream: {
      /**
       * 追加输出文本分片。
       * @param {string} chunk 输出分片
       * @returns {boolean} 恒返回 true
       */
      write(chunk) {
        buf += String(chunk);
        return true;
      },
    },
    /**
     * 读取已累积的全部输出文本。
     * @returns {string} 输出内容
     */
    read() {
      return buf;
    },
  };
}

test('主从门控公式与 saveConfigPatch 定向同步杜绝 CLI 假暂停与别名覆写冲突', (t) => {
  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');

  // 1. 静态默认配置：仅开启 APP 时 desktop 走 combined，未开启的 IDE 与 CLI 均彻底跳过
  const defCfg = loadConfig(dataDir, { detectClients: false });
  assert.equal(resolveExecutionMode('desktop', defCfg), 'combined');
  assert.equal(resolveExecutionMode('ide', defCfg), 'skip');
  assert.equal(resolveExecutionMode('cli', defCfg), 'skip');

  // 1.5. 三端均开启时，桌面端、IDE 与 CLI 均走 combined
  const allClientsCfg = saveConfigPatch(dataDir, { enableApp: true, enableCli: true, enableIde: true });
  assert.equal(resolveExecutionMode('desktop', allClientsCfg), 'combined');
  assert.equal(resolveExecutionMode('ide', allClientsCfg), 'combined');
  assert.equal(resolveExecutionMode('cli', allClientsCfg), 'combined');

  // 2. 暂停提示词主开关 enabled=false 时，已开启端均真正暂停提示词（不假暂停），仅保留 title_only
  const pausedSuggest = saveConfigPatch(dataDir, { enabled: false });
  assert.equal(resolveExecutionMode('cli', pausedSuggest), 'title_only');
  assert.equal(resolveExecutionMode('desktop', pausedSuggest), 'title_only');
  assert.equal(resolveExecutionMode('ide', pausedSuggest), 'title_only');

  // 2.5. 关闭某端总开关后（即使开启自动命名），该端彻底跳过（不预测也不自动命名）
  const cliOffCfg = saveConfigPatch(dataDir, { enabled: true, enableCli: false, titleEnabled: true, titleEnableCli: true });
  assert.equal(resolveExecutionMode('cli', cliOffCfg), 'skip');
  assert.equal(resolveExecutionMode('desktop', cliOffCfg), 'combined');
  saveConfigPatch(dataDir, { enableCli: true });

  // 3. 标题主开关 titleEnabled=false 时即使 titleEnableCli=true，CLI 自动命名也必须暂停（不复活）
  const pausedTitle = saveConfigPatch(dataDir, { enabled: true, titleEnabled: false, titleEnableCli: true });
  assert.equal(pausedTitle.enableCombinedTitle, false);
  assert.equal(resolveExecutionMode('cli', pausedTitle), 'suggest_only');
  assert.equal(resolveExecutionMode('desktop', pausedTitle), 'suggest_only');
  const allPaused = saveConfigPatch(dataDir, { enabled: false, titleEnabled: false, titleEnableCli: true });
  assert.equal(resolveExecutionMode('cli', allPaused), 'skip');

  // 4. 定向同步：仅传入旧别名 enableCombinedTitle=true 时同步恢复 titleEnabled=true
  const viaLegacyAlias = saveConfigPatch(dataDir, { enableCombinedTitle: true });
  assert.equal(viaLegacyAlias.titleEnabled, true);
  assert.equal(viaLegacyAlias.enableCombinedTitle, true);
  assert.equal(viaLegacyAlias.titleEnableCli, true);

  // 5. 动态文件锁过期阈值按 2*timeout+30s 放大（180s 超时至少 390s）
  assert.equal(computeDynamicLockStaleMs({ modelTimeoutSeconds: 45 }), 120_000);
  assert.equal(computeDynamicLockStaleMs({ modelTimeoutSeconds: 180 }), 390_000);
});

test('过渡期旧 agy-title 精确退让：杜绝互相让位死局与无锁双跑互锁', (t) => {
  const root = makeTempDir(t);
  const legacyPluginDir = path.join(root, 'plugins', 'agy-title');
  const legacyDataDir = path.join(root, 'legacy-title-data');
  const globalCfgPath = path.join(root, 'config.json');

  fs.mkdirSync(path.join(legacyPluginDir, 'skills', 'agy-title'), { recursive: true });
  fs.writeFileSync(path.join(legacyPluginDir, 'hooks.json'), JSON.stringify({
    'agy-title': { Stop: [{ type: 'command', command: 'python3 ./scripts/agy_title.py hook' }] },
  }));
  fs.writeFileSync(path.join(legacyPluginDir, 'skills', 'agy-title', 'SKILL.md'), '# agy-title\n');
  fs.mkdirSync(legacyDataDir, { recursive: true });
  fs.writeFileSync(path.join(legacyDataDir, 'config.json'), JSON.stringify({ enabled: true, enable_cli: true }));
  fs.writeFileSync(globalCfgPath, JSON.stringify({ plugins: {} }));

  const defaultCfg = loadConfig(path.join(root, 'data'));

  // 场景 A：沿用 agy-next-prompt 且桌面端 combined -> 旧插件会自动让位，新插件绝不退让
  const desktopCombined = detectLegacyTitleConflict({
    mode: 'combined',
    client: 'desktop',
    config: defaultCfg,
    currentPluginDirName: 'agy-next-prompt',
    legacyTitlePluginDir: legacyPluginDir,
    legacyTitleDataDir: legacyDataDir,
    globalConfigPath: globalCfgPath,
    env: {},
  });
  assert.equal(desktopCombined.defer, false);

  // 场景 B：默认 CLI 走 title_only -> 旧插件不会让位，新插件精确暂避防止双跑互锁
  const cliTitleOnly = detectLegacyTitleConflict({
    mode: 'title_only',
    client: 'cli',
    config: defaultCfg,
    currentPluginDirName: 'agy-next-prompt',
    legacyTitlePluginDir: legacyPluginDir,
    legacyTitleDataDir: legacyDataDir,
    globalConfigPath: globalCfgPath,
    env: {},
  });
  assert.equal(cliTitleOnly.defer, true);
  assert.equal(cliTitleOnly.reason, 'deferred_to_legacy_agy_title');

  // 场景 C：旧 agy-title 已执行 pause（enabled: false）-> 绝不向已暂停旧插件退让
  fs.writeFileSync(path.join(legacyDataDir, 'config.json'), JSON.stringify({ enabled: false, enable_cli: true }));
  const pausedLegacy = detectLegacyTitleConflict({
    mode: 'title_only',
    client: 'cli',
    config: defaultCfg,
    currentPluginDirName: 'agy-next-prompt',
    legacyTitlePluginDir: legacyPluginDir,
    legacyTitleDataDir: legacyDataDir,
    globalConfigPath: globalCfgPath,
    env: {},
  });
  assert.equal(pausedLegacy.defer, false);

  // inspectLegacyPlugins 应能检测活跃旧插件及同名 Skill 警告
  const inspection = inspectLegacyPlugins({
    legacyTitlePluginDir: legacyPluginDir,
    globalConfigPath: globalCfgPath,
    env: {},
  });
  assert.equal(inspection.installed, true);
  assert.equal(inspection.skillConflict, true);
  assert.ok(inspection.warning && inspection.warning.includes('agy-title'));
});

test('安全懒迁移覆盖 4 类老用户配置生效态、非生产目录隔离与并发等锁排他复制', async (t) => {
  const root = makeTempDir(t);
  const cid = '11111111-2222-4333-8444-555555555555';

  // 1. 四类老用户配置生效态合并矩阵
  // (a) 仅 agy-title 暂停：保留 enable_cli 偏好，主开关关闭
  const caseA = mergeLegacyConfigs(null, { enabled: false, enable_cli: true, model: 'gemini-4-carbon-low', allow_pbtxt_fallback: false });
  assert.equal(caseA.titleEnabled, false);
  assert.equal(caseA.titleEnableCli, true);
  assert.equal(caseA.titleModel, 'gemini-4-carbon-low');
  assert.equal(caseA.titleAllowPbtxtFallback, false);

  // (b) 双插件合并 + 按 README 暂停了旧 agy-title：绝不误关桌面端合并标题，且 CLI 按原 enableCli 实际生效态推导
  const caseB = mergeLegacyConfigs(
    { enabled: true, enableCli: false, enableCombinedTitle: true },
    { enabled: false, enable_cli: true },
  );
  assert.equal(caseB.titleEnabled, true);
  assert.equal(caseB.titleEnableCli, false);

  // (b2) 双插件合并 + 开启了 CLI 合并预测 + 按 README 暂停了旧 agy-title：CLI 自动命名应保持开启
  const caseB2 = mergeLegacyConfigs(
    { enabled: true, enableCli: true, enableCombinedTitle: true },
    { enabled: false },
  );
  assert.equal(caseB2.titleEnabled, true);
  assert.equal(caseB2.titleEnableCli, true);

  // (c) 旧 np 关了合并标题 + 旧 agy-title 独立启用：升级后保持开启自动命名
  const caseC = mergeLegacyConfigs(
    { enabled: true, enableCli: false, enableCombinedTitle: false },
    { enabled: true, enable_cli: true, model: 'gemini-4-carbon-low' },
  );
  assert.equal(caseC.titleEnabled, true);
  assert.equal(caseC.titleEnableCli, true);
  assert.equal(caseC.titleModel, 'gemini-4-carbon-low');

  // (d) 仅装过旧 agy-next-prompt（无 agy-title）
  const caseD = mergeLegacyConfigs({ enabled: true, enableCli: false, enableCombinedTitle: true }, null);
  assert.equal(caseD.titleEnabled, true);
  assert.equal(caseD.titleEnableCli, false);

  // 2. 非默认生产目录默认严禁触发自动迁移（保护测试沙盒）
  const sandboxDir = path.join(root, 'sandbox-data');
  const blocked = await migrateLegacyDataIfNeeded(sandboxDir, { env: {} });
  assert.equal(blocked.migrated, false);
  assert.equal(blocked.reason, 'non_production_dir');

  // 3. 即使目标 config.json 已存在，以 .migrated-v1 为判据执行合并与排他复制，且并发调用等锁安全
  const targetDir = path.join(root, 'prod-sim');
  const legacyTitleDir = path.join(root, 'legacy-title');
  fs.mkdirSync(targetDir, { recursive: true });
  fs.writeFileSync(
    path.join(targetDir, 'config.json'),
    JSON.stringify({ enabled: true, enableCli: false, enableCombinedTitle: false }),
  );
  fs.mkdirSync(path.join(legacyTitleDir, 'threads'), { recursive: true });
  fs.mkdirSync(path.join(legacyTitleDir, 'usage'), { recursive: true });
  fs.writeFileSync(
    path.join(legacyTitleDir, 'config.json'),
    JSON.stringify({ enabled: true, enable_cli: true, model: 'gemini-4-carbon-low', allow_pbtxt_fallback: false }),
  );
  fs.writeFileSync(
    path.join(legacyTitleDir, 'threads', `${cid}.json`),
    JSON.stringify({ locked: true, lock_reason: '用户设置', last_seen_title: '🛠️ 核心｜手动锁定标题' }),
  );
  fs.writeFileSync(
    path.join(legacyTitleDir, 'usage', '2026-12-27.jsonl'),
    `${JSON.stringify({ time: '2026-12-27T10:00:00Z', purpose: 'title', model: 'gemini-4-hydrogen-low', status: 'completed', usage: { total_tokens: 100 } })}\n`,
  );

  const [m1, m2] = await Promise.all([
    migrateLegacyDataIfNeeded(targetDir, {
      forceAllowMigration: true,
      legacyTitleDataDir: legacyTitleDir,
      legacyNextPromptDataDir: '',
    }),
    migrateLegacyDataIfNeeded(targetDir, {
      forceAllowMigration: true,
      legacyTitleDataDir: legacyTitleDir,
      legacyNextPromptDataDir: '',
    }),
  ]);
  assert.equal([m1.migrated, m2.migrated].filter(Boolean).length, 1);

  const mergedCfg = loadConfig(targetDir);
  assert.equal(mergedCfg.titleEnabled, true);
  assert.equal(mergedCfg.titleEnableCli, true);
  assert.equal(mergedCfg.titleModel, 'gemini-4-carbon-low');
  assert.equal(mergedCfg.titleAllowPbtxtFallback, false);

  // 验证锁定状态被安全复制到分仓 title_states/ 且老源文件未被删除
  assert.equal(readTitleThreadState(targetDir, cid).locked, true);
  assert.equal(fs.existsSync(path.join(legacyTitleDir, 'threads', `${cid}.json`)), true);
  assert.equal(fs.existsSync(path.join(targetDir, 'usage', '2026-12-27.jsonl')), true);

  // 4. 验证从更名前的旧 agy-next-prompt 目录无损继承 config、index、threads、title_states 与 overlay-state
  const renamedTargetDir = path.join(root, 'next-prompt-data');
  const legacyNpDir = path.join(root, 'old-agy-np-data');
  fs.mkdirSync(path.join(legacyNpDir, 'threads'), { recursive: true });
  fs.mkdirSync(path.join(legacyNpDir, 'title_states'), { recursive: true });
  fs.writeFileSync(path.join(legacyNpDir, 'config.json'), JSON.stringify({ enabled: true, enableCli: true, titleEnabled: true, titleEnableCli: true, model: 'gemini-helium-medium' }));
  fs.writeFileSync(path.join(legacyNpDir, 'index.json'), JSON.stringify({ latestConversationId: cid, conversations: {} }));
  fs.writeFileSync(path.join(legacyNpDir, 'overlay-state.json'), JSON.stringify({ horizontalLayout: true }));
  fs.writeFileSync(path.join(legacyNpDir, 'threads', `${cid}.json`), JSON.stringify({ conversationId: cid, status: 'ready', suggestions: [] }));
  fs.writeFileSync(path.join(legacyNpDir, 'title_states', `${cid}.json`), JSON.stringify({ locked: true, last_seen_title: '🛠️ 旧名｜保留锁' }));

  const renamedMig = await migrateLegacyDataIfNeeded(renamedTargetDir, {
    forceAllowMigration: true,
    legacyNextPromptDataDir: legacyNpDir,
    legacyTitleDataDir: path.join(root, 'nonexistent-legacy-title'),
  });
  assert.equal(renamedMig.migrated, true);
  assert.equal(loadConfig(renamedTargetDir).model, 'gemini-helium-medium');
  assert.equal(fs.existsSync(path.join(renamedTargetDir, 'overlay-state.json')), true);
  assert.equal(readTitleThreadState(renamedTargetDir, cid).locked, true);

  // 5. 验证无三端字段的旧配置迁移时沿用本机安装探测（仅装 IDE -> 仅开 IDE；APP/IDE 均无 -> 仅开 CLI）
  const fakeIdeBundle = path.join(root, 'Antigravity IDE.app');
  fs.mkdirSync(fakeIdeBundle, { recursive: true });
  const ideOnlyMerged = mergeLegacyConfigs(
    { enabled: true, enableCombinedTitle: true },
    null,
    { env: { AGY_NEXT_PROMPT_DETECT_APP_PATHS: '', AGY_NEXT_PROMPT_DETECT_IDE_PATHS: fakeIdeBundle } },
  );
  assert.equal(ideOnlyMerged.enableApp, false);
  assert.equal(ideOnlyMerged.enableCli, false);
  assert.equal(ideOnlyMerged.enableIde, true);

  const cliOnlyMerged = mergeLegacyConfigs(
    null,
    { enabled: true, enable_cli: true },
    { env: { AGY_NEXT_PROMPT_DETECT_APP_PATHS: '', AGY_NEXT_PROMPT_DETECT_IDE_PATHS: '' } },
  );
  assert.equal(cliOnlyMerged.enableApp, false);
  assert.equal(cliOnlyMerged.enableCli, true);
  assert.equal(cliOnlyMerged.enableIde, false);
});

test('title_only 全链路隔离不写 threads/index.json，且支持纯确认跳过、重名重试与 sqlite fail-closed', async (t) => {
  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');
  const appDataDir = path.join(root, 'app-data', '.gemini', 'antigravity-cli');
  const cid = '22222222-3333-4444-8555-666666666666';
  const otherCid = '99999999-3333-4444-8555-666666666666';
  const transcriptPath = writeConversationFixtures(appDataDir, cid, [
    { user: '帮我重构支付回调的幂等校验逻辑', assistant: '好的，我先查看支付回调模块。' },
  ]);

  // 1. 开启 CLI 且停用提示词预测（enabled=false）后，Stop Hook 路由至 title_only，且绝不写 threads/ 和 index.json
  saveConfigPatch(dataDir, { enabled: false, enableCli: true });
  const spawned = [];
  const hookRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: cid, transcriptPath, cwd: '/work/pay-service' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: appDataDir },
      /** 记录派生的 worker 载荷。 */
      spawnWorker: (p) => spawned.push(p),
      ensureOverlay: false,
    },
  );
  assert.equal(hookRes.dispatched, true);
  assert.equal(hookRes.mode, 'title_only');
  assert.equal(readThreadState(dataDir, cid), null);
  assert.equal(readIndex(dataDir).latestConversationId, null);

  // 2. 模拟 node:sqlite 加载失败且无 RPC -> fail-closed 跳过（sqlite_unavailable）
  const sqliteFail = await runWorker(spawned[0], {
    dataDir,
    env: {},
    settleDelayMs: 0,
    initialTitleWaitMs: 0,
    sqliteAvailable: false,
    legacyTitlePluginDir: '',
  });
  assert.equal(sqliteFail.status, 'sqlite_unavailable');
  assert.equal(readThreadState(dataDir, cid), null);

  // 3. 预置同 scope 已有标题，验证三源重名检测 + 二次重试避让成功，且不写 threads/
  const snapTmp = buildTitleSnapshot(
    { title: '', cwd: '/work/pay-service', projectId: '', clientKind: 'cli', turns: [{ id: '1', messages: [{ role: 'user', text: 'x' }] }] },
    loadConfig(dataDir),
  );
  fs.mkdirSync(path.join(dataDir, 'title_states'), { recursive: true });
  fs.writeFileSync(
    titleStateFilePath(dataDir, otherCid),
    JSON.stringify({ last_seen_title: '🛠️ 支付回调｜幂等重构', scope_key: snapTmp.scopeKey }),
  );

  let modelCalls = 0;
  const renameRes = await runWorker(spawned[0], {
    dataDir,
    env: {},
    settleDelayMs: 0,
    initialTitleWaitMs: 0,
    sqliteAvailable: true,
    legacyTitlePluginDir: '',
    /**
     * 模拟第一次返回重名标题，第二次根据 conflicting_titles 避让返回新标题。
     * @param {{ context: Record<string, unknown> }} p 预测参数
     * @returns {Promise<Record<string, unknown>>} 标题结果
     */
    titlePredictor: async (p) => {
      modelCalls += 1;
      if (modelCalls === 1) {
        assert.ok(Array.isArray(p.context.conflicting_titles));
        return {
          titleCandidate: { action: 'rename', title: '🛠️ 支付回调｜幂等重构', reason: '首轮候选' },
          modelUsed: DEFAULT_TITLE_MODEL,
          usage: { total_tokens: 50 },
        };
      }
      return {
        titleCandidate: { action: 'rename', title: '🛠️ 支付回调｜幂等校验改造', reason: '避让重名' },
        modelUsed: DEFAULT_TITLE_MODEL,
        usage: { total_tokens: 45 },
      };
    },
  });
  assert.equal(renameRes.status, 'renamed');
  assert.equal(renameRes.title, '🛠️ 支付回调｜幂等校验改造');
  assert.equal(modelCalls, 2);
  assert.equal(readThreadState(dataDir, cid), null);
  assert.equal(readIndex(dataDir).latestConversationId, null);

  // 4. 新增 1 轮纯确认回复（“好的”）-> 零模型跳过（confirmation_only）
  writeConversationFixtures(
    appDataDir,
    cid,
    [
      { user: '帮我重构支付回调的幂等校验逻辑', assistant: '好的，我先查看支付回调模块。' },
      { user: '好的', assistant: '已完成修改。' },
    ],
    '🛠️ 支付回调｜幂等校验改造',
  );
  const confirmCallsBefore = modelCalls;
  const confirmRes = await processTitleOnlyConversation({
    conversationId: cid,
    dataDir,
    appDataDir,
    config: loadConfig(dataDir),
    apply: true,
    fromHook: true,
    cwd: '/work/pay-service',
    env: {},
    initialTitleWaitMs: 0,
    sqliteAvailable: true,
    /**
     * 纯确认跳过时不应触发此模型调用。
     */
    generateTitle: async () => {
      modelCalls += 1;
      throw new Error('纯确认轮次不应调用模型');
    },
  });
  assert.equal(confirmRes.status, 'kept');
  assert.equal(confirmRes.skip_reason, 'confirmation_only');
  assert.equal(modelCalls, confirmCallsBefore);

  // 4.5. 验证 AGY_TITLE_DATA 独立标题目录时，写入前复核从主 configDataDir 读取配置（即使本机装有 APP 也不因标题目录缺配置误判 CLI 关闭）
  const splitTitleDir = path.join(root, 'split-title-data');
  const fakeAppBundle = path.join(root, 'Antigravity.app');
  fs.mkdirSync(fakeAppBundle, { recursive: true });
  const splitCid = '77777777-3333-4444-8555-666666666666';
  const splitTranscript = writeConversationFixtures(appDataDir, splitCid, [
    { user: '排查分仓配置目录读取异常', assistant: '已定位并准备修复。' },
  ]);
  const splitRes = await processTitleOnlyConversation({
    conversationId: splitCid,
    dataDir: splitTitleDir,
    configDataDir: dataDir,
    appDataDir,
    client: 'cli',
    config: loadConfig(dataDir),
    apply: true,
    fromHook: true,
    transcriptPath: splitTranscript,
    cwd: '/work/split-title',
    env: { AGY_NEXT_PROMPT_DETECT_APP_PATHS: fakeAppBundle, AGY_NEXT_PROMPT_DETECT_IDE_PATHS: '' },
    initialTitleWaitMs: 0,
    sqliteAvailable: true,
    /**
     * 模拟纯标题模型返回合规新标题。
     * @returns {Promise<Record<string, unknown>>} 模拟标题结果
     */
    generateTitle: async () => ({
      titleCandidate: { action: 'rename', title: '🛠️ 配置目录｜修复分仓复核', reason: '分仓测试' },
      modelUsed: DEFAULT_TITLE_MODEL,
      usage: { total_tokens: 30 },
    }),
  });
  assert.equal(splitRes.status, 'renamed');
  assert.equal(splitRes.title, '🛠️ 配置目录｜修复分仓复核');

  // 4.6. 关闭 CLI 总开关后，即使 titleEnabled/titleEnableCli 为 true，Hook 触发的纯标题流程也返回 client_disabled
  const cliDisabledRes = await processTitleOnlyConversation({
    conversationId: cid,
    dataDir,
    appDataDir,
    client: 'cli',
    config: { ...loadConfig(dataDir), enableCli: false, titleEnabled: true, titleEnableCli: true },
    apply: true,
    fromHook: true,
    cwd: '/work/pay-service',
    env: {},
    initialTitleWaitMs: 0,
    sqliteAvailable: true,
    /** 关闭客户端时不应触发模型调用。 */
    generateTitle: async () => {
      throw new Error('CLI 关闭时不应调用命名模型');
    },
  });
  assert.equal(cliDisabledRes.status, 'client_disabled');

  // 5. 纯问候检测辅助函数验证
  assert.equal(
    isGreetingOnlyContext({ recent_turns: [{ id: '1', messages: [{ role: 'user', text: '你好！' }] }] }),
    true,
  );
  assert.equal(
    countConfirmationOnlyTurns(
      {
        title: '🛠️ 支付回调｜幂等校验改造',
        cwd: '/work/pay-service',
        clientKind: 'cli',
        turns: [
          { id: '1', rawUserText: '帮我重构支付回调的幂等校验逻辑', messages: [{ role: 'user', text: '帮我重构支付回调的幂等校验逻辑' }] },
          { id: '3', rawUserText: '继续', hasAttachments: true, messages: [{ role: 'user', text: '继续' }] },
        ],
      },
      readTitleThreadState(dataDir, cid),
      loadConfig(dataDir),
    ),
    0,
  );
});

test('combined 模式重名重试前优先落盘 suggestions 为 ready，且清空 threads/ 不影响 title_states 锁定', async (t) => {
  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');
  const appDataDir = path.join(root, 'app-data', '.gemini', 'antigravity');
  const cid = '33333333-4444-4555-8666-777777777777';
  const otherCid = '88888888-4444-4555-8666-777777777777';
  const transcriptPath = writeConversationFixtures(appDataDir, cid, [
    { user: '给订单导出接口增加流式分页和超时控制', assistant: '已整理方案，准备实现。' },
  ]);

  const snapScope = buildTitleSnapshot(
    { title: '', cwd: '/work/order-api', projectId: '', clientKind: 'desktop', turns: [{ id: '1', messages: [{ role: 'user', text: 'x' }] }] },
    loadConfig(dataDir),
  );
  fs.mkdirSync(path.join(dataDir, 'title_states'), { recursive: true });
  fs.writeFileSync(
    titleStateFilePath(dataDir, otherCid),
    JSON.stringify({ last_seen_title: '🛠️ 订单导出｜分页超时优化', scope_key: snapScope.scopeKey }),
  );

  let statusWhenRetryStarts = '';
  const result = await runWorker(
    {
      conversationId: cid,
      dataDir,
      appDataDir,
      transcriptPath,
      cwd: '/work/order-api',
      client: 'desktop',
      mode: 'combined',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      sqliteAvailable: true,
      legacyTitlePluginDir: '',
      /**
       * 模拟首轮联合调用返回建议 + 重名标题。
       * @returns {Promise<Record<string, unknown>>} 联合预测结果
       */
      predictor: async () => ({
        suggestions: [{ id: 's1', tag: '实施', prompt: '直接按方案实现流式分页并跑单测。', reason: '推进实现' }],
        titleCandidate: { action: 'rename', title: '🛠️ 订单导出｜分页超时优化', reason: '重名测试' },
        modelUsed: 'gemini-helium-low',
        durationMs: 120,
      }),
      /**
       * 验证进入重名重试时，建议已提前落盘为 ready 解除 UI 等待。
       * @returns {Promise<Record<string, unknown>>} 重试标题结果
       */
      titlePredictor: async () => {
        statusWhenRetryStarts = readThreadState(dataDir, cid)?.status || '';
        return {
          titleCandidate: { action: 'rename', title: '🛠️ 订单导出｜流式分页与超时控制', reason: '区分重名' },
          modelUsed: DEFAULT_TITLE_MODEL,
        };
      },
    },
  );

  assert.equal(statusWhenRetryStarts, 'ready');
  assert.equal(result.title, '🛠️ 订单导出｜流式分页与超时控制');

  // 锁定标题后模拟悬浮窗“清空全部数据”（删除 threads/*.json 与 index.json），验证 title_states/ 完好保留
  await setTitleLockState(dataDir, cid, true, { appDataDir, env: {} });
  fs.rmSync(path.join(dataDir, 'threads'), { recursive: true, force: true });
  fs.rmSync(path.join(dataDir, 'index.json'), { force: true });
  assert.equal(readTitleThreadState(dataDir, cid).locked, true);
  assert.ok(fs.existsSync(titleThreadStatePath(dataDir, cid)));
  assert.ok(readRecentTitleAuditLogs(dataDir, 5).length >= 1);
});

test('统一 CLI (cli.mjs / hook.mjs 透传 / Skill run.mjs) 全部 title 与基础子命令闭环', async (t) => {
  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');
  const appDataDir = path.join(root, 'app-data', '.gemini', 'antigravity');
  const cid = '44444444-5555-4666-8777-888888888888';
  writeConversationFixtures(appDataDir, cid, [{ user: '排查构建脚本缓存失效', assistant: '已定位。' }], '🛠️ 构建脚本｜缓存排查');

  const env = {
    ...process.env,
    AGY_NEXT_PROMPT_DATA: dataDir,
    AGY_NEXT_PROMPT_APP_DATA_DIR: appDataDir,
    AGY_LEGACY_TITLE_PLUGIN_DIR: '',
    ANTIGRAVITY_CONVERSATION_ID: cid,
  };

  // 1. title pause / resume / configure
  const outPause = createBufferStream();
  assert.equal(await runCli(['title', 'pause', '--data-dir', dataDir], { env, stdout: outPause.stream }), 0);
  assert.equal(JSON.parse(outPause.read()).titleEnabled, false);

  const outResume = createBufferStream();
  assert.equal(await runCli(['title', 'resume', '--data-dir', dataDir], { env, stdout: outResume.stream }), 0);
  assert.equal(JSON.parse(outResume.read()).titleEnabled, true);

  const outCfg = createBufferStream();
  assert.equal(
    await runCli(['title', 'configure', '--model', 'gemini-4-carbon-low', '--no-enable-cli', '--data-dir', dataDir], { env, stdout: outCfg.stream }),
    0,
  );
  const cfgParsed = JSON.parse(outCfg.read());
  assert.equal(cfgParsed.titleModel, 'gemini-4-carbon-low');
  assert.equal(cfgParsed.titleEnableCli, false);

  // 2. title lock / unlock / status / doctor
  const outLock = createBufferStream();
  assert.equal(await runCli(['title', 'lock', cid, '--data-dir', dataDir], { env, stdout: outLock.stream }), 0);
  assert.equal(JSON.parse(outLock.read()).status, 'locked');
  assert.equal(readTitleThreadState(dataDir, cid).locked, true);

  const outUnlock = createBufferStream();
  assert.equal(await runCli(['title', 'unlock', cid, '--data-dir', dataDir], { env, stdout: outUnlock.stream }), 0);
  assert.equal(JSON.parse(outUnlock.read()).status, 'unlocked');
  assert.equal(readTitleThreadState(dataDir, cid).locked, false);

  const outDoctor = createBufferStream();
  assert.equal(await runCli(['doctor', '--data-dir', dataDir], { env, stdout: outDoctor.stream }), 0);
  const doctorObj = JSON.parse(outDoctor.read());
  assert.equal(doctorObj.sqliteOk, true);
  assert.equal(doctorObj.namingPromptFileExists, true);

  // 3. 验证 skills/agy-title/scripts/run.mjs 与 src/hook.mjs 兼容透传
  const skillEntry = path.resolve(import.meta.dirname, '..', 'skills', 'agy-title', 'scripts', 'run.mjs');
  const skillStatusRaw = execFileSync(process.execPath, [skillEntry, 'status', '--data-dir', dataDir], {
    env,
    encoding: 'utf8',
  });
  const skillStatus = JSON.parse(skillStatusRaw);
  assert.equal(skillStatus.config.titleModel, 'gemini-4-carbon-low');
  assert.ok(Array.isArray(skillStatus.recent_events));

  const hookEntry = path.resolve(import.meta.dirname, '..', 'src', 'hook.mjs');
  const hookStatusRaw = execFileSync(process.execPath, [hookEntry, 'status', '--data-dir', dataDir], {
    env,
    encoding: 'utf8',
  });
  assert.equal(JSON.parse(hookStatusRaw).config.titleModel, 'gemini-4-carbon-low');
});

test('Stop Hook 与 Worker 双层拦截子代理会话：不写 threads/index.json 且可撤回预写占位记录', async (t) => {
  const DatabaseSync = loadDatabaseSync();
  assert.ok(DatabaseSync, '当前测试环境需支持 node:sqlite');

  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');
  const appDataDir = path.join(root, 'app-data', '.gemini', 'antigravity');
  const mainCid = 'aaaaaaaa-1111-4222-8333-444444444444';
  const subCid = 'bbbbbbbb-1111-4222-8333-444444444444';

  const subTranscript = writeConversationFixtures(appDataDir, subCid, [
    { user: '内部子代理任务', assistant: '已完成检索。' },
  ]);

  // 预置一条正常主会话到 index.json
  saveThreadState(dataDir, mainCid, {
    title: '🛠️ 主会话｜正常记录',
    client: 'desktop',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续下一步', reason: '正常主会话' }],
  });

  // 在模拟 conversation_summaries.db 写入子代理元数据（parent_conversation_id + nesting_depth = 1）
  const dbPath = path.join(appDataDir, 'conversation_summaries.db');
  const db = new DatabaseSync(dbPath);
  db.exec(`
    CREATE TABLE conversation_summaries (
      conversation_id TEXT PRIMARY KEY,
      title TEXT,
      workspace_uris TEXT,
      project_id TEXT,
      parent_conversation_id TEXT,
      nesting_depth INTEGER,
      last_modified_time INTEGER
    );
  `);
  db.prepare(
    'INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)',
  ).run(subCid, '', '["file:///work/nvc"]', 'proj-1', mainCid, 1, Date.now());
  db.close();

  // 1. Hook 第一道防线：直接拦截子代理，不派发 worker、不写 threads/ 与 index.json
  let spawned = 0;
  const hookRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: subCid, transcriptPath: subTranscript, cwd: '/work/nvc' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_APP_DATA_DIR: appDataDir },
      /** 统计是否误派发 worker。 */
      spawnWorker: () => {
        spawned += 1;
      },
      ensureOverlay: false,
    },
  );
  assert.equal(hookRes.dispatched, false);
  assert.equal(hookRes.reason, 'subagent_skipped');
  assert.equal(spawned, 0);
  assert.equal(readThreadState(dataDir, subCid), null);
  assert.equal(readIndex(dataDir).conversations[subCid], undefined);
  assert.equal(readIndex(dataDir).latestConversationId, mainCid);

  // 2. Worker 第二道防线：模拟竞态下 Hook 已预写 generating，Worker 复核发现子代理后应撤回清理并恢复 latestConversationId
  saveThreadState(dataDir, subCid, {
    title: '',
    client: 'desktop',
    status: 'generating',
  });
  assert.equal(readIndex(dataDir).latestConversationId, subCid);

  const workerRes = await runWorker(
    {
      conversationId: subCid,
      dataDir,
      appDataDir,
      transcriptPath: subTranscript,
      cwd: '/work/nvc',
      client: 'desktop',
      mode: 'combined',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      sqliteAvailable: true,
      legacyTitlePluginDir: '',
      /** 子代理被拦截时绝不应触发模型调用。 */
      predictor: async () => {
        throw new Error('子代理不应触发模型预测');
      },
    },
  );

  assert.equal(workerRes.status, 'skipped');
  assert.equal(workerRes.skipReason, 'subagent_skipped');
  assert.equal(readThreadState(dataDir, subCid), null);
  assert.equal(readIndex(dataDir).conversations[subCid], undefined);
  assert.equal(readIndex(dataDir).latestConversationId, mainCid);
});

test('无头 CLI 会话（non_top_level=1、print 参数、嵌套父会话与 AGY_NEXT_PROMPT_SKIP）全链路跳过建议与自动命名', async (t) => {
  const DatabaseSync = loadDatabaseSync();
  assert.ok(DatabaseSync, '当前 Node 运行时应支持 node:sqlite');

  // 1. 命令行参数判定：精确识别无头 print 模式，不误伤交互模式与值参数
  assert.equal(isHeadlessCliCommandArgs('agy -p "执行盲审" --output-format json'), true);
  assert.equal(isHeadlessCliCommandArgs('agy --prompt "执行盲审"'), true);
  assert.equal(isHeadlessCliCommandArgs('agy acp'), true);
  assert.equal(isHeadlessCliCommandArgs('agy -p 请审查 -i 参数改动 --output-format json'), true);
  assert.equal(isHeadlessCliCommandArgs('/usr/local/bin/agy --conversation abc --print "续接"'), true);
  assert.equal(isHeadlessCliCommandArgs('env FOO=1 agy --input-format=stream-json'), true);
  assert.equal(isHeadlessCliCommandArgs('node /opt/bin/agy.mjs --disable-slash-commands'), true);
  assert.equal(isHeadlessCliCommandArgs("agy --add-dir /tmp/user's -p 请执行审查"), true);
  assert.equal(isHeadlessCliCommandArgs('agy'), false);
  assert.equal(isHeadlessCliCommandArgs('agy --dangerously-skip-permissions'), false);
  assert.equal(isHeadlessCliCommandArgs('agy --add-dir /tmp/-p --project -p -r abc --model gemini-4-neon-high'), false);
  assert.equal(isHeadlessCliCommandArgs('agy -i "交互首轮提示"'), false);
  assert.equal(isHeadlessCliCommandArgs('agy -i 请帮我修复 agy -p 的问题'), false);
  assert.equal(isHeadlessCliCommandArgs('agy --prompt-interactive "交互首轮提示"'), false);
  assert.equal(isHeadlessCliCommandArgs('agy --hub --hub-port 4400'), false);
  assert.equal(isHeadlessCliCommandArgs('node --test -p foo.test.mjs'), false);

  // 2. 祖先进程遍历：仅穿透 shell/language_server，遇到 node --test 立即停止避免测试误判
  const headlessTree = {
    200: { ppid: 100, args: '/bin/sh -c "node ./src/hook.mjs hook"' },
    100: { ppid: 50, args: 'agy -p "审查" --mode plan --output-format json' },
  };
  assert.equal(
    isHeadlessCliProcess({
      startPid: 200,
      /** 读取模拟进程表。 */
      getProcessInfo: (pid) => headlessTree[pid] || null,
    }),
    true,
  );

  const interactiveTree = {
    201: { ppid: 101, args: '/bin/sh -c "node ./src/hook.mjs hook"' },
    101: { ppid: 50, args: 'agy --dangerously-skip-permissions' },
  };
  assert.equal(
    isHeadlessCliProcess({
      startPid: 201,
      /** 读取模拟交互进程表。 */
      getProcessInfo: (pid) => interactiveTree[pid] || null,
    }),
    false,
  );

  const testRunnerInsideWorkerTree = {
    300: { ppid: 250, args: 'node --test tests/tui-tmux.test.mjs' },
    250: { ppid: 100, args: '/bin/sh -c "npm test"' },
    100: { ppid: 50, args: 'agy -p "worker-agy 执行开发任务" --mode auto' },
  };
  assert.equal(
    isHeadlessCliProcess({
      startPid: 300,
      /** 读取模拟单测运行器进程表。 */
      getProcessInfo: (pid) => testRunnerInsideWorkerTree[pid] || null,
    }),
    false,
  );

  // 3. 显式跳过环境变量校验
  assert.equal(isExplicitSkipEnv({ AGY_NEXT_PROMPT_SKIP: '1' }), true);
  assert.equal(isExplicitSkipEnv({ NEXT_PROMPT_SKIP: 'true' }), true);
  assert.equal(isExplicitSkipEnv({ AGY_NEXT_PROMPT_SKIP: '0' }), false);
  assert.equal(isExplicitSkipEnv({}), false);

  // 4. 嵌套父会话环境变量校验（桌面端 run_command 拉起 CLI 命中，人工终端/tmux 或同会话不误伤）
  const parentCid = '10000000-1111-4222-8333-444444444444';
  const childCid = '20000000-1111-4222-8333-444444444444';
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_CONVERSATION_ID: parentCid }, { sourceAppBundleId: 'com.google.antigravity' }),
    true,
  );
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_CONVERSATION_ID: parentCid }, { sourceAppBundleId: '' }),
    true,
  );
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_CONVERSATION_ID: parentCid }, { tmuxPane: '%7', sourceAppBundleId: 'com.google.antigravity' }),
    false,
  );
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_CONVERSATION_ID: parentCid }, { sourceAppBundleId: 'com.mitchellh.ghostty' }),
    false,
  );
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_AGENT: '1', ANTIGRAVITY_CONVERSATION_ID: parentCid }, { sourceAppBundleId: 'com.stablyai.orca' }),
    true,
  );
  assert.equal(
    isNestedAgentCliEnv(childCid, { ANTIGRAVITY_CONVERSATION_ID: childCid }, { sourceAppBundleId: 'com.google.antigravity' }),
    false,
  );

  // 5. 端到端 Hook + Worker（含 non_top_level=1、title_only、DB 未落盘首轮与显式环境变量）
  const root = makeTempDir(t);
  const dataDir = path.join(root, 'data');
  const cliAppDir = path.join(root, 'app-data', '.gemini', 'antigravity-cli');
  const normalCliCid = '30000000-1111-4222-8333-444444444444';
  const reviewCliCid = '40000000-1111-4222-8333-444444444444';
  const freshHeadlessCid = '50000000-1111-4222-8333-444444444444';

  saveConfigPatch(dataDir, { enableApp: true, enableCli: true, titleEnabled: true, titleEnableCli: true });

  const normalTranscript = writeConversationFixtures(cliAppDir, normalCliCid, [
    { user: '检查构建产物体积', assistant: '已分析完成。' },
  ]);
  const reviewTranscript = writeConversationFixtures(cliAppDir, reviewCliCid, [
    { user: '执行阶段 1 独立盲审', assistant: '未发现阻断缺陷。' },
  ]);
  const freshTranscript = writeConversationFixtures(cliAppDir, freshHeadlessCid, [
    { user: '执行代码审查', assistant: '审查完成。' },
  ]);

  saveThreadState(dataDir, normalCliCid, {
    title: '🔎 构建产物｜体积盘点',
    client: 'cli',
    status: 'ready',
    suggestions: [{ id: 's1', tag: '继续', prompt: '继续优化', reason: '正常交互 CLI' }],
  });

  // 写入带 non_top_level 列的 conversation_summaries.db（模拟新版 agy -p）
  const dbPath = path.join(cliAppDir, 'conversation_summaries.db');
  const db = new DatabaseSync(dbPath);
  db.exec(`
    CREATE TABLE conversation_summaries (
      conversation_id TEXT PRIMARY KEY,
      title TEXT,
      workspace_uris TEXT,
      project_id TEXT,
      parent_conversation_id TEXT,
      nesting_depth INTEGER,
      non_top_level NUMERIC,
      spawner_conversation_id TEXT,
      last_modified_time INTEGER
    );
  `);
  db.prepare('INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)').run(
    normalCliCid, '🔎 构建产物｜体积盘点', '["file:///work/app"]', 'proj-cli', '', 0, 0, '', Date.now(),
  );
  db.prepare('INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)').run(
    reviewCliCid, '🔎 富文本与优化视图｜独立盲审', '["file:///work/app"]', 'proj-cli', '', 0, 1, '', Date.now(),
  );
  db.close();

  // listExistingTitles 应排除 non_top_level=1 的无头会话标题
  const existingTitles = await listExistingTitles(cliAppDir, 'proj-cli', freshHeadlessCid, {
    dataDir,
    env: {},
    sqliteAvailable: true,
  });
  assert.equal(existingTitles.has('🔎 构建产物｜体积盘点'), true);
  assert.equal(existingTitles.has('🔎 富文本与优化视图｜独立盲审'), false);

  let spawnedCount = 0;
  /** 记录 worker 派发次数。 */
  const countSpawner = () => {
    spawnedCount += 1;
  };

  // 5a. DB 已带 non_top_level=1 -> Hook 第一道防线拦截，不派发、不写 threads/
  const nonTopHookRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: reviewCliCid, transcriptPath: reviewTranscript, cwd: '/work/app' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: cliAppDir },
      parentPid: 201,
      /** 模拟非无头进程以独立验证 DB non_top_level 拦截。 */
      getProcessInfo: (pid) => interactiveTree[pid] || null,
      spawnWorker: countSpawner,
      ensureOverlay: false,
    },
  );
  assert.equal(nonTopHookRes.dispatched, false);
  assert.equal(nonTopHookRes.reason, 'subagent_skipped');
  assert.equal(spawnedCount, 0);
  assert.equal(readThreadState(dataDir, reviewCliCid), null);

  // 5b. DB 尚未落盘的首轮无头 agy -p -> 进程祖先防线直接同步拦截（combined 与 title_only 均拦截）
  const freshHeadlessRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: freshHeadlessCid, transcriptPath: freshTranscript, cwd: '/work/app' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: cliAppDir },
      parentPid: 200,
      /** 模拟 agy -p 祖先进程。 */
      getProcessInfo: (pid) => headlessTree[pid] || null,
      spawnWorker: countSpawner,
      ensureOverlay: false,
    },
  );
  assert.equal(freshHeadlessRes.dispatched, false);
  assert.equal(freshHeadlessRes.reason, 'headless_cli_skipped');
  assert.equal(spawnedCount, 0);
  assert.equal(readThreadState(dataDir, freshHeadlessCid), null);

  // 切换为 title_only 模式后同样被同步拦截
  saveConfigPatch(dataDir, { enabled: false, titleEnabled: true, enableCli: true, titleEnableCli: true });
  const titleOnlyHeadlessRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: freshHeadlessCid, transcriptPath: freshTranscript, cwd: '/work/app' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: cliAppDir },
      parentPid: 200,
      /** 模拟 agy -p 祖先进程。 */
      getProcessInfo: (pid) => headlessTree[pid] || null,
      spawnWorker: countSpawner,
      ensureOverlay: false,
    },
  );
  assert.equal(titleOnlyHeadlessRes.dispatched, false);
  assert.equal(titleOnlyHeadlessRes.reason, 'headless_cli_skipped');
  assert.equal(spawnedCount, 0);

  // 恢复自动预测，验证 AGY_NEXT_PROMPT_SKIP=1 显式跳过
  saveConfigPatch(dataDir, { enabled: true });
  const skipEnvRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: normalCliCid, transcriptPath: normalTranscript, cwd: '/work/app' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: cliAppDir, AGY_NEXT_PROMPT_SKIP: '1' },
      parentPid: 201,
      /** 模拟正常交互进程以验证环境变量优先拦截。 */
      getProcessInfo: (pid) => interactiveTree[pid] || null,
      spawnWorker: countSpawner,
      ensureOverlay: false,
    },
  );
  assert.equal(skipEnvRes.dispatched, false);
  assert.equal(skipEnvRes.reason, 'skip_env');
  assert.equal(spawnedCount, 0);

  // 5c. 正常交互 CLI 会话（non_top_level=0 + 交互进程）放行派发
  const normalDispatchRes = handleHookEvent(
    { hookEventName: 'Stop', conversationId: normalCliCid, transcriptPath: normalTranscript, cwd: '/work/app' },
    {
      dataDir,
      env: { AGY_NEXT_PROMPT_CLI_APP_DATA_DIR: cliAppDir, TERM_PROGRAM: 'ghostty' },
      parentPid: 201,
      /** 模拟正常交互 agy 进程。 */
      getProcessInfo: (pid) => interactiveTree[pid] || null,
      spawnWorker: countSpawner,
      ensureOverlay: false,
    },
  );
  assert.equal(normalDispatchRes.dispatched, true);
  assert.equal(spawnedCount, 1);

  // 5d. Worker 第二道防线（combined 与 title_only）：复核 non_top_level=1 后撤回占位且不调用模型
  saveThreadState(dataDir, reviewCliCid, { title: '', client: 'cli', status: 'generating' });
  const workerCombinedRes = await runWorker(
    {
      conversationId: reviewCliCid,
      dataDir,
      appDataDir: cliAppDir,
      transcriptPath: reviewTranscript,
      cwd: '/work/app',
      client: 'cli',
      mode: 'combined',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      sqliteAvailable: true,
      legacyTitlePluginDir: '',
      /** 无头 CLI 复核命中时绝不应调用预测模型。 */
      predictor: async () => {
        throw new Error('non_top_level=1 会话不应触发模型预测');
      },
    },
  );
  assert.equal(workerCombinedRes.status, 'skipped');
  assert.equal(workerCombinedRes.skipReason, 'subagent_skipped');
  assert.equal(readThreadState(dataDir, reviewCliCid), null);
  assert.equal(readIndex(dataDir).latestConversationId, normalCliCid);

  const workerTitleOnlyRes = await runWorker(
    {
      conversationId: reviewCliCid,
      dataDir,
      appDataDir: cliAppDir,
      transcriptPath: reviewTranscript,
      cwd: '/work/app',
      client: 'cli',
      mode: 'title_only',
      fromHook: true,
    },
    {
      dataDir,
      env: {},
      settleDelayMs: 0,
      initialTitleWaitMs: 0,
      sqliteAvailable: true,
      legacyTitlePluginDir: '',
      /** 无头 CLI 在 title_only 模式下绝不应调用标题模型。 */
      titlePredictor: async () => {
        throw new Error('non_top_level=1 会话不应触发纯命名模型');
      },
    },
  );
  assert.equal(workerTitleOnlyRes.status, 'subagent_skipped');
  assert.equal(fs.existsSync(titleThreadStatePath(dataDir, reviewCliCid)), false);
});
