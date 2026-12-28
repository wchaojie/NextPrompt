/**
 * 统一 CLI 入口模块：承接建议预测子命令（status/doctor/suggest/overlay/tui/inject/config）
 * 以及完整的会话自动命名管理子命令组（title <status|usage|doctor|rename|lock|unlock|pause|resume|configure>）。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  loadConfig,
  resolveDataDir,
  saveConfigPatch,
} from './config.mjs';
import {
  computeDynamicLockStaleMs,
  readIndex,
  validateConversationId,
  withConversationLock,
  withWorkerSlot,
} from './storage.mjs';
import {
  buildPredictionContext,
  checkSqliteAvailability,
  detectClientKind,
  readConversationTitle,
  readTranscriptTurns,
  resolveConversationAppDataDir,
  resolveTranscriptPath,
} from './transcript.mjs';
import { findAgyBinary, predictTitleOnly } from './predictor.mjs';
import {
  processTitleOnlyConversation,
  readConversationMetaForTitle,
  readRecentTitleAuditLogs,
  resolveTitleDataDir,
  setTitleLockState,
} from './title-sync.mjs';
import { usageReport } from './usage-ledger.mjs';
import {
  inspectLegacyPlugins,
  migrateLegacyDataIfNeeded,
} from './migration.mjs';
import {
  PLUGIN_ROOT,
  parseBooleanFlagValue,
  parseCliArgs,
  runInjectCommand,
  runWorker,
  spawnWorkerDetached,
} from './hook.mjs';
import {
  ensureOverlayRunning,
  getOverlayStatus,
  stopOverlay,
  syncOverlayWithConfig,
} from './overlay.mjs';
import { getTmuxEnvironmentStatus } from './tmux.mjs';
import { startTui } from './tui.mjs';
import { resolveLocale, t } from './i18n.mjs';

const __filename = fileURLToPath(import.meta.url);

/**
 * 统计分仓 title_states/ 目录下的已跟踪会话数。
 * @param {string} titleDataDir 标题数据目录
 * @returns {number} 已跟踪会话数量
 */
function countTrackedTitleStates(titleDataDir) {
  const dir = path.join(titleDataDir, 'title_states');
  if (!fs.existsSync(dir)) {
    return 0;
  }
  try {
    return fs.readdirSync(dir).filter(
      /**
       * 仅统计 .json 状态文件。
       * @param {string} name 文件名
       * @returns {boolean} 是否匹配
       */
      (name) => name.endsWith('.json'),
    ).length;
  } catch {
    return 0;
  }
}

/**
 * 执行插件综合自检并返回诊断报告对象（包含 sqliteOk 与旧插件残留检测）。
 * @param {string} dataDir 插件数据目录
 * @param {string} [conversationId] 可选会话 UUID
 * @param {{ env?: NodeJS.ProcessEnv }} [options={}] 选项
 * @returns {Promise<Record<string, unknown>>} 诊断报告
 */
export async function runDoctor(dataDir, conversationId, options = {}) {
  const env = options.env || process.env;
  const config = loadConfig(dataDir, { env });
  let agyBin = '';
  let agyError = '';
  try {
    agyBin = findAgyBinary(config.agyBin, env);
  } catch (err) {
    agyError = err instanceof Error ? err.message : String(err);
  }

  const sqliteStatus = checkSqliteAvailability();
  const legacyPlugins = inspectLegacyPlugins({ env, config });

  const report = {
    node: process.version,
    sqliteOk: sqliteStatus.ok,
    sqliteReason: sqliteStatus.reason,
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    hooksFileExists: fs.existsSync(path.join(PLUGIN_ROOT, 'hooks.json')),
    mcpConfigExists: fs.existsSync(path.join(PLUGIN_ROOT, 'mcp_config.json')),
    promptFileExists: fs.existsSync(path.join(PLUGIN_ROOT, 'prompts', 'suggest.md')),
    combinedPromptFileExists: fs.existsSync(path.join(PLUGIN_ROOT, 'prompts', 'combined.md')),
    namingPromptFileExists: fs.existsSync(path.join(PLUGIN_ROOT, 'prompts', 'naming.md')),
    config,
    agyBin,
    agyOk: Boolean(agyBin),
    agyError,
    legacyPlugins,
    overlay: getOverlayStatus(dataDir, PLUGIN_ROOT),
    tmux: getTmuxEnvironmentStatus(),
  };

  if (conversationId) {
    const cid = validateConversationId(conversationId);
    const appDataDir = resolveConversationAppDataDir(cid, { enableCli: true, env });
    const transcriptPath = resolveTranscriptPath(cid, appDataDir);
    const turns = readTranscriptTurns(transcriptPath);
    const meta = await readConversationMetaForTitle(cid, appDataDir, env);
    const title = meta.title || await readConversationTitle(cid, appDataDir, { env });
    const snap = buildPredictionContext({ title, cwd: meta.workspaces[0] || '', turns }, config);
    report.conversation = {
      conversationId: cid,
      client: detectClientKind(appDataDir),
      appDataDir,
      transcriptPath,
      transcriptExists: fs.existsSync(transcriptPath),
      title,
      archived: meta.archived,
      isSubagent: meta.isSubagent,
      projectId: meta.projectId,
      rpcAvailable: meta.rpcAvailable,
      metaReliable: meta.metaReliable,
      turnCount: snap.turnCount,
      hasMessages: snap.hasMessages,
      fingerprint: snap.fingerprint,
    };
  }

  return report;
}

