/**
 * 对话记录解析、标题读取、端识别与上下文指纹模块。
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { expandHome } from './config.mjs';
import { t } from './i18n.mjs';
import { validateConversationId } from './storage.mjs';

/** 上下文提取与指纹策略版本号，规则变更时递增以触发重新预测 */
export const POLICY_VERSION = 1;

/** 需要忽略的防递归临时工作目录前缀（防止插件自身及旧版插件互触发） */
const RECURSIVE_DIR_PREFIXES = [
  'next-prompt-',
  'agy-next-prompt-',
  'agy-companion-',
  'agy-title-',
  'oil-agy-title-',
];

/** 需要从用户原始输入中剥离的宿主注入系统标签 */
const USER_STRIP_TAGS = [
  'ADDITIONAL_METADATA',
  'USER_SETTINGS_CHANGE',
  'SYSTEM_MESSAGE',
  'in-app-browser-context',
  'environment_context',
  'recommended_plugins',
  'skills_instructions',
  'app-context',
];

/** 泛化目录名黑名单，不作为项目线索透传 */
const GENERIC_DIR_NAMES = new Set([
  'desktop',
  'documents',
  'downloads',
  'tmp',
  'temp',
  'project',
  'projects',
]);

/**
 * 返回 Antigravity 桌面端默认数据目录，支持环境变量覆盖。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} 桌面端数据目录绝对路径
 */
export function defaultDesktopAppDataDir(env = process.env) {
  const override = env?.AGY_NEXT_PROMPT_APP_DATA_DIR || env?.ANTIGRAVITY_APP_DATA_DIR;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  return path.join(os.homedir(), '.gemini', 'antigravity');
}

/**
 * 返回 agy CLI 默认数据目录，支持环境变量覆盖。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} CLI 数据目录绝对路径
 */
export function defaultCliAppDataDir(env = process.env) {
  const override = env?.AGY_NEXT_PROMPT_CLI_APP_DATA_DIR;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  return path.join(os.homedir(), '.gemini', 'antigravity-cli');
}

/**
 * 返回 Antigravity IDE 默认数据目录，支持 AGY_NEXT_PROMPT_IDE_APP_DATA_DIR 覆盖。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} IDE 数据目录绝对路径
 */
export function defaultIdeAppDataDir(env = process.env) {
  const override = env?.AGY_NEXT_PROMPT_IDE_APP_DATA_DIR;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  return path.join(os.homedir(), '.gemini', 'antigravity-ide');
}

/**
 * 返回 Antigravity IDE 的 VS Code workspaceStorage 目录路径，支持环境变量覆盖便于测试。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} workspaceStorage 目录绝对路径
 */
export function defaultIdeWorkspaceStorageDir(env = process.env) {
  const override = env?.AGY_NEXT_PROMPT_IDE_WORKSPACE_STORAGE_DIR;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  if (process.platform === 'darwin') {
    return path.join(os.homedir(), 'Library', 'Application Support', 'Antigravity IDE', 'User', 'workspaceStorage');
  }
  if (process.platform === 'win32') {
    const appData = env?.APPDATA || path.join(os.homedir(), 'AppData', 'Roaming');
    return path.join(appData, 'Antigravity IDE', 'User', 'workspaceStorage');
  }
  const xdgConfig = env?.XDG_CONFIG_HOME || path.join(os.homedir(), '.config');
  return path.join(xdgConfig, 'Antigravity IDE', 'User', 'workspaceStorage');
}

let cachedDatabaseSync = undefined;

/**
 * 懒加载 Node 内置 node:sqlite DatabaseSync；旧版 Node 不支持时缓存为 null 并安全降级。
 * @returns {typeof import('node:sqlite').DatabaseSync | null} DatabaseSync 构造函数或 null
 */
export function loadDatabaseSync() {
  if (cachedDatabaseSync !== undefined) {
    return cachedDatabaseSync;
  }
  try {
    const require = createRequire(import.meta.url);
    const sqlite = require('node:sqlite');
    cachedDatabaseSync = typeof sqlite?.DatabaseSync === 'function' ? sqlite.DatabaseSync : null;
  } catch {
    cachedDatabaseSync = null;
  }
  return cachedDatabaseSync;
}

/** agy CLI 无头 / print 模式参数集合（用于识别非交互子代理或脚本调用） */
const AGY_PRINT_MODE_FLAGS = new Set([
  '-p',
  '--print',
  '--prompt',
  '--output-format',
  '--input-format',
  '--print-timeout',
  '--disable-slash-commands',
]);

/** agy CLI 显式交互模式参数集合 */
const AGY_INTERACTIVE_FLAGS = new Set([
  '-i',
  '--prompt-interactive',
]);

/** agy CLI 携带独立后续值参数的常规选项（解析时跳过其值，避免把路径或提示词误判为开关） */
const AGY_VALUE_FLAGS = new Set([
  '-m',
  '-r',
  '--model',
  '--add-dir',
  '--agent',
  '--conversation',
  '--resume',
  '--effort',
  '--hub-port',
  '--json-schema',
  '--log-file',
  '--mode',
  '--project',
  '--settings',
  '--cwd',
]);

/** Stop Hook 祖先进程链中允许穿透检查的薄包装进程名集合（避开 node --test / npm 等测试或外部宿主进程） */
const ALLOWED_ANCESTOR_WRAPPERS = new Set([
  'sh',
  'bash',
  'zsh',
  'dash',
  'fish',
  'ash',
  'ksh',
  'env',
  'timeout',
  'language_server',
]);

/**
 * 判断 conversation_summaries 单行记录是否属于子代理或非顶层无头会话。
 * @param {Record<string, unknown> | null | undefined} row SQLite 查询结果行
 * @returns {boolean} 属于子代理或非顶层会话返回 true
 */
export function isNonTopLevelSummaryRow(row) {
  if (!row || typeof row !== 'object') {
    return false;
  }
  return Boolean(row.parent_conversation_id)
    || Number(row.nesting_depth || 0) > 0
    || Boolean(row.spawner_conversation_id)
    || Number(row.non_top_level || 0) !== 0;
}

/**
 * 将 POSIX 命令行字符串拆分为参数 token 数组，支持单双引号与反斜杠转义。
 * @param {string} commandLine 原始命令行文本
 * @returns {string[]} 拆分后的参数数组
 */
function tokenizeCommandLine(commandLine) {
  if (typeof commandLine !== 'string' || !commandLine.trim()) {
    return [];
  }
  const tokens = [];
  let current = '';
  let inSingle = false;
  let inDouble = false;
  let escaped = false;

  for (let i = 0; i < commandLine.length; i += 1) {
    const ch = commandLine[i];
    if (escaped) {
      current += ch;
      escaped = false;
      continue;
    }
    if (ch === '\\' && !inSingle) {
      escaped = true;
      continue;
    }
    if (ch === '\'' && !inDouble) {
      inSingle = !inSingle;
      continue;
    }
    if (ch === '"' && !inSingle) {
      inDouble = !inDouble;
      continue;
    }
    if (/\s/.test(ch) && !inSingle && !inDouble) {
      if (current) {
        tokens.push(current);
        current = '';
      }
      continue;
    }
    current += ch;
  }
  if (inSingle || inDouble) {
    // ps -o args= 输出不会转义参数内的撇号/引号；遇到未闭合引号时回退空白拆分，避免吞掉后续开关
    return commandLine.trim().split(/\s+/).filter(Boolean);
  }
  if (current) {
    tokens.push(current);
  }
  return tokens;
}

