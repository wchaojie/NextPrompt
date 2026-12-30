/**
 * 会话标题同步与完整命名引擎模块：
 * 统一实现格式校验、手动改名自动加锁、纯确认/纯问候跳过、三源重名避让与二次重试、
 * 跨端 RPC 门控、SQLite 可用性 fail-closed、双通道写回与物理分仓（title_states/<cid>.json）。
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  atomicWriteJsonSync,
  defaultProductionDataDir,
  expandHome,
  isClientEnabled,
  loadConfig,
  readJsonObjectSync,
} from './config.mjs';
import {
  computeDynamicLockStaleMs,
  isPbtxtArchived,
  validateConversationId,
  withConversationLock,
} from './storage.mjs';
import {
  checkSqliteAvailability,
  decodeFileUriToPath,
  detectClientKind,
  extractProjectHint,
  isNonTopLevelSummaryRow,
  isRpcSameClient,
  loadDatabaseSync,
  parsePbtxtTitle,
  readTranscriptTurns,
  resolveTranscriptPath,
} from './transcript.mjs';

/** 会话标题允许的 8 个类别 emoji（工具开发使用 🛠️，并兼容无 \uFE0F 变体符输出） */
export const ALLOWED_TITLE_EMOJI = Object.freeze(['🎬', '🛠️', '🔎', '📝', '📅', '🎨', '⚙️', '💬']);

/** 标题策略版本（与原 agy-title 保持兼容） */
export const TITLE_POLICY_VERSION = 1;

/** 纯确认短语集合（仅在已有合规基线时跳过，最多连续 2 轮） */
const CONFIRMATION_PHRASES = new Set([
  '好',
  '好的',
  '可以',
  '收到',
  '谢谢',
  '继续',
  'ok',
  'okay',
  'thanks',
  'thank you',
  'continue',
  '嗯',
  '行',
]);

/** 纯问候短语集合（信息不足时零模型跳过） */
const GREETING_PHRASES = new Set([
  '你好',
  '您好',
  '嗨',
  '哈喽',
  '在吗',
  '在不在',
  '早',
  '早上好',
  '晚上好',
  'hi',
  'hello',
  'hey',
  'yo',
  'ping',
  'test',
  '测试',
]);

/**
 * 解析标题状态所在的数据根目录；默认与插件主数据目录统一，支持环境变量覆写。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @param {string} [fallbackDataDir] 插件主数据目录（优先于默认生产路径）
 * @returns {string} 标题状态根目录绝对路径
 */
export function resolveTitleDataDir(env = process.env, fallbackDataDir) {
  const override = env?.AGY_TITLE_DATA || env?.OIL_AGY_TITLE_DATA;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  if (typeof fallbackDataDir === 'string' && fallbackDataDir.trim()) {
    return path.resolve(expandHome(fallbackDataDir));
  }
  return defaultProductionDataDir();
}

/**
 * 返回指定会话在分仓目录 title_states/ 下的持久标题状态路径。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {string} title_states/<cid>.json 路径
 */
export function titleThreadStatePath(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  return path.join(dataDir, 'title_states', `${cid}.json`);
}

/**
 * 判断一个已读取的 JSON 对象是否符合标题状态结构（排除建议态 threads/<cid>.json）。
 * @param {unknown} obj 待检测对象
 * @returns {boolean} 符合标题状态结构返回 true
 */
function looksLikeTitleStateObject(obj) {
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    return false;
  }
  if (Array.isArray(obj.suggestions)) {
    return false;
  }
  return (
    'locked' in obj
    || 'last_seen_title' in obj
    || 'last_generated_title' in obj
    || 'last_fingerprint' in obj
    || 'last_turn_id' in obj
    || 'policy_version' in obj
    || 'pending_title' in obj
  );
}

/**
 * 读取指定会话的持久标题状态对象；优先读取 title_states/<cid>.json，
 * 不存在时兼容探测旧布局 threads/<cid>.json（严格排除建议态文件）。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @returns {Record<string, unknown>} 会话标题状态
 */
export function readTitleThreadState(dataDir, conversationId) {
  const cid = validateConversationId(conversationId);
  const primaryPath = titleThreadStatePath(dataDir, cid);
  if (fs.existsSync(primaryPath)) {
    try {
      return readJsonObjectSync(primaryPath, {});
    } catch {
      return {};
    }
  }
  const legacyPath = path.join(dataDir, 'threads', `${cid}.json`);
  if (fs.existsSync(legacyPath)) {
    try {
      const legacyObj = readJsonObjectSync(legacyPath, {});
      if (looksLikeTitleStateObject(legacyObj)) {
        return legacyObj;
      }
    } catch {
      return {};
    }
  }
  return {};
}

/**
 * 向 logs/<cid>.jsonl 追加一条标题审计事件，供 status 查看与问题排查。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID 或模块标识
 * @param {Record<string, unknown>} event 审计载荷
 */
export function auditTitleEvent(dataDir, conversationId, event) {
  if (!dataDir) {
    return;
  }
  try {
    const safeStem = String(conversationId || 'general').replace(/[^a-z0-9._-]/gi, '_').slice(0, 80) || 'general';
    const logsDir = path.join(dataDir, 'logs');
    fs.mkdirSync(logsDir, { recursive: true });
    const filePath = path.join(logsDir, `${safeStem}.jsonl`);
    const entry = {
      time: Math.floor(Date.now() / 1000),
      ...event,
    };
    fs.appendFileSync(filePath, `${JSON.stringify(entry)}\n`, 'utf8');
  } catch {
    // 审计日志失败绝不阻塞主流程
  }
}

/**
 * 读取最近 N 条标题审计日志摘要（按日志文件 mtime 降序）。
 * @param {string} dataDir 插件数据目录
 * @param {number} [limit=5] 最大返回条数
 * @returns {Array<Record<string, unknown>>} 最近审计事件数组
 */
export function readRecentTitleAuditLogs(dataDir, limit = 5) {
  const logsDir = path.join(dataDir, 'logs');
  if (!fs.existsSync(logsDir)) {
    return [];
  }
  try {
    const files = fs.readdirSync(logsDir)
      .filter(
        /**
         * 仅筛选 .jsonl 审计日志文件。
         * @param {string} name 文件名
         * @returns {boolean} 是否匹配
         */
        (name) => name.endsWith('.jsonl'),
      )
      .map(
        /**
         * 读取每个日志文件的 mtime 用于按最新排序。
         * @param {string} name 文件名
         * @returns {{ name: string, fullPath: string, mtimeMs: number }} 文件元信息
         */
        (name) => {
          const fullPath = path.join(logsDir, name);
          let mtimeMs = 0;
          try {
            mtimeMs = fs.statSync(fullPath).mtimeMs;
          } catch {
            mtimeMs = 0;
          }
          return { name, fullPath, mtimeMs };
        },
      )
      .sort(
        /**
         * 按修改时间降序排列日志文件。
         * @param {{ mtimeMs: number }} a 前一项
         * @param {{ mtimeMs: number }} b 后一项
         * @returns {number} 排序差值
         */
        (a, b) => b.mtimeMs - a.mtimeMs,
      )
      .slice(0, Math.max(1, limit));

    const results = [];
    for (const file of files) {
      try {
        const lines = fs.readFileSync(file.fullPath, 'utf8')
          .split(/\r?\n/)
          .filter(
            /**
             * 过滤空白行。
             * @param {string} ln 行文本
             * @returns {boolean} 是否非空
             */
            (ln) => ln.trim().length > 0,
          );
        if (lines.length === 0) {
          continue;
        }
        const last = JSON.parse(lines[lines.length - 1]);
        results.push({
          conversation_id: file.name.slice(0, -'.jsonl'.length),
          ...last,
        });
      } catch {
        // 忽略损坏单行
      }
    }
    return results;
  } catch {
    return [];
  }
}