/**
 * 执行 title 子命令组（兼容原 agy-title Skill 的全部交互能力）。
 * @param {string[]} subPositional title 后的位置参数（首个为子命令）
 * @param {Record<string, string | boolean>} flags 已解析的选项集合
 * @param {string} dataDir 插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv, stdout?: NodeJS.WritableStream, stderr?: NodeJS.WritableStream, titlePredictor?: typeof predictTitleOnly }} [io={}] 运行环境与流注入
 * @returns {Promise<number>} 进程退出码
 */
export async function runTitleCommand(subPositional, flags, dataDir, io = {}) {
  const env = io.env || process.env;
  const stdout = io.stdout || process.stdout;
  const stderr = io.stderr || process.stderr;
  const titleDataDir = resolveTitleDataDir(env, dataDir);
  const subCmd = subPositional[0] || 'status';
  const rest = subPositional.slice(1);

  if (subCmd === 'status') {
    const config = loadConfig(dataDir, { env });
    const out = {
      config: {
        enableApp: config.enableApp,
        enableCli: config.enableCli,
        enableIde: config.enableIde,
        titleEnabled: config.titleEnabled,
        titleEnableCli: config.titleEnableCli,
        titleModel: config.titleModel,
        titleAllowPbtxtFallback: config.titleAllowPbtxtFallback,
        combinedModel: config.model,
        suggestionsEnabled: config.enabled,
      },
      data_dir: titleDataDir,
      tracked_conversations: countTrackedTitleStates(titleDataDir),
      legacy_plugins: inspectLegacyPlugins({ env, config }),
      recent_events: readRecentTitleAuditLogs(titleDataDir, 5),
    };
    stdout.write(`${JSON.stringify(out, null, 2)}\n`);
    return 0;
  }

  if (subCmd === 'usage') {
    const days = flags.days !== undefined ? Number.parseInt(String(flags.days), 10) : 30;
    const report = usageReport(dataDir, Number.isInteger(days) ? days : 30);
    stdout.write(`${JSON.stringify(report, null, 2)}\n`);
    return 0;
  }

  if (subCmd === 'doctor') {
    const rawCid = typeof flags.conversation === 'string'
      ? flags.conversation
      : (rest[0] || env.ANTIGRAVITY_CONVERSATION_ID || '');
    const report = await runDoctor(dataDir, rawCid || undefined, { env });
    stdout.write(`${JSON.stringify(report, null, 2)}\n`);
    return 0;
  }

  if (subCmd === 'pause' || subCmd === 'resume') {
    const updated = saveConfigPatch(dataDir, { titleEnabled: subCmd === 'resume' });
    stdout.write(`${JSON.stringify(updated, null, 2)}\n`);
    return 0;
  }

  if (subCmd === 'configure') {
    const patch = {};
    if (typeof flags.model === 'string' && flags.model.trim()) {
      patch.titleModel = flags.model.trim();
    }
    if (typeof flags['title-model'] === 'string' && flags['title-model'].trim()) {
      patch.titleModel = flags['title-model'].trim();
    }
    if (typeof flags['agy-bin'] === 'string' && flags['agy-bin'].trim()) {
      patch.agyBin = findAgyBinary(flags['agy-bin'].trim(), env);
    }
    if (flags['no-enable-cli'] === true) {
      patch.titleEnableCli = false;
    } else if (flags['enable-cli'] !== undefined) {
      patch.titleEnableCli = flags['enable-cli'] === true
        ? true
        : parseBooleanFlagValue(flags['enable-cli'], 'enable-cli');
    }
    if (flags['no-allow-pbtxt-fallback'] === true) {
      patch.titleAllowPbtxtFallback = false;
    } else if (flags['allow-pbtxt-fallback'] !== undefined) {
      patch.titleAllowPbtxtFallback = flags['allow-pbtxt-fallback'] === true
        ? true
        : parseBooleanFlagValue(flags['allow-pbtxt-fallback'], 'allow-pbtxt-fallback');
    }
    const updated = Object.keys(patch).length > 0
      ? saveConfigPatch(dataDir, patch)
      : loadConfig(dataDir);
    stdout.write(`${JSON.stringify(updated, null, 2)}\n`);
    return 0;
  }

  if (subCmd === 'lock' || subCmd === 'unlock') {
    const rawCid = rest[0] || env.ANTIGRAVITY_CONVERSATION_ID || '';
    const cid = validateConversationId(rawCid);
    const appDataDir = resolveConversationAppDataDir(cid, { enableCli: true, env });
    const config = loadConfig(dataDir);
    const res = await setTitleLockState(titleDataDir, cid, subCmd === 'lock', {
      lockDataDir: dataDir,
      appDataDir,
      env,
      reason: t('backend.mcp.lockReasonUser', undefined, { config, env }),
    });
    stdout.write(`${JSON.stringify(res)}\n`);
    return 0;
  }

  if (subCmd === 'rename') {
    const rawCid = rest[0] || env.ANTIGRAVITY_CONVERSATION_ID || '';
    const cid = validateConversationId(rawCid);
    const appDataDir = resolveConversationAppDataDir(cid, { enableCli: true, env });
    const config = loadConfig(dataDir);
    const staleMs = computeDynamicLockStaleMs(config);
    const apply = Boolean(flags.apply);
    const titlePredictorFn = io.titlePredictor || predictTitleOnly;
    const deadline = Date.now() + Math.max(5, Number(config.modelTimeoutSeconds || 45)) * 1000;

    /**
     * 在单会话互斥锁内执行手动预览或重命名流程。
     * @returns {Promise<Record<string, unknown>>} 命名结果
     */
    const runCore = async () => processTitleOnlyConversation({
      conversationId: cid,
      dataDir: titleDataDir,
      appDataDir,
      config,
      apply,
      fromHook: false,
      env,
      initialTitleWaitMs: 0,
      /**
       * 手动预览或重命名时在并发槽位保护下调用独立轻量命名模型。
       * @param {Record<string, unknown>} context 标题上下文
       * @returns {Promise<{ titleCandidate: Record<string, unknown>, usage?: Record<string, unknown>, modelUsed?: string }>} 标题模型结果
       */
      generateTitle: async (context) => {
        const slotRes = await withWorkerSlot(
          dataDir,
          config.maxParallelWorkers,
          /**
           * 调用纯标题模型。
           * @returns {Promise<Record<string, unknown>>} 模型结果
           */
          async () => titlePredictorFn({
            conversationId: cid,
            context,
            config,
            pluginRoot: PLUGIN_ROOT,
            dataDir,
            purpose: apply ? 'manual_rename' : 'manual_preview',
            deadline,
          }),
          { waitMs: Math.max(5_000, Number(config.modelTimeoutSeconds || 45) * 1000), staleMs },
        );
        if (!slotRes.acquired) {
          throw new Error(t('cli.titleSlotsFull', undefined, { config, env }));
        }
        return slotRes.value;
      },
    });

    const lockRes = await withConversationLock(dataDir, cid, runCore, { waitMs: apply ? 10_000 : 0, staleMs });
    if (!lockRes.acquired) {
      stdout.write(`${JSON.stringify({ status: 'busy', conversation_id: cid }, null, 2)}\n`);
      return 1;
    }
    stdout.write(`${JSON.stringify(lockRes.value, null, 2)}\n`);
    return 0;
  }

  const locale = resolveLocale(loadConfig(dataDir).language, { env });
  stderr.write(`${t('cli.usageTitle', undefined, { locale })}\n`);
  return 1;
}