/**
 * 规范化可执行文件或脚本路径为小写基名（去掉 login shell 前导横杠与 Windows 扩展名）。
 * @param {string} rawToken 命令行首 token
 * @returns {string} 规范化后的基名
 */
function normalizeExecutableBasename(rawToken) {
  const cleaned = String(rawToken || '').trim().replace(/^-+/, '');
  if (!cleaned) {
    return '';
  }
  const slashIdx = Math.max(cleaned.lastIndexOf('/'), cleaned.lastIndexOf('\\'));
  const base = slashIdx >= 0 ? cleaned.slice(slashIdx + 1) : cleaned;
  return base.toLowerCase().replace(/\.(exe|cmd|bat|mjs|cjs|js)$/i, '');
}

/**
 * 定位命令行中真正执行的程序基名与起始索引（跳过 env 赋值、timeout 时长与 node 包装器）。
 * @param {string[]} tokens 已拆分的命令行参数
 * @returns {{ name: string, argStart: number }} 规范化程序名与后续参数起始下标
 */
function resolveCommandTarget(tokens) {
  let idx = 0;
  while (idx < tokens.length) {
    const token = tokens[idx];
    const base = normalizeExecutableBasename(token);
    if (base === 'env') {
      idx += 1;
      while (idx < tokens.length && (tokens[idx].startsWith('-') || /^[A-Za-z_][A-Za-z0-9_]*=/.test(tokens[idx]))) {
        idx += 1;
      }
      continue;
    }
    if (base === 'timeout') {
      idx += 1;
      while (idx < tokens.length && tokens[idx].startsWith('-')) {
        idx += 1;
      }
      // 跳过时长位置参数
      if (idx < tokens.length) {
        idx += 1;
      }
      continue;
    }
    if (base === 'node' || base === 'bun' || base === 'deno') {
      let nextIdx = idx + 1;
      while (nextIdx < tokens.length && tokens[nextIdx].startsWith('-')) {
        nextIdx += 1;
      }
      if (nextIdx < tokens.length && normalizeExecutableBasename(tokens[nextIdx]) === 'agy') {
        return { name: 'agy', argStart: nextIdx + 1 };
      }
    }
    return { name: base, argStart: idx + 1 };
  }
  return { name: '', argStart: tokens.length };
}

/**
 * 判断命令行是否属于无头 / print 模式的 agy CLI 调用（如 -p、--print、--prompt、--output-format、acp 子命令等，且非 -i 交互模式）。
 * 按首个命中的模式参数立即定性，避免 ps -o args= 剥离引号后提示词正文里的 "-i" 或 "-p" 反向干扰判定。
 * @param {string} commandLine 进程命令行字符串
 * @returns {boolean} 属于无头 agy CLI 调用返回 true
 */
export function isHeadlessCliCommandArgs(commandLine) {
  const tokens = tokenizeCommandLine(commandLine);
  if (tokens.length === 0) {
    return false;
  }
  const { name, argStart } = resolveCommandTarget(tokens);
  if (name !== 'agy') {
    return false;
  }
  if (argStart < tokens.length && tokens[argStart] === 'acp') {
    return true;
  }

  for (let i = argStart; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token === '--') {
      break;
    }
    const eqIdx = token.indexOf('=');
    const flagName = eqIdx > 0 ? token.slice(0, eqIdx) : token;

    if (AGY_INTERACTIVE_FLAGS.has(flagName)) {
      return false;
    }
    if (AGY_PRINT_MODE_FLAGS.has(flagName)) {
      return true;
    }
    if (eqIdx < 0 && AGY_VALUE_FLAGS.has(flagName)) {
      i += 1;
    }
  }

  return false;
}

/**
 * 在 POSIX 平台读取指定 PID 的父进程号与完整命令行，失败或 Windows 平台安全返回 null。
 * @param {number} pid 目标进程号
 * @returns {{ ppid: number, args: string } | null} 进程信息或 null
 */