/**
 * 转义 pbtxt title 字符串中的特殊字符。
 * @param {string} value 标题文本
 * @returns {string} 转义后的文本
 */
function pbtxtEscape(value) {
  return String(value)
    .replace(/\\/g, '\\\\')
    .replace(/"/g, '\\"')
    .replace(/[\r\n]+/g, ' ');
}

/**
 * 替换或插入 annotations pbtxt 文本中的 title 字段。
 * @param {string} text 原 pbtxt 内容
 * @param {string} newTitle 新标题
 * @returns {string} 更新后的 pbtxt 内容
 */
export function replacePbtxtTitle(text, newTitle) {
  const escaped = pbtxtEscape(newTitle);
  const pattern = /(^|\s)title:"(?:\\.|[^"\\])*"/;
  if (pattern.test(text)) {
    return text.replace(pattern, (match, prefix) => `${prefix}title:"${escaped}"`);
  }
  const stripped = String(text || '').trim();
  return stripped ? `title:"${escaped}" ${stripped}` : `title:"${escaped}"`;
}

/**
 * 去掉与外层项目目录名精确重复的前缀（保留 keep 与不截断短词）。
 * @param {{ action: string, title: string, reason: string }} candidate 候选标题对象
 * @param {string} projectHint 外层项目目录线索
 * @returns {{ action: string, title: string, reason: string }} 规范化后的候选标题对象
 */
export function normalizeTitleProjectPrefix(candidate, projectHint) {
  const hint = String(projectHint || '').replace(/[\W_]+/g, '');
  if (!candidate || candidate.action !== 'rename' || !hint || !String(candidate.title || '').includes(' ')) {
    return candidate;
  }
  const spaceIdx = candidate.title.indexOf(' ');
  const emoji = candidate.title.slice(0, spaceIdx);
  const body = candidate.title.slice(spaceIdx + 1);
  const patternStr = `^${hint.split('').map(
    /**
     * 转义正则特殊字符以安全拼接项目名匹配模式。
     * @param {string} ch 单个字符
     * @returns {string} 转义后的字符
     */
    (ch) => ch.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'),
  ).join('[\\s._-]*')}\\s+(.+)$`;
  const match = body.match(new RegExp(patternStr, 'i'));
  if (!match) {
    return candidate;
  }
  const remaining = match[1].trim();
  if (remaining.length < 2 || /^(与|和|到|及|→|->|vs\b|to\b)/i.test(remaining)) {
    return candidate;
  }
  return { ...candidate, title: `${emoji} ${remaining}` };
}

/**
 * 匹配允许的类别 emoji 前缀，兼容模型遗漏变体选择符（\uFE0F）的输出并归回规范形式。
 * @param {string} trimmed 已去首尾空白的候选标题
 * @returns {{ canonical: string, rawLength: number } | null} 命中返回规范 emoji 与原始前缀长度，否则返回 null
 */
function matchAllowedTitleEmojiPrefix(trimmed) {
  for (const emoji of ALLOWED_TITLE_EMOJI) {
    if (trimmed.startsWith(`${emoji} `)) {
      return { canonical: emoji, rawLength: emoji.length };
    }
    if (emoji.includes('\uFE0F')) {
      const bare = emoji.replaceAll('\uFE0F', '');
      if (trimmed.startsWith(`${bare} `)) {
        return { canonical: emoji, rawLength: bare.length };
      }
    }
  }
  return null;
}

/**
 * 严格校验模型输出的标题候选是否符合「emoji 对象｜目标」规范与安全边界。
 * @param {unknown} rawCandidate 模型返回的 title 对象
 * @param {string} currentTitle 当前已有标题
 * @returns {{ action: 'keep' | 'rename', title: string, reason: string } | null} 校验通过返回规范对象，非法返回 null
 */
export function validateTitleCandidate(rawCandidate, currentTitle) {
  if (!rawCandidate || typeof rawCandidate !== 'object' || Array.isArray(rawCandidate)) {
    return null;
  }
  const action = rawCandidate.action;
  const title = rawCandidate.title;
  const reason = typeof rawCandidate.reason === 'string' ? rawCandidate.reason.trim().slice(0, 200) : '';
  if (action !== 'keep' && action !== 'rename') {
    return null;
  }
  if (typeof title !== 'string') {
    return null;
  }
  if (action === 'keep') {
    return { action: 'keep', title: String(currentTitle || ''), reason };
  }

  const trimmed = title.trim();
  if (trimmed !== title || trimmed.length < 4) {
    return null;
  }
  const matchedPrefix = matchAllowedTitleEmojiPrefix(trimmed);
  if (!matchedPrefix) {
    return null;
  }
  const body = trimmed.slice(matchedPrefix.rawLength + 1);
  const normalizedTitle = `${matchedPrefix.canonical} ${body}`;
  if (normalizedTitle.length > 48) {
    return null;
  }
  const parts = body.split('｜');
  if (parts.length !== 2 || body.includes('|')) {
    return null;
  }
  if (parts.some(
    /**
     * 检查分隔符两侧对象与目标是否为空或含边缘空白。
     * @param {string} part 片段
     * @returns {boolean} 是否无效
     */
    (part) => !part || part !== part.trim(),
  )) {
    return null;
  }
  if (/[\u0000-\u001F\u007F]/.test(normalizedTitle)) {
    return null;
  }
  if (/[A-Za-z]:[\\/]|\\\\/.test(normalizedTitle)) {
    return null;
  }
  if (['\n', '\r', '`', 'https://', 'http://', '@', '/Users/', 'sk-'].some(
    /**
     * 检查标题是否包含不允许的格式字符或私人信息片段。
     * @param {string} token 禁用片段
     * @returns {boolean} 是否命中
     */
    (token) => normalizedTitle.includes(token),
  )) {
    return null;
  }
  // 禁止正文中出现其他 emoji
  for (const ch of body) {
    const cp = ch.codePointAt(0) || 0;
    if ((cp >= 0x1F000 && cp <= 0x1FAFF) || (cp >= 0x2600 && cp <= 0x27BF)) {
      return null;
    }
  }
  return { action: 'rename', title: normalizedTitle, reason };
}

/**
 * 判断已有标题是否需要格式迁移（存在旧标题但不符合「emoji 对象｜目标」规范）。
 * @param {string} currentTitle 当前标题
 * @returns {boolean} 需要格式迁移时返回 true
 */
export function needsFormatMigration(currentTitle) {
  const trimmed = String(currentTitle || '').trim();
  if (!trimmed) {
    return false;
  }
  return validateTitleCandidate({ action: 'rename', title: trimmed, reason: '' }, trimmed) === null;
}

/**
 * 判断对话上下文是否仅包含无实质需求的纯问候（满足条件时零模型跳过）。
 * @param {Record<string, unknown>} context 标题上下文对象
 * @returns {boolean} 仅为纯问候返回 true
 */
export function isGreetingOnlyContext(context) {
  const recent = Array.isArray(context?.recent_turns) ? context.recent_turns : [];
  if (recent.length === 0 || recent.length > 2) {
    return false;
  }
  const userTexts = [];
  for (const turn of recent) {
    const msgs = Array.isArray(turn?.messages) ? turn.messages : [];
    for (const msg of msgs) {
      if (msg?.role === 'user' && typeof msg.text === 'string' && msg.text.trim()) {
        userTexts.push(msg.text.trim());
      }
    }
  }
  if (userTexts.length === 0) {
    return false;
  }
  return userTexts.every(
    /**
     * 判断单条用户消息清理首尾标点后是否落入纯问候集合。
     * @param {string} text 用户文本
     * @returns {boolean} 是否为纯问候
     */
    (text) => GREETING_PHRASES.has(text.replace(/[\s.!。！?？,，~～]+$/g, '').toLowerCase()),
  );
}

