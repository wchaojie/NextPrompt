/**
 * Stop Hook 快速入口、主从门控三态路由与后台 Worker 调度模块。
 * 保持对既有全部 CLI 子命令向 src/cli.mjs 的向后兼容透传，确保悬浮窗与 tmux 热键零中断。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';
import { isClientEnabled, loadConfig, resolveDataDir } from './config.mjs';
import {
  computeDynamicLockStaleMs,
  readThreadState,
  removeThreadState,
  resolveTargetConversationId,
  saveThreadState,
  validateConversationId,
  withConversationLock,
  withWorkerSlot,
} from './storage.mjs';
import {
  buildPredictionContext,
  cleanAssistantText,
  conversationLevelSync,
  detectClientKind,
  detectTerminalSource,
  detectTmuxContext,
  isHeadlessCliProcess,
  isIdeWorkspaceConversation,
  isNestedAgentCliEnv,
  isRecursiveWorkdir,
  readConversationTitle,
  readTranscriptTurns,
  resolveConversationAppDataDir,
  resolveHookAppDataDir,
  resolveTranscriptPath,
} from './transcript.mjs';
import { findAgyBinary, predictSuggestions, predictTitleOnly } from './predictor.mjs';
import { ensureWarmupDaemonRunning } from './warmup-daemon.mjs';
import {
  applyCombinedTitleResult,
  auditTitleEvent,
  buildTitleSnapshot,
  evaluateTitleEligibility,
  listExistingTitles,
  processTitleOnlyConversation,
  readConversationMetaForTitle,
  resolveTitleDataDir,
} from './title-sync.mjs';
import {
  detectLegacyTitleConflict,
  migrateLegacyDataIfNeeded,
} from './migration.mjs';
import { ensureOverlayRunning } from './overlay.mjs';
import { injectOrFallbackCopy, isValidTmuxPane, parseTmuxSocket } from './tmux.mjs';
import { t } from './i18n.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

/** 插件根目录绝对路径 */
export const PLUGIN_ROOT = path.resolve(__dirname, '..');

/** 后台 worker 派发目标脚本（无论直接运行 src/hook.mjs 还是被打包进 dist/mcp-server.mjs，均稳定指向 src/hook.mjs） */
const HOOK_SCRIPT_PATH = path.join(PLUGIN_ROOT, 'src', 'hook.mjs');

/** 忽略的终止原因集合（中断或取消时不触发预测与命名，兼容英美双拼写） */
const IGNORED_TERMINATION_REASONS = new Set([
  'CANCELED',
  'CANCELLED',
  'INTERRUPTED',
  'ABORTED',
  'USER_CANCELED',
  'USER_CANCELLED',
  'ERROR',
  'FAILED',
]);

/** 必须接收下一个参数值的命令行选项集合 */
const VALUE_FLAGS = new Set([
  'data-dir',
  'payload-json',
  'conversation',
  'pane',
  'model',
  'title-model',
  'agy-bin',
  'language',
  'days',
  'suggestion-count',
  'enable-app',
  'enable-cli',
  'enable-ide',
  'enabled',
  'overlay',
  'combined-title',
  'title-enabled',
  'title-enable-cli',
  'title-allow-pbtxt-fallback',
  'text',
  'cwd',
  'socket',
  'clear-lines',
  'chips-json',
  'optimize-model',
  'optimize-with-context',
  'optimize-anchor',
]);

/** 不接收后续位置参数的纯布尔开关集合 */
const BOOLEAN_FLAGS = new Set([
  'force',
  'popup',
  'send',
  'force-pane',
  'from-tmux',
  'json',
  'apply',
  'no-enable-cli',
  'no-allow-pbtxt-fallback',
  'allow-pbtxt-fallback',
  'no-context',
]);

/**
 * 异步休眠指定毫秒数。
 * @param {number} ms 毫秒数
 * @returns {Promise<void>} 休眠结束
 */
function sleepMs(ms) {
  return new Promise(
    /**
     * 启动定时器并在到期后兑现 Promise。
     * @param {() => void} resolve Promise 兑现回调
     */
    (resolve) => setTimeout(resolve, Math.max(0, ms)),
  );
}

/**
 * 仅在最近写入的完整最终回复稳定后缩短等待。固定读取文件尾部，避免大会话被解析两遍。
 * @param {string} file 转录文件路径
 * @param {number} previousUpdatedAt 上轮建议更新时间，防止复用上一轮的最终回复
 * @returns {Promise<boolean>} 文件被替换、仍在写入或末行过长时返回 false，读取异常交由调用方回退
 */
async function hasStableFinalReply(file, previousUpdatedAt) {
  const before = fs.statSync(file);
  const age = Date.now() - Math.floor(before.mtimeMs);
  if (!before.isFile() || !before.size || age < 0 || age > 5000 || before.mtimeMs <= previousUpdatedAt) {
    return false;
  }
  await sleepMs(80);
  const fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NONBLOCK);
  try {
    const after = fs.fstatSync(fd);
    if (before.dev !== after.dev || before.ino !== after.ino || before.size !== after.size
      || before.mtimeMs !== after.mtimeMs || before.ctimeMs !== after.ctimeMs) return false;
    const tail = Buffer.allocUnsafe(Math.min(32768, after.size));
    if (fs.readSync(fd, tail, 0, tail.length, after.size - tail.length) !== tail.length
      || tail.at(-1) !== 10 || tail.length < 2) return false;
    const start = tail.lastIndexOf(10, tail.length - 2) + 1;
    if (start === 0 && after.size > tail.length) return false;
    const last = JSON.parse(tail.toString('utf8', start));
    return last?.type === 'PLANNER_RESPONSE' && last.status === 'DONE'
      && !(Array.isArray(last.tool_calls) ? last.tool_calls.length : last.tool_calls)
      && Boolean(cleanAssistantText(last.content));
  } finally {
    fs.closeSync(fd);
  }
}

/**
 * 在会话锁内等待 Stop 转录落盘，探测失败只等待原有 800 毫秒预算的剩余部分。
 * @param {Record<string, unknown>} payload 后台预测任务
 * @returns {Promise<void>} 终态稳定或等待预算用尽时继续
 */
async function waitForPredictionTranscript(payload) {
  const started = performance.now();
  if (payload.confirmedTopLevel && payload.transcriptPath) {
    try {
      if (await hasStableFinalReply(payload.transcriptPath, payload.previousUpdatedAt)) return;
    } catch {
      // 文件正在轮换或 JSON 尚未写完，沿用原有等待窗口。
    }
  }
  await sleepMs(800 - (performance.now() - started));
}

/**
 * 从 stdin 读取事件 JSON，带最大字节数上限防止异常大输入阻塞 Hook。
 * @param {NodeJS.ReadableStream} stream 输入流
 * @param {number} [maxBytes=524288] 最大读取字节数（默认 512KB）
 * @returns {Promise<string>} 读取到的完整字符串
 */