function readPosixProcessInfo(pid) {
  if (process.platform === 'win32' || !Number.isInteger(pid) || pid <= 1) {
    return null;
  }
  try {
    const raw = execFileSync('ps', ['-o', 'ppid=,args=', '-p', String(pid)], {
      encoding: 'utf8',
      timeout: 800,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const line = String(raw || '').split(/\r?\n/).find(
      /**
       * 查找首个非空 ps 输出行。
       * @param {string} item 行文本
       * @returns {boolean} 是否非空
       */
      (item) => item.trim().length > 0,
    );
    if (!line) {
      return null;
    }
    const match = line.trim().match(/^(\d+)\s+([\s\S]+)$/);
    if (!match) {
      return null;
    }
    return {
      ppid: Number(match[1]),
      args: match[2].trim(),
    };
  } catch {
    return null;
  }
}

/**
 * 沿当前 Stop Hook 的直接祖先进程链（仅穿透 shell 包装器与 language_server）检测是否由无头 agy -p 进程拉起。
 * 遇到 node --test / npm 等非 Hook 包装进程时立即终止遍历，避免测试环境误判。
 * @param {{ startPid?: number, maxDepth?: number, getProcessInfo?: (pid: number) => { ppid: number, args: string } | null }} [options={}] 检测选项
 * @returns {boolean} 命中无头 agy CLI 祖先进程返回 true
 */
export function isHeadlessCliProcess(options = {}) {
  const getProcessInfo = typeof options.getProcessInfo === 'function'
    ? options.getProcessInfo
    : readPosixProcessInfo;
  const maxDepth = typeof options.maxDepth === 'number' && options.maxDepth > 0 ? options.maxDepth : 6;
  let currentPid = Number.isInteger(options.startPid) ? options.startPid : process.ppid;
  const visited = new Set();

  for (let depth = 0; depth < maxDepth; depth += 1) {
    if (!Number.isInteger(currentPid) || currentPid <= 1 || visited.has(currentPid)) {
      return false;
    }
    visited.add(currentPid);
    let info = null;
    try {
      info = getProcessInfo(currentPid);
    } catch {
      return false;
    }
    if (!info || typeof info.args !== 'string' || !info.args.trim()) {
      return false;
    }
    const tokens = tokenizeCommandLine(info.args);
    const { name } = resolveCommandTarget(tokens);
    if (name === 'agy') {
      return isHeadlessCliCommandArgs(info.args);
    }
    const isWrapper = ALLOWED_ANCESTOR_WRAPPERS.has(name) || name.startsWith('language_server');
    if (!isWrapper) {
      return false;
    }
    currentPid = Number(info.ppid || 0);
  }
  return false;
}

/**
 * 检测 CLI Stop Hook 是否运行在另一条父 Agent 会话的嵌套工具壳中（如桌面端或终端内父 Agent 通过 run_command 拉起 agy CLI）。
 * 在非用户终端下直接比对父子会话 UUID；若继承自用户终端应用（如 Orca/Ghostty/iTerm），则仅在同时携带 ANTIGRAVITY_AGENT=1 且父子 UUID 不同时判定，避免误伤人工终端或 tmux 会话。
 * @param {string} conversationId 当前 CLI 会话 UUID
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @param {{ tmuxPane?: string, sourceAppBundleId?: string }} [context={}] 终端与 tmux 来源上下文
 * @returns {boolean} 判定为嵌套非交互子代理 CLI 时返回 true
 */
export function isNestedAgentCliEnv(conversationId, env = process.env, context = {}) {
  if (!conversationId || !env || typeof env !== 'object') {
    return false;
  }
  let currentCid;
  try {
    currentCid = validateConversationId(conversationId);
  } catch {
    return false;
  }
  const tmuxPane = String(context?.tmuxPane || '').trim();
  if (tmuxPane) {
    return false;
  }
  const sourceBundle = String(context?.sourceAppBundleId || '').trim().toLowerCase();
  const isUserTerminalBundle = Boolean(sourceBundle) && sourceBundle !== 'com.google.antigravity';
  if (isUserTerminalBundle && env?.ANTIGRAVITY_AGENT !== '1') {
    return false;
  }
  for (const key of ['ANTIGRAVITY_CONVERSATION_ID', 'ANTIGRAVITY_ROOT_CONVERSATION_ID']) {
    const raw = typeof env[key] === 'string' ? env[key].trim() : '';
    if (!raw) {
      continue;
    }
    try {
      const parentCid = validateConversationId(raw);
      if (parentCid !== currentCid) {
        return true;
      }
    } catch {
      // 忽略非 UUID 环境变量
    }
  }
  return false;
}

/**
 * 同步只读查询本地 conversation_summaries.db，判断目标会话是否为子代理或非顶层无头会话
 * （parent_conversation_id / spawner_conversation_id 非空、nesting_depth > 0 或 non_top_level != 0）。
 * 专为 Stop Hook 毫秒级拦截设计，兼容旧版无新列的 schema；数据库不存在、被锁或 Node 不支持 sqlite 时安全回退为 false（交由后台 Worker 兜底复核）。
 * @param {string} conversationId 会话 UUID
 * @param {string} appDataDir Antigravity 数据目录路径
 * @returns {boolean} 确认为子代理或非顶层会话返回 true，否则返回 false
 */
export function isSubagentConversationSync(conversationId, appDataDir) {
  return conversationLevelSync(conversationId, appDataDir) === 'nested';
}

/**
 * 复用 Hook 已有的摘要查询，区分已确认的顶层会话和仍需等待落盘的未知会话。
 * @param {string} conversationId 会话标识
 * @param {string} appDataDir 宿主数据目录
 * @returns {'top' | 'nested' | 'unknown'} 未找到记录或查询失败时不推断为顶层
 */
export function conversationLevelSync(conversationId, appDataDir) {
  if (!appDataDir) {
    return 'unknown';
  }
  let cid;
  try {
    cid = validateConversationId(conversationId);
  } catch {
    return 'unknown';
  }
  const dbPath = path.join(appDataDir, 'conversation_summaries.db');
  if (!fs.existsSync(dbPath)) {
    return 'unknown';
  }
  const DatabaseSync = loadDatabaseSync();
  if (!DatabaseSync) {
    return 'unknown';
  }
  let db = null;
  try {
    db = new DatabaseSync(dbPath, { readOnly: true });
    let row = null;
    try {
      row = db
        .prepare(
          'SELECT parent_conversation_id, nesting_depth, non_top_level, spawner_conversation_id '
          + 'FROM conversation_summaries WHERE conversation_id = ? LIMIT 1',
        )
        .get(cid);
    } catch {
      // 兼容旧版缺少 non_top_level / spawner_conversation_id 列的摘要库
      row = db
        .prepare('SELECT parent_conversation_id, nesting_depth FROM conversation_summaries WHERE conversation_id = ? LIMIT 1')
        .get(cid);
    }
    if (!row) return 'unknown';
    return isNonTopLevelSummaryRow(row) ? 'nested' : 'top';
  } catch {
    return 'unknown';
  } finally {
    try {
      db?.close();
    } catch {
      // 忽略关闭异常
    }
  }
}

/**
 * 检查当前 Node 运行时是否内置可用的 node:sqlite 模块（需 Node.js >= 22.13.0）。
 * @returns {{ ok: boolean, reason: string }} 检查结果
 */
export function checkSqliteAvailability() {
  const DatabaseSync = loadDatabaseSync();
  if (DatabaseSync) {
    return { ok: true, reason: '' };
  }
  return {
    ok: false,
    reason: t('backend.transcript.sqliteUnsupported', { version: process.version }),
  };
}

/**
 * 将 file:// URI 解码为本地绝对路径（用于解析 conversation_summaries.db 的 workspace_uris）。
 * @param {string} rawUri URI 或本地路径字符串
 * @returns {string} 解码后的本地路径，非法时返回空字符串
 */
export function decodeFileUriToPath(rawUri) {
  if (typeof rawUri !== 'string' || !rawUri.trim()) {
    return '';
  }
  const trimmed = rawUri.trim();
  if (!trimmed.startsWith('file://')) {
    return trimmed;
  }
  try {
    return fileURLToPath(trimmed);
  } catch {
    try {
      const u = new URL(trimmed);
      let decoded = decodeURIComponent(u.pathname || '');
      if (u.hostname && u.hostname !== 'localhost') {
        decoded = `//${u.hostname}${decoded}`;
      } else if (/^\/[A-Za-z]:[\\/]/.test(decoded)) {
        decoded = decoded.slice(1);
      }
      return decoded;
    } catch {
      return '';
    }
  }
}

/**
 * 判断当前进程注入的本地 ConversationService RPC 环境是否与目标 appDataDir 同属一端。
 * 避免在桌面端通过 Skill 操作 CLI 会话时误连桌面端 RPC 导致串端读写或超时。
 * @param {string} targetAppDataDir 目标会话的数据目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {boolean} 同端或无法判定宿主端时返回 true，明确跨端返回 false
 */
export function isRpcSameClient(targetAppDataDir, env = process.env) {
  const hostCidRaw = typeof env?.ANTIGRAVITY_CONVERSATION_ID === 'string'
    ? env.ANTIGRAVITY_CONVERSATION_ID.trim()
    : '';
  if (!hostCidRaw) {
    return true;
  }
  let hostCid;
  try {
    hostCid = validateConversationId(hostCidRaw);
  } catch {
    return true;
  }
  const targetClient = detectClientKind(targetAppDataDir);
  const desktopDir = defaultDesktopAppDataDir(env);
  if (hasConversationFiles(desktopDir, hostCid)) {
    return targetClient === 'desktop';
  }
  const cliDir = defaultCliAppDataDir(env);
  if (hasConversationFiles(cliDir, hostCid)) {
    return targetClient === 'cli';
  }
  const ideDir = defaultIdeAppDataDir(env);
  if (hasConversationFiles(ideDir, hostCid)) {
    return targetClient === 'ide';
  }
  return true;
}

/**
 * 将 workspace.json 的 folder URI 转为本地规范化路径用于优先匹配 cwd。
 * @param {string} folderUri file:// URI 字符串
 * @returns {string} 规范化路径（小写、去尾斜杠），解析失败返回空字符串
 */
function normalizeFolderUri(folderUri) {
  if (typeof folderUri !== 'string' || !folderUri.trim()) {
    return '';
  }
  try {
    if (folderUri.startsWith('file://')) {
      return path.resolve(fileURLToPath(folderUri)).replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase();
    }
    return '';
  } catch {
    return '';
  }
}

/**
 * 只读检查 Antigravity IDE 工作区 state.vscdb 中的 google.google-antigravity 状态，
 * 判断共享 hub 会话 ID 是否属于 IDE 客户端。
 * @param {string} conversationId 会话 UUID
 * @param {{ cwd?: string, env?: NodeJS.ProcessEnv }} [options={}] 探测选项
 * @returns {boolean} 命中 IDE 工作区记录返回 true，否则返回 false
 */
export function isIdeWorkspaceConversation(conversationId, options = {}) {
  let cid;
  try {
    cid = validateConversationId(conversationId);
  } catch {
    return false;
  }
  const DatabaseSync = loadDatabaseSync();
  if (!DatabaseSync) {
    return false;
  }
  const storageDir = defaultIdeWorkspaceStorageDir(options.env || process.env);
  let entries;
  try {
    if (!fs.existsSync(storageDir)) {
      return false;
    }
    entries = fs.readdirSync(storageDir, { withFileTypes: true });
  } catch {
    return false;
  }

  const targetCwd = typeof options.cwd === 'string' && options.cwd.trim()
    ? path.resolve(options.cwd).replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase()
    : '';

  const preferred = [];
  const others = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) {
      continue;
    }
    const wsDir = path.join(storageDir, entry.name);
    const dbPath = path.join(wsDir, 'state.vscdb');
    if (!fs.existsSync(dbPath)) {
      continue;
    }
    if (targetCwd) {
      let matched = false;
      try {
        const wsJsonPath = path.join(wsDir, 'workspace.json');
        if (fs.existsSync(wsJsonPath)) {
          const wsObj = JSON.parse(fs.readFileSync(wsJsonPath, 'utf8'));
          const folderNorm = normalizeFolderUri(wsObj?.folder || '');
          if (folderNorm && (targetCwd === folderNorm || targetCwd.startsWith(`${folderNorm}/`))) {
            matched = true;
          }
        }
      } catch {
        // 忽略单个损坏的 workspace.json
      }
      if (matched) {
        preferred.push(dbPath);
        continue;
      }
    }
    others.push(dbPath);
  }

  for (const dbPath of [...preferred, ...others]) {
    let db = null;
    try {
      db = new DatabaseSync(dbPath, { readOnly: true });
      const row = db.prepare("SELECT value FROM ItemTable WHERE key = 'google.google-antigravity'").get();
      if (!row || typeof row.value !== 'string' || !row.value.toLowerCase().includes(cid)) {
        continue;
      }
      const parsed = JSON.parse(row.value);
      if (typeof parsed?.lastConversationId === 'string' && parsed.lastConversationId.toLowerCase() === cid) {
        return true;
      }
      if (parsed && typeof parsed['jetski.resolvedHunks'] === 'object' && parsed['jetski.resolvedHunks'] !== null) {
        if (Object.keys(parsed['jetski.resolvedHunks']).some((k) => k.toLowerCase().startsWith(`${cid}_`))) {
          return true;
        }
      }
    } catch {
      // 单个 SQLite 文件被锁或结构异常时安全跳过
    } finally {
      try {
        db?.close();
      } catch {
        // 忽略关闭异常
      }
    }
  }
  return false;
}