/**
 * 构建与原 agy-title 对齐的标题快照：包含上下文、SHA-256 指纹与分端 scopeKey。
 * @param {{ title?: string, cwd?: string, projectId?: string, clientKind?: string, turns?: Array<Record<string, unknown>> }} conversation 会话数据
 * @param {{ recentTurns?: number, maxContextChars?: number }} [config={}] 插件配置
 * @returns {{ title: string, latestTurnId: string | null, fingerprint: string, scopeKey: string, hasMessages: boolean, turnCount: number, context: Record<string, unknown> }} 标题快照
 */
export function buildTitleSnapshot(conversation, config = {}) {
  const turns = Array.isArray(conversation?.turns) ? conversation.turns : [];
  const effective = turns.filter(
    /**
     * 过滤包含有效用户输入的轮次。
     * @param {Record<string, unknown>} turn 轮次对象
     * @returns {boolean} 是否有效
     */
    (turn) => Array.isArray(turn?.messages) && turn.messages.some(
      /**
       * 判断是否包含非空用户文本。
       * @param {{ role?: string, text?: string }} msg 消息条目
       * @returns {boolean} 是否有效
       */
      (msg) => msg?.role === 'user' && typeof msg.text === 'string' && msg.text.trim().length > 0,
    ),
  );

  const title = typeof conversation?.title === 'string' ? conversation.title.trim() : '';
  const recentLimit = Math.max(2, Math.min(8, Number(config?.recentTurns) || 5));
  const maxContextChars = Math.max(2000, Number(config?.maxContextChars) || 12000);
  const selected = effective.slice(-recentLimit);
  const msgCount = Math.max(
    1,
    selected.reduce(
      /**
       * 统计选中轮次消息总数用于分摊预算。
       * @param {number} acc 累计值
       * @param {Record<string, unknown>} turn 轮次对象
       * @returns {number} 累计消息数
       */
      (acc, turn) => acc + (Array.isArray(turn.messages) ? turn.messages.length : 0),
      0,
    ),
  );
  const perMessage = Math.max(200, Math.floor((maxContextChars - 2000) / msgCount));

  const recent = selected.map(
    /**
     * 按角色预算裁剪每轮用户与助手文本。
     * @param {Record<string, unknown>} turn 轮次对象
     * @returns {{ id: string, messages: Array<{ role: string, text: string }> }} 裁剪后轮次
     */
    (turn) => ({
      id: String(turn.id ?? ''),
      messages: turn.messages.map(
        /**
         * 裁剪单条消息文本。
         * @param {{ role: string, text: string }} msg 消息对象
         * @returns {{ role: string, text: string }} 裁剪后消息
         */
        (msg) => ({
          role: msg.role,
          text: String(msg.text || '').slice(0, Math.min(perMessage, msg.role === 'user' ? 1200 : 500)),
        }),
      ),
    }),
  );

  let originalGoal = '';
  if (effective.length > 0) {
    const firstUser = effective[0].messages.find(
      /**
       * 寻找首轮用户文本。
       * @param {{ role?: string, text?: string }} msg 消息条目
       * @returns {boolean} 是否为用户消息
       */
      (msg) => msg?.role === 'user' && msg.text,
    );
    originalGoal = firstUser ? String(firstUser.text).slice(0, 800) : '';
  }

  const latestTurnId = effective.length > 0 ? String(effective[effective.length - 1].id ?? '') : null;
  const projectHint = extractProjectHint(String(conversation?.cwd || ''));
  const context = {
    current_title: title,
    project_hint: projectHint,
    original_goal: originalGoal,
    recent_turns: recent,
  };

  const signature = JSON.stringify({
    policy_version: TITLE_POLICY_VERSION,
    project_hint: projectHint,
    latest_id: latestTurnId,
    effective: selected.map(
      /**
       * 抽取稳定字段用于计算标题内容指纹。
       * @param {Record<string, unknown>} turn 轮次对象
       * @returns {{ id: string, messages: Array<{ role: string, text: string }> }} 稳定轮次
       */
      (turn) => ({
        id: String(turn.id ?? ''),
        messages: turn.messages.map(
          /**
           * 保留角色与文本字段。
           * @param {{ role: string, text: string }} msg 消息对象
           * @returns {{ role: string, text: string }} 精简消息
           */
          (msg) => ({ role: msg.role, text: String(msg.text || '') }),
        ),
      }),
    ),
  });
  const fingerprint = crypto.createHash('sha256').update(signature).digest('hex');

  let scopeBasis = String(conversation?.projectId || conversation?.cwd || '').trim();
  const clientKind = String(conversation?.clientKind || 'desktop');
  if (scopeBasis && (clientKind === 'cli' || clientKind === 'ide')) {
    scopeBasis = `${clientKind}:${scopeBasis}`;
  }
  const scopeKey = scopeBasis
    ? crypto.createHash('sha256').update(scopeBasis).digest('hex')
    : '';

  return {
    title,
    latestTurnId,
    fingerprint,
    scopeKey,
    hasMessages: effective.length > 0,
    turnCount: effective.length,
    context,
  };
}

/**
 * 基线一致时检测新增轮次是否全为纯确认短语（最多连续跳过 2 轮；附件、遗漏轮次或规则升级均重新判断）。
 * @param {{ title?: string, cwd?: string, projectId?: string, clientKind?: string, turns?: Array<Record<string, unknown>> }} conversation 会话数据
 * @param {Record<string, unknown>} state 已有标题状态
 * @param {Record<string, unknown>} config 插件配置
 * @returns {number} 本次可跳过的纯确认轮次数，不可跳过时返回 0
 */
export function countConfirmationOnlyTurns(conversation, state, config) {
  if (Number(state?.policy_version) !== TITLE_POLICY_VERSION || !state?.last_fingerprint) {
    return 0;
  }
  const current = String(conversation?.title || '');
  if (!validateTitleCandidate({ action: 'rename', title: current, reason: '' }, current)) {
    return 0;
  }
  const turns = (Array.isArray(conversation?.turns) ? conversation.turns : []).filter(
    /**
     * 筛选含用户消息的轮次。
     * @param {Record<string, unknown>} t 轮次
     * @returns {boolean} 是否含用户消息
     */
    (t) => Array.isArray(t?.messages) && t.messages.some(
      /**
       * 检查消息是否来自用户角色。
       * @param {{ role?: string }} m 消息条目
       * @returns {boolean} 是否为用户消息
       */
      (m) => m?.role === 'user',
    ),
  );
  const lastTurnId = String(state.last_turn_id || '');
  const idx = turns.findIndex(
    /**
     * 查找上次命名基线对应的轮次索引。
     * @param {Record<string, unknown>} t 轮次
     * @returns {boolean} 是否匹配
     */
    (t) => String(t.id ?? '') === lastTurnId,
  );
  if (idx < 0) {
    return 0;
  }
  const pending = turns.slice(idx + 1);
  const prevSkips = Number(state.confirmation_skips || 0);
  if (pending.length === 0 || pending.length + prevSkips > 2) {
    return 0;
  }
  const baselineSnap = buildTitleSnapshot({ ...conversation, turns: turns.slice(0, idx + 1) }, config);
  if (baselineSnap.fingerprint !== state.last_fingerprint) {
    return 0;
  }
  for (const turn of pending) {
    if (turn.hasAttachments) {
      return 0;
    }
    const rawText = typeof turn.rawUserText === 'string'
      ? turn.rawUserText
      : String(turn.messages?.find(
        /**
         * 查找该轮次的首条用户消息。
         * @param {{ role?: string }} m 消息条目
         * @returns {boolean} 是否为用户消息
         */
        (m) => m?.role === 'user',
      )?.text || '');
    const normalized = rawText.replace(/^[\s\t\r\n.!。！]+|[\s\t\r\n.!。！]+$/g, '').toLowerCase();
    if (!CONFIRMATION_PHRASES.has(normalized)) {
      return 0;
    }
  }
  return pending.length;
}