function readStdinLimited(stream, maxBytes = 512 * 1024) {
  return new Promise(
    /**
     * 收集输入流分片并在超限时停止累加。
     * @param {(text: string) => void} resolve 成功回调
     */
    (resolve) => {
      const chunks = [];
      let total = 0;
      stream.on(
        'data',
        /**
         * 接收 stdin 缓冲区并限制累计大小。
         * @param {Buffer | string} chunk 数据分片
         */
        (chunk) => {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
          if (total < maxBytes) {
            const slice = buf.subarray(0, Math.max(0, maxBytes - total));
            chunks.push(slice);
            total += slice.length;
          }
        },
      );
      stream.on(
        'end',
        /** 输入结束时拼接 UTF-8 文本。 */
        () => resolve(Buffer.concat(chunks).toString('utf8')),
      );
      stream.on(
        'error',
        /** 读取异常时回退为空字符串。 */
        () => resolve(''),
      );
    },
  );
}

/**
 * 判断进程环境变量是否携带防递归 Worker 标记。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {boolean} 命中任意 Worker 标记返回 true
 */
export function isRecursiveWorkerEnv(env = process.env) {
  return (
    env?.AGY_NEXT_PROMPT_WORKER === '1'
    || env?.AGY_COMPANION_WORKER === '1'
    || env?.AGY_TITLE_WORKER === '1'
    || env?.OIL_AGY_TITLE_WORKER === '1'
  );
}

/**
 * 判断进程环境变量是否显式要求跳过本次 Hook 触发（预留给外部脚本或自定义工作流静默调用）。
 * 支持 AGY_NEXT_PROMPT_SKIP 与 NEXT_PROMPT_SKIP，识别 1 / true / yes / on（不区分大小写）。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {boolean} 显式声明跳过时返回 true
 */
export function isExplicitSkipEnv(env = process.env) {
  for (const key of ['AGY_NEXT_PROMPT_SKIP', 'NEXT_PROMPT_SKIP']) {
    const raw = env?.[key];
    if (typeof raw !== 'string') {
      continue;
    }
    const norm = raw.trim().toLowerCase();
    if (norm === '1' || norm === 'true' || norm === 'yes' || norm === 'on') {
      return true;
    }
  }
  return false;
}

/**
 * 根据客户端类型与统一配置，决定本轮执行模式（先检查对应端总开关，再结合提示词与自动命名主从门控）。
 * @param {'desktop' | 'cli' | 'ide'} client 客户端类型
 * @param {Record<string, unknown>} config 插件配置对象
 * @returns {'combined' | 'suggest_only' | 'title_only' | 'skip'} 本轮执行模式
 */
export function resolveExecutionMode(client, config) {
  if (!isClientEnabled(client, config)) {
    return 'skip';
  }
  const titleMainEnabled = config?.titleEnabled !== undefined
    ? Boolean(config.titleEnabled)
    : config?.enableCombinedTitle !== false;
  const wantSuggestions = Boolean(config?.enabled);
  const wantTitle = titleMainEnabled
    && (client === 'cli' ? config?.titleEnableCli !== false : true);

  if (wantSuggestions && wantTitle) {
    return 'combined';
  }
  if (wantSuggestions) {
    return 'suggest_only';
  }
  if (wantTitle) {
    return 'title_only';
  }
  return 'skip';
}

/**
 * 以脱离父进程的方式派生后台 worker 进程，立即 unref 确保 Stop Hook 毫秒级返回。
 * @param {Record<string, unknown>} payload 传递给 worker 的任务载荷
 * @param {{ nodeBin?: string, env?: NodeJS.ProcessEnv }} [options={}] 派生选项
 * @returns {number | undefined} 子进程 PID
 */
export function spawnWorkerDetached(payload, options = {}) {
  const nodeBin = options.nodeBin || process.execPath;
  const env = { ...(options.env || process.env) };
  const child = spawn(
    nodeBin,
    [HOOK_SCRIPT_PATH, 'worker', '--payload-json', JSON.stringify(payload)],
    {
      cwd: PLUGIN_ROOT,
      env,
      detached: true,
      stdio: 'ignore',
      windowsHide: true,
    },
  );
  child.unref();
  return child.pid;
}

/**
 * 首次模型调用事件与停止事件共用过滤规则，仅停止事件按三态模式派生后台 worker。
 * 关键边界：仅 combined / suggest_only 模式写 threads/ 与拉起悬浮窗；title_only 不写 threads/、不改 index.json、不拉悬浮窗。
 * @param {Record<string, unknown>} event 首次模型调用事件只预热，停止事件才派发预测
 * @param {{ dataDir: string, env?: NodeJS.ProcessEnv, spawnWorker?: typeof spawnWorkerDetached, ensureOverlay?: boolean, ensureWarmup?: boolean }} options 执行选项
 * @returns {{ dispatched: boolean, reason?: string, conversationId?: string, mode?: 'combined' | 'suggest_only' | 'title_only' }} 调度结果
 */
