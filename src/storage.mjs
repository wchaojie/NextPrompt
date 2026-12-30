/**
 * 状态存储与文件锁模块：负责 UUID 防穿越校验、文件锁、索引与单会话状态原子读写及 PanelPayload 拼装。
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  DEFAULT_MODEL,
  atomicWriteJsonSync,
  buildSettingsPayload,
  isClientEnabled,
  loadConfig,
  readJsonObjectSync,
} from './config.mjs';
import { t } from './i18n.mjs';

/** 标准 UUID 格式校验正则（严格防止路径穿越） */
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** 锁名称允许的安全字符集 */
const LOCK_NAME_PATTERN = /^[a-z0-9._-]{1,80}$/i;

/** 索引中保留的最近会话最大数量 */
export const MAX_RECENT_CONVERSATIONS = 20;

/** 允许的会话状态枚举 */
const VALID_STATUSES = new Set(['idle', 'generating', 'ready', 'error', 'skipped']);

/** 允许的客户端类型枚举 */
const VALID_CLIENTS = new Set(['desktop', 'cli', 'ide']);

/** 合法 tmux pane ID 校验正则 */
const TMUX_PANE_PATTERN = /^%\d{1,12}$/;

/**
 * 规范化 tmux pane ID，非法值回退为空字符串。
 * @param {unknown} value 原始 pane ID
 * @returns {string} 规范化后的 pane ID 或空字符串
 */
function normalizeTmuxPane(value) {
  if (typeof value !== 'string') {
    return '';
  }
  const trimmed = value.trim();
  return TMUX_PANE_PATTERN.test(trimmed) ? trimmed : '';
}

/**
 * 规范化 tmux socket 绝对路径，过滤控制字符与超长值。
 * @param {unknown} value 原始 socket 路径
 * @returns {string} 安全的绝对路径或空字符串
 */
function normalizeTmuxSocket(value) {
  if (typeof value !== 'string') {
    return '';
  }
  const trimmed = value.trim();
  if (!trimmed.startsWith('/') || trimmed.length > 256 || /[\u0000-\u001F\u007F]/.test(trimmed)) {
    return '';
  }
  return trimmed;
}

/**
 * 严格校验并规范化会话 UUID，拒绝任何路径穿越字符。
 * @param {unknown} value 待校验的会话 ID
 * @returns {string} 小写规范化的 UUID 字符串
 * @throws {Error} 不是合法 UUID 时抛出异常
 */
export function validateConversationId(value) {
  if (typeof value !== 'string') {
    throw new Error(t('backend.storage.cidString'));
  }
  const trimmed = value.trim();
  if (!UUID_PATTERN.test(trimmed)) {
    throw new Error(t('backend.storage.cidInvalid', { value: trimmed || '(empty)' }));
  }
  return trimmed.toLowerCase();
}

/**
 * 校验锁文件名称，避免路径注入。
 * @param {string} name 锁名称
 * @returns {string} 合法锁名称
 * @throws {Error} 名称包含非法字符时抛出异常
 */
function validateLockName(name) {
  if (typeof name !== 'string' || !LOCK_NAME_PATTERN.test(name)) {
    throw new Error(t('backend.storage.lockInvalid', { name: String(name) }));
  }
  return name;
}

/**
 * 返回锁目录路径。
 * @param {string} dataDir 插件数据目录
 * @returns {string} locks 目录绝对路径
 */
export function locksDirPath(dataDir) {
  return path.join(dataDir, 'locks');
}

/**
 * 返回索引文件路径。
 * @param {string} dataDir 插件数据目录
 * @returns {string} index.json 绝对路径
 */
export function indexFilePath(dataDir) {
  return path.join(dataDir, 'index.json');
}

/**
 * 返回指定会话状态文件路径。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {string} threads/<uuid>.json 绝对路径
 */
export function threadFilePath(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  return path.join(dataDir, 'threads', `${cid}.json`);
}

/**
 * 检查锁文件是否已过期（超过 staleMs 或已损坏无法读取且 mtime 过期）。
 * @param {string} lockPath 锁文件路径
 * @param {number} staleMs 过期毫秒数
 * @param {number} now 当前时间戳（毫秒）
 * @returns {boolean} 若已过期可清理则返回 true
 */
function isLockStale(lockPath, staleMs, now) {
  try {
    const stat = fs.statSync(lockPath);
    if (now - stat.mtimeMs > staleMs) {
      return true;
    }
    const raw = fs.readFileSync(lockPath, 'utf8');
    if (raw.trim()) {
      const info = JSON.parse(raw);
      if (typeof info.createdAt === 'number' && now - info.createdAt > staleMs) {
        return true;
      }
    }
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      return false;
    }
    // 锁文件可能正在写入中，未超期时不贸然删除
    return false;
  }
  return false;
}