/**
 * 统一 CLI 主调度函数（支持由 cli.mjs 直接执行或由 hook.mjs 兼容透传调用）。
 * @param {string[]} [argv=process.argv.slice(2)] 命令行参数
 * @param {{ env?: NodeJS.ProcessEnv, stdout?: NodeJS.WritableStream, stderr?: NodeJS.WritableStream, titlePredictor?: typeof predictTitleOnly }} [io={}] 可选流与环境注入
 * @returns {Promise<number>} 进程退出码
 */
export async function runCli(argv = process.argv.slice(2), io = {}) {
  const env = io.env || process.env;
  const stdout = io.stdout || process.stdout;
  const stderr = io.stderr || process.stderr;
  const { command, positional, flags } = parseCliArgs(argv);
  const cliDataDir = typeof flags['data-dir'] === 'string' ? flags['data-dir'] : undefined;
  const dataDir = resolveDataDir(cliDataDir, env);

  // 非 Hook 短路径初始化阶段执行幂等生产目录安全懒迁移
  try {
    await migrateLegacyDataIfNeeded(dataDir, { env });
  } catch {
    // 忽略迁移异常
  }

  if (command === 'title') {
    return runTitleCommand(positional, flags, dataDir, io);
  }

  if (command === 'status') {
    const config = loadConfig(dataDir, { env });
    const index = readIndex(dataDir);
    const titleDataDir = resolveTitleDataDir(env, dataDir);
    stdout.write(`${JSON.stringify({
      dataDir,
      config,
      latestConversationId: index.latestConversationId,
      trackedCount: Object.keys(index.conversations).length,
      trackedTitleCount: countTrackedTitleStates(titleDataDir),
      legacyPlugins: inspectLegacyPlugins({ env, config }),
      recentConversations: Object.values(index.conversations),
    }, null, 2)}\n`);
    return 0;
  }

  if (command === 'doctor') {
    const cid = typeof flags.conversation === 'string'
      ? flags.conversation
      : (positional[0] || env.ANTIGRAVITY_CONVERSATION_ID || '');
    const report = await runDoctor(dataDir, cid || undefined, { env });
    stdout.write(`${JSON.stringify(report, null, 2)}\n`);
    return 0;
  }

  if (command === 'suggest') {
    const rawCid = positional[0] || env.ANTIGRAVITY_CONVERSATION_ID || '';
    const cid = validateConversationId(rawCid);
    const result = await runWorker(
      {
        conversationId: cid,
        dataDir,
        force: Boolean(flags.force),
        fromHook: false,
        skipDelay: true,
      },
      { dataDir, env },
    );
    stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  }

  if (command === 'overlay') {
    const action = positional[0] || 'status';
    if (action === 'start') {
      const res = ensureOverlayRunning(dataDir, PLUGIN_ROOT, { env });
      stdout.write(`${JSON.stringify({ ...res, status: getOverlayStatus(dataDir, PLUGIN_ROOT) }, null, 2)}\n`);
      return 0;
    }
    if (action === 'stop') {
      const res = stopOverlay(dataDir);
      stdout.write(`${JSON.stringify({ ...res, status: getOverlayStatus(dataDir, PLUGIN_ROOT) }, null, 2)}\n`);
      return 0;
    }
    stdout.write(`${JSON.stringify(getOverlayStatus(dataDir, PLUGIN_ROOT), null, 2)}\n`);
    return 0;
  }

  if (command === 'tui') {
    const targetPane = typeof flags.pane === 'string' ? flags.pane : '';
    const conversationId = typeof flags.conversation === 'string' ? flags.conversation : undefined;
    return startTui({
      dataDir,
      targetPane,
      conversationId,
      popup: Boolean(flags.popup),
      forcePane: Boolean(flags['force-pane']),
      spawnWorker: spawnWorkerDetached,
    });
  }

  if (command === 'inject') {
    const idxNum = Number.parseInt(String(positional[0] || '1'), 10);
    const out = runInjectCommand(dataDir, {
      indexNum: idxNum,
      pane: typeof flags.pane === 'string' ? flags.pane : undefined,
      conversationId: typeof flags.conversation === 'string' ? flags.conversation : undefined,
      send: Boolean(flags.send),
      forcePane: Boolean(flags['force-pane']),
      env,
      stream: stdout,
    });
    if (flags.json) {
      stdout.write(`${JSON.stringify(out, null, 2)}\n`);
    } else if (out.ok) {
      const cfg = loadConfig(dataDir);
      const locale = resolveLocale(cfg.language, { env });
      const res = out.result || {};
      const msg = res.action === 'sent'
        ? t('cli.injectSent', { index: out.index, pane: res.pane }, { locale })
        : res.action === 'injected'
          ? t('cli.injectFilled', { index: out.index, pane: res.pane }, { locale })
          : (res.detail || t('cli.injectCopied', { index: out.index }, { locale }));
      stdout.write(`${msg}\n`);
    } else {
      const cfg = loadConfig(dataDir);
      const locale = resolveLocale(cfg.language, { env });
      stderr.write(`${out.error || t('cli.injectFailed', undefined, { locale })}\n`);
    }
    return out.ok ? 0 : 1;
  }

  if (command === 'config') {
    const patch = {};
    if (flags.enabled !== undefined) {
      patch.enabled = parseBooleanFlagValue(flags.enabled, 'enabled');
    }
    if (flags['enable-app'] !== undefined) {
      patch.enableApp = parseBooleanFlagValue(flags['enable-app'], 'enable-app');
    }
    if (flags['enable-cli'] !== undefined) {
      patch.enableCli = parseBooleanFlagValue(flags['enable-cli'], 'enable-cli');
    }
    if (flags['enable-ide'] !== undefined) {
      patch.enableIde = parseBooleanFlagValue(flags['enable-ide'], 'enable-ide');
    }
    if (flags.overlay !== undefined) {
      patch.overlayEnabled = parseBooleanFlagValue(flags.overlay, 'overlay');
    }
    if (flags['combined-title'] !== undefined) {
      patch.enableCombinedTitle = parseBooleanFlagValue(flags['combined-title'], 'combined-title');
    }
    if (flags['title-enabled'] !== undefined) {
      patch.titleEnabled = parseBooleanFlagValue(flags['title-enabled'], 'title-enabled');
    }
    if (flags['title-enable-cli'] !== undefined) {
      patch.titleEnableCli = parseBooleanFlagValue(flags['title-enable-cli'], 'title-enable-cli');
    }
    if (flags['title-allow-pbtxt-fallback'] !== undefined) {
      patch.titleAllowPbtxtFallback = parseBooleanFlagValue(
        flags['title-allow-pbtxt-fallback'],
        'title-allow-pbtxt-fallback',
      );
    }
    if (typeof flags.model === 'string' && flags.model.trim()) {
      patch.model = flags.model.trim();
    }
    if (typeof flags['title-model'] === 'string' && flags['title-model'].trim()) {
      patch.titleModel = flags['title-model'].trim();
    }
    if (typeof flags.language === 'string' && flags.language.trim()) {
      patch.language = flags.language.trim();
    }
    if (flags['suggestion-count'] !== undefined) {
      patch.suggestionCount = Number.parseInt(String(flags['suggestion-count']), 10);
    }
    const result = Object.keys(patch).length > 0
      ? saveConfigPatch(dataDir, patch, { env })
      : loadConfig(dataDir, { env });
    if (typeof patch.overlayEnabled === 'boolean') {
      try {
        syncOverlayWithConfig(dataDir, PLUGIN_ROOT, result);
      } catch {
        // 忽略悬浮窗启停异常
      }
    }
    stdout.write(`${JSON.stringify({ dataDir, config: result }, null, 2)}\n`);
    return 0;
  }

  const locale = resolveLocale(loadConfig(dataDir).language, { env });
  stderr.write(`${t('cli.usageMain', undefined, { locale })}\n`);
  return 1;
}