export function handleHookEvent(event, options) {
  const env = options.env || process.env;
  if (isRecursiveWorkerEnv(env)) {
    return { dispatched: false, reason: 'worker_recursion' };
  }
  if (isExplicitSkipEnv(env)) {
    return { dispatched: false, reason: 'skip_env' };
  }
  const prewarming = event?.hookEventName === 'PreInvocation';
  // 同一轮的工具调用会再次触发此事件。只响应第一轮，避免反复续期和查询会话。
  if (prewarming && Number(event.invocationNum ?? 0) !== 0) {
    return { dispatched: false, reason: 'followup_invocation' };
  }
  // 共享宿主可能只提供工作区列表，不透传预测子进程的环境变量。
  if (prewarming && Array.isArray(event.workspacePaths) && event.workspacePaths.some(isRecursiveWorkdir)) {
    return { dispatched: false, reason: 'worker_recursion' };
  }
  const dataDir = options.dataDir;
  const config = loadConfig(dataDir, { env });
  const titleMainEnabled = config.titleEnabled !== undefined
    ? Boolean(config.titleEnabled)
    : config.enableCombinedTitle !== false;
  if (!config.enabled && !titleMainEnabled) {
    return { dispatched: false, reason: 'disabled' };
  }
  if (!event || typeof event !== 'object') {
    return { dispatched: false, reason: 'invalid_event' };
  }
  if (!prewarming && event.hookEventName && event.hookEventName !== 'Stop') {
    return { dispatched: false, reason: 'unsupported_event' };
  }
  if (!prewarming && event.continuationActive === true) {
    return { dispatched: false, reason: 'continuation_active' };
  }
  if (!prewarming && event.fullyIdle === false) {
    return { dispatched: false, reason: 'not_fully_idle' };
  }
  const terminationReason = String(event.terminationReason || '');
  if (!prewarming && IGNORED_TERMINATION_REASONS.has(terminationReason)) {
    return { dispatched: false, reason: `ignored_${terminationReason.toLowerCase()}` };
  }

  const allowCliDiscovery = Boolean(
    config.enableCli
    && (config.enabled || (titleMainEnabled && config.titleEnableCli !== false)),
  );
  const targetAppDataDir = resolveHookAppDataDir(event, { enableCli: allowCliDiscovery, env });
  if (!targetAppDataDir) {
    return { dispatched: false, reason: 'unsupported_client_or_recursive_cwd' };
  }

  let cid;
  try {
    cid = validateConversationId(event.conversationId);
  } catch {
    return { dispatched: false, reason: 'invalid_conversation_id' };
  }

  // 第一道防线：拦截子代理及非顶层无头会话（payload 显式标记或本地摘要库 parent/spawner/nesting_depth/non_top_level），不写 threads/ 与 index.json
  const isEventSubagent = Boolean(event.parentConversationId)
    || Boolean(event.spawnerConversationId)
    || event.nonTopLevel === true
    || Number(event.nestingDepth || 0) > 0;
  const level = isEventSubagent ? 'nested' : conversationLevelSync(cid, targetAppDataDir);
  if (level === 'nested') {
    return { dispatched: false, reason: 'subagent_skipped' };
  }

  const cwd = typeof event.cwd === 'string' ? event.cwd : '';
  let client = detectClientKind(targetAppDataDir);
  // 预热只需知道能否启动和使用哪个模型。桌面端与 IDE 路由相同时，无需读取历史或遍历工作区数据库。
  const distinguishIde = client === 'desktop'
    && (!prewarming || resolveExecutionMode('desktop', config) !== resolveExecutionMode('ide', config));
  const existing = !prewarming || distinguishIde ? readThreadState(dataDir, cid) : null;
  if (distinguishIde) {
    // 共享 hub 场景下 Antigravity IDE 也写 ~/.gemini/antigravity；保留已有 ide 标记并探测 IDE 工作区活跃会话
    if (existing?.client === 'ide' || isIdeWorkspaceConversation(cid, { cwd, env })) {
      client = 'ide';
    }
  }

  if (!isClientEnabled(client, config)) {
    return { dispatched: false, reason: 'client_disabled' };
  }

  const mode = resolveExecutionMode(client, config);
  if (mode === 'skip') {
    return { dispatched: false, reason: 'disabled' };
  }

  const terminalSource = client === 'cli' ? detectTerminalSource(env) : { bundleId: '', name: '' };
  const tmuxCtx = client === 'cli' ? detectTmuxContext(env) : { pane: '', socket: '' };

  // CLI 第一道无头进程防线：在 DB 尚未落盘的首轮即同步拦截 agy -p / --print 等非交互调用与嵌套子代理 CLI
  if (client === 'cli') {
    const isHeadlessCli = isNestedAgentCliEnv(cid, env, {
      tmuxPane: tmuxCtx.pane,
      sourceAppBundleId: terminalSource.bundleId,
    }) || isHeadlessCliProcess({
      startPid: options.parentPid,
      getProcessInfo: options.getProcessInfo,
    });
    if (isHeadlessCli) {
      return { dispatched: false, reason: 'headless_cli_skipped' };
    }
  }
  // 通过同一套开关、客户端和递归检查后才预热。预热阶段不读取正文、不写预测状态。
  if (options.ensureWarmup !== false) {
    try {
      const agyBin = findAgyBinary(config.agyBin, env);
      const warmModel = mode === 'title_only'
        ? String(config.titleModel || config.model || '')
        : String(config.model || '');
      if (agyBin && warmModel) {
        ensureWarmupDaemonRunning({ dataDir, binary: agyBin, model: warmModel, env });
      }
    } catch {
      // 预热失败不影响宿主提交消息和后续冷启动预测
    }
  }
  if (prewarming) {
    return { dispatched: false, reason: 'prewarm_only' };
  }
  const transcriptPath = resolveTranscriptPath(
    cid,
    targetAppDataDir,
    typeof event.transcriptPath === 'string' ? event.transcriptPath : '',
  );

  // 仅当需要产出下一步建议时才写入 threads/<cid>.json 与拉起悬浮窗；title_only 全程不触碰建议态
  const createdPlaceholder = Boolean((mode === 'combined' || mode === 'suggest_only') && !existing);
  const previousStatus = existing?.status || '';
  const previousUpdatedAt = typeof existing?.updatedAt === 'number' ? existing.updatedAt : 0;
  if (mode === 'combined' || mode === 'suggest_only') {
    const preserveGenerating = Boolean(
      existing
      && existing.status === 'generating'
      && Date.now() - Number(existing.updatedAt || 0) < 3000,
    );
    if (!preserveGenerating) {
      saveThreadState(
        dataDir,
        cid,
        {
          client,
          status: 'generating',
          model: config.model,
          error: '',
          skipReason: '',
          transcriptPath,
          appDataDir: targetAppDataDir,
          cwd,
          combinedTitle: mode === 'combined',
          sourceAppBundleId: terminalSource.bundleId || existing?.sourceAppBundleId || '',
          sourceAppName: terminalSource.name || existing?.sourceAppName || '',
          tmuxPane: tmuxCtx.pane || existing?.tmuxPane || '',
          tmuxSocket: tmuxCtx.socket || existing?.tmuxSocket || '',
          updatedAt: Date.now(),
        },
        { updateLatest: true, defaultModel: config.model },
      );
    }
  }

  const payload = {
    conversationId: cid,
    dataDir,
    appDataDir: targetAppDataDir,
    transcriptPath,
    cwd,
    client,
    mode,
    sourceAppBundleId: terminalSource.bundleId,
    sourceAppName: terminalSource.name,
    tmuxPane: tmuxCtx.pane,
    tmuxSocket: tmuxCtx.socket,
    createdPlaceholder,
    previousStatus,
    previousUpdatedAt,
    confirmedTopLevel: level === 'top',
    force: false,
    fromHook: true,
    terminationReason,
  };

  const spawner = options.spawnWorker || spawnWorkerDetached;
  spawner(payload, { env });

  if ((mode === 'combined' || mode === 'suggest_only') && config.overlayEnabled && options.ensureOverlay !== false) {
    try {
      ensureOverlayRunning(dataDir, PLUGIN_ROOT, { env });
    } catch {
      // 悬浮窗拉起异常绝不阻塞 Stop Hook
    }
  }
  return { dispatched: true, conversationId: cid, mode };
}

/**
 * 客户端被关闭或暂停时安全处理预写入的 generating 占位状态：
 * - 若本轮确认为新建空占位（createdPlaceholder=true 且无历史建议），或无旧记录标识的纯空占位，撤回清理；
 * - 若该会话此前已有历史记录（无论原本是 ready 含建议，还是 skipped/idle/error 等空建议历史），恢复原状态并保留原记录，绝不删除历史。
 * @param {string} dataDir 插件数据目录
 * @param {string} cid 会话 UUID
 * @param {Record<string, unknown> | null} existing 当前读取到的会话状态
 * @param {'desktop' | 'cli' | 'ide'} client 客户端类型
 * @param {Record<string, unknown>} config 当前插件配置
 * @param {{ createdPlaceholder?: boolean, previousStatus?: string, previousUpdatedAt?: number }} [meta={}] 占位元信息
 */