/**
 * 根据数据目录路径判断所属端类型。
 * @param {string} appDataDir 数据目录路径
 * @returns {'desktop' | 'cli' | 'ide'} 客户端类型标识
 */
export function detectClientKind(appDataDir) {
  const normalized = String(appDataDir || '').replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase();
  if (
    normalized.endsWith('/antigravity-cli')
    || normalized === 'antigravity-cli'
    || `${normalized}/`.includes('/.gemini/antigravity-cli/')
  ) {
    return 'cli';
  }
  if (
    normalized.endsWith('/antigravity-ide')
    || normalized === 'antigravity-ide'
    || `${normalized}/`.includes('/.gemini/antigravity-ide/')
  ) {
    return 'ide';
  }
  return 'desktop';
}

/** 常见终端 TERM_PROGRAM 到 macOS Bundle ID 与展示名的映射表 */
const TERM_PROGRAM_MAP = Object.freeze({
  'iterm.app': { bundleId: 'com.googlecode.iterm2', name: 'iTerm' },
  apple_terminal: { bundleId: 'com.apple.Terminal', name: 'Terminal' },
  ghostty: { bundleId: 'com.mitchellh.ghostty', name: 'Ghostty' },
  wezterm: { bundleId: 'com.github.wez.wezterm', name: 'WezTerm' },
  warpterminal: { bundleId: 'dev.warp.Warp-Stable', name: 'Warp' },
  kitty: { bundleId: 'net.kovidgoyal.kitty', name: 'kitty' },
  alacritty: { bundleId: 'org.alacritty', name: 'Alacritty' },
  vscode: { bundleId: 'com.microsoft.VSCode', name: 'VS Code' },
  cursor: { bundleId: 'com.todesktop.230313mzl4w4u92', name: 'Cursor' },
  hyper: { bundleId: 'co.zeit.hyper', name: 'Hyper' },
  tabby: { bundleId: 'org.tabby', name: 'Tabby' },
});

/** Bundle ID 到简洁展示名的补充映射 */
const BUNDLE_ID_DISPLAY_MAP = Object.freeze({
  'com.googlecode.iterm2': 'iTerm',
  'com.apple.terminal': 'Terminal',
  'com.mitchellh.ghostty': 'Ghostty',
  'com.github.wez.wezterm': 'WezTerm',
  'dev.warp.warp-stable': 'Warp',
  'net.kovidgoyal.kitty': 'kitty',
  'org.alacritty': 'Alacritty',
  'com.microsoft.vscode': 'VS Code',
  'com.todesktop.230313mzl4w4u92': 'Cursor',
  'co.zeit.hyper': 'Hyper',
  'org.tabby': 'Tabby',
  'com.google.antigravity-ide': 'Antigravity IDE',
});

/** 合法 Bundle ID 字符校验正则 */
const SAFE_BUNDLE_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{1,127}$/;

/** 合法 tmux pane ID 正则（形如 %0、%12） */
const SAFE_TMUX_PANE_PATTERN = /^%\d{1,12}$/;

/**
 * 从 Hook 环境变量识别当前 CLI 会话所属的 tmux pane 与 socket 路径。
 * 仅在 TMUX_PANE 合法时返回有效上下文，防止异常环境变量污染状态文件。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {{ pane: string, socket: string }} 识别到的 tmux 上下文
 */
export function detectTmuxContext(env = process.env) {
  const rawPane = typeof env?.TMUX_PANE === 'string' ? env.TMUX_PANE.trim() : '';
  if (!SAFE_TMUX_PANE_PATTERN.test(rawPane)) {
    return { pane: '', socket: '' };
  }
  let socket = '';
  if (typeof env?.TMUX === 'string' && env.TMUX.trim()) {
    const firstPart = env.TMUX.split(',')[0].trim();
    if (
      firstPart.startsWith('/')
      && firstPart.length <= 256
      && !/[\u0000-\u001F\u007F]/.test(firstPart)
    ) {
      socket = firstPart;
    }
  }
  return { pane: rawPane, socket };
}

