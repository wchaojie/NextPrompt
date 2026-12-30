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
  validateModelId,
} from './config.mjs';
import {
  computeDynamicLockStaleMs,
  readIndex,
  resolveTargetConversationId,
  validateConversationId,
  withConversationLock,
  withWorkerSlot,
} from './storage.mjs';
import {
  buildOptimizeContext,
  buildPredictionContext,
  checkSqliteAvailability,
  detectClientKind,
  readConversationTitle,
  readTranscriptTurns,
  resolveConversationAppDataDir,
  resolveTranscriptPath,
} from './transcript.mjs';
import {
  OPTIMIZE_MAX_DRAFT_CHARS,
  findAgyBinary,
  predictPromptOptimizations,
  predictTitleOnly,
} from './predictor.mjs';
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
import {
  ensureWarmupDaemonRunning,
  getWarmupDaemonStatus,
  stopWarmupDaemon,
} from './warmup-daemon.mjs';
import {
  getTmuxEnvironmentStatus,
  readPromptFromTmuxPane,
  replacePromptInTmuxPane,
} from './tmux.mjs';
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
    optimizePromptFileExists: fs.existsSync(path.join(PLUGIN_ROOT, 'prompts', 'optimize.md')),
    config,
    agyBin,
    agyOk: Boolean(agyBin),
    agyError,
    legacyPlugins,
    overlay: getOverlayStatus(dataDir, PLUGIN_ROOT),
    warmup: await getWarmupDaemonStatus(dataDir, { env }),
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
 * 异步读取标准输入流全部文本（TTY 交互终端下直接返回空串，避免无输入时永久挂起）。
 * @param {NodeJS.ReadableStream | undefined} stream 输入流对象
 * @returns {Promise<string>} 读取到的完整文本
 */
async function readStdinText(stream) {
  if (!stream || stream.isTTY) {
    return '';
  }
  return new Promise(
    /**
     * 监听标准输入流分片并拼接完整字符串。
     * @param {(text: string) => void} resolve 成功回调
     * @param {(err: Error) => void} reject 失败回调
     */
    (resolve, reject) => {
      const chunks = [];
      stream.setEncoding?.('utf8');
      stream.on(
        'data',
        /**
         * 收集输入流分片。
         * @param {string | Buffer} chunk 数据分片
         */
        (chunk) => {
          chunks.push(typeof chunk === 'string' ? chunk : chunk.toString('utf8'));
        },
      );
      stream.on(
        'end',
        /**
         * 流结束时返回拼接文本。
         */
        () => resolve(chunks.join('')),
      );
      stream.on(
        'error',
        /**
         * 流读取异常时拒绝 Promise。
         * @param {Error} err 读取错误
         */
        (err) => reject(err),
      );
    },
  );
}

/**
 * 执行提示词优化子命令：读取草稿（--text、位置参数、stdin 或 --from-tmux/--pane）、按需注入轻量会话上下文并走独立快速通道调用优化模型。
 * @param {string[]} positional optimize 后的位置参数
 * @param {Record<string, string | boolean>} flags 已解析的命令行选项
 * @param {string} dataDir 插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv, stdin?: NodeJS.ReadableStream, stdout?: NodeJS.WritableStream, stderr?: NodeJS.WritableStream, promptOptimizer?: typeof predictPromptOptimizations, tmuxReader?: typeof readPromptFromTmuxPane }} [io={}] 运行环境与依赖注入
 * @returns {Promise<number>} 进程退出码（0 表示成功，1 表示输入无效或优化失败）
 */