function restoreOrDiscardDisabledClientPlaceholder(dataDir, cid, existing, client, config, meta = {}) {
  if (!existing || existing.status !== 'generating') {
    return;
  }
  const hasPreviousSuggestions = Array.isArray(existing.suggestions) && existing.suggestions.length > 0;
  const hasExplicitPreviousRecord = meta.createdPlaceholder === false
    || (typeof meta.previousStatus === 'string' && meta.previousStatus.length > 0 && meta.previousStatus !== 'generating');
  const shouldRemove = !hasPreviousSuggestions && !hasExplicitPreviousRecord;

  if (shouldRemove) {
    removeThreadState(dataDir, cid);
    return;
  }

  const restoredStatus = (typeof meta.previousStatus === 'string' && meta.previousStatus && meta.previousStatus !== 'generating')
    ? meta.previousStatus
    : (hasPreviousSuggestions ? 'ready' : 'idle');
  const restoredUpdatedAt = (typeof meta.previousUpdatedAt === 'number' && meta.previousUpdatedAt > 0)
    ? meta.previousUpdatedAt
    : (typeof existing.updatedAt === 'number' && existing.updatedAt > 0 ? existing.updatedAt : Date.now());

  saveThreadState(
    dataDir,
    cid,
    {
      client,
      status: restoredStatus,
      error: '',
      skipReason: restoredStatus === 'skipped' ? (existing.skipReason || '') : '',
      updatedAt: restoredUpdatedAt,
    },
    { updateLatest: false, defaultModel: config?.model },
  );
}

/**
 * 独立执行纯标题模式 Worker（严禁调用 saveThreadState，异常与结果仅落盘至 title_states/ 与 logs/）。
 * @param {Record<string, unknown>} payload 任务载荷
 * @param {{ dataDir: string, titleDataDir: string, pluginRoot: string, titlePredictor?: typeof predictTitleOnly, settleDelayMs?: number, initialTitleWaitMs?: number, env?: NodeJS.ProcessEnv, legacyTitlePluginDir?: string | null, globalConfigPath?: string, sqliteAvailable?: boolean }} options 运行选项
 * @returns {Promise<Record<string, unknown>>} 标题命名结果
 */
async function runTitleOnlyWorker(payload, options) {
  const cid = validateConversationId(payload?.conversationId);
  const dataDir = options.dataDir;
  const titleDataDir = options.titleDataDir;
  const pluginRoot = options.pluginRoot;
  const env = options.env || process.env;
  const fromHook = Boolean(payload?.fromHook);
  const config = loadConfig(dataDir);
  const staleMs = computeDynamicLockStaleMs(config);
  const lockWaitMs = Math.max(5_000, Number(config.modelTimeoutSeconds || 45) * 2 * 1000);
  const titlePredictorFn = options.titlePredictor || predictTitleOnly;

  const locked = await withConversationLock(
    dataDir,
    cid,
    /**
     * 在单会话互斥锁保护下执行纯标题命名流程。
     * @returns {Promise<Record<string, unknown>>} 命名结果
     */
    async () => {
      const delayMs = typeof options.settleDelayMs === 'number'
        ? options.settleDelayMs
        : (fromHook && !payload?.skipDelay ? 800 : 0);
      if (delayMs > 0) {
        await sleepMs(delayMs);
      }

      const latestConfig = loadConfig(dataDir, { env });
      const appDataDir = (typeof payload?.appDataDir === 'string' && payload.appDataDir.trim())
        ? path.resolve(payload.appDataDir)
        : resolveConversationAppDataDir(cid, { enableCli: true, env });
      const client = (payload?.client === 'cli' || payload?.client === 'ide' || payload?.client === 'desktop')
        ? payload.client
        : detectClientKind(appDataDir);

      if (fromHook && !isClientEnabled(client, latestConfig)) {
        return { status: 'client_disabled', conversation_id: cid, client };
      }

      // 过渡期旧 agy-title 精确退让校验：防止无锁并发双跑互锁
      if (fromHook) {
        const legacyConflict = detectLegacyTitleConflict({
          mode: 'title_only',
          client,
          config: latestConfig,
          currentPluginDirName: path.basename(pluginRoot),
          legacyTitlePluginDir: options.legacyTitlePluginDir,
          globalConfigPath: options.globalConfigPath,
          env,
        });
        if (legacyConflict.defer) {
          const out = { status: legacyConflict.reason, conversation_id: cid, client };
          auditTitleEvent(titleDataDir, cid, out);
          return out;
        }
      }

      const deadline = Date.now() + Math.max(5, Number(latestConfig.modelTimeoutSeconds || 45)) * 1000;
      const slotWaitMs = Math.max(5_000, Number(latestConfig.modelTimeoutSeconds || 45) * 1000);

      return processTitleOnlyConversation({
        conversationId: cid,
        dataDir: titleDataDir,
        configDataDir: dataDir,
        appDataDir,
        client,
        config: latestConfig,
        apply: true,
        fromHook,
        transcriptPath: typeof payload?.transcriptPath === 'string' ? payload.transcriptPath : '',
        cwd: typeof payload?.cwd === 'string' ? payload.cwd : '',
        env,
        initialTitleWaitMs: options.initialTitleWaitMs,
        sqliteAvailable: options.sqliteAvailable,
        /**
         * 在全局并发槽位锁内执行纯标题模型调用（获取槽位后重读主配置，防排队期间关端或暂停仍触发调用）。
         * @param {Record<string, unknown>} context 标题上下文
         * @returns {Promise<{ titleCandidate?: Record<string, unknown>, usage?: Record<string, unknown>, modelUsed?: string, abortedStatus?: string }>} 标题模型结果
         */
        generateTitle: async (context) => {
          const slotRes = await withWorkerSlot(
            dataDir,
            latestConfig.maxParallelWorkers,
            /**
             * 获取并发槽位后先复核最新主配置，再调用纯标题独立轻量模型。
             * @returns {Promise<{ titleCandidate?: Record<string, unknown>, usage?: Record<string, unknown>, modelUsed?: string, abortedStatus?: string }>} 标题预测结果
             */
            async () => {
              /**
               * 在每次尝试调用或降级重试纯标题模型前，重读主配置检查客户端与命名开关。
               * @returns {string | null} 需要中止时返回原因码，允许继续返回 null
               */
              const checkTitleAbort = () => {
                if (!fromHook) {
                  return null;
                }
                const liveCfg = loadConfig(dataDir, { env });
                if (!isClientEnabled(client, liveCfg)) {
                  return 'client_disabled';
                }
                if (!liveCfg.titleEnabled) {
                  return 'disabled';
                }
                if (client === 'cli' && !liveCfg.titleEnableCli) {
                  return 'cli_disabled';
                }
                return null;
              };
              const abortNow = checkTitleAbort();
              if (abortNow) {
                return { abortedStatus: abortNow };
              }
              const slotConfig = loadConfig(dataDir, { env });
              return titlePredictorFn({
                conversationId: cid,
                context,
                config: slotConfig,
                pluginRoot,
                dataDir,
                env,
                purpose: 'title_only',
                deadline,
                shouldAbort: checkTitleAbort,
              });
            },
            { waitMs: slotWaitMs, staleMs },
          );
          if (!slotRes.acquired) {
            throw new Error(t('backend.hook.titleSlotsFull', undefined, { config: latestConfig, env }));
          }
          return slotRes.value;
        },
      });
    },
    { waitMs: lockWaitMs, staleMs },
  );

  if (!locked.acquired) {
    return { status: 'busy', conversation_id: cid };
  }
  return locked.value;
}