/**
 * 读取会话的归档、子代理、项目 ID、工作区路径与已有标题元数据；
 * 具备跨端 RPC 门控、workspace_uris 解码与 SQLite 可用性显式标注（用于区分环境缺失与正常新会话）。
 * @param {string} conversationId 会话 UUID
 * @param {string} appDataDir Antigravity 数据目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量（含可选本地 RPC 凭证）
 * @param {{ sqliteAvailable?: boolean }} [options={}] 可选注入开关（便于测试模拟缺失 sqlite）
 * @returns {Promise<{ title: string, archived: boolean, isSubagent: boolean, projectId: string, workspaces: string[], rpcAvailable: boolean, sqliteOk: boolean, metaReliable: boolean }>} 会话元数据
 */
export async function readConversationMetaForTitle(conversationId, appDataDir, env = process.env, options = {}) {
  const cid = validateConversationId(conversationId);
  let title = '';
  let archived = false;
  let isSubagent = false;
  let projectId = '';
  const workspaces = [];
  let rpcAvailable = false;

  // 1. 仅在同端 RPC 时尝试官方本地 ConversationService/GetConversation
  const lsAddress = String(env?.ANTIGRAVITY_LS_ADDRESS || '').trim();
  const csrfToken = String(env?.ANTIGRAVITY_CSRF_TOKEN || '').trim();
  const sameClientRpc = !appDataDir || isRpcSameClient(appDataDir, env);
  if (lsAddress && csrfToken && sameClientRpc && typeof fetch === 'function') {
    try {
      const resp = await fetch(`http://${lsAddress}/product.v1.ConversationService/GetConversation`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Connect-Protocol-Version': '1',
          'x-antigravity-csrf-token': csrfToken,
        },
        body: JSON.stringify({ conversationId: cid }),
        signal: AbortSignal.timeout(2500),
      });
      if (resp.ok) {
        rpcAvailable = true;
        const data = await resp.json();
        const annotations = data?.annotations || {};
        const metadata = data?.metadata || {};
        if (typeof annotations.title === 'string') {
          title = annotations.title.trim();
        }
        archived = Boolean(annotations.archived);
        projectId = typeof metadata.projectId === 'string' ? metadata.projectId : '';
        isSubagent = Boolean(metadata.parentConversationId)
          || Boolean(metadata.spawnerConversationId)
          || Boolean(metadata.nonTopLevel);
      }
    } catch {
      // RPC 不可用时继续读取本地文件兜底
    }
  }

  // 2. 补充读取 pbtxt 与只读 SQLite 摘要库
  const sqliteCheck = typeof options.sqliteAvailable === 'boolean'
    ? { ok: options.sqliteAvailable }
    : checkSqliteAvailability();
  const sqliteOk = Boolean(sqliteCheck.ok);

  if (appDataDir) {
    const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
    if (fs.existsSync(pbtxtPath)) {
      try {
        const raw = fs.readFileSync(pbtxtPath, 'utf8');
        if (!title) {
          title = parsePbtxtTitle(raw);
        }
        if (isPbtxtArchived(raw)) {
          archived = true;
        }
      } catch {
        // 忽略读取异常
      }
    }

    const dbPath = path.join(appDataDir, 'conversation_summaries.db');
    if (sqliteOk && fs.existsSync(dbPath)) {
      const DatabaseSync = loadDatabaseSync();
      if (DatabaseSync) {
        let db = null;
        try {
          db = new DatabaseSync(dbPath, { readOnly: true });
          let row = null;
          try {
            row = db
              .prepare(
                'SELECT title, workspace_uris, project_id, parent_conversation_id, nesting_depth, non_top_level, spawner_conversation_id '
                + 'FROM conversation_summaries WHERE conversation_id = ? LIMIT 1',
              )
              .get(cid);
          } catch {
            // 兼容旧版缺少 non_top_level / spawner_conversation_id 列的摘要库
            row = db
              .prepare(
                'SELECT title, workspace_uris, project_id, parent_conversation_id, nesting_depth '
                + 'FROM conversation_summaries WHERE conversation_id = ? LIMIT 1',
              )
              .get(cid);
          }
          if (row) {
            if (!title && typeof row.title === 'string') {
              title = row.title.trim();
            }
            if (!projectId && typeof row.project_id === 'string') {
              projectId = row.project_id;
            }
            if (isNonTopLevelSummaryRow(row)) {
              isSubagent = true;
            }
            if (typeof row.workspace_uris === 'string' && row.workspace_uris.trim()) {
              try {
                const parsed = JSON.parse(row.workspace_uris);
                if (Array.isArray(parsed)) {
                  for (const item of parsed) {
                    const decoded = decodeFileUriToPath(String(item || ''));
                    if (decoded && !workspaces.includes(decoded)) {
                      workspaces.push(decoded);
                    }
                  }
                }
              } catch {
                // 忽略损坏 workspace_uris JSON
              }
            }
          }
        } catch {
          // 忽略只读 DB 异常
        } finally {
          try {
            db?.close();
          } catch {
            // 忽略关闭异常
          }
        }
      }
    }
  }

  // 严格区分“环境缺失 node:sqlite 且无本地 RPC”与“SQLite 可用但新会话尚未落盘 DB”
  const metaReliable = rpcAvailable || sqliteOk;
  return {
    title,
    archived,
    isSubagent,
    projectId,
    workspaces,
    rpcAvailable,
    sqliteOk,
    metaReliable,
  };
}

/**
 * 查询同项目下其他非子代理会话的已有标题集合（纯本地读取：SQLite conversation_summaries.db + 本地 title_states/），
 * 避免每次预测发起约 1 秒的 ListConversations RPC。
 * @param {string} appDataDir Antigravity 数据目录
 * @param {string} projectId 项目 ID
 * @param {string} excludeId 当前会话 UUID
 * @param {{ dataDir?: string, scopeKey?: string, env?: NodeJS.ProcessEnv, sqliteAvailable?: boolean }} [options={}] 附加查询参数
 * @returns {Promise<Set<string>>} 同项目其他会话标题集合
 */