/**
 * 同步尝试获取一个基于 wx 原子创建的文件锁；支持自动清理过期锁。
 * @param {string} dataDir 插件数据目录
 * @param {string} lockName 锁名称（不含扩展名）
 * @param {{ staleMs?: number }} [options={}] 锁配置
 * @returns {{ acquired: boolean, release: () => void, lockPath: string }} 获取结果与释放函数
 */
export function tryAcquireLockSync(dataDir, lockName, options = {}) {
  const safeName = validateLockName(lockName);
  const staleMs = typeof options.staleMs === 'number' && options.staleMs > 0 ? options.staleMs : 120_000;
  const dir = locksDirPath(dataDir);
  fs.mkdirSync(dir, { recursive: true });
  const lockPath = path.join(dir, `${safeName}.lock`);
  const token = `${process.pid}-${Date.now()}-${crypto.randomBytes(6).toString('hex')}`;

  /**
   * 仅当锁文件内容仍属于当前 token 时才安全删除锁文件，避免误删他进程新获取的锁。
   */
  const release = () => {
    try {
      const current = fs.readFileSync(lockPath, 'utf8');
      const parsed = JSON.parse(current);
      if (parsed && parsed.token === token) {
        fs.unlinkSync(lockPath);
      }
    } catch {
      // 文件已被清理或不可读时静默忽略
    }
  };

  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      const fd = fs.openSync(lockPath, 'wx', 0o600);
      try {
        const payload = JSON.stringify({ pid: process.pid, createdAt: Date.now(), token });
        fs.writeFileSync(fd, `${payload}\n`, 'utf8');
      } finally {
        fs.closeSync(fd);
      }
      return { acquired: true, release, lockPath };
    } catch (err) {
      if (!err || err.code !== 'EEXIST') {
        throw err;
      }
      if (attempt === 0 && isLockStale(lockPath, staleMs, Date.now())) {
        try {
          fs.unlinkSync(lockPath);
        } catch {
          // 其他进程可能已抢先清理，进入下一轮重试即可
        }
        continue;
      }
      return {
        acquired: false,
        /** 未获取到锁时的空释放函数 */
        release: () => {},
        lockPath,
      };
    }
  }

  return {
    acquired: false,
    /** 兜底空释放函数 */
    release: () => {},
    lockPath,
  };
}

/**
 * 异步休眠指定毫秒数。
 * @param {number} ms 休眠时长（毫秒）
 * @returns {Promise<void>} 定时完成后兑现的 Promise
 */
function sleepMs(ms) {
  return new Promise(
    /**
     * 注册定时器在指定时间后结束等待。
     * @param {() => void} resolve Promise 兑现回调
     */
    (resolve) => setTimeout(resolve, Math.max(0, ms)),
  );
}

/**
 * 在文件锁保护下执行异步任务，支持等待重试与过期清理，结束时自动释放锁。
 * @template T
 * @param {string} dataDir 插件数据目录
 * @param {string} lockName 锁名称
 * @param {() => Promise<T> | T} fn 受保护的业务回调
 * @param {{ waitMs?: number, staleMs?: number, retryIntervalMs?: number }} [options={}] 锁等待参数
 * @returns {Promise<{ acquired: boolean, value?: T }>} 是否获得锁及回调返回值
 */
export async function withFileLock(dataDir, lockName, fn, options = {}) {
  const waitMs = typeof options.waitMs === 'number' && options.waitMs > 0 ? options.waitMs : 0;
  const staleMs = typeof options.staleMs === 'number' && options.staleMs > 0 ? options.staleMs : 120_000;
  const retryIntervalMs = typeof options.retryIntervalMs === 'number' && options.retryIntervalMs > 0
    ? options.retryIntervalMs
    : 50;
  const deadline = Date.now() + waitMs;

  while (true) {
    const handle = tryAcquireLockSync(dataDir, lockName, { staleMs });
    if (handle.acquired) {
      try {
        const value = await fn();
        return { acquired: true, value };
      } finally {
        handle.release();
      }
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      return { acquired: false };
    }
    await sleepMs(Math.min(retryIntervalMs, remaining));
  }
}

/**
 * 根据模型超时配置动态计算文件锁过期阈值，防止长超时或重名二次重试期间活锁被误删。
 * @param {{ modelTimeoutSeconds?: number }} [config] 插件配置对象
 * @returns {number} 锁过期毫秒数（至少 120 秒）
 */
export function computeDynamicLockStaleMs(config) {
  const timeoutSec = Math.max(5, Number(config?.modelTimeoutSeconds) || 45);
  return Math.max(120_000, timeoutSec * 2 * 1000 + 30_000);
}