export async function runOptimizeCommand(positional, flags, dataDir, io = {}) {
  const env = io.env || process.env;
  const stdout = io.stdout || process.stdout;
  const stdin = io.stdin !== undefined ? io.stdin : process.stdin;
  const config = loadConfig(dataDir, { env });
  const locale = resolveLocale(config.language, { env });

  let rawDraft = '';
  let tmuxMeta = null;
  const wantsTmuxRead = Boolean(flags['from-tmux']) || (typeof flags.pane === 'string' && Boolean(flags.pane.trim()));
  if (typeof flags.text === 'string') {
    rawDraft = flags.text;
  } else if (positional.length > 0) {
    rawDraft = positional.join(' ');
  } else if (wantsTmuxRead) {
    const reader = io.tmuxReader || readPromptFromTmuxPane;
    const readRes = reader({
      pane: typeof flags.pane === 'string' ? flags.pane.trim() : '',
      socket: typeof flags.socket === 'string' ? flags.socket.trim() : '',
      preferredCwd: typeof flags.cwd === 'string' ? flags.cwd.trim() : '',
      forcePane: Boolean(flags['force-pane']),
      env,
      locale,
    });
    if (!readRes.ok) {
      stdout.write(`${JSON.stringify({
        status: 'error',
        code: String(readRes.reason || 'TMUX_READ_FAILED').toUpperCase(),
        error: readRes.detail || t('backend.predictor.optimizeEmpty', undefined, { locale }),
        pane: readRes.pane || '',
        currentCommand: readRes.currentCommand || '',
      }, null, 2)}\n`);
      return 1;
    }
    rawDraft = readRes.text;
    tmuxMeta = readRes;
  } else {
    rawDraft = await readStdinText(stdin);
  }
  const draft = rawDraft.trim();
  if (!draft) {
    stdout.write(`${JSON.stringify({
      status: 'error',
      code: 'EMPTY_DRAFT',
      error: t('backend.predictor.optimizeEmpty', undefined, { locale }),
    }, null, 2)}\n`);
    return 1;
  }
  if (draft.length > OPTIMIZE_MAX_DRAFT_CHARS) {
    stdout.write(`${JSON.stringify({
      status: 'error',
      code: 'DRAFT_TOO_LONG',
      error: t('backend.predictor.optimizeTooLong', { max: OPTIMIZE_MAX_DRAFT_CHARS }, { locale }),
    }, null, 2)}\n`);
    return 1;
  }

  let useContext = config.optimizeWithContext !== false;
  if (flags['no-context'] === true) {
    useContext = false;
  } else if (flags.context !== undefined) {
    useContext = flags.context === true
      ? true
      : parseBooleanFlagValue(flags.context, 'context');
  }

  let modelOverride = '';
  if (typeof flags.model === 'string' && flags.model.trim()) {
    try {
      modelOverride = validateModelId(flags.model.trim());
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      stdout.write(`${JSON.stringify({
        status: 'error',
        code: 'INVALID_MODEL',
        error: msg,
      }, null, 2)}\n`);
      return 1;
    }
  }

  let conversationId = '';
  const rawCid = typeof flags.conversation === 'string'
    ? flags.conversation.trim()
    : '';
  if (rawCid) {
    try {
      conversationId = validateConversationId(rawCid);
    } catch {
      conversationId = '';
    }
  } else if (tmuxMeta?.pane) {
    conversationId = resolveTargetConversationId(dataDir, {
      tmuxPane: tmuxMeta.pane,
      preferCli: true,
    })?.conversationId || '';
  }

  const explicitCwd = (typeof flags.cwd === 'string' && flags.cwd.trim())
    ? flags.cwd.trim()
    : (tmuxMeta?.cwd || '');
  let lightContext = null;
  let usedContext = false;
  if (useContext && (conversationId || explicitCwd)) {
    try {
      let title = '';
      let cwd = explicitCwd;
      let turns = [];
      if (conversationId) {
        const appDataDir = resolveConversationAppDataDir(conversationId, { enableCli: true, env });
        const transcriptPath = resolveTranscriptPath(conversationId, appDataDir);
        if (fs.existsSync(transcriptPath)) {
          turns = readTranscriptTurns(transcriptPath);
        }
        try {
          title = await readConversationTitle(conversationId, appDataDir, { env });
        } catch {
          title = '';
        }
      }
      const windowTurns = Math.max(2, Math.min(6, Number(config.recentTurns) || 5));
      const windowBudget = Math.max(1200, Math.min(3600, Number(config.maxContextChars) || 3600));
      const built = buildOptimizeContext({ title, cwd, turns }, { windowTurns, maxContextChars: windowBudget });
      if (built.hasContext) {
        lightContext = built;
        usedContext = true;
      }
    } catch {
      // 读取上下文失败时安全退化为纯文本优化，绝不阻塞主流程
      lightContext = null;
      usedContext = false;
    }
  }

  let richTokens = null;
  if (typeof flags['chips-json'] === 'string' && flags['chips-json'].trim()) {
    try {
      const parsedChips = JSON.parse(flags['chips-json']);
      if (parsedChips && typeof parsedChips === 'object' && !Array.isArray(parsedChips)) {
        const sanitized = {};
        for (const [key, val] of Object.entries(parsedChips)) {
          if (/^\[\[CHIP_\d+\]\]$/.test(key) && typeof val === 'string' && val.trim()) {
            sanitized[key] = val.trim().slice(0, 80);
          }
        }
        if (Object.keys(sanitized).length > 0) {
          richTokens = sanitized;
        }
      }
    } catch {
      // 非法 chips-json 静默忽略，不影响主优化流程
      richTokens = null;
    }
  }

  let selectionContext = null;
  if (typeof flags['selection-context-json'] === 'string' && flags['selection-context-json'].trim()) {
    try {
      const parsedSelCtx = JSON.parse(flags['selection-context-json']);
      if (parsedSelCtx && typeof parsedSelCtx === 'object' && !Array.isArray(parsedSelCtx)) {
        const ctxObj = {};
        if (typeof parsedSelCtx.before === 'string' && parsedSelCtx.before.trim()) {
          const normBefore = parsedSelCtx.before.replace(/\r\n?/g, '\n').trim();
          ctxObj.before = normBefore.length > 300 ? normBefore.slice(normBefore.length - 300) : normBefore;
        }
        if (typeof parsedSelCtx.after === 'string' && parsedSelCtx.after.trim()) {
          const normAfter = parsedSelCtx.after.replace(/\r\n?/g, '\n').trim();
          ctxObj.after = normAfter.length > 300 ? normAfter.slice(0, 300) : normAfter;
        }
        if (ctxObj.before || ctxObj.after) {
          selectionContext = ctxObj;
        }
      }
    } catch {
      // 非法 selection-context-json 静默忽略，不影响主优化流程
      selectionContext = null;
    }
  }

  const optimizerFn = io.promptOptimizer || predictPromptOptimizations;
  try {
    const res = await optimizerFn({
      draft,
      conversationId,
      context: lightContext,
      richTokens,
      selectionContext,
      config,
      pluginRoot: PLUGIN_ROOT,
      dataDir,
      env,
      modelOverride: modelOverride || undefined,
      optionCount: 3,
    });
    stdout.write(`${JSON.stringify({
      status: 'ok',
      original: draft,
      options: res.options,
      modelUsed: res.modelUsed,
      durationMs: res.durationMs,
      usedContext,
      contextTurns: lightContext?.windowMeta?.includedTurns ?? 0,
      ...(tmuxMeta ? { tmuxPane: tmuxMeta.pane, tmuxLineCount: tmuxMeta.lineCount } : {}),
    }, null, 2)}\n`);
    return 0;
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    stdout.write(`${JSON.stringify({
      status: 'error',
      code: 'OPTIMIZE_FAILED',
      error: msg,
    }, null, 2)}\n`);
    return 1;
  }
}