/**
 * 执行单会话后台预测/命名流程：先完成生产目录安全懒迁移，再按 mode 分流执行。
 * @param {Record<string, unknown>} payload 任务载荷
 * @param {{ dataDir?: string, titleDataDir?: string, pluginRoot?: string, predictor?: typeof predictSuggestions, titlePredictor?: typeof predictTitleOnly, settleDelayMs?: number, initialTitleWaitMs?: number, env?: NodeJS.ProcessEnv, legacyTitlePluginDir?: string | null, globalConfigPath?: string, sqliteAvailable?: boolean }} [options={}] 运行选项
 * @returns {Promise<Record<string, unknown>>} 最终会话状态或跳过摘要
 */
export async function runWorker(payload, options = {}) {
  const cid = validateConversationId(payload?.conversationId);
  const env = options.env || process.env;
  const dataDir = resolveDataDir(
    options.dataDir || (typeof payload?.dataDir === 'string' ? payload.dataDir : undefined),
    env,
  );
  const pluginRoot = options.pluginRoot || PLUGIN_ROOT;

  // 后台初始化阶段执行幂等生产目录懒迁移（读取配置与 title_states/ 前等待迁移锁释放）
  try {
    await migrateLegacyDataIfNeeded(dataDir, { env });
  } catch {
    // 迁移异常绝不阻断后续主流程
  }

  const titleDataDir = options.titleDataDir || resolveTitleDataDir(env, dataDir);
  const force = Boolean(payload?.force);
  const fromHook = Boolean(payload?.fromHook);
  const config = loadConfig(dataDir, { env });

  if (payload?.mode === 'title_only' && !force) {
    return runTitleOnlyWorker(payload, {
      dataDir,
      titleDataDir,
      pluginRoot,
      titlePredictor: options.titlePredictor,
      settleDelayMs: options.settleDelayMs,
      initialTitleWaitMs: options.initialTitleWaitMs,
      env,
      legacyTitlePluginDir: options.legacyTitlePluginDir,
      globalConfigPath: options.globalConfigPath,
      sqliteAvailable: options.sqliteAvailable,
    });
  }

  const predictorFn = options.predictor || predictSuggestions;
  const titlePredictorFn = options.titlePredictor || predictTitleOnly;
  const staleMs = computeDynamicLockStaleMs(config);
  const lockWaitMs = Math.max(5_000, Number(config.modelTimeoutSeconds || 45) * 2 * 1000);

  const locked = await withConversationLock(
    dataDir,
    cid,
    /**
     * 在单会话互斥锁保护下执行完整的预测与状态落盘流程。
     * @returns {Promise<Record<string, unknown>>} 更新后的会话状态
     */
    async () => {
      if (typeof options.settleDelayMs === 'number') {
        if (options.settleDelayMs > 0) await sleepMs(options.settleDelayMs);
      } else if (fromHook && !force && !payload?.skipDelay) {
        await waitForPredictionTranscript(payload);
      }

      const latestConfig = loadConfig(dataDir, { env });
      const existing = readThreadState(dataDir, cid);
      const appDataDir = (typeof payload?.appDataDir === 'string' && payload.appDataDir.trim())
        ? path.resolve(payload.appDataDir)
        : (existing?.appDataDir || resolveConversationAppDataDir(cid, { enableCli: true, env }));
      const cwd = typeof payload?.cwd === 'string' && payload.cwd
        ? payload.cwd
        : (existing?.cwd || '');
      let client = typeof payload?.client === 'string' && (payload.client === 'cli' || payload.client === 'ide' || payload.client === 'desktop')
        ? payload.client
        : detectClientKind(appDataDir);
      if (client === 'desktop') {
        if (existing?.client === 'ide' || isIdeWorkspaceConversation(cid, { cwd, env })) {
          client = 'ide';
        }
      }
      const placeholderMeta = {
        createdPlaceholder: payload?.createdPlaceholder,
        previousStatus: typeof payload?.previousStatus === 'string' ? payload.previousStatus : '',
        previousUpdatedAt: typeof payload?.previousUpdatedAt === 'number' ? payload.previousUpdatedAt : 0,
      };
      if (!force && !isClientEnabled(client, latestConfig)) {
        restoreOrDiscardDisabledClientPlaceholder(dataDir, cid, existing, client, latestConfig, placeholderMeta);
        return {
          conversationId: cid,
          client,
          status: 'skipped',
          skipReason: 'client_disabled',
        };
      }
      const sourceAppBundleId = typeof payload?.sourceAppBundleId === 'string' && payload.sourceAppBundleId.trim()
        ? payload.sourceAppBundleId.trim()
        : (existing?.sourceAppBundleId || '');
      const sourceAppName = typeof payload?.sourceAppName === 'string' && payload.sourceAppName.trim()
        ? payload.sourceAppName.trim()
        : (existing?.sourceAppName || '');
      const tmuxPane = typeof payload?.tmuxPane === 'string' && payload.tmuxPane.trim()
        ? payload.tmuxPane.trim()
        : (existing?.tmuxPane || '');
      const tmuxSocket = typeof payload?.tmuxSocket === 'string' && payload.tmuxSocket.trim()
        ? payload.tmuxSocket.trim()
        : (existing?.tmuxSocket || '');
      const transcriptPath = resolveTranscriptPath(
        cid,
        appDataDir,
        (typeof payload?.transcriptPath === 'string' && payload.transcriptPath)
          ? payload.transcriptPath
          : (existing?.transcriptPath || ''),
      );

      if (!force && !latestConfig.enabled) {
        return saveThreadState(
          dataDir,
          cid,
          {
            client,
            status: 'skipped',
            skipReason: 'disabled',
            error: '',
            transcriptPath,
            appDataDir,
            cwd,
          },
          { updateLatest: false, defaultModel: latestConfig.model },
        );
      }

      const meta = await readConversationMetaForTitle(cid, appDataDir, env, {
        sqliteAvailable: options.sqliteAvailable,
      });
      // 第二道防线：若首轮 DB 尚未落盘导致绕过同步 Hook 拦截，此处复核发现为子代理时撤回预写入的占位记录
      if (meta.isSubagent) {
        removeThreadState(dataDir, cid);
        return {
          conversationId: cid,
          client,
          status: 'skipped',
          skipReason: 'subagent_skipped',
        };
      }
      const effectiveCwd = cwd || meta.workspaces[0] || '';
      const title = meta.title || await readConversationTitle(cid, appDataDir, { env });
      const turns = readTranscriptTurns(transcriptPath);
      const snap = buildPredictionContext({ title, cwd: effectiveCwd, turns }, latestConfig);

      if (!snap.hasMessages) {
        return saveThreadState(
          dataDir,
          cid,
          {
            title: title || existing?.title || '',
            client,
            status: 'skipped',
            suggestions: [],
            skipReason: 'empty_conversation',
            error: '',
            transcriptPath,
            appDataDir,
            cwd: effectiveCwd,
            sourceAppBundleId,
            sourceAppName,
            tmuxPane,
            tmuxSocket,
          },
          { updateLatest: !fromHook, defaultModel: latestConfig.model },
        );
      }

      // 非强制重算时，若指纹未变且已有可用建议，则直接恢复 ready 状态
      if (
        !force
        && existing
        && existing.fingerprint === snap.fingerprint
        && Array.isArray(existing.suggestions)
        && existing.suggestions.length > 0
      ) {
        return saveThreadState(
          dataDir,
          cid,
          {
            title: title || existing.title,
            client,
            status: 'ready',
            error: '',
            skipReason: '',
            transcriptPath,
            appDataDir,
            cwd: effectiveCwd,
          },
          { updateLatest: false, defaultModel: latestConfig.model },
        );
      }

      // 合并标题模式：检查主从开关、过渡期旧插件退让、SQLite 可靠性、归档/子代理/锁定与手动改名保护
      const titleMainEnabled = latestConfig.titleEnabled !== undefined
        ? Boolean(latestConfig.titleEnabled)
        : latestConfig.enableCombinedTitle !== false;
      const wantTitleInCombined = payload?.mode === 'suggest_only'
        ? false
        : (titleMainEnabled && (client === 'cli' ? latestConfig.titleEnableCli !== false : true));

      let titleEligible = false;
      let titleSnap = null;
      let preloadedConflicts = [];
      if (wantTitleInCombined) {
        const legacyConflict = fromHook
          ? detectLegacyTitleConflict({
            mode: 'combined',
            client,
            config: latestConfig,
            currentPluginDirName: path.basename(pluginRoot),
            legacyTitlePluginDir: options.legacyTitlePluginDir,
            globalConfigPath: options.globalConfigPath,
            env,
          })
          : { defer: false, reason: '' };

        if (legacyConflict.defer) {
          auditTitleEvent(titleDataDir, cid, { status: legacyConflict.reason, client, source: 'combined' });
        } else {
          const eligibility = evaluateTitleEligibility({
            conversationId: cid,
            titleDataDir,
            meta: { ...meta, title },
            latestTurnId: snap.latestTurnId,
            fromHook,
            applyLockOnExternalRename: true,
          });
          if (!eligibility.eligible && eligibility.reason === 'sqlite_unavailable') {
            auditTitleEvent(titleDataDir, cid, { status: 'sqlite_unavailable', client, source: 'combined' });
          }
          titleEligible = eligibility.eligible;
          if (titleEligible) {
            titleSnap = buildTitleSnapshot(
              { title, cwd: effectiveCwd, projectId: meta.projectId, clientKind: client, turns },
              latestConfig,
            );
            const existingTitleSet = await listExistingTitles(appDataDir, meta.projectId, cid, {
              dataDir: titleDataDir,
              scopeKey: titleSnap.scopeKey,
              env,
              sqliteAvailable: options.sqliteAvailable,
            });
            if (existingTitleSet.size > 0) {
              preloadedConflicts = Array.from(existingTitleSet).slice(0, 50);
            }
          }
        }
      }

      const combinedContext = {
        ...snap.context,
        title_enabled: titleEligible,
        ...(preloadedConflicts.length > 0 ? { conflicting_titles: preloadedConflicts } : {}),
      };

      const deadline = Date.now() + Math.max(5, Number(latestConfig.modelTimeoutSeconds || 45)) * 1000;
      const slotWaitMs = Math.max(5_000, Number(latestConfig.modelTimeoutSeconds || 45) * 1000);
      const slotRes = await withWorkerSlot(
        dataDir,
        latestConfig.maxParallelWorkers,
        /**
         * 获取并发槽位后先重读最新配置复核客户端与总开关，并在主模型与 fallback 备用模型每次调用前持续校验。
         * @returns {Promise<Record<string, unknown>>} 模型预测结果或提前中止标记
         */
        async () => {
          /**
           * 每次尝试调用主模型或 fallback 备用模型前实时复核客户端与自动预测开关。
           * @returns {string | null} 需中止时返回原因码，允许继续返回 null
           */
          const checkPredictAbort = () => {
            if (force) {
              return null;
            }
            const liveCfg = loadConfig(dataDir, { env });
            if (!isClientEnabled(client, liveCfg)) {
              return 'client_disabled';
            }
            if (!liveCfg.enabled) {
              return 'disabled';
            }
            return null;
          };
          const abortNow = checkPredictAbort();
          if (abortNow) {
            return { __abortedReason: abortNow };
          }
          const slotConfig = loadConfig(dataDir, { env });
          return predictorFn({
            conversationId: cid,
            context: combinedContext,
            config: slotConfig,
            pluginRoot,
            mode: titleEligible ? 'combined' : 'suggest_only',
            dataDir,
            env,
            deadline,
            shouldAbort: checkPredictAbort,
          });
        },
        { waitMs: slotWaitMs, staleMs },
      );

      if (!slotRes.acquired) {
        return saveThreadState(
          dataDir,
          cid,
          {
            title: title || existing?.title || '',
            client,
            status: 'error',
            model: latestConfig.model,
            error: t('backend.hook.predictSlotsFull', undefined, { config: latestConfig, env }),
            skipReason: '',
            transcriptPath,
            appDataDir,
            cwd: effectiveCwd,
          },
          { updateLatest: false, defaultModel: latestConfig.model },
        );
      }

      const prediction = slotRes.value;
      // 模型耗时或槽位排队期间配置可能变更，或 IDE 刚把新会话 ID 刷入 state.vscdb，落盘前重读最新配置复核
      const postConfig = loadConfig(dataDir, { env });
      if (client === 'desktop' && isIdeWorkspaceConversation(cid, { cwd: effectiveCwd, env })) {
        client = 'ide';
      }
      if (prediction?.__abortedReason === 'client_disabled' || (!force && !isClientEnabled(client, postConfig))) {
        restoreOrDiscardDisabledClientPlaceholder(dataDir, cid, existing, client, postConfig, placeholderMeta);
        return {
          conversationId: cid,
          client,
          status: 'skipped',
          skipReason: 'client_disabled',
        };
      }
      if (prediction?.__abortedReason === 'disabled') {
        restoreOrDiscardDisabledClientPlaceholder(dataDir, cid, existing, client, postConfig, placeholderMeta);
        return {
          conversationId: cid,
          client,
          status: 'skipped',
          skipReason: 'disabled',
        };
      }

      let effectiveTitle = title || existing?.title || '';
      const suggestions = Array.isArray(prediction?.suggestions) ? prediction.suggestions : [];

      // 先将下一步建议原子落盘为 ready/skipped，立即解除 UI 与悬浮窗等待，再做标题写回/重名避让
      let savedState = saveThreadState(
        dataDir,
        cid,
        {
          title: effectiveTitle,
          client,
          status: suggestions.length === 0 ? 'skipped' : 'ready',
          suggestions,
          model: prediction?.modelUsed || latestConfig.model,
          fingerprint: snap.fingerprint,
          durationMs: Number(prediction?.durationMs || 0),
          error: '',
          skipReason: suggestions.length === 0 ? 'no_suggestions' : '',
          transcriptPath,
          appDataDir,
          cwd: effectiveCwd,
          sourceAppBundleId,
          sourceAppName,
          tmuxPane,
          tmuxSocket,
        },
        { updateLatest: suggestions.length > 0 ? !fromHook : false, defaultModel: latestConfig.model },
      );

      // 若本轮合并产出了标题候选，安全校验并双通道写回（标题异常绝不影响已落盘的建议）
      const postTitleMainEnabled = postConfig.titleEnabled !== undefined
        ? Boolean(postConfig.titleEnabled)
        : postConfig.enableCombinedTitle !== false;
      const postWantTitle = postTitleMainEnabled
        && (force || isClientEnabled(client, postConfig))
        && (client === 'cli' ? postConfig.titleEnableCli !== false : true);
      if (titleEligible && postWantTitle && prediction?.titleCandidate) {
        try {
          const titleApplied = await applyCombinedTitleResult({
            conversationId: cid,
            rawTitleCandidate: prediction.titleCandidate,
            currentTitle: title,
            projectHint: String(snap.context?.project_hint || ''),
            projectId: meta.projectId || '',
            scopeKey: titleSnap?.scopeKey || '',
            titleFingerprint: titleSnap?.fingerprint || '',
            latestTurnId: snap.latestTurnId,
            fromHook,
            appDataDir,
            titleDataDir,
            allowPbtxtFallback: postConfig.titleAllowPbtxtFallback !== false,
            env,
            /**
             * 在重名查询与二次重试完成、即将执行标题写回前，最后一次重读主配置校验客户端与标题开关。
             * @returns {string | null} 需中止写入返回原因码，允许写回返回 null
             */
            shouldAbortBeforeWrite: () => {
              if (force) {
                return null;
              }
              const writeCfg = loadConfig(dataDir, { env });
              if (!isClientEnabled(client, writeCfg)) {
                return 'client_disabled';
              }
              const writeTitleOn = writeCfg.titleEnabled !== undefined
                ? Boolean(writeCfg.titleEnabled)
                : writeCfg.enableCombinedTitle !== false;
              if (!writeTitleOn) {
                return 'disabled';
              }
              if (client === 'cli' && writeCfg.titleEnableCli === false) {
                return 'cli_disabled';
              }
              return null;
            },
            /**
             * 首轮联合模型仍产出重名标题时，在共享总 deadline 剩余时间充足时执行一次轻量重试。
             * @param {string[]} conflicts 冲突标题列表
             * @returns {Promise<unknown>} 重试得到的标题候选
             */
            retryTitleFn: async (conflicts) => {
              if (deadline - Date.now() < 6_000 || !titleSnap) {
                return null;
              }
              const retrySlot = await withWorkerSlot(
                dataDir,
                postConfig.maxParallelWorkers,
                /**
                 * 获取槽位后先复核最新配置，再调用纯标题模型完成重名避让。
                 * @returns {Promise<Record<string, unknown> | null>} 模型返回或中止空值
                 */
                async () => {
                  /**
                   * 每次尝试调用或降级重试标题模型前复核最新配置。
                   * @returns {string | null} 需中止返回原因码，否则返回 null
                   */
                  const checkRetryAbort = () => {
                    if (force) {
                      return null;
                    }
                    const liveCfg = loadConfig(dataDir, { env });
                    if (!isClientEnabled(client, liveCfg)) {
                      return 'client_disabled';
                    }
                    const liveTitleOn = liveCfg.titleEnabled !== undefined
                      ? Boolean(liveCfg.titleEnabled)
                      : liveCfg.enableCombinedTitle !== false;
                    if (!liveTitleOn) {
                      return 'disabled';
                    }
                    if (client === 'cli' && liveCfg.titleEnableCli === false) {
                      return 'cli_disabled';
                    }
                    return null;
                  };
                  if (checkRetryAbort()) {
                    return null;
                  }
                  const retryCfg = loadConfig(dataDir, { env });
                  return titlePredictorFn({
                    conversationId: cid,
                    context: {
                      ...titleSnap.context,
                      conflicting_titles: conflicts,
                      naming_feedback: '候选与已有会话重名。请用对话里真实的项目、模块或内容主题区分；无法区分就 keep，不编造编号。',
                    },
                    config: retryCfg,
                    pluginRoot,
                    dataDir,
                    env,
                    purpose: 'combined_conflict_retry',
                    deadline,
                    shouldAbort: checkRetryAbort,
                  });
                },
                { waitMs: Math.max(1_000, deadline - Date.now()), staleMs },
              );
              return retrySlot.acquired ? retrySlot.value?.titleCandidate : null;
            },
          });
          if (titleApplied?.title && titleApplied.title !== effectiveTitle) {
            effectiveTitle = titleApplied.title;
            savedState = saveThreadState(
              dataDir,
              cid,
              { title: effectiveTitle },
              { updateLatest: false, defaultModel: latestConfig.model },
            );
          }
        } catch {
          // 标题写回异常静默隔离，保证下一步建议照常展示
        }
      }

      return savedState;
    },
    { waitMs: lockWaitMs, staleMs },
  );

  if (!locked.acquired) {
    return { status: 'busy', conversationId: cid };
  }
  return locked.value;
}