/**
 * 按会话维度加互斥锁并执行异步回调，防止同一会话并发写入状态冲突。
 * @template T
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @param {() => Promise<T> | T} fn 受保护的业务回调
 * @param {{ waitMs?: number, staleMs?: number, retryIntervalMs?: number }} [options={}] 锁参数
 * @returns {Promise<{ acquired: boolean, value?: T }>} 获取结果与返回值
 */
export async function withConversationLock(dataDir, conversationId, fn, options = {}) {
  const cid = validateConversationId(conversationId);
  return withFileLock(dataDir, `conv-${cid}`, fn, options);
}

/**
 * 在全局并发槽位池中抢占一个空闲槽位锁，用于限制后台预测模型并发数。
 * @template T
 * @param {string} dataDir 插件数据目录
 * @param {number} maxParallelWorkers 最大并发槽位数
 * @param {() => Promise<T> | T} fn 受保护的业务回调
 * @param {{ waitMs?: number, staleMs?: number, retryIntervalMs?: number }} [options={}] 锁参数
 * @returns {Promise<{ acquired: boolean, value?: T }>} 获取结果与返回值
 */
export async function withWorkerSlot(dataDir, maxParallelWorkers, fn, options = {}) {
  const limit = Math.max(1, Math.min(8, Number.isInteger(maxParallelWorkers) ? maxParallelWorkers : 2));
  const waitMs = typeof options.waitMs === 'number' && options.waitMs > 0 ? options.waitMs : 0;
  const staleMs = typeof options.staleMs === 'number' && options.staleMs > 0 ? options.staleMs : 120_000;
  const retryIntervalMs = typeof options.retryIntervalMs === 'number' && options.retryIntervalMs > 0
    ? options.retryIntervalMs
    : 80;
  const deadline = Date.now() + waitMs;

  while (true) {
    for (let index = 0; index < limit; index += 1) {
      const handle = tryAcquireLockSync(dataDir, `slot-${index}`, { staleMs });
      if (handle.acquired) {
        try {
          const value = await fn();
          return { acquired: true, value };
        } finally {
          handle.release();
        }
      }
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      return { acquired: false };
    }
    await sleepMs(Math.min(retryIntervalMs, remaining));
  }
}

/**
 * 规范化单条建议对象，确保字段齐全且类型正确。
 * @param {unknown} item 原始建议对象
 * @param {number} index 数组索引
 * @returns {{ id: string, tag: string, prompt: string, reason: string } | null} 规范化建议或 null
 */
function normalizeStoredSuggestion(item, index) {
  if (!item || typeof item !== 'object') {
    return null;
  }
  const prompt = typeof item.prompt === 'string' ? item.prompt.trim() : '';
  if (!prompt) {
    return null;
  }
  const id = typeof item.id === 'string' && item.id.trim() ? item.id.trim() : `s${index + 1}`;
  const tag = typeof item.tag === 'string' ? item.tag.trim() : '';
  const reason = typeof item.reason === 'string' ? item.reason.trim() : '';
  return { id, tag, prompt, reason };
}

/**
 * 创建单会话完整状态的默认骨架。
 * @param {string} conversationId 会话 UUID
 * @param {string} [defaultModel=DEFAULT_MODEL] 默认模型名
 * @returns {Record<string, unknown>} 默认会话状态对象
 */
export function createDefaultThreadState(conversationId, defaultModel = DEFAULT_MODEL) {
  const cid = validateConversationId(conversationId);
  return {
    conversationId: cid,
    title: '',
    client: 'desktop',
    status: 'idle',
    suggestions: [],
    model: defaultModel,
    fingerprint: '',
    updatedAt: 0,
    durationMs: 0,
    error: '',
    skipReason: '',
    transcriptPath: '',
    appDataDir: '',
    cwd: '',
    combinedTitle: false,
    sourceAppBundleId: '',
    sourceAppName: '',
    tmuxPane: '',
    tmuxSocket: '',
  };
}

/**
 * 规范化单会话状态对象，补齐缺失字段并校验枚举值。
 * @param {string} conversationId 会话 UUID
 * @param {Record<string, unknown>} raw 原始状态对象
 * @param {string} [fallbackModel=DEFAULT_MODEL] 缺省模型
 * @returns {Record<string, unknown>} 规范化的完整会话状态
 */