/**
 * 从 Hook 环境变量识别当前 CLI 会话所属的来源终端应用（Bundle ID 与展示名）。
 * 优先读取 macOS 的 __CFBundleIdentifier，其次按 TERM_PROGRAM 与常见终端特征变量映射。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {{ bundleId: string, name: string }} 识别到的来源终端信息，未知时返回空字符串
 */
export function detectTerminalSource(env = process.env) {
  const rawBundleId = typeof env?.__CFBundleIdentifier === 'string' ? env.__CFBundleIdentifier.trim() : '';
  const termProgram = typeof env?.TERM_PROGRAM === 'string' ? env.TERM_PROGRAM.trim() : '';
  const termKey = termProgram.toLowerCase();

  if (rawBundleId && SAFE_BUNDLE_ID_PATTERN.test(rawBundleId)) {
    const lowerBid = rawBundleId.toLowerCase();
    const mappedName = BUNDLE_ID_DISPLAY_MAP[lowerBid]
      || (TERM_PROGRAM_MAP[termKey]?.name)
      || rawBundleId.split('.').pop()
      || rawBundleId;
    return {
      bundleId: rawBundleId,
      name: String(mappedName).slice(0, 64),
    };
  }

  if (termKey && TERM_PROGRAM_MAP[termKey]) {
    return { ...TERM_PROGRAM_MAP[termKey] };
  }

  if (env?.ITERM_SESSION_ID) {
    return { ...TERM_PROGRAM_MAP['iterm.app'] };
  }
  if (env?.GHOSTTY_RESOURCES_DIR) {
    return { ...TERM_PROGRAM_MAP.ghostty };
  }
  if (env?.WEZTERM_PANE) {
    return { ...TERM_PROGRAM_MAP.wezterm };
  }
  if (env?.KITTY_WINDOW_ID) {
    return { ...TERM_PROGRAM_MAP.kitty };
  }
  if (env?.WARP_IS_LOCAL_SHELL_SESSION) {
    return { ...TERM_PROGRAM_MAP.warpterminal };
  }
  if (env?.TERM_SESSION_ID) {
    return { ...TERM_PROGRAM_MAP.apple_terminal };
  }

  return { bundleId: '', name: '' };
}

/**
 * 判断工作目录末级目录名是否属于插件临时目录，防止插件间或自身递归触发。
 * @param {string} cwd 工作目录路径
 * @returns {boolean} 若为防递归临时目录返回 true
 */
export function isRecursiveWorkdir(cwd) {
  if (typeof cwd !== 'string' || !cwd.trim()) {
    return false;
  }
  const normalized = cwd.trim().replace(/\\/g, '/').replace(/\/+$/, '');
  const lastSegment = normalized.includes('/')
    ? normalized.slice(normalized.lastIndexOf('/') + 1)
    : normalized;
  const lower = lastSegment.toLowerCase();
  return RECURSIVE_DIR_PREFIXES.some(
    /**
     * 检查目录名是否命中任意防递归前缀。
     * @param {string} prefix 前缀字符串
     * @returns {boolean} 是否匹配
     */
    (prefix) => lower.startsWith(prefix),
  );
}

/**
 * 检查指定数据目录下是否存在目标会话的 brain 目录或 annotations 文件。
 * @param {string} appDataDir 数据目录
 * @param {string} conversationId 已校验的会话 UUID
 * @returns {boolean} 是否存在该会话文件
 */
function hasConversationFiles(appDataDir, conversationId) {
  const brainDir = path.join(appDataDir, 'brain', conversationId);
  const annoFile = path.join(appDataDir, 'annotations', `${conversationId}.pbtxt`);
  try {
    if (fs.existsSync(brainDir) && fs.statSync(brainDir).isDirectory()) {
      return true;
    }
    if (fs.existsSync(annoFile) && fs.statSync(annoFile).isFile()) {
      return true;
    }
  } catch {
    return false;
  }
  return false;
}

/**
 * 根据 Stop Hook 事件载荷识别所属数据目录（支持 desktop / cli / ide）；不支持的端或防递归临时目录返回 null。
 * @param {Record<string, unknown>} event Stop Hook 输入事件对象
 * @param {{ enableCli?: boolean, env?: NodeJS.ProcessEnv }} [options={}] 解析选项
 * @returns {string | null} 匹配的数据目录绝对路径，不处理时返回 null
 */
export function resolveHookAppDataDir(event, options = {}) {
  const enableCli = Boolean(options.enableCli);
  const env = options.env || process.env;
  if (!event || typeof event !== 'object') {
    return null;
  }

  // 第一道防递归防线：忽略插件独立模型临时目录
  if (isRecursiveWorkdir(String(event.cwd || ''))) {
    return null;
  }

  for (const key of ['transcriptPath', 'artifactDirectoryPath']) {
    const rawVal = event[key];
    if (typeof rawVal !== 'string' || !rawVal.trim()) {
      continue;
    }
    const norm = rawVal.replace(/\\/g, '/');
    const match = norm.match(/^(.*?\/\.gemini\/(antigravity-cli|antigravity-ide|antigravity))(?:\/|$)/i);
    if (match) {
      const rootStr = match[1];
      const kind = match[2].toLowerCase();
      if (kind === 'antigravity-cli') {
        if (!enableCli) {
          return null;
        }
        return env?.AGY_NEXT_PROMPT_CLI_APP_DATA_DIR
          ? defaultCliAppDataDir(env)
          : path.resolve(rootStr);
      }
      if (kind === 'antigravity-ide') {
        return env?.AGY_NEXT_PROMPT_IDE_APP_DATA_DIR
          ? defaultIdeAppDataDir(env)
          : path.resolve(rootStr);
      }
      return env?.AGY_NEXT_PROMPT_APP_DATA_DIR
        ? defaultDesktopAppDataDir(env)
        : path.resolve(rootStr);
    }
    if (norm.toLowerCase().includes('antigravity-cli')) {
      return enableCli ? defaultCliAppDataDir(env) : null;
    }
    if (norm.toLowerCase().includes('antigravity-ide')) {
      return defaultIdeAppDataDir(env);
    }
  }

  // 若事件未带路径，校验 UUID 后按桌面端、CLI 端、IDE 端顺序探测目录是否存在
  if (typeof event.conversationId === 'string' && event.conversationId.trim()) {
    let cid;
    try {
      cid = validateConversationId(event.conversationId);
    } catch {
      return null;
    }
    const desktopDir = defaultDesktopAppDataDir(env);
    if (hasConversationFiles(desktopDir, cid)) {
      return desktopDir;
    }
    if (enableCli) {
      const cliDir = defaultCliAppDataDir(env);
      if (hasConversationFiles(cliDir, cid)) {
        return cliDir;
      }
    }
    const ideDir = defaultIdeAppDataDir(env);
    if (hasConversationFiles(ideDir, cid)) {
      return ideDir;
    }
  }

  return null;
}

/**
 * 根据会话 ID 定位所属数据目录（供命令行调试或手动重新生成回退使用）。
 * @param {string} conversationId 会话 UUID
 * @param {{ enableCli?: boolean, env?: NodeJS.ProcessEnv }} [options={}] 探测选项
 * @returns {string} 定位到的数据目录，默认返回桌面端目录
 */