/**
 * 解析布尔型 CLI 参数值（支持 true/false/1/0/on/off）。
 * @param {unknown} raw 原始参数值
 * @param {string} flagName 选项名（用于错误提示）
 * @returns {boolean} 解析后的布尔值
 * @throws {Error} 无法识别为布尔值时抛出异常
 */
export function parseBooleanFlagValue(raw, flagName) {
  if (typeof raw === 'boolean') {
    return raw;
  }
  const norm = String(raw || '').trim().toLowerCase();
  if (norm === 'true' || norm === '1' || norm === 'yes' || norm === 'on') {
    return true;
  }
  if (norm === 'false' || norm === '0' || norm === 'no' || norm === 'off') {
    return false;
  }
  throw new Error(t('backend.hook.flagBoolean', { flag: flagName, value: String(raw) }));
}

/**
 * 解析命令行选项，区分纯布尔开关与值参数，避免布尔开关吞掉位置参数。
 * @param {string[]} argv 命令行参数切片（不含 node 与脚本路径）
 * @returns {{ command: string, positional: string[], flags: Record<string, string | boolean> }} 解析结果
 */
export function parseCliArgs(argv) {
  const positional = [];
  const flags = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg.startsWith('--')) {
      const eqIdx = arg.indexOf('=');
      if (eqIdx > 2) {
        flags[arg.slice(2, eqIdx)] = arg.slice(eqIdx + 1);
      } else {
        const key = arg.slice(2);
        if (BOOLEAN_FLAGS.has(key)) {
          flags[key] = true;
          continue;
        }
        const next = argv[i + 1];
        if (VALUE_FLAGS.has(key) && next !== undefined) {
          flags[key] = next;
          i += 1;
        } else if (next !== undefined && !next.startsWith('--')) {
          flags[key] = next;
          i += 1;
        } else {
          flags[key] = true;
        }
      }
    } else {
      positional.push(arg);
    }
  }
  return {
    command: positional[0] || '',
    positional: positional.slice(1),
    flags,
  };
}