export async function listExistingTitles(appDataDir, projectId, excludeId, options = {}) {
  const titles = new Set();

  // 1. SQLite conversation_summaries.db（本地毫秒级只读）
  const sqliteOk = typeof options.sqliteAvailable === 'boolean'
    ? options.sqliteAvailable
    : checkSqliteAvailability().ok;
  if (appDataDir && sqliteOk) {
    const dbPath = path.join(appDataDir, 'conversation_summaries.db');
    const DatabaseSync = loadDatabaseSync();
    if (DatabaseSync && fs.existsSync(dbPath)) {
      let db = null;
      try {
        db = new DatabaseSync(dbPath, { readOnly: true });
        let rows = [];
        try {
          rows = projectId
            ? db
              .prepare(
                "SELECT conversation_id, title FROM conversation_summaries "
                + "WHERE project_id = ? AND nesting_depth = 0 AND COALESCE(non_top_level, 0) = 0 AND title != '' LIMIT 200",
              )
              .all(projectId)
            : db
              .prepare(
                "SELECT conversation_id, title FROM conversation_summaries "
                + "WHERE nesting_depth = 0 AND COALESCE(non_top_level, 0) = 0 AND title != '' ORDER BY last_modified_time DESC LIMIT 200",
              )
              .all();
        } catch {
          // 兼容旧版不含 non_top_level 列的摘要库
          rows = projectId
            ? db
              .prepare(
                "SELECT conversation_id, title FROM conversation_summaries "
                + "WHERE project_id = ? AND nesting_depth = 0 AND title != '' LIMIT 200",
              )
              .all(projectId)
            : db
              .prepare(
                "SELECT conversation_id, title FROM conversation_summaries "
                + "WHERE nesting_depth = 0 AND title != '' ORDER BY last_modified_time DESC LIMIT 200",
              )
              .all();
        }
        for (const row of rows) {
          if (row.conversation_id !== excludeId && typeof row.title === 'string' && row.title.trim()) {
            titles.add(row.title.trim());
          }
        }
      } catch {
        // 忽略只读 DB 异常
      } finally {
        try {
          db?.close();
        } catch {
          // 忽略关闭异常
        }
      }
    }
  }

  // 3. 本地 title_states/*.json 分仓查重
  if (options.dataDir) {
    const statesDir = path.join(options.dataDir, 'title_states');
    if (fs.existsSync(statesDir)) {
      try {
        for (const entry of fs.readdirSync(statesDir)) {
          if (!entry.endsWith('.json')) {
            continue;
          }
          const stem = entry.slice(0, -'.json'.length);
          if (stem === excludeId) {
            continue;
          }
          try {
            const st = readJsonObjectSync(path.join(statesDir, entry), {});
            if (options.scopeKey && st.scope_key && st.scope_key !== options.scopeKey) {
              continue;
            }
            if (typeof st.last_seen_title === 'string' && st.last_seen_title.trim()) {
              titles.add(st.last_seen_title.trim());
            }
          } catch {
            // 跳过损坏状态文件
          }
        }
      } catch {
        // 忽略目录读取异常
      }
    }
  }

  return titles;
}

/**
 * 判断本轮调用是否允许更新该会话标题（完整沿用手动改名保护、锁定与同轮防重规则）。
 * @param {{ conversationId: string, titleDataDir: string, meta: { title: string, archived: boolean, isSubagent: boolean, metaReliable?: boolean }, latestTurnId?: string | null, fromHook?: boolean, applyLockOnExternalRename?: boolean }} params 检查参数
 * @returns {{ eligible: boolean, reason?: string, state: Record<string, unknown> }} 判定结果
 */
export function evaluateTitleEligibility(params) {
  const cid = validateConversationId(params.conversationId);
  const state = readTitleThreadState(params.titleDataDir, cid);
  const currentTitle = String(params.meta?.title || '');

  if (params.meta?.metaReliable === false) {
    return { eligible: false, reason: 'sqlite_unavailable', state };
  }
  if (params.meta?.isSubagent) {
    return { eligible: false, reason: 'subagent_skipped', state };
  }
  if (params.meta?.archived) {
    return { eligible: false, reason: 'archived', state };
  }

  // 若上次写入的 pending_title 已被宿主应用，先补全基线
  if (state.pending_title && state.pending_title === currentTitle && currentTitle) {
    state.last_seen_title = currentTitle;
    state.last_generated_title = currentTitle;
    delete state.pending_title;
    try {
      atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), state);
    } catch {
      // 忽略落盘异常
    }
  }

  const established = Boolean(state.last_fingerprint || state.last_generated_title);
  if (state.locked && state.lock_reason === '检测到外部改名' && !established) {
    const recovered = {
      ...state,
      locked: false,
      lock_reason: '首次标题尚未建立稳定基线',
      updated_at: Math.floor(Date.now() / 1000),
    };
    try {
      atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), recovered);
      auditTitleEvent(params.titleDataDir, cid, { status: 'initial_baseline_recovered' });
    } catch {
      // 忽略落盘异常
    }
    return { eligible: true, state: recovered };
  }

  if (state.locked) {
    return { eligible: false, reason: 'locked', state };
  }

  if (established && typeof state.last_seen_title === 'string' && state.last_seen_title !== currentTitle) {
    // 检测到用户外部手动改名，自动加锁保护不再覆盖
    if (params.applyLockOnExternalRename !== false) {
      const lockedState = {
        ...state,
        locked: true,
        lock_reason: '检测到外部改名',
        last_seen_title: currentTitle,
        updated_at: Math.floor(Date.now() / 1000),
      };
      try {
        atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), lockedState);
      } catch {
        // 忽略落盘异常
      }
      return { eligible: false, reason: 'manual_title', state: lockedState };
    }
    return { eligible: false, reason: 'manual_title', state };
  }

  // 与原 agy-title 对齐：同一用户轮次若已有合规标题，避免并发或重复触发 Stop 时再次改名
  const latestTurnId = params.latestTurnId !== undefined && params.latestTurnId !== null
    ? String(params.latestTurnId)
    : '';
  if (
    params.fromHook
    && latestTurnId
    && Number(state.policy_version) === TITLE_POLICY_VERSION
    && String(state.last_turn_id || '') === latestTurnId
    && currentTitle
    && validateTitleCandidate({ action: 'rename', title: currentTitle, reason: '' }, currentTitle)
  ) {
    return { eligible: false, reason: 'same_user_turn', state };
  }

  return { eligible: true, state };
}

/**
 * 将新标题写回 Antigravity（同端优先官方 ConversationService 热更新，不可用时按配置决定是否原子回退写 pbtxt）。
 * @param {string} conversationId 会话 UUID
 * @param {string} newTitle 已校验的新标题
 * @param {string} appDataDir Antigravity 数据目录
 * @param {{ env?: NodeJS.ProcessEnv, allowPbtxtFallback?: boolean }} [options={}] 写回选项
 * @returns {Promise<'conversation_service' | 'pbtxt_fallback'>} 实际生效的写入通道
 */
export async function writeConversationTitle(conversationId, newTitle, appDataDir, options = {}) {
  const cid = validateConversationId(conversationId);
  const env = options.env || process.env;
  const lsAddress = String(env?.ANTIGRAVITY_LS_ADDRESS || '').trim();
  const csrfToken = String(env?.ANTIGRAVITY_CSRF_TOKEN || '').trim();
  const sameClientRpc = !appDataDir || isRpcSameClient(appDataDir, env);

  if (lsAddress && csrfToken && sameClientRpc && typeof fetch === 'function') {
    try {
      const resp = await fetch(`http://${lsAddress}/product.v1.ConversationService/UpdateConversation`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Connect-Protocol-Version': '1',
          'x-antigravity-csrf-token': csrfToken,
        },
        body: JSON.stringify({
          conversationId: cid,
          annotations: { title: newTitle },
        }),
        signal: AbortSignal.timeout(4000),
      });
      if (resp.ok) {
        const updated = await resp.json();
        if (updated?.annotations?.title === newTitle) {
          return 'conversation_service';
        }
      }
    } catch {
      // RPC 失败则降级 pbtxt
    }
  }

  if (options.allowPbtxtFallback === false) {
    throw new Error('ConversationService 不可用且已禁用 pbtxt 回退');
  }

  const pbtxtPath = path.join(appDataDir, 'annotations', `${cid}.pbtxt`);
  fs.mkdirSync(path.dirname(pbtxtPath), { recursive: true });
  const existing = fs.existsSync(pbtxtPath) ? fs.readFileSync(pbtxtPath, 'utf8') : '';
  const updatedText = replacePbtxtTitle(existing, newTitle);
  const tmpPath = path.join(path.dirname(pbtxtPath), `.next-prompt-title.${process.pid}.${Date.now()}.tmp`);
  try {
    fs.writeFileSync(tmpPath, updatedText, 'utf8');
    fs.renameSync(tmpPath, pbtxtPath);
  } finally {
    if (fs.existsSync(tmpPath)) {
      try {
        fs.unlinkSync(tmpPath);
      } catch {
        // 忽略清理异常
      }
    }
  }
  return 'pbtxt_fallback';
}