/**
 * 判断当前模块是否作为 CLI 主入口直接执行（兼容通过符号链接目录启动）。
 * @param {string} modulePath 当前模块文件路径
 * @returns {boolean} 作为主入口执行时返回 true
 */
function isDirectCliEntry(modulePath) {
  if (!process.argv[1]) {
    return false;
  }
  /**
   * 规范化路径为真实物理路径，失败时退回绝对路径解析。
   * @param {string} targetPath 待规范化路径
   * @returns {string} 规范化后的路径
   */
  const normalizePath = (targetPath) => {
    try {
      return fs.realpathSync(targetPath);
    } catch {
      return path.resolve(targetPath);
    }
  };
  return normalizePath(process.argv[1]) === normalizePath(modulePath);
}

if (!globalThis.__NEXT_PROMPT_MCP_BUNDLE__ && isDirectCliEntry(__filename)) {
  runCli()
    .then(
      /**
       * 以主流程返回的退出码结束进程。
       * @param {number} code 退出码
       */
      (code) => {
        process.exitCode = code;
      },
    )
    .catch(
      /**
       * 兜底捕获未处理异常并返回非零状态码。
       * @param {Error} err 未捕获异常
       */
      (err) => {
        process.stderr.write(`${err instanceof Error ? err.message : String(err)}\n`);
        process.exitCode = 1;
      },
    );
}