/**
 * 执行一次性建议注入（供 tmux 热键 run-shell 或外部脚本直接调用）。
 * @param {string} dataDir 插件数据目录
 * @param {{ indexNum: number, pane?: string, conversationId?: string, send?: boolean, forcePane?: boolean, env?: NodeJS.ProcessEnv, injector?: typeof injectOrFallbackCopy, stream?: { isTTY?: boolean, write: (chunk: string) => unknown } }} options 注入参数
 * @returns {{ ok: boolean, conversationId?: string, index?: number, prompt?: string, result?: Record<string, unknown>, error?: string }} 执行摘要
 */
export function runInjectCommand(dataDir, options) {
  const env = options?.env || process.env;
  let localeConfig = { language: 'auto' };
  try {
    localeConfig = loadConfig(dataDir);
  } catch {
    // 忽略配置读取失败，按系统语言兜底
  }
  const localeOpts = { config: localeConfig, env };
  const idxNum = Number(options?.indexNum);
  if (!Number.isInteger(idxNum) || idxNum < 1 || idxNum > 3) {
    return { ok: false, error: t('backend.hook.indexInvalid', undefined, localeOpts) };
  }
  const rawExplicitPane = typeof options?.pane === 'string' ? options.pane.trim() : '';
  if (rawExplicitPane && !isValidTmuxPane(rawExplicitPane)) {
    return { ok: false, error: t('backend.hook.paneInvalid', { pane: rawExplicitPane }, localeOpts) };
  }
  const requestedPane = rawExplicitPane
    || (isValidTmuxPane(env?.TMUX_PANE) ? String(env.TMUX_PANE).trim() : '');

  const resolved = resolveTargetConversationId(dataDir, {
    conversationId: options?.conversationId,
    tmuxPane: requestedPane,
    preferCli: true,
  });
  if (!resolved.conversationId) {
    return { ok: false, error: t('backend.hook.noRecordedSuggestions', undefined, localeOpts) };
  }

  const thread = readThreadState(dataDir, resolved.conversationId);
  const suggestions = Array.isArray(thread?.suggestions) ? thread.suggestions : [];
  const item = suggestions[idxNum - 1];
  if (!item || !item.prompt) {
    return {
      ok: false,
      conversationId: resolved.conversationId,
      index: idxNum,
      error: t('backend.hook.indexOutOfRange', { count: suggestions.length, index: idxNum }, localeOpts),
    };
  }

  const targetPane = requestedPane || (isValidTmuxPane(thread?.tmuxPane) ? String(thread.tmuxPane) : '');
  const socket = String(thread?.tmuxSocket || parseTmuxSocket(env?.TMUX) || '');
  const injector = options?.injector || injectOrFallbackCopy;
  const result = injector(item.prompt, {
    pane: targetPane,
    socket,
    send: Boolean(options?.send),
    forcePane: Boolean(options?.forcePane),
    env,
    locale: localeConfig.language,
    stream: options?.stream,
  });

  return {
    ok: Boolean(result.ok),
    conversationId: resolved.conversationId,
    index: idxNum,
    prompt: item.prompt,
    result,
    error: result.ok ? undefined : (result.detail || result.reason || t('backend.hook.injectFailed', undefined, localeOpts)),
  };
}