export function resolveConversationAppDataDir(conversationId, options = {}) {
  const enableCli = options.enableCli !== false;
  const env = options.env || process.env;
  const desktopDir = defaultDesktopAppDataDir(env);
  if (!conversationId) {
    return desktopDir;
  }
  const cid = validateConversationId(conversationId);
  if (hasConversationFiles(desktopDir, cid)) {
    return desktopDir;
  }
  if (enableCli) {
    const cliDir = defaultCliAppDataDir(env);
    if (hasConversationFiles(cliDir, cid)) {
      return cliDir;
    }
  }
  const ideDir = defaultIdeAppDataDir(env);
  if (hasConversationFiles(ideDir, cid)) {
    return ideDir;
  }
  return desktopDir;
}

/**
 * 清理用户原始输入中的 <USER_REQUEST> 外壳与宿主注入的系统标签块。
 * @param {unknown} raw 原始用户输入字符串
 * @returns {string} 清理后的用户纯文本
 */
export function extractUserText(raw) {
  if (typeof raw !== 'string' || !raw) {
    return '';
  }
  const userReqMatch = raw.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/);
  let text = userReqMatch ? userReqMatch[1] : raw;
  for (const tag of USER_STRIP_TAGS) {
    const pattern = new RegExp(`<${tag}\\b[^>]*>[\\s\\S]*?<\\/${tag}>`, 'g');
    text = text.replace(pattern, '');
  }
  return text.trim();
}

/**
 * 清理助手最终回复文本中的系统消息标签。
 * @param {unknown} raw 原始助手文本
 * @returns {string} 清理后的助手文本
 */
export function cleanAssistantText(raw) {
  if (typeof raw !== 'string' || !raw) {
    return '';
  }
  return raw.replace(/<SYSTEM_MESSAGE>[\s\S]*?<\/SYSTEM_MESSAGE>/g, '').trim();
}

/**
 * 解析 Antigravity transcript.jsonl，仅提取用户显式输入和无 tool_calls 的最终助手回复。
 * @param {string} transcriptPath transcript.jsonl 文件绝对路径
 * @returns {Array<Record<string, unknown>>} 按轮次组织的对话数组
 */
export function readTranscriptTurns(transcriptPath) {
  if (typeof transcriptPath !== 'string' || !transcriptPath || !fs.existsSync(transcriptPath)) {
    return [];
  }
  let rawText = '';
  try {
    rawText = fs.readFileSync(transcriptPath, 'utf8');
  } catch {
    return [];
  }

  const turns = [];
  let current = null;
  const lines = rawText.split(/\r?\n/);

  for (const line of lines) {
    if (!line.trim()) {
      continue;
    }
    let entry;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    if (!entry || typeof entry !== 'object') {
      continue;
    }

    const etype = entry.type;
    const source = entry.source;
    const stepIdx = entry.step_index;

    if (
      etype === 'USER_INPUT'
      && (source === 'USER_EXPLICIT' || source === 'USER' || source === undefined || source === null)
    ) {
      const rawContent = typeof entry.content === 'string' ? entry.content : '';
      const cleaned = extractUserText(rawContent);
      const hasAttachments = rawContent.toLowerCase().includes('<attached_')
        || String(entry.attachments ?? '').toLowerCase().includes('image');
      current = {
        id: stepIdx !== undefined && stepIdx !== null ? String(stepIdx) : String(turns.length),
        stepIndex: typeof stepIdx === 'number' ? stepIdx : turns.length,
        status: typeof entry.status === 'string' ? entry.status : 'DONE',
        rawUserText: cleaned,
        hasAttachments,
        messages: cleaned ? [{ role: 'user', text: cleaned }] : [],
      };
      turns.push(current);
    } else if (etype === 'PLANNER_RESPONSE' && current !== null) {
      const content = entry.content;
      const toolCalls = entry.tool_calls;
      const hasToolCalls = Array.isArray(toolCalls) ? toolCalls.length > 0 : Boolean(toolCalls);
      if (typeof content === 'string' && content.trim() && !hasToolCalls) {
        const cleaned = cleanAssistantText(content);
        if (cleaned) {
          // 同一轮若出现多段最终回复，仅保留最新一段作为本轮结论
          current.messages = current.messages.filter(
            /**
             * 保留当前轮次的用户消息，替换旧助手最终回复。
             * @param {{ role: string, text: string }} msg 消息条目
             * @returns {boolean} 是否保留
             */
            (msg) => msg.role === 'user',
          );
          current.messages.push({ role: 'assistant', text: cleaned });
          current.assistantStepIndex = stepIdx;
        }
      }
    }
  }

  return turns;
}

/**
 * 解析 annotations pbtxt 文本中的 title 字段并还原转义字符。
 * @param {string} pbtxtText pbtxt 文件内容
 * @returns {string} 解析出的会话标题，未命中时返回空字符串
 */
export function parsePbtxtTitle(pbtxtText) {
  if (typeof pbtxtText !== 'string' || !pbtxtText) {
    return '';
  }
  const match = pbtxtText.match(/(?:^|\s)title:"((?:\\.|[^"\\])*)"/);
  if (!match) {
    return '';
  }
  return match[1].replace(/\\(["\\])/g, '$1').trim();
}

/**
 * 尝试通过本地 ConversationService/GetConversation 只读获取会话标题，失败静默返回空字符串。
 * @param {string} conversationId 会话 UUID
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {Promise<string>} 会话标题或空字符串
 */
async function readTitleViaRpc(conversationId, env = process.env) {
  const lsAddress = String(env?.ANTIGRAVITY_LS_ADDRESS || '').trim();
  const csrfToken = String(env?.ANTIGRAVITY_CSRF_TOKEN || '').trim();
  if (!lsAddress || !csrfToken || typeof fetch !== 'function') {
    return '';
  }
  try {
    const resp = await fetch(`http://${lsAddress}/product.v1.ConversationService/GetConversation`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Connect-Protocol-Version': '1',
        'x-antigravity-csrf-token': csrfToken,
      },
      body: JSON.stringify({ conversationId }),
      signal: AbortSignal.timeout(2000),
    });
    if (!resp.ok) {
      return '';
    }
    const data = await resp.json();
    const title = data?.annotations?.title;
    return typeof title === 'string' ? title.trim() : '';
  } catch {
    return '';
  }
}

/**
 * 尝试通过 Node 内置 sqlite 模块只读查询 conversation_summaries.db 中的会话标题，失败静默返回空字符串。
 * @param {string} conversationId 会话 UUID
 * @param {string} appDataDir 数据目录路径
 * @returns {Promise<string>} 会话标题或空字符串
 */
async function readTitleViaSqlite(conversationId, appDataDir) {
  const dbPath = path.join(appDataDir, 'conversation_summaries.db');
  if (!fs.existsSync(dbPath)) {
    return '';
  }
  try {
    const sqlite = await import('node:sqlite');
    if (typeof sqlite.DatabaseSync !== 'function') {
      return '';
    }
    const db = new sqlite.DatabaseSync(dbPath, { readOnly: true });
    try {
      const row = db
        .prepare('SELECT title FROM conversation_summaries WHERE conversation_id = ? LIMIT 1')
        .get(conversationId);
      return row && typeof row.title === 'string' ? row.title.trim() : '';
    } finally {
      db.close();
    }
  } catch {
    return '';
  }
}