/**
 * 校验并应用联合预测返回的标题结果，同步维护分仓 title_states/<cid>.json 与审计日志；
 * 遇到同项目重名且提供 retryTitleFn 时支持二次轻量避让重试。
 * @param {{ conversationId: string, rawTitleCandidate: unknown, currentTitle: string, projectHint: string, projectId: string, scopeKey?: string, titleFingerprint?: string, latestTurnId: string | null, fromHook?: boolean, appDataDir: string, titleDataDir: string, allowPbtxtFallback?: boolean, env?: NodeJS.ProcessEnv, retryTitleFn?: (conflicts: string[]) => Promise<unknown> }} params 应用参数
 * @returns {Promise<{ status: string, title: string, writeBackend?: string }>} 标题应用结果
 */
export async function applyCombinedTitleResult(params) {
  const cid = validateConversationId(params.conversationId);
  /**
   * 去除与项目名重复的前缀并执行严格标题格式校验。
   * @param {unknown} raw 原始标题候选对象
   * @returns {{ action: 'keep' | 'rename', title: string, reason: string } | null} 规范化候选或 null
   */
  const normalizeAndValidate = (raw) => {
    const normalizedRaw = (raw && typeof raw === 'object')
      ? normalizeTitleProjectPrefix(raw, params.projectHint)
      : raw;
    return validateTitleCandidate(normalizedRaw, params.currentTitle);
  };

  let validated = normalizeAndValidate(params.rawTitleCandidate);
  if (!validated) {
    return { status: 'invalid_title_skipped', title: params.currentTitle };
  }

  const state = readTitleThreadState(params.titleDataDir, cid);
  if (state.locked) {
    const latestTitle = typeof state.last_seen_title === 'string' && state.last_seen_title
      ? state.last_seen_title
      : params.currentTitle;
    return { status: 'locked', title: latestTitle };
  }

  // 写入前防竞态复核：若模型运行期间标题已被用户或外部更新，放弃覆写
  const established = Boolean(state.last_fingerprint || state.last_generated_title);
  if (established && typeof state.last_seen_title === 'string' && state.last_seen_title !== params.currentTitle) {
    return { status: 'stale_title_skipped', title: state.last_seen_title || params.currentTitle };
  }
  const latestTurnId = params.latestTurnId !== undefined && params.latestTurnId !== null
    ? String(params.latestTurnId)
    : '';
  if (
    params.fromHook
    && latestTurnId
    && Number(state.policy_version) === TITLE_POLICY_VERSION
    && String(state.last_turn_id || '') === latestTurnId
    && typeof state.last_seen_title === 'string'
    && state.last_seen_title
    && validateTitleCandidate({ action: 'rename', title: state.last_seen_title, reason: '' }, state.last_seen_title)
  ) {
    return { status: 'same_user_turn_skipped', title: state.last_seen_title };
  }

  const nowSec = Math.floor(Date.now() / 1000);
  if (validated.action === 'keep' || validated.title === params.currentTitle) {
    const nextState = {
      ...state,
      last_seen_title: params.currentTitle,
      last_turn_id: latestTurnId || state.last_turn_id || '',
      scope_key: params.scopeKey || state.scope_key || '',
      last_fingerprint: params.titleFingerprint || state.last_fingerprint || '',
      updated_at: nowSec,
      policy_version: TITLE_POLICY_VERSION,
    };
    try {
      atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), nextState);
    } catch {
      // 忽略状态写入失败
    }
    return { status: 'kept', title: params.currentTitle };
  }

  // 同项目三源重名避让；若提供 retryTitleFn 允许二次轻量重试，否则保守保留原标题
  const existingTitles = await listExistingTitles(params.appDataDir, params.projectId, cid, {
    dataDir: params.titleDataDir,
    scopeKey: params.scopeKey,
    env: params.env,
  });
  if (existingTitles.has(validated.title)) {
    if (typeof params.retryTitleFn === 'function') {
      try {
        const retriedRaw = await params.retryTitleFn([validated.title]);
        const retried = normalizeAndValidate(retriedRaw);
        if (!retried || retried.action === 'keep' || retried.title === params.currentTitle) {
          return { status: 'kept', title: params.currentTitle };
        }
        if (existingTitles.has(retried.title)) {
          return { status: 'ambiguous_title', title: params.currentTitle };
        }
        validated = retried;
      } catch {
        return { status: 'ambiguous_title', title: params.currentTitle };
      }
    } else {
      return { status: 'ambiguous_title', title: params.currentTitle };
    }
  }

  // 在重名查询与重试全部异步步骤完成后、即将写回标题前最后一次复核配置开关
  if (typeof params.shouldAbortBeforeWrite === 'function') {
    const abortReason = params.shouldAbortBeforeWrite();
    if (abortReason) {
      return { status: abortReason, title: params.currentTitle };
    }
  }

  // 写入 pending_title 后落盘，并通过读回核验保证一致性
  const pendingState = {
    ...state,
    pending_title: validated.title,
    last_seen_title: params.currentTitle,
    last_turn_id: latestTurnId || state.last_turn_id || '',
    scope_key: params.scopeKey || state.scope_key || '',
    updated_at: nowSec,
    policy_version: TITLE_POLICY_VERSION,
  };
  try {
    atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), pendingState);
  } catch {
    // 忽略预写入状态异常
  }

  const writeBackend = await writeConversationTitle(cid, validated.title, params.appDataDir, {
    env: params.env,
    allowPbtxtFallback: params.allowPbtxtFallback !== false,
  });

  const nextState = {
    ...pendingState,
    last_seen_title: validated.title,
    last_generated_title: validated.title,
    last_fingerprint: params.titleFingerprint || state.last_fingerprint || '',
    confirmation_skips: 0,
    updated_at: Math.floor(Date.now() / 1000),
  };
  delete nextState.pending_title;
  try {
    atomicWriteJsonSync(titleThreadStatePath(params.titleDataDir, cid), nextState);
  } catch {
    // 忽略状态写入失败
  }

  auditTitleEvent(params.titleDataDir, cid, {
    status: 'renamed',
    title: validated.title,
    previous_title: params.currentTitle,
    write_backend: writeBackend,
    source: 'combined',
  });

  return { status: 'renamed', title: validated.title, writeBackend };
}

/**
 * 异步休眠辅助函数。
 * @param {number} ms 毫秒数
 * @returns {Promise<void>} 休眠结束
 */
function delayMs(ms) {
  return new Promise(
    /**
     * 启动定时器并在到期后兑现 Promise。
     * @param {() => void} resolve Promise 兑现回调
     */
    (resolve) => setTimeout(resolve, Math.max(0, ms)),
  );
}