/**
 * 执行 `tmux-read` 子命令：读取目标或活跃白名单 tmux pane 当前输入框中的草稿文本并输出标准 JSON。
 * @param {Record<string, string | boolean>} flags 已解析的命令行选项
 * @param {string} dataDir 插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv, stdout?: NodeJS.WritableStream, tmuxReader?: typeof readPromptFromTmuxPane }} [io={}] 运行环境与依赖注入
 * @returns {number} 进程退出码（0 表示成功读取到非空草稿，1 表示无可用草稿或被拦截）
 */
export function runTmuxReadCommand(flags, dataDir, io = {}) {
  const env = io.env || process.env;
  const stdout = io.stdout || process.stdout;
  const config = loadConfig(dataDir, { env });
  const locale = resolveLocale(config.language, { env });
  const reader = io.tmuxReader || readPromptFromTmuxPane;
  const res = reader({
    pane: typeof flags.pane === 'string' ? flags.pane.trim() : '',
    socket: typeof flags.socket === 'string' ? flags.socket.trim() : '',
    preferredCwd: typeof flags.cwd === 'string' ? flags.cwd.trim() : '',
    forcePane: Boolean(flags['force-pane']),
    env,
    locale,
  });
  if (!res.ok) {
    stdout.write(`${JSON.stringify({
      status: 'error',
      code: String(res.reason || 'TMUX_READ_FAILED').toUpperCase(),
      error: res.detail || t('cli.tmux.emptyPrompt', { pane: res.pane || '' }, { locale }),
      pane: res.pane || '',
      socket: res.socket || '',
      currentCommand: res.currentCommand || '',
    }, null, 2)}\n`);
    return 1;
  }
  const matchedCid = resolveTargetConversationId(dataDir, {
    tmuxPane: res.pane,
    preferCli: true,
  })?.conversationId || '';
  stdout.write(`${JSON.stringify({
    status: 'ok',
    source: res.source,
    text: res.text,
    lineCount: res.lineCount,
    pane: res.pane,
    socket: res.socket,
    currentCommand: res.currentCommand,
    cwd: res.cwd,
    conversationId: matchedCid,
  }, null, 2)}\n`);
  return 0;
}