function normalizeThreadState(conversationId, raw = {}, fallbackModel = DEFAULT_MODEL) {
  const base = createDefaultThreadState(conversationId, fallbackModel);
  const suggestions = Array.isArray(raw.suggestions)
    ? raw.suggestions
      .map(
        /**
         * 规范化数组中的每条建议项。
         * @param {unknown} item 原始项
         * @param {number} idx 索引
         * @returns {{ id: string, tag: string, prompt: string, reason: string } | null} 规范化建议
         */
        (item, idx) => normalizeStoredSuggestion(item, idx),
      )
      .filter(Boolean)
    : [];

  return {
    conversationId: base.conversationId,
    title: typeof raw.title === 'string' ? raw.title : base.title,
    client: VALID_CLIENTS.has(raw.client) ? raw.client : base.client,
    status: VALID_STATUSES.has(raw.status) ? raw.status : base.status,
    suggestions,
    model: typeof raw.model === 'string' && raw.model.trim() ? raw.model.trim() : base.model,
    fingerprint: typeof raw.fingerprint === 'string' ? raw.fingerprint : base.fingerprint,
    updatedAt: typeof raw.updatedAt === 'number' && Number.isFinite(raw.updatedAt) ? raw.updatedAt : base.updatedAt,
    durationMs: typeof raw.durationMs === 'number' && Number.isFinite(raw.durationMs) ? raw.durationMs : base.durationMs,
    error: typeof raw.error === 'string' ? raw.error : base.error,
    skipReason: typeof raw.skipReason === 'string' ? raw.skipReason : base.skipReason,
    transcriptPath: typeof raw.transcriptPath === 'string' ? raw.transcriptPath : base.transcriptPath,
    appDataDir: typeof raw.appDataDir === 'string' ? raw.appDataDir : base.appDataDir,
    cwd: typeof raw.cwd === 'string' ? raw.cwd : base.cwd,
    combinedTitle: typeof raw.combinedTitle === 'boolean' ? raw.combinedTitle : base.combinedTitle,
    sourceAppBundleId: typeof raw.sourceAppBundleId === 'string' ? raw.sourceAppBundleId.trim().slice(0, 128) : base.sourceAppBundleId,
    sourceAppName: typeof raw.sourceAppName === 'string' ? raw.sourceAppName.trim().slice(0, 64) : base.sourceAppName,
    tmuxPane: normalizeTmuxPane(raw.tmuxPane),
    tmuxSocket: normalizeTmuxSocket(raw.tmuxSocket),
  };
}

/**
 * 读取索引文件；若不存在或损坏则安全回退为空索引。
 * @param {string} dataDir 插件数据目录
 * @returns {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} 索引对象
 */
export function readIndex(dataDir) {
  const filePath = indexFilePath(dataDir);
  if (!fs.existsSync(filePath)) {
    return { latestConversationId: null, conversations: {} };
  }
  try {
    const raw = readJsonObjectSync(filePath, {});
    const conversations = {};
    if (raw.conversations && typeof raw.conversations === 'object' && !Array.isArray(raw.conversations)) {
      for (const [key, item] of Object.entries(raw.conversations)) {
        try {
          const cid = validateConversationId(key);
          if (!item || typeof item !== 'object') {
            continue;
          }
          conversations[cid] = {
            conversationId: cid,
            title: typeof item.title === 'string' ? item.title : '',
            client: VALID_CLIENTS.has(item.client) ? item.client : 'desktop',
            status: VALID_STATUSES.has(item.status) ? item.status : 'idle',
            updatedAt: typeof item.updatedAt === 'number' && Number.isFinite(item.updatedAt) ? item.updatedAt : 0,
            suggestionCount: typeof item.suggestionCount === 'number' && Number.isInteger(item.suggestionCount)
              ? Math.max(0, item.suggestionCount)
              : 0,
            tmuxPane: normalizeTmuxPane(item.tmuxPane),
            cwd: typeof item.cwd === 'string' ? item.cwd : '',
          };
        } catch {
          // 忽略异常键，避免单条坏数据影响全局索引读取
        }
      }
    }
    let latestConversationId = null;
    if (typeof raw.latestConversationId === 'string' && raw.latestConversationId.trim()) {
      try {
        latestConversationId = validateConversationId(raw.latestConversationId);
      } catch {
        latestConversationId = null;
      }
    }
    return { latestConversationId, conversations };
  } catch {
    return { latestConversationId: null, conversations: {} };
  }
}

/**
 * 裁剪索引中的会话映射，按 updatedAt 降序仅保留最近 maxEntries 条。
 * @param {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} index 索引对象
 * @param {number} [maxEntries=MAX_RECENT_CONVERSATIONS] 最大保留条数
 * @returns {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} 裁剪后的索引对象
 */