/**
 * 按优先级只读获取会话标题：pbtxt > ConversationService RPC > conversation_summaries.db > 空字符串。
 * @param {string} conversationId 会话 UUID
 * @param {string} appDataDir 数据目录路径
 * @param {{ useRpc?: boolean, env?: NodeJS.ProcessEnv }} [options={}] 读取选项
 * @returns {Promise<string>} 会话标题
 */
export async function readConversationTitle(conversationId, appDataDir, options = {}) {
  const cid = validateConversationId(conversationId);
  if (appDataDir) {
    const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
    if (fs.existsSync(pbtxtPath)) {
      try {
        const title = parsePbtxtTitle(fs.readFileSync(pbtxtPath, 'utf8'));
        if (title) {
          return title;
        }
      } catch {
        // 静默回退到后续来源
      }
    }
  }

  if (options.useRpc !== false && (!appDataDir || isRpcSameClient(appDataDir, options.env || process.env))) {
    const rpcTitle = await readTitleViaRpc(cid, options.env || process.env);
    if (rpcTitle) {
      return rpcTitle;
    }
  }

  if (appDataDir) {
    const dbTitle = await readTitleViaSqlite(cid, appDataDir);
    if (dbTitle) {
      return dbTitle;
    }
  }

  return '';
}

/**
 * 定位会话的 transcript.jsonl 路径（若显式路径存在则优先使用）。
 * @param {string} conversationId 会话 UUID
 * @param {string} appDataDir 数据目录路径
 * @param {string} [explicitPath] Hook 事件传入的显式 transcriptPath
 * @returns {string} transcript.jsonl 绝对路径
 */