/**
 * 执行完整的纯标题命名流程（供 title_only 后台 Hook 与 CLI 手动 rename / 预览共用），
 * 完整对标原 agy-title 的防护、纯确认/纯问候跳过、旧格式迁移、三源重名重试、写入前复核与读回校验。
 * @param {{ conversationId: string, dataDir: string, appDataDir: string, config: Record<string, unknown>, generateTitle: (context: Record<string, unknown>) => Promise<{ titleCandidate: Record<string, unknown>, usage?: Record<string, unknown>, modelUsed?: string }>, apply?: boolean, fromHook?: boolean, transcriptPath?: string, cwd?: string, env?: NodeJS.ProcessEnv, initialTitleWaitMs?: number, sqliteAvailable?: boolean }} params 执行参数
 * @returns {Promise<Record<string, unknown>>} 结构化命名结果
 */
export async function processTitleOnlyConversation(params) {
  const cid = validateConversationId(params.conversationId);
  const dataDir = params.dataDir;
  const configDataDir = params.configDataDir || dataDir;
  const appDataDir = params.appDataDir;
  const env = params.env || process.env;
  const config = params.config || loadConfig(configDataDir, { env });
  const apply = Boolean(params.apply);
  const fromHook = Boolean(params.fromHook);
  const clientKind = (params.client === 'cli' || params.client === 'ide' || params.client === 'desktop')
    ? params.client
    : detectClientKind(appDataDir);

  if (fromHook && !isClientEnabled(clientKind, config)) {
    return { status: 'client_disabled', conversation_id: cid };
  }
  if (fromHook && !config.titleEnabled) {
    return { status: 'disabled', conversation_id: cid };
  }
  if (fromHook && clientKind === 'cli' && !config.titleEnableCli) {
    return { status: 'cli_disabled', conversation_id: cid };
  }

  let meta = await readConversationMetaForTitle(cid, appDataDir, env, {
    sqliteAvailable: params.sqliteAvailable,
  });
  if (!meta.metaReliable) {
    const out = { status: 'sqlite_unavailable', conversation_id: cid, title: meta.title };
    if (apply) {
      auditTitleEvent(dataDir, cid, { ...out, client: clientKind });
    }
    return out;
  }
  if (meta.isSubagent) {
    return { status: 'subagent_skipped', conversation_id: cid };
  }
  if (meta.archived) {
    return { status: 'archived', conversation_id: cid };
  }

  const transcriptPath = resolveTranscriptPath(cid, appDataDir, params.transcriptPath || '');
  let turns = readTranscriptTurns(transcriptPath);

  // 首轮无标题时短暂等待，避免与桌面端原生初始标题生成互覆
  const waitInitialMs = typeof params.initialTitleWaitMs === 'number' ? params.initialTitleWaitMs : 1500;
  if (fromHook && !meta.title && turns.length <= 1 && waitInitialMs > 0) {
    await delayMs(waitInitialMs);
    meta = await readConversationMetaForTitle(cid, appDataDir, env, {
      sqliteAvailable: params.sqliteAvailable,
    });
    turns = readTranscriptTurns(transcriptPath);
  }

  const effectiveCwd = (typeof params.cwd === 'string' && params.cwd.trim())
    ? params.cwd.trim()
    : (meta.workspaces[0] || '');

  const convObj = {
    title: meta.title,
    cwd: effectiveCwd,
    projectId: meta.projectId,
    clientKind,
    turns,
  };
  const before = buildTitleSnapshot(convObj, config);
  if (!before.hasMessages) {
    return { status: 'empty', conversation_id: cid };
  }

  const eligibility = evaluateTitleEligibility({
    conversationId: cid,
    titleDataDir: dataDir,
    meta,
    latestTurnId: before.latestTurnId,
    fromHook,
    applyLockOnExternalRename: apply,
  });
  if (!eligibility.eligible) {
    const out = { status: eligibility.reason || 'skipped', conversation_id: cid, title: before.title };
    if (apply && eligibility.reason === 'manual_title') {
      auditTitleEvent(dataDir, cid, { ...out, client: clientKind });
    }
    return out;
  }

  const state = eligibility.state;
  if (state.last_fingerprint === before.fingerprint && before.title) {
    return { status: 'unchanged', conversation_id: cid, title: before.title };
  }

  const confirmationSkips = countConfirmationOnlyTurns(convObj, state, config);
  let candidate;
  let usage = {};
  let skipReason = '';

  if (confirmationSkips > 0) {
    candidate = { action: 'keep', title: before.title, reason: '新增内容仅为确认，保留稳定标题' };
    skipReason = 'confirmation_only';
  } else if (isGreetingOnlyContext(before.context) && !needsFormatMigration(before.title)) {
    candidate = { action: 'keep', title: before.title, reason: '仅含问候，暂无实质命名依据' };
    skipReason = 'greeting_only';
  } else {
    const existingForPrompt = await listExistingTitles(appDataDir, meta.projectId, cid, {
      dataDir,
      scopeKey: before.scopeKey,
      env,
      sqliteAvailable: params.sqliteAvailable,
    });
    const firstContext = {
      ...before.context,
      ...(existingForPrompt.size > 0 ? { conflicting_titles: Array.from(existingForPrompt).slice(0, 50) } : {}),
    };
    const firstCall = await params.generateTitle(firstContext);
    if (firstCall?.abortedStatus) {
      return { status: firstCall.abortedStatus, conversation_id: cid };
    }
    usage = { ...(firstCall?.usage || {}) };
    const normalizedFirst = normalizeTitleProjectPrefix(firstCall?.titleCandidate, before.context.project_hint);
    candidate = validateTitleCandidate(normalizedFirst, before.title);
    if (!candidate) {
      throw new Error('独立命名模型返回的标题候选不符合规范');
    }

    // 若旧标题不合规（无｜或使用旧图标）但模型误判 keep，带提示重试一次格式迁移
    if (candidate.action === 'keep' && needsFormatMigration(before.title)) {
      const retryCall = await params.generateTitle({
        ...firstContext,
        naming_feedback: '当前标题不符合「类别 emoji + 空格 + 对象｜目标」规范；如主线明确，请完成格式迁移返回 rename，不要借迁移缩成局部步骤。',
      });
      if (retryCall?.abortedStatus) {
        return { status: retryCall.abortedStatus, conversation_id: cid };
      }
      if (retryCall?.usage) {
        for (const [k, v] of Object.entries(retryCall.usage)) {
          if (typeof v === 'number') {
            usage[k] = Number(usage[k] || 0) + v;
          }
        }
      }
      const normalizedRetry = normalizeTitleProjectPrefix(retryCall?.titleCandidate, before.context.project_hint);
      const validatedRetry = validateTitleCandidate(normalizedRetry, before.title);
      if (validatedRetry) {
        candidate = validatedRetry;
      }
    }

    // 三源重名冲突检测与带冲突列表二次重试避让
    if (candidate.action === 'rename') {
      const existingTitles = await listExistingTitles(appDataDir, meta.projectId, cid, {
        dataDir,
        scopeKey: before.scopeKey,
        env,
        sqliteAvailable: params.sqliteAvailable,
      });
      if (existingTitles.has(candidate.title)) {
        const conflictRetry = await params.generateTitle({
          ...before.context,
          conflicting_titles: Array.from(existingTitles).slice(0, 50),
          naming_feedback: '候选与已有会话重名。请用对话里真实的项目、模块或内容主题区分；无法区分就 keep，不编造编号。',
        });
        if (conflictRetry?.abortedStatus) {
          return { status: conflictRetry.abortedStatus, conversation_id: cid };
        }
        if (conflictRetry?.usage) {
          for (const [k, v] of Object.entries(conflictRetry.usage)) {
            if (typeof v === 'number') {
              usage[k] = Number(usage[k] || 0) + v;
            }
          }
        }
        const normalizedConflict = normalizeTitleProjectPrefix(conflictRetry?.titleCandidate, before.context.project_hint);
        const validatedConflict = validateTitleCandidate(normalizedConflict, before.title);
        if (!validatedConflict) {
          throw new Error('重名避让重试返回的标题候选不符合规范');
        }
        candidate = validatedConflict;
        if (candidate.action === 'rename' && existingTitles.has(candidate.title)) {
          const ambiguousOut = {
            status: 'ambiguous_title',
            conversation_id: cid,
            title: before.title,
            usage,
          };
          if (apply) {
            auditTitleEvent(dataDir, cid, { ...ambiguousOut, client: clientKind });
          }
          return ambiguousOut;
        }
      }
    }
  }

  const result = {
    status: 'preview',
    conversation_id: cid,
    action: candidate.action,
    title: candidate.title,
    reason: candidate.reason,
    previous_title: before.title,
    client: clientKind,
    usage,
    ...(skipReason ? { skip_reason: skipReason } : {}),
  };

  if (!apply) {
    return result;
  }

  // 写入前再次复核主配置目录中的开关、锁定、归档与对话/标题是否已变化，防竞态覆写及 AGY_TITLE_DATA 分仓误判
  const latestCfg = loadConfig(configDataDir, { env });
  if (fromHook && !isClientEnabled(clientKind, latestCfg)) {
    return { status: 'client_disabled', conversation_id: cid };
  }
  if (fromHook && !latestCfg.titleEnabled) {
    return { status: 'disabled', conversation_id: cid };
  }
  if (fromHook && clientKind === 'cli' && !latestCfg.titleEnableCli) {
    return { status: 'cli_disabled', conversation_id: cid };
  }
  if (readTitleThreadState(dataDir, cid).locked) {
    return { status: 'locked', conversation_id: cid, title: before.title };
  }
  const afterMeta = await readConversationMetaForTitle(cid, appDataDir, env, {
    sqliteAvailable: params.sqliteAvailable,
  });
  if (afterMeta.archived) {
    return { status: 'archived', conversation_id: cid };
  }
  const afterTurns = readTranscriptTurns(transcriptPath);
  const afterSnap = buildTitleSnapshot(
    {
      title: afterMeta.title,
      cwd: effectiveCwd,
      projectId: afterMeta.projectId,
      clientKind,
      turns: afterTurns,
    },
    latestCfg,
  );
  if (afterSnap.title !== before.title || afterSnap.fingerprint !== before.fingerprint) {
    const staleOut = { status: 'stale_result', conversation_id: cid, title: afterSnap.title };
    auditTitleEvent(dataDir, cid, { ...staleOut, client: clientKind });
    return staleOut;
  }

  // afterMeta RPC 异步等待结束后、即将实际写回标题前，再重读一次主配置防止等待期间关闭客户端或命名开关
  const preWriteCfg = loadConfig(configDataDir, { env });
  if (fromHook && !isClientEnabled(clientKind, preWriteCfg)) {
    return { status: 'client_disabled', conversation_id: cid };
  }
  if (fromHook && !preWriteCfg.titleEnabled) {
    return { status: 'disabled', conversation_id: cid };
  }
  if (fromHook && clientKind === 'cli' && !preWriteCfg.titleEnableCli) {
    return { status: 'cli_disabled', conversation_id: cid };
  }

  const nextState = {
    ...state,
    last_seen_title: before.title,
    last_turn_id: before.latestTurnId || state.last_turn_id || '',
    scope_key: before.scopeKey || state.scope_key || '',
    updated_at: Math.floor(Date.now() / 1000),
    policy_version: TITLE_POLICY_VERSION,
    confirmation_skips: confirmationSkips > 0 ? Number(state.confirmation_skips || 0) + confirmationSkips : 0,
  };

  if (candidate.action === 'rename' && candidate.title !== before.title) {
    nextState.pending_title = candidate.title;
    atomicWriteJsonSync(titleThreadStatePath(dataDir, cid), nextState);

    const writeBackend = await writeConversationTitle(cid, candidate.title, appDataDir, {
      env,
      allowPbtxtFallback: preWriteCfg.titleAllowPbtxtFallback !== false,
    });

    const verifiedMeta = await readConversationMetaForTitle(cid, appDataDir, env, {
      sqliteAvailable: params.sqliteAvailable,
    });
    if (verifiedMeta.title !== candidate.title) {
      throw new Error('标题写入后读回核验不一致');
    }
    nextState.last_seen_title = candidate.title;
    nextState.last_generated_title = candidate.title;
    delete nextState.pending_title;
    result.status = 'renamed';
    result.write_backend = writeBackend;
  } else {
    result.status = 'kept';
  }

  nextState.last_fingerprint = before.fingerprint;
  atomicWriteJsonSync(titleThreadStatePath(dataDir, cid), nextState);
  auditTitleEvent(dataDir, cid, {
    status: result.status,
    title: result.title,
    previous_title: before.title,
    write_backend: result.write_backend || '',
    client: clientKind,
    source: fromHook ? 'title_only_hook' : 'manual_cli',
  });

  return result;
}