/**
 * 执行 `tmux-replace` 子命令：先安全清空目标 tmux pane 当前输入行，再以 Bracketed Paste 填入新提示词。
 * @param {string[]} positional 子命令后的位置参数
 * @param {Record<string, string | boolean>} flags 已解析的命令行选项
 * @param {string} dataDir 插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv, stdin?: NodeJS.ReadableStream, stdout?: NodeJS.WritableStream, tmuxReplacer?: typeof replacePromptInTmuxPane }} [io={}] 运行环境与依赖注入
 * @returns {Promise<number>} 进程退出码（0 表示替换成功，1 表示校验失败或被拦截）
 */
export async function runTmuxReplaceCommand(positional, flags, dataDir, io = {}) {
  const env = io.env || process.env;
  const stdout = io.stdout || process.stdout;
  const stdin = io.stdin !== undefined ? io.stdin : process.stdin;
  const config = loadConfig(dataDir, { env });
  const locale = resolveLocale(config.language, { env });

  let rawText = '';
  if (typeof flags.text === 'string') {
    rawText = flags.text;
  } else if (positional.length > 0) {
    rawText = positional.join(' ');
  } else {
    rawText = await readStdinText(stdin);
  }
  const text = rawText.trim();
  const clearLinesRaw = flags['clear-lines'] !== undefined
    ? Number.parseInt(String(flags['clear-lines']), 10)
    : 1;
  const replacer = io.tmuxReplacer || replacePromptInTmuxPane;
  const res = replacer(text, {
    pane: typeof flags.pane === 'string' ? flags.pane.trim() : '',
    socket: typeof flags.socket === 'string' ? flags.socket.trim() : '',
    clearLines: Number.isNaN(clearLinesRaw) ? 1 : clearLinesRaw,
    send: Boolean(flags.send),
    forcePane: Boolean(flags['force-pane']),
    env,
    locale,
  });
  if (!res.ok) {
    stdout.write(`${JSON.stringify({
      status: 'error',
      code: String(res.reason || 'TMUX_REPLACE_FAILED').toUpperCase(),
      error: res.detail || t('cli.injectFailed', undefined, { locale }),
      pane: res.pane || '',
      currentCommand: res.currentCommand || '',
    }, null, 2)}\n`);
    return 1;
  }
  stdout.write(`${JSON.stringify({
    status: 'ok',
    action: res.sent ? 'sent' : 'injected',
    pane: res.pane,
    clearedLines: res.clearedLines,
    currentCommand: res.currentCommand || '',
  }, null, 2)}\n`);
  return 0;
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

  if (command === 'optimize') {
    return runOptimizeCommand(positional, flags, dataDir, io);
  }

  if (command === 'tmux-read') {
    return runTmuxReadCommand(flags, dataDir, io);
  }

  if (command === 'tmux-replace') {
    return runTmuxReplaceCommand(positional, flags, dataDir, io);
  }

  if (command === 'status') {
    const config = loadConfig(dataDir, { env });
    const index = readIndex(dataDir);
    const titleDataDir = resolveTitleDataDir(env, dataDir);
    const warmup = await getWarmupDaemonStatus(dataDir, { env });
    stdout.write(`${JSON.stringify({
      dataDir,
      config,
      warmup,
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

  if (command === 'warmup') {
    const action = positional[0] || 'status';
    if (action === 'start') {
      const cfg = loadConfig(dataDir, { env });
      const agyBin = findAgyBinary(cfg.agyBin, env);
      const res = ensureWarmupDaemonRunning({ dataDir, binary: agyBin, model: cfg.model, env });
      stdout.write(`${JSON.stringify({ ...res, status: await getWarmupDaemonStatus(dataDir, { env }) }, null, 2)}\n`);
      return 0;
    }
    if (action === 'stop') {
      const res = await stopWarmupDaemon(dataDir);
      stdout.write(`${JSON.stringify({ ...res, status: await getWarmupDaemonStatus(dataDir, { env }) }, null, 2)}\n`);
      return 0;
    }
    stdout.write(`${JSON.stringify(await getWarmupDaemonStatus(dataDir, { env }), null, 2)}\n`);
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
    if (flags['optimize-with-context'] !== undefined) {
      patch.optimizeWithContext = parseBooleanFlagValue(flags['optimize-with-context'], 'optimize-with-context');
    }
    if (typeof flags['optimize-model'] === 'string') {
      patch.optimizeModel = flags['optimize-model'].trim();
    }
    if (flags['optimize-anchor'] !== undefined) {
      patch.overlayOptimizeAnchorEnabled = parseBooleanFlagValue(flags['optimize-anchor'], 'optimize-anchor');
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
    if (result.enabled === false && result.titleEnabled === false) {
      try {
        await stopWarmupDaemon(dataDir);
      } catch {
        // 忽略预热守护进程停止异常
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