export function resolveTranscriptPath(conversationId, appDataDir, explicitPath) {
  if (typeof explicitPath === 'string' && explicitPath.trim()) {
    const expanded = path.resolve(expandHome(explicitPath));
    if (fs.existsSync(expanded) && fs.statSync(expanded).isFile()) {
      return expanded;
    }
  }
  const cid = validateConversationId(conversationId);
  return path.join(appDataDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');
}

/**
 * 从工作目录路径提取安全的项目目录名提示，过滤主目录和常见泛化目录名。
 * @param {string} cwd 工作目录路径
 * @returns {string} 简短项目目录名或空字符串
 */
export function extractProjectHint(cwd) {
  if (typeof cwd !== 'string' || !cwd.trim()) {
    return '';
  }
  const normalized = path.resolve(expandHome(cwd));
  if (normalized === path.resolve(os.homedir())) {
    return '';
  }
  const parentName = path.basename(path.dirname(normalized)).toLowerCase();
  if (parentName === 'users' || parentName === 'home') {
    return '';
  }
  const baseName = path.basename(normalized);
  if (!baseName || GENERIC_DIR_NAMES.has(baseName.toLowerCase())) {
    return '';
  }
  return /^[\w .-]{1,64}$/.test(baseName) ? baseName.slice(0, 64) : '';
}

/**
 * 裁剪文本到指定最大字符数，超长时保留末尾省略标记。
 * @param {string} text 原始文本
 * @param {number} maxChars 最大字符数
 * @returns {string} 裁剪后的文本
 */
function truncateText(text, maxChars) {
  if (typeof text !== 'string') {
    return '';
  }
  if (text.length <= maxChars) {
    return text;
  }
  return `${text.slice(0, Math.max(1, maxChars - 1))}…`;
}

/**
 * 构建下一步提示词预测上下文与 SHA-256 指纹（用于同轮去重）。
 * @param {{ title?: string, cwd?: string, turns?: Array<Record<string, unknown>> }} conversation 会话读取结果
 * @param {{ recentTurns: number, maxContextChars: number, suggestionCount: number }} config 插件配置
 * @returns {{ hasMessages: boolean, turnCount: number, latestTurnId: string | null, fingerprint: string, context: Record<string, unknown> }} 上下文与指纹结果
 */
export function buildPredictionContext(conversation, config) {
  const turns = Array.isArray(conversation?.turns) ? conversation.turns : [];
  const effective = turns.filter(
    /**
     * 筛选包含至少一条非空用户消息的有效轮次。
     * @param {Record<string, unknown>} turn 轮次对象
     * @returns {boolean} 是否有效
     */
    (turn) => Array.isArray(turn?.messages) && turn.messages.some(
      /**
       * 检查消息是否为用户非空文本。
       * @param {{ role?: string, text?: string }} msg 消息条目
       * @returns {boolean} 是否为非空用户消息
       */
      (msg) => msg?.role === 'user' && typeof msg.text === 'string' && msg.text.trim().length > 0,
    ),
  );

  const recentLimit = Math.max(2, Math.min(8, Number(config?.recentTurns) || 5));
  const maxContextChars = Math.max(2000, Number(config?.maxContextChars) || 12000);
  const suggestionCount = Math.max(1, Math.min(3, Number(config?.suggestionCount) || 3));

  const selected = effective.slice(-recentLimit);
  const totalMessages = Math.max(
    1,
    selected.reduce(
      /**
       * 累加选中轮次中的消息总数，用于平均分配字符预算。
       * @param {number} sum 当前累计值
       * @param {Record<string, unknown>} turn 当前轮次
       * @returns {number} 累计消息数
       */
      (sum, turn) => sum + (Array.isArray(turn.messages) ? turn.messages.length : 0),
      0,
    ),
  );
  const perMessageBudget = Math.max(240, Math.floor((maxContextChars - 1600) / totalMessages));

  const recentTurns = selected.map(
    /**
     * 按字符预算裁剪单轮对话中的用户与助手消息。
     * @param {Record<string, unknown>} turn 轮次对象
     * @param {number} turnIdx 选中列表中的索引
     * @returns {{ id: string, messages: Array<{ role: string, text: string }> }} 裁剪后的轮次
     */
    (turn, turnIdx) => {
      const isLatestTurn = turnIdx === selected.length - 1;
      return {
        id: String(turn.id ?? turnIdx),
        messages: turn.messages.map(
          /**
           * 按角色限制单条消息长度，最后一轮助手回复适当多留上下文。
           * @param {{ role: string, text: string }} msg 消息对象
           * @returns {{ role: string, text: string }} 裁剪后的消息
           */
          (msg) => {
            const roleCap = msg.role === 'user'
              ? 1200
              : (isLatestTurn ? 1800 : 800);
            return {
              role: msg.role,
              text: truncateText(String(msg.text || ''), Math.min(perMessageBudget, roleCap)),
            };
          },
        ),
      };
    },
  );

  let originalGoal = '';
  if (effective.length > 0) {
    const firstUser = effective[0].messages.find(
      /**
       * 查找首轮中的用户消息。
       * @param {{ role?: string, text?: string }} msg 消息对象
       * @returns {boolean} 是否为用户消息
       */
      (msg) => msg.role === 'user' && msg.text,
    );
    originalGoal = firstUser ? truncateText(firstUser.text, 800) : '';
  }

  const latestTurnId = effective.length > 0 ? String(effective[effective.length - 1].id ?? effective.length - 1) : null;
  const currentTitle = typeof conversation?.title === 'string' ? conversation.title.trim() : '';
  const projectHint = extractProjectHint(String(conversation?.cwd || ''));

  const context = {
    current_title: currentTitle,
    project_hint: projectHint,
    original_goal: originalGoal,
    recent_turns: recentTurns,
    suggestion_count: suggestionCount,
  };

  // 指纹包含策略版本、最新轮次 ID、最近几轮裁剪前文本和建议数量，确保内容或配置变化即触发重新生成
  const signaturePayload = {
    policyVersion: POLICY_VERSION,
    latestTurnId,
    suggestionCount,
    recentTurns: selected.map(
      /**
       * 生成用于指纹计算的稳定轮次结构。
       * @param {Record<string, unknown>} turn 轮次对象
       * @returns {{ id: string, messages: Array<{ role: string, text: string }> }} 稳定轮次对象
       */
      (turn) => ({
        id: String(turn.id ?? ''),
        messages: turn.messages.map(
          /**
           * 提取消息的角色和完整文本用于指纹摘要。
           * @param {{ role: string, text: string }} msg 消息对象
           * @returns {{ role: string, text: string }} 精简消息对象
           */
          (msg) => ({ role: msg.role, text: String(msg.text || '') }),
        ),
      }),
    ),
  };
  const fingerprint = crypto
    .createHash('sha256')
    .update(JSON.stringify(signaturePayload))
    .digest('hex');

  return {
    hasMessages: effective.length > 0,
    turnCount: effective.length,
    latestTurnId,
    fingerprint,
    context,
  };
}

/**
 * 构建用于提示词优化的滑动窗口上下文（标题 + 项目目录线索 + 从最新一轮逆序装填的动态滑窗对话）：
 * 优先保留紧邻当前草稿的最近 1～2 轮细节以消解代词指代和校准术语拼写，越早的轮次按剩余字符预算紧凑收口，
 * 超出窗口上限自动滑出，最后恢复时间正序输出；无有效历史时安全退化为 hasContext = false。
 * @param {{ title?: string, cwd?: string, turns?: Array<Record<string, unknown>> }} conversation 会话读取结果
 * @param {{ windowTurns?: number, recentTurns?: number, maxContextChars?: number }} [options={}] 滑动窗口参数
 * @returns {{ hasContext: boolean, current_title: string, project_hint: string, recent_turns: Array<{ id: string, messages: Array<{ role: string, text: string }> }>, windowMeta: { windowTurns: number, includedTurns: number, totalTurns: number, usedChars: number, maxChars: number } }} 滑动窗口上下文对象
 */
export function buildOptimizeContext(conversation, options = {}) {
  const turns = Array.isArray(conversation?.turns) ? conversation.turns : [];
  const effective = turns.filter(
    /**
     * 筛选包含至少一条非空消息的轮次。
     * @param {Record<string, unknown>} turn 轮次对象
     * @returns {boolean} 是否有效
     */
    (turn) => Array.isArray(turn?.messages) && turn.messages.some(
      /**
       * 检查消息是否包含非空文本。
       * @param {{ text?: string }} msg 消息条目
       * @returns {boolean} 是否非空
       */
      (msg) => typeof msg?.text === 'string' && msg.text.trim().length > 0,
    ),
  );

  const rawWindow = options.windowTurns ?? options.recentTurns;
  const windowTurns = Math.max(1, Math.min(8, Number(rawWindow) || 5));
  const maxContextChars = Math.max(800, Math.min(8000, Number(options.maxContextChars) || 3600));
  const candidates = effective.slice(-windowTurns);

  const currentTitle = typeof conversation?.title === 'string' ? conversation.title.trim() : '';
  const projectHint = extractProjectHint(String(conversation?.cwd || ''));
  const headerChars = currentTitle.length + projectHint.length;
  let remainingBudget = Math.max(200, maxContextChars - headerChars);
  let usedChars = headerChars;

  // 从最新一轮向更早轮次逆序装入滑动窗口，确保距离当前草稿最近的上下文优先保留
  const pickedReversed = [];
  for (let offset = 0; offset < candidates.length; offset += 1) {
    const turn = candidates[candidates.length - 1 - offset];
    const nonEmptyMsgs = turn.messages.filter(
      /**
       * 过滤出含非空文本的消息条目。
       * @param {{ text?: string }} msg 消息条目
       * @returns {boolean} 是否非空
       */
      (msg) => typeof msg?.text === 'string' && msg.text.trim().length > 0,
    );
    if (nonEmptyMsgs.length === 0) {
      continue;
    }

    // 更早轮次在剩余预算不足以容纳完整问答对时直接停止滑入，避免截成有问无答的半截轮次
    const minNeededForTurn = nonEmptyMsgs.length * 80;
    if (offset > 0 && remainingBudget < minNeededForTurn) {
      break;
    }
    if (remainingBudget < 80) {
      break;
    }

    // 按距离当前草稿的远近分级设定单条消息字符上限（越近越详尽，越远越紧凑）
    const userCap = offset === 0 ? 500 : (offset === 1 ? 360 : 240);
    const assistantCap = offset === 0 ? 900 : (offset === 1 ? 550 : 320);
    const rawCaps = nonEmptyMsgs.map(
      /**
       * 计算单条消息在当前轮次距离下的期望字符上限。
       * @param {{ role?: string }} msg 消息条目
       * @returns {number} 期望字符上限
       */
      (msg) => (msg.role === 'user' ? userCap : assistantCap),
    );
    const totalDesired = rawCaps.reduce(
      /**
       * 累加当前轮次全部消息的期望预算总和。
       * @param {number} sum 累计值
       * @param {number} cap 单条上限
       * @returns {number} 累计和
       */
      (sum, cap) => sum + cap,
      0,
    );
    const scale = totalDesired > remainingBudget ? (remainingBudget / totalDesired) : 1;

    const turnMessages = [];
    let turnChars = 0;
    for (let i = 0; i < nonEmptyMsgs.length; i += 1) {
      const msg = nonEmptyMsgs[i];
      const rawText = msg.text.trim();
      const leftForTurn = remainingBudget - turnChars;
      if (leftForTurn < 20) {
        break;
      }
      const allocated = Math.max(40, Math.floor(rawCaps[i] * scale));
      const clipped = truncateText(rawText, Math.min(allocated, leftForTurn));
      if (!clipped) {
        continue;
      }
      turnMessages.push({
        role: msg.role,
        text: clipped,
      });
      turnChars += clipped.length;
    }

    if (turnMessages.length > 0) {
      pickedReversed.push({
        id: String(turn.id ?? (candidates.length - 1 - offset)),
        messages: turnMessages,
      });
      remainingBudget -= turnChars;
      usedChars += turnChars;
    }
  }

  const recentTurns = pickedReversed.reverse();
  const hasContext = Boolean(currentTitle || projectHint || recentTurns.length > 0);

  return {
    hasContext,
    current_title: currentTitle,
    project_hint: projectHint,
    recent_turns: recentTurns,
    windowMeta: {
      windowTurns,
      includedTurns: recentTurns.length,
      totalTurns: effective.length,
      usedChars,
      maxChars: maxContextChars,
    },
  };
}