/**
 * hook.mjs 主入口：直接处理 hook 与 worker，并将全部其他既有子命令兼容透传至 src/cli.mjs。
 * @param {string[]} [argv=process.argv.slice(2)] 命令行参数
 * @returns {Promise<number>} 进程退出码
 */
async function main(argv = process.argv.slice(2)) {
  const { command, flags } = parseCliArgs(argv);
  const cliDataDir = typeof flags['data-dir'] === 'string' ? flags['data-dir'] : undefined;
  const dataDir = resolveDataDir(cliDataDir);

  if (command === 'hook' || command === 'prewarm') {
    try {
      const raw = await readStdinLimited(process.stdin);
      if (raw.trim()) {
        const event = JSON.parse(raw);
        // 即使宿主省略事件名，预热入口也绝不能误派发正式预测。
        if (command === 'prewarm') {
          event.hookEventName = 'PreInvocation';
        }
        handleHookEvent(event, { dataDir });
      }
    } catch {
      // Hook 绝不抛出未捕获错误阻塞宿主对话循环
    }
    process.stdout.write('{}\n');
    return 0;
  }

  if (command === 'worker') {
    let payload = null;
    try {
      const rawJson = typeof flags['payload-json'] === 'string' ? flags['payload-json'] : '';
      payload = JSON.parse(rawJson);
      await runWorker(payload, { dataDir: cliDataDir });
    } catch (err) {
      const errMessage = (err instanceof Error ? err.message : String(err)).slice(0, 300);
      try {
        if (payload?.conversationId) {
          const cid = validateConversationId(payload.conversationId);
          const targetDir = resolveDataDir(cliDataDir || payload.dataDir);
          // 关键隔离：title_only 异常严禁写入 threads/ 与 index.json，仅记录至 logs/<cid>.jsonl
          if (payload?.mode === 'title_only') {
            auditTitleEvent(resolveTitleDataDir(process.env, targetDir), cid, {
              status: 'error',
              message: errMessage,
              client: payload.client || '',
              source: 'title_only_worker',
            });
          } else {
            saveThreadState(
              targetDir,
              cid,
              {
                status: 'error',
                error: errMessage,
                skipReason: '',
              },
              { updateLatest: false },
            );
          }
        }
      } catch {
        // 忽略错误状态落盘异常
      }
    }
    return 0;
  }

  // 全部其他既有子命令（status / doctor / suggest / overlay / tui / inject / config / title）透传至 cli.mjs
  const { runCli } = await import('./cli.mjs');
  return runCli(argv);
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
  main()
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
       * 兜底捕获未处理异常，确保非 hook 命令返回非零状态码。
       * @param {Error} err 未捕获异常
       */
      (err) => {
        process.stderr.write(`${err instanceof Error ? err.message : String(err)}\n`);
        process.exitCode = 1;
      },
    );
}