export function pruneIndex(index, maxEntries = MAX_RECENT_CONVERSATIONS) {
  const entries = Object.values(index.conversations || {})
    .sort(
      /**
       * 按更新时间降序排列会话摘要。
       * @param {Record<string, unknown>} a 前一项
       * @param {Record<string, unknown>} b 后一项
       * @returns {number} 排序差值
       */
      (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
    )
    .slice(0, Math.max(1, maxEntries));

  const conversations = {};
  for (const item of entries) {
    conversations[item.conversationId] = item;
  }

  let latestConversationId = index.latestConversationId || null;
  if (latestConversationId && !conversations[latestConversationId]) {
    latestConversationId = entries[0]?.conversationId || null;
  }

  return { latestConversationId, conversations };
}

/**
 * 原子写入索引文件（自动裁剪至最近 20 条）。
 * @param {string} dataDir 插件数据目录
 * @param {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} index 索引对象
 * @returns {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} 落盘后的索引对象
 */
export function writeIndex(dataDir, index) {
  const pruned = pruneIndex(index, MAX_RECENT_CONVERSATIONS);
  atomicWriteJsonSync(indexFilePath(dataDir), pruned);
  return pruned;
}

/**
 * 读取指定会话的完整状态；若文件不存在返回 null。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {Record<string, unknown> | null} 规范化的会话状态或 null
 */
export function readThreadState(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  const filePath = threadFilePath(dataDir, cid);
  if (!fs.existsSync(filePath)) {
    return null;
  }
  try {
    const raw = readJsonObjectSync(filePath, {});
    return normalizeThreadState(cid, raw);
  } catch {
    return null;
  }
}

/**
 * 合并并原子保存单个会话的完整状态，同时同步更新 index.json 摘要。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @param {Record<string, unknown>} patch 要更新的状态字段
 * @param {{ updateLatest?: boolean, defaultModel?: string }} [options={}] 更新选项
 * @returns {Record<string, unknown>} 保存后的完整会话状态
 */
export function saveThreadState(dataDir, conversationId, patch, options = {}) {
  const cid = validateConversationId(conversationId);
  const updateLatest = options.updateLatest !== false;
  const fallbackModel = options.defaultModel || DEFAULT_MODEL;
  const existing = readThreadState(dataDir, cid) || createDefaultThreadState(cid, fallbackModel);

  const merged = normalizeThreadState(
    cid,
    {
      ...existing,
      ...patch,
      conversationId: cid,
      updatedAt: typeof patch?.updatedAt === 'number' ? patch.updatedAt : Date.now(),
    },
    fallbackModel,
  );

  atomicWriteJsonSync(threadFilePath(dataDir, cid), merged);

  // 更新索引时使用带短退避自旋的索引锁，避免多会话并发写入丢失彼此摘要
  let indexLock = tryAcquireLockSync(dataDir, 'index', { staleMs: 10_000 });
  if (!indexLock.acquired) {
    const spinDeadline = Date.now() + 250;
    const waitBuf = new Int32Array(new SharedArrayBuffer(4));
    while (!indexLock.acquired && Date.now() < spinDeadline) {
      Atomics.wait(waitBuf, 0, 0, 15);
      indexLock = tryAcquireLockSync(dataDir, 'index', { staleMs: 10_000 });
    }
  }
  try {
    const index = readIndex(dataDir);
    index.conversations[cid] = {
      conversationId: cid,
      title: merged.title,
      client: merged.client,
      status: merged.status,
      updatedAt: merged.updatedAt,
      suggestionCount: merged.suggestions.length,
      tmuxPane: merged.tmuxPane,
      cwd: merged.cwd,
    };
    if (updateLatest) {
      index.latestConversationId = cid;
    }
    writeIndex(dataDir, index);
  } finally {
    indexLock.release();
  }

  return merged;
}

/**
 * 从建议态缓存中移除指定会话（同步删除 threads/<cid>.json 与 index.json 对应摘要，不触碰 title_states/）。
 * 用于 Worker 二次复核发现子代理会话时撤回 Hook 阶段预写入的 generating 占位记录。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {boolean} 若存在并移除了对应条目则返回 true
 */
export function removeThreadState(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  let removed = false;
  const filePath = threadFilePath(dataDir, cid);
  if (fs.existsSync(filePath)) {
    try {
      fs.unlinkSync(filePath);
      removed = true;
    } catch {
      // 忽略删除异常
    }
  }

  let indexLock = tryAcquireLockSync(dataDir, 'index', { staleMs: 10_000 });
  if (!indexLock.acquired) {
    const spinDeadline = Date.now() + 250;
    const waitBuf = new Int32Array(new SharedArrayBuffer(4));
    while (!indexLock.acquired && Date.now() < spinDeadline) {
      Atomics.wait(waitBuf, 0, 0, 15);
      indexLock = tryAcquireLockSync(dataDir, 'index', { staleMs: 10_000 });
    }
  }
  try {
    const index = readIndex(dataDir);
    if (index.conversations[cid] || index.latestConversationId === cid) {
      delete index.conversations[cid];
      if (index.latestConversationId === cid) {
        const remaining = Object.values(index.conversations).sort(
          /**
           * 按更新时间降序选出次新主会话作为 latestConversationId。
           * @param {Record<string, unknown>} a 前一项
           * @param {Record<string, unknown>} b 后一项
           * @returns {number} 排序差值
           */
          (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
        );
        index.latestConversationId = remaining[0]?.conversationId || null;
      }
      writeIndex(dataDir, index);
      removed = true;
    }
  } finally {
    indexLock.release();
  }

  return removed;
}

/**
 * 清空指定会话的建议列表并将状态重置为 idle。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {Record<string, unknown>} 更新后的完整会话状态
 */
export function dismissThreadSuggestions(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  return saveThreadState(
    dataDir,
    cid,
    {
      status: 'idle',
      suggestions: [],
      error: '',
      skipReason: '',
      updatedAt: Date.now(),
    },
    { updateLatest: false },
  );
}

/**
 * 将内部完整会话状态裁剪为前端面板契约所需的 active 对象（剥离本机路径等内部字段）。
 * @param {Record<string, unknown>} thread 内部完整会话状态
 * @returns {Record<string, unknown>} 符合 PanelPayload.active 契约的对象
 */
export function toPublicActiveThread(thread) {
  return {
    conversationId: thread.conversationId,
    title: thread.title,
    client: thread.client,
    status: thread.status,
    suggestions: thread.suggestions,
    model: thread.model,
    updatedAt: thread.updatedAt,
    durationMs: thread.durationMs,
    error: thread.error,
    skipReason: thread.skipReason,
  };
}

/**
 * 返回指定会话的持久标题状态文件路径（与可清空的 threads/ 物理分仓）。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {string} title_states/<uuid>.json 绝对路径
 */
export function titleStateFilePath(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  return path.join(dataDir, 'title_states', `${cid}.json`);
}

/**
 * 判断 annotations pbtxt 原文是否声明了顶层 archived:true（先剥离双引号字面量，避免标题含 archived:true 误判）。
 * @param {unknown} pbtxtText pbtxt 原文
 * @returns {boolean} 已归档返回 true，否则返回 false
 */
export function isPbtxtArchived(pbtxtText) {
  if (typeof pbtxtText !== 'string' || !pbtxtText) {
    return false;
  }
  const stripped = pbtxtText.replace(/"(?:\\.|[^"\\])*"/g, '""');
  return /(?:^|\s)archived:\s*true(?=$|\s)/.test(stripped);
}

/**
 * 检测单条会话在 Antigravity 宿主目录中的实时状态（与 macOS 悬浮窗保持完全一致的判定规则）：
 * - 无可靠 appDataDir 或宿主目录未就绪时安全返回 'active'（绝不误删测试或离线数据）；
 * - 先判删除（非 generating 状态下：conversations/ 存在时检查 <cid>.db/.pb，否则回退检查 brain/<cid> 与 transcriptPath）；
 * - 再判归档（检查 annotations/<cid>.pbtxt 顶层 archived:true）。
 * @param {string} conversationId 会话 UUID
 * @param {Record<string, unknown> | null | undefined} thread 单会话状态对象
 * @returns {'active' | 'archived' | 'deleted'} 宿主侧会话同步状态
 */
export function inspectHostConversationState(conversationId, thread) {
  let cid;
  try {
    cid = validateConversationId(conversationId);
  } catch {
    return 'active';
  }
  const rawAppDataDir = typeof thread?.appDataDir === 'string' ? thread.appDataDir.trim() : '';
  if (!rawAppDataDir) {
    return 'active';
  }

  let rootStat;
  try {
    rootStat = fs.statSync(rawAppDataDir);
  } catch {
    return 'active';
  }
  if (!rootStat.isDirectory()) {
    return 'active';
  }

  const conversationsDir = path.join(rawAppDataDir, 'conversations');
  const brainDir = path.join(rawAppDataDir, 'brain');
  let hasConversationsDir = false;
  let hasBrainDir = false;
  try {
    hasConversationsDir = fs.statSync(conversationsDir).isDirectory();
  } catch {
    hasConversationsDir = false;
  }
  try {
    hasBrainDir = fs.statSync(brainDir).isDirectory();
  } catch {
    hasBrainDir = false;
  }
  if (!hasConversationsDir && !hasBrainDir) {
    return 'active';
  }

  // 1. 删除判定（generating 占位态暂不触发删除，避免宿主刚落盘瞬间误清）
  const status = typeof thread?.status === 'string' ? thread.status : 'idle';
  if (status !== 'generating') {
    if (hasConversationsDir) {
      const dbExists = fs.existsSync(path.join(conversationsDir, `${cid}.db`));
      const pbExists = fs.existsSync(path.join(conversationsDir, `${cid}.pb`));
      if (!dbExists && !pbExists) {
        return 'deleted';
      }
    } else if (hasBrainDir) {
      const convBrainExists = fs.existsSync(path.join(brainDir, cid));
      const transcriptPath = typeof thread?.transcriptPath === 'string' ? thread.transcriptPath.trim() : '';
      const transcriptExists = Boolean(transcriptPath) && fs.existsSync(transcriptPath);
      if (!convBrainExists && !transcriptExists) {
        return 'deleted';
      }
    }
  }

  // 2. 归档判定（仅动态隐藏，保留磁盘缓存以便取消归档后自动恢复）
  const pbtxtPath = path.join(rawAppDataDir, 'annotations', `${cid}.pbtxt`);
  if (fs.existsSync(pbtxtPath)) {
    try {
      const raw = fs.readFileSync(pbtxtPath, 'utf8');
      if (isPbtxtArchived(raw)) {
        return 'archived';
      }
    } catch {
      return 'active';
    }
  }
  return 'active';
}

/**
 * 同步索引与宿主侧归档/删除状态：
 * - 已删除会话自动从本地 index.json 与 threads/<cid>.json 清理（不触碰 title_states/）；
 * - 已归档会话仅从返回视图中隐藏，保留磁盘缓存以便取消归档自动恢复。
 * @param {string} dataDir 插件数据目录
 * @param {{ latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }} index 索引对象
 * @returns {{ activeIndex: { latestConversationId: string | null, conversations: Record<string, Record<string, unknown>> }, archivedIds: Set<string>, deletedIds: Set<string> }} 过滤后的活跃索引与状态集合
 */
export function syncIndexWithHostState(dataDir, index) {
  const activeConversations = {};
  const archivedIds = new Set();
  const deletedIds = new Set();

  for (const [cid, item] of Object.entries(index.conversations || {})) {
    const thread = readThreadState(dataDir, cid);
    if (!thread) {
      continue;
    }
    const hostState = inspectHostConversationState(cid, thread);
    if (hostState === 'deleted') {
      deletedIds.add(cid);
      removeThreadState(dataDir, cid);
      continue;
    }
    if (hostState === 'archived') {
      archivedIds.add(cid);
      continue;
    }
    activeConversations[cid] = item;
  }

  let latestConversationId = index.latestConversationId || null;
  if (latestConversationId && !activeConversations[latestConversationId]) {
    const sorted = Object.values(activeConversations).sort(
      /**
       * 按更新时间降序选出次新活跃会话作为 latestConversationId。
       * @param {Record<string, unknown>} a 前一项
       * @param {Record<string, unknown>} b 后一项
       * @returns {number} 排序差值
       */
      (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
    );
    latestConversationId = sorted[0]?.conversationId || null;
  }

  return {
    activeIndex: { latestConversationId, conversations: activeConversations },
    archivedIds,
    deletedIds,
  };
}

/**
 * 拼装前端 MCP App 面板所需的完整 PanelPayload。
 * @param {string} dataDir 插件数据目录
 * @param {{ conversationId?: string, legacyPluginWarning?: string | null }} [options={}] 可选目标会话 ID 与警告文案
 * @returns {Record<string, unknown>} 符合 PanelPayload 契约的完整对象
 */
export function buildPanelPayload(dataDir, options = {}) {
  const config = loadConfig(dataDir, { env: options.env });
  const rawIndex = pruneIndex(readIndex(dataDir), MAX_RECENT_CONVERSATIONS);
  const { activeIndex: index, archivedIds, deletedIds } = syncIndexWithHostState(dataDir, rawIndex);
  const recentConversations = Object.values(index.conversations)
    .filter(
      /**
       * 仅展示当前已开启客户端的历史会话，未启用端数据保留在磁盘但不出现在侧边栏列表中。
       * @param {Record<string, unknown>} item 索引会话摘要
       * @returns {boolean} 对应端已启用返回 true
       */
      (item) => isClientEnabled(item.client, config),
    )
    .sort(
      /**
       * 按更新时间降序输出最近会话列表。
       * @param {Record<string, unknown>} a 前一项
       * @param {Record<string, unknown>} b 后一项
       * @returns {number} 排序差值
       */
      (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
    );

  const enabledIdSet = new Set(
    recentConversations.map(
      /**
       * 提取可见会话 ID 集合。
       * @param {Record<string, unknown>} item 会话摘要
       * @returns {string} 会话 ID
       */
      (item) => String(item.conversationId),
    ),
  );
  const latestConversationId = (index.latestConversationId && enabledIdSet.has(index.latestConversationId))
    ? index.latestConversationId
    : (recentConversations[0]?.conversationId || null);

  let targetId = null;
  if (typeof options.conversationId === 'string' && options.conversationId.trim()) {
    const requestedId = validateConversationId(options.conversationId);
    const requestedThread = readThreadState(dataDir, requestedId);
    const requestedHostState = requestedThread
      ? inspectHostConversationState(requestedId, requestedThread)
      : 'active';
    if (requestedHostState === 'deleted') {
      removeThreadState(dataDir, requestedId);
    }
    if (
      archivedIds.has(requestedId)
      || deletedIds.has(requestedId)
      || requestedHostState !== 'active'
      || (requestedThread && !isClientEnabled(requestedThread.client, config))
    ) {
      targetId = latestConversationId;
    } else {
      targetId = requestedId;
    }
  } else {
    targetId = latestConversationId;
  }

  let active = null;
  if (targetId) {
    const thread = readThreadState(dataDir, targetId) || createDefaultThreadState(targetId, config.model);
    active = toPublicActiveThread(thread);
    try {
      const titleState = readJsonObjectSync(titleStateFilePath(dataDir, targetId), {});
      active.titleLocked = Boolean(titleState.locked);
    } catch {
      active.titleLocked = false;
    }
  }

  return {
    latestConversationId,
    active,
    recentConversations,
    settings: buildSettingsPayload(config, { env: options.env }),
    legacyPluginWarning: typeof options.legacyPluginWarning === 'string' && options.legacyPluginWarning.trim()
      ? options.legacyPluginWarning.trim()
      : null,
    serverTime: Date.now(),
  };
}

/**
 * 按优先级为 CLI / tmux TUI 解析目标会话 ID：
 * 1) 显式 conversationId；2) 与目标 tmuxPane 绑定的最近会话；
 * 3) preferCli 开启时回退最近 CLI 会话；4) 兜底回退全局最新会话。
 * @param {string} dataDir 插件数据目录
 * @param {{ conversationId?: string, tmuxPane?: string, preferCli?: boolean }} [options={}] 解析选项
 * @returns {{ conversationId: string | null, matchedBy: 'explicit' | 'pane' | 'latest_cli' | 'latest' | 'none', recentConversations: Array<Record<string, unknown>> }} 解析结果
 */
export function resolveTargetConversationId(dataDir, options = {}) {
  const rawIndex = pruneIndex(readIndex(dataDir), MAX_RECENT_CONVERSATIONS);
  const { activeIndex: index } = syncIndexWithHostState(dataDir, rawIndex);
  const recentConversations = Object.values(index.conversations).sort(
    /**
     * 按更新时间降序排列最近会话。
     * @param {Record<string, unknown>} a 前一项
     * @param {Record<string, unknown>} b 后一项
     * @returns {number} 排序差值
     */
    (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
  );

  if (typeof options.conversationId === 'string' && options.conversationId.trim()) {
    return {
      conversationId: validateConversationId(options.conversationId),
      matchedBy: 'explicit',
      recentConversations,
    };
  }

  const targetPane = normalizeTmuxPane(options.tmuxPane);
  if (targetPane) {
    const paneMatched = recentConversations.find(
      /**
       * 查找与当前 tmux pane 绑定的最新会话。
       * @param {Record<string, unknown>} item 索引摘要
       * @returns {boolean} 是否命中目标 pane
       */
      (item) => item.tmuxPane === targetPane,
    );
    if (paneMatched) {
      return {
        conversationId: String(paneMatched.conversationId),
        matchedBy: 'pane',
        recentConversations,
      };
    }
  }

  if (options.preferCli !== false) {
    const cliMatched = recentConversations.find(
      /**
       * 查找最近的 CLI 客户端会话。
       * @param {Record<string, unknown>} item 索引摘要
       * @returns {boolean} 是否为 CLI 会话
       */
      (item) => item.client === 'cli',
    );
    if (cliMatched) {
      return {
        conversationId: String(cliMatched.conversationId),
        matchedBy: 'latest_cli',
        recentConversations,
      };
    }
  }

  const fallbackId = index.latestConversationId || recentConversations[0]?.conversationId || null;
  return {
    conversationId: fallbackId ? String(fallbackId) : null,
    matchedBy: fallbackId ? 'latest' : 'none',
    recentConversations,
  };
}