/**
 * 在会话互斥锁保护下锁定或解锁指定会话的标题，避免与后台 worker 并发写回竞态覆写。
 * 锁定或解锁时会同步刷新 last_seen_title，并清除 last_fingerprint 与 pending_title。
 * @param {string} dataDir 插件数据目录
 * @param {string} conversationId 会话 UUID
 * @param {boolean} locked true 表示锁定，false 表示解锁
 * @param {{ appDataDir: string, env?: NodeJS.ProcessEnv, reason?: string, waitMs?: number }} options 选项
 * @returns {Promise<{ status: 'locked' | 'unlocked', conversation_id: string, title: string }>} 执行结果
 */
export async function setTitleLockState(dataDir, conversationId, locked, options) {
  const cid = validateConversationId(conversationId);
  const lockDir = options?.lockDataDir || dataDir;
  const config = loadConfig(lockDir);
  const staleMs = computeDynamicLockStaleMs(config);
  const waitMs = typeof options?.waitMs === 'number' ? options.waitMs : 10_000;

  const lockRes = await withConversationLock(
    lockDir,
    cid,
    /**
     * 在会话锁内读取当前标题并原子更新锁定状态。
     * @returns {Promise<{ status: 'locked' | 'unlocked', conversation_id: string, title: string }>} 更新结果
     */
    async () => {
      const meta = await readConversationMetaForTitle(cid, options.appDataDir, options.env || process.env);
      const currentTitle = meta.title || '';
      const prev = readTitleThreadState(dataDir, cid);
      const next = {
        ...prev,
        locked: Boolean(locked),
        lock_reason: options?.reason || '用户设置',
        last_seen_title: currentTitle,
        updated_at: Math.floor(Date.now() / 1000),
      };
      delete next.last_fingerprint;
      delete next.pending_title;
      atomicWriteJsonSync(titleThreadStatePath(dataDir, cid), next);
      auditTitleEvent(dataDir, cid, {
        status: locked ? 'locked' : 'unlocked',
        title: currentTitle,
        reason: next.lock_reason,
      });
      return {
        status: locked ? 'locked' : 'unlocked',
        conversation_id: cid,
        title: currentTitle,
      };
    },
    { waitMs, staleMs },
  );

  if (!lockRes.acquired) {
    throw new Error('该会话正在处理标题或建议，请稍后再试');
  }
  return lockRes.value;
}
