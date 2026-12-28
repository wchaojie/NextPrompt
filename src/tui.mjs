/**
 * 纯终端伴生 TUI 模块（零外部依赖，兼容常驻分屏与 tmux display-popup 浮窗模式）：
 * - 监听插件数据目录变化，实时渲染当前或指定 tmux pane 对应会话的下一步提示词；
 * - 支持 1/2/3 与 Enter 填入、s/!/@/# 填入并发送、c 复制、←/→ 翻看历史、r 重算、p 暂停、e 一键开启 CLI 支持；
 * - 自适应窄终端与紧凑分屏高度，内置全角中文显示宽度裁剪避免折行错位。
 */
import fs from 'node:fs';
import path from 'node:path';
import { loadConfig, saveConfigPatch } from './config.mjs';
import {
  MAX_RECENT_CONVERSATIONS,
  pruneIndex,
  readIndex,
  readThreadState,
  resolveTargetConversationId,
  saveThreadState,
  validateConversationId,
} from './storage.mjs';
import { detectClientKind, resolveConversationAppDataDir, resolveTranscriptPath } from './transcript.mjs';
import {
  copyToClipboard,
  injectOrFallbackCopy,
  isValidTmuxPane,
  parseTmuxSocket,
} from './tmux.mjs';
import {
  ALLOWED_LANGUAGES,
  createTranslator,
  formatLanguageLabel,
  resolveLocale,
  t,
  translateSkipReason,
} from './i18n.mjs';

/** ANSI 终端控制常量 */
const ANSI = Object.freeze({
  reset: '\x1b[0m',
  bold: '\x1b[1m',
  dim: '\x1b[2m',
  cyan: '\x1b[36m',
  green: '\x1b[32m',
  yellow: '\x1b[33m',
  red: '\x1b[31m',
  gray: '\x1b[90m',
  bgSelected: '\x1b[48;5;237m',
  altScreenOn: '\x1b[?1049h',
  altScreenOff: '\x1b[?1049l',
  cursorHide: '\x1b[?25l',
  cursorShow: '\x1b[?25h',
  clearHome: '\x1b[2J\x1b[H',
});

/** 剥离 ANSI 控制序列的正则 */
const ANSI_ESCAPE_PATTERN = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;

/**
 * 去除字符串中的 ANSI 控制序列，便于准确计算终端显示宽度。
 * @param {string} text 含 ANSI 序列的文本
 * @returns {string} 纯文本内容
 */
export function stripAnsi(text) {
  return String(text || '').replace(ANSI_ESCAPE_PATTERN, '');
}

/**
 * 估算单个 Unicode 码点在终端中的显示列宽（0 / 1 / 2）。
 * @param {number} cp Unicode 码点
 * @returns {number} 终端列宽
 */
function codePointWidth(cp) {
  if (cp <= 0x1F || (cp >= 0x7F && cp <= 0x9F)) {
    return 0;
  }
  // 常见组合音标与零宽连接符
  if (
    (cp >= 0x0300 && cp <= 0x036F)
    || (cp >= 0xFE00 && cp <= 0xFE0F)
    || cp === 0x200D
  ) {
    return 0;
  }
  // CJK、全角符号、假名、谚文及常见 Emoji 区块按双列宽度计算
  if (
    (cp >= 0x1100 && cp <= 0x115F)
    || (cp >= 0x2329 && cp <= 0x232A)
    || (cp >= 0x2E80 && cp <= 0x303E)
    || (cp >= 0x3040 && cp <= 0xA4CF)
    || (cp >= 0xAC00 && cp <= 0xD7A3)
    || (cp >= 0xF900 && cp <= 0xFAFF)
    || (cp >= 0xFE10 && cp <= 0xFE6F)
    || (cp >= 0xFF01 && cp <= 0xFF60)
    || (cp >= 0xFFE0 && cp <= 0xFFE6)
    || (cp >= 0x1F300 && cp <= 0x1FAFF)
    || (cp >= 0x20000 && cp <= 0x3FFFD)
  ) {
    return 2;
  }
  return 1;
}

/**
 * 计算纯文本在终端中的显示列宽（兼容中文双宽字符）。
 * @param {string} text 待测量文本
 * @returns {number} 显示列宽
 */
export function displayWidth(text) {
  const plain = stripAnsi(text);
  let width = 0;
  for (const ch of plain) {
    width += codePointWidth(ch.codePointAt(0) || 0);
  }
  return width;
}

/**
 * 按终端显示列宽安全裁剪单行文本，超出时补省略号，防止折行破坏 TUI 布局。
 * @param {string} text 原始文本
 * @param {number} maxCols 最大允许列宽
 * @returns {string} 裁剪后的单行文本
 */
export function truncateByWidth(text, maxCols) {
  const limit = Math.max(1, Math.floor(Number(maxCols) || 1));
  const singleLine = String(text || '').replace(/[\r\n\t]+/g, ' ').trim();
  if (displayWidth(singleLine) <= limit) {
    return singleLine;
  }
  if (limit <= 1) {
    return '…';
  }
  let out = '';
  let used = 0;
  for (const ch of singleLine) {
    const w = codePointWidth(ch.codePointAt(0) || 0);
    if (used + w > limit - 1) {
      break;
    }
    out += ch;
    used += w;
  }
  return `${out}…`;
}

/**
 * 在纯文本右侧补足空格使其达到目标列宽，便于高亮选中行铺满整行。
 * @param {string} text 原始文本
 * @param {number} width 目标列宽
 * @returns {string} 补齐空格后的文本
 */
function padRightWidth(text, width) {
  const used = displayWidth(text);
  if (used >= width) {
    return text;
  }
  return `${text}${' '.repeat(width - used)}`;
}

/**
 * 将原始终端字节流解析为语义化的 TUI 按键事件。
 * @param {string | Buffer} chunk stdin 收到的原始按键数据
 * @returns {{ type: string, index?: number }} 解析后的按键动作
 */
export function parseTuiKey(chunk) {
  const raw = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk || '');
  if (!raw) {
    return { type: 'noop' };
  }
  if (raw === '\x03') {
    return { type: 'quit' };
  }
  if (raw === '\x1b') {
    return { type: 'escape' };
  }
  if (raw === '\x1b[A' || raw === '\x1bOA' || raw === 'k') {
    return { type: 'up' };
  }
  if (raw === '\x1b[B' || raw === '\x1bOB' || raw === 'j') {
    return { type: 'down' };
  }
  if (raw === '\x1b[D' || raw === '\x1bOD' || raw === '[') {
    return { type: 'prev_conv' };
  }
  if (raw === '\x1b[C' || raw === '\x1bOC' || raw === ']') {
    return { type: 'next_conv' };
  }
  if (raw === '\r' || raw === '\n') {
    return { type: 'inject_selected' };
  }
  if (raw === '1' || raw === '2' || raw === '3') {
    return { type: 'inject_index', index: Number(raw) - 1 };
  }
  if (raw === '!') {
    return { type: 'send_index', index: 0 };
  }
  if (raw === '@') {
    return { type: 'send_index', index: 1 };
  }
  if (raw === '#') {
    return { type: 'send_index', index: 2 };
  }
  if (raw === 's' || raw === 'S') {
    return { type: 'send_selected' };
  }
  if (raw === 'c' || raw === 'C') {
    return { type: 'copy_selected' };
  }
  if (raw === 'r' || raw === 'R') {
    return { type: 'regenerate' };
  }
  if (raw === 'p' || raw === 'P') {
    return { type: 'toggle_pause' };
  }
  if (raw === 'l' || raw === 'L') {
    return { type: 'cycle_language' };
  }
  if (raw === 'q' || raw === 'Q') {
    return { type: 'quit' };
  }
  return { type: 'noop' };
}

/**
 * 构建供 TUI 展示的会话快照：加载配置、历史列表、当前选中会话及目标 tmux pane。
 * @param {string} dataDir 插件数据目录
 * @param {{ conversationId?: string, pinnedConversationId?: string | null, targetPane?: string, preferCli?: boolean }} [options={}] 加载选项
 * @returns {{ config: Record<string, unknown>, conversations: Array<Record<string, unknown>>, activeIndex: number, activeThread: Record<string, unknown> | null, matchedBy: string, effectivePane: string }} TUI 快照
 */
export function loadTuiSnapshot(dataDir, options = {}) {
  const config = loadConfig(dataDir);
  const index = pruneIndex(readIndex(dataDir), MAX_RECENT_CONVERSATIONS);
  const allRecent = Object.values(index.conversations).sort(
    /**
     * 按最近更新时间倒序排列会话列表。
     * @param {Record<string, unknown>} a 前一项
     * @param {Record<string, unknown>} b 后一项
     * @returns {number} 排序差值
     */
    (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
  );
  const cliOnly = allRecent.filter(
    /**
     * 筛选 CLI 端会话以便在纯终端中优先翻阅。
     * @param {Record<string, unknown>} item 索引摘要
     * @returns {boolean} 是否为 CLI 会话
     */
    (item) => item.client === 'cli',
  );
  const conversations = cliOnly.length > 0 ? cliOnly : allRecent;

  let activeId = null;
  let matchedBy = 'none';
  if (options.pinnedConversationId) {
    const exists = conversations.some(
      /**
       * 检查手动切换选中的历史会话是否仍在最近列表中。
       * @param {Record<string, unknown>} item 索引摘要
       * @returns {boolean} 是否匹配
       */
      (item) => item.conversationId === options.pinnedConversationId,
    );
    if (exists) {
      activeId = options.pinnedConversationId;
      matchedBy = 'pinned';
    }
  }

  if (!activeId) {
    const resolved = resolveTargetConversationId(dataDir, {
      conversationId: options.conversationId,
      tmuxPane: options.targetPane,
      preferCli: options.preferCli !== false,
    });
    activeId = resolved.conversationId;
    matchedBy = resolved.matchedBy;
  }

  let activeIndex = conversations.findIndex(
    /**
     * 定位当前活跃会话在历史列表中的下标。
     * @param {Record<string, unknown>} item 索引摘要
     * @returns {boolean} 是否命中
     */
    (item) => item.conversationId === activeId,
  );
  if (activeIndex < 0 && conversations.length > 0) {
    activeIndex = 0;
    activeId = String(conversations[0].conversationId);
  }

  const activeThread = activeId ? readThreadState(dataDir, activeId) : null;
  const explicitPane = isValidTmuxPane(options.targetPane) ? String(options.targetPane).trim() : '';
  const effectivePane = explicitPane || (isValidTmuxPane(activeThread?.tmuxPane) ? String(activeThread.tmuxPane) : '');

  return {
    config,
    conversations,
    activeIndex: Math.max(0, activeIndex),
    activeThread,
    matchedBy,
    effectivePane,
  };
}

/**
 * 格式化当前会话状态徽标文本与颜色码。
 * @param {Record<string, unknown>} config 插件配置
 * @param {Record<string, unknown> | null} thread 当前会话状态
 * @returns {{ label: string, color: string }} 状态标签与 ANSI 颜色
 */
function formatStatusBadge(config, thread, tr) {
  if (!config?.enabled) {
    return { label: tr('cli.tui.badgePaused'), color: ANSI.yellow };
  }
  const status = String(thread?.status || 'idle');
  if (status === 'generating') {
    return { label: tr('cli.tui.badgeGenerating'), color: ANSI.cyan };
  }
  if (status === 'ready') {
    return { label: tr('cli.tui.badgeReady'), color: ANSI.green };
  }
  if (status === 'error') {
    return { label: tr('cli.tui.badgeError'), color: ANSI.red };
  }
  if (status === 'skipped') {
    return { label: tr('cli.tui.badgeSkipped'), color: ANSI.gray };
  }
  return { label: tr('cli.tui.badgeIdle'), color: ANSI.gray };
}

/**
 * 纯函数：根据当前快照、光标位置、提示消息与终端尺寸渲染完整 TUI 画面。
 * @param {{ snapshot: ReturnType<typeof loadTuiSnapshot>, selectedIndex: number, notice?: { text: string, tone?: 'info' | 'ok' | 'warn' | 'err' } | null, columns?: number, rows?: number, popup?: boolean, locale?: string }} state 渲染状态
 * @returns {string} 包含 ANSI 控制码的多行渲染字符串
 */
export function renderTuiFrame(state) {
  const cols = Math.max(40, Math.floor(Number(state?.columns) || 80));
  const rows = Math.max(6, Math.floor(Number(state?.rows) || 12));
  const snapshot = state.snapshot;
  const config = snapshot?.config || {};
  const { locale, t: tr } = createTranslator(state?.locale || config.language || 'auto');
  const thread = snapshot?.activeThread || null;
  const conversations = Array.isArray(snapshot?.conversations) ? snapshot.conversations : [];
  const suggestions = Array.isArray(thread?.suggestions) ? thread.suggestions : [];
  const selectedIndex = suggestions.length > 0
    ? Math.max(0, Math.min(suggestions.length - 1, Number(state?.selectedIndex) || 0))
    : 0;

  const lines = [];
  const divider = `${ANSI.gray}${'─'.repeat(cols)}${ANSI.reset}`;

  // 第 1 行：顶栏（标题、目标 pane、页码、运行状态）
  const paneTag = snapshot?.effectivePane ? `CLI · ${snapshot.effectivePane}` : tr('cli.tui.copyMode');
  const pager = conversations.length > 0
    ? `${(snapshot?.activeIndex || 0) + 1}/${conversations.length}`
    : '0/0';
  const badge = formatStatusBadge(config, thread, tr);
  const rawTitle = thread?.title
    ? String(thread.title)
    : (thread?.conversationId
      ? tr('common.conversationShort', { id: String(thread.conversationId).slice(0, 8) })
      : tr('cli.tui.waitingConv'));
  const rightPlain = `${pager}  ${badge.label}`;
  const leftBudget = Math.max(12, cols - displayWidth(rightPlain) - 2);
  const leftHeader = truncateByWidth(`Next Prompt [${paneTag}] ${rawTitle}`, leftBudget);
  const headerGap = Math.max(1, cols - displayWidth(leftHeader) - displayWidth(rightPlain));
  lines.push(
    `${ANSI.bold}${leftHeader}${ANSI.reset}${' '.repeat(headerGap)}${ANSI.gray}${pager}${ANSI.reset}  ${badge.color}${badge.label}${ANSI.reset}`,
  );
  lines.push(divider);

  // 计算中间内容区可用行数（扣除顶部与底部提示行）
  const hasNotice = Boolean(state?.notice?.text);
  const footerLines = hasNotice ? 3 : 2;
  const bodyBudget = Math.max(2, rows - lines.length - footerLines);
  const showReasons = bodyBudget >= suggestions.length * 2 + 1;

  if (suggestions.length > 0) {
    for (let i = 0; i < suggestions.length; i += 1) {
      if (lines.length >= rows - footerLines) {
        break;
      }
      const item = suggestions[i];
      const isSelected = i === selectedIndex;
      const prefix = isSelected ? '▸' : ' ';
      const tagPart = item.tag ? `[${item.tag}] ` : '';
      const rawLine = `${prefix} [${i + 1}] ${tagPart}${item.prompt}`;
      const fitted = padRightWidth(truncateByWidth(rawLine, cols), cols);
      if (isSelected) {
        lines.push(`${ANSI.bgSelected}${ANSI.bold}${fitted}${ANSI.reset}`);
      } else {
        lines.push(fitted);
      }

      if (showReasons && item.reason && lines.length < rows - footerLines) {
        const reasonText = truncateByWidth(`      ${item.reason}`, cols);
        lines.push(`${ANSI.dim}${reasonText}${ANSI.reset}`);
      }
    }
  } else {
    let emptyMsg = tr('cli.tui.emptyDefault');
    let emptyColor = ANSI.gray;
    if (thread?.status === 'generating') {
      emptyMsg = tr('cli.tui.emptyGenerating', {
        model: thread.model || config.model || tr('cli.tui.defaultModelName'),
      });
      emptyColor = ANSI.cyan;
    } else if (thread?.status === 'error') {
      emptyMsg = tr('cli.tui.emptyError', {
        error: thread.error || tr('common.unknownError'),
      });
      emptyColor = ANSI.red;
    } else if (thread?.status === 'skipped') {
      emptyMsg = tr('cli.tui.emptySkipped', {
        reason: translateSkipReason(thread.skipReason, locale),
      });
      emptyColor = ANSI.yellow;
    }
    lines.push(`${emptyColor}${truncateByWidth(emptyMsg, cols)}${ANSI.reset}`);
  }

  // 用空行撑满到固定底栏，避免残留旧字符
  while (lines.length < rows - footerLines) {
    lines.push('');
  }

  lines.push(divider);

  if (hasNotice) {
    const toneColor = state.notice.tone === 'ok'
      ? ANSI.green
      : state.notice.tone === 'warn'
        ? ANSI.yellow
        : state.notice.tone === 'err'
          ? ANSI.red
          : ANSI.cyan;
    lines.push(`${toneColor}${truncateByWidth(state.notice.text, cols)}${ANSI.reset}`);
  }

  const pauseHint = config.enabled ? tr('cli.tui.pauseHint') : tr('cli.tui.resumeHint');
  const exitHint = state?.popup ? tr('cli.tui.closeHint') : tr('cli.tui.quitHint');
  const langHint = tr('cli.tui.langHint');
  const footerText = truncateByWidth(
    tr('cli.tui.footer', { pause: pauseHint, lang: langHint, exit: exitHint }),
    cols,
  );
  lines.push(`${ANSI.gray}${footerText}${ANSI.reset}`);

  return lines.slice(0, rows).join('\n');
}

/**
 * 启动交互式纯终端伴生 TUI 主循环（支持常驻分屏与 --popup 浮窗模式）。
 * @param {{ dataDir: string, targetPane?: string, conversationId?: string, popup?: boolean, forcePane?: boolean, env?: NodeJS.ProcessEnv, stdin?: NodeJS.ReadStream, stdout?: NodeJS.WriteStream, spawnWorker?: (payload: Record<string, unknown>, opts?: Record<string, unknown>) => void, injector?: typeof injectOrFallbackCopy, copier?: typeof copyToClipboard }} options 运行选项
 * @returns {Promise<number>} 进程退出码
 */
export async function startTui(options) {
  const dataDir = options.dataDir;
  const env = options.env || process.env;
  const stdin = options.stdin || process.stdin;
  const stdout = options.stdout || process.stdout;
  const popup = Boolean(options.popup);
  const forcePane = Boolean(options.forcePane);
  const injector = options.injector || injectOrFallbackCopy;
  const copier = options.copier || copyToClipboard;

  if (!stdin?.isTTY || !stdout?.isTTY) {
    let initLocale = resolveLocale('auto', { env });
    try {
      initLocale = resolveLocale(loadConfig(dataDir).language, { env });
    } catch {
      // 忽略读取异常
    }
    process.stderr.write(`${t('cli.tui.needTty', undefined, { locale: initLocale })}\n`);
    return 1;
  }

  fs.mkdirSync(path.join(dataDir, 'threads'), { recursive: true });

  let pinnedConversationId = options.conversationId ? validateConversationId(options.conversationId) : null;
  let selectedIndex = 0;
  let notice = null;
  let noticeTimer = null;
  let refreshDebounce = null;
  let closed = false;
  let snapshot = loadTuiSnapshot(dataDir, {
    conversationId: options.conversationId,
    pinnedConversationId,
    targetPane: options.targetPane,
  });

  /**
   * 写入临时状态提示并在超时后自动清除重绘。
   * @param {string} text 提示文案
   * @param {'info' | 'ok' | 'warn' | 'err'} [tone='info'] 提示色调
   */
  const setNotice = (text, tone = 'info') => {
    notice = { text, tone };
    if (noticeTimer) {
      clearTimeout(noticeTimer);
      noticeTimer = null;
    }
    noticeTimer = setTimeout(
      /**
       * 到期清除提示条并触发画面重绘。
       */
      () => {
        notice = null;
        noticeTimer = null;
        draw();
      },
      2800,
    );
    noticeTimer.unref?.();
    draw();
  };

  /**
   * 返回当前快照配置对应的实时翻译函数与生效语种。
   * @returns {{ locale: string, t: (key: string, params?: Record<string, unknown>) => string }} 翻译器
   */
  const getTr = () => createTranslator(snapshot?.config?.language || 'auto', { env });

  /**
   * 将当前最新状态渲染到备用屏幕缓冲区。
   */
  const draw = () => {
    if (closed) {
      return;
    }
    const frame = renderTuiFrame({
      snapshot,
      selectedIndex,
      notice,
      columns: stdout.columns || 80,
      rows: stdout.rows || 12,
      popup,
      locale: getTr().locale,
    });
    stdout.write(`${ANSI.clearHome}${frame}`);
  };

  /**
   * 重新加载磁盘上的配置与会话状态并刷新画面，异常时降级提示而不破坏终端。
   */
  const reload = () => {
    if (closed) {
      return;
    }
    try {
      const prevId = snapshot?.activeThread?.conversationId || null;
      snapshot = loadTuiSnapshot(dataDir, {
        conversationId: options.conversationId,
        pinnedConversationId,
        targetPane: options.targetPane,
      });
      const nextId = snapshot?.activeThread?.conversationId || null;
      const count = Array.isArray(snapshot?.activeThread?.suggestions) ? snapshot.activeThread.suggestions.length : 0;
      if (nextId !== prevId) {
        selectedIndex = 0;
      } else if (count === 0) {
        selectedIndex = 0;
      } else if (selectedIndex >= count) {
        selectedIndex = count - 1;
      }
      draw();
    } catch (err) {
      setNotice(getTr().t('cli.tui.readError', { error: err instanceof Error ? err.message : String(err) }), 'err');
    }
  };

  /**
   * 防抖合并短时间内的多次目录变更事件。
   */
  const scheduleReload = () => {
    if (closed) {
      return;
    }
    if (refreshDebounce) {
      clearTimeout(refreshDebounce);
    }
    refreshDebounce = setTimeout(
      /**
       * 触发一次防抖后的状态重载。
       */
      () => {
        refreshDebounce = null;
        reload();
      },
      80,
    );
    refreshDebounce.unref?.();
  };

  /**
   * 针对指定下标的建议执行填入、发送或复制操作。
   * @param {number} idx 建议数组下标
   * @param {{ mode: 'inject' | 'send' | 'copy' }} actionCfg 动作模式
   * @returns {boolean} 是否触发 popup 自动退出
   */
  const runSuggestionAction = (idx, actionCfg) => {
    const { locale, t: tr } = getTr();
    const thread = snapshot?.activeThread;
    const suggestions = Array.isArray(thread?.suggestions) ? thread.suggestions : [];
    if (idx < 0 || idx >= suggestions.length) {
      setNotice(tr('cli.tui.noActionableItem'), 'warn');
      return false;
    }
    selectedIndex = idx;
    const target = suggestions[idx];
    const pane = snapshot.effectivePane;
    const socket = String(thread?.tmuxSocket || parseTmuxSocket(env?.TMUX) || '');

    if (actionCfg.mode === 'copy') {
      const copied = copier(target.prompt, { env, locale, stream: stdout });
      if (copied.copied) {
        setNotice(tr('cli.tui.copiedItem', { index: idx + 1, method: copied.method }), 'ok');
        return popup;
      }
      setNotice(tr('cli.tui.copyFailed', { detail: copied.detail || tr('cli.tui.noClipboardShort') }), 'err');
      return false;
    }

    const res = injector(target.prompt, {
      pane,
      socket,
      send: actionCfg.mode === 'send',
      forcePane,
      env,
      locale,
      stream: stdout,
    });
    if (res.ok && (res.action === 'injected' || res.action === 'sent')) {
      const verb = res.action === 'sent' ? tr('cli.tui.verbSent') : tr('cli.tui.verbFilled');
      setNotice(tr('cli.tui.actionDone', { verb, index: idx + 1, pane: res.pane }), 'ok');
      return popup;
    }
    if (res.ok && res.action === 'copied') {
      setNotice(`⚠ ${res.detail || tr('cli.tui.fallbackCopyNotice', { method: res.method })}`, 'warn');
      return popup;
    }
    setNotice(tr('cli.tui.actionFailed', { detail: res.detail || res.reason || tr('common.unknownError') }), 'err');
    return false;
  };

  /**
   * 触发当前活跃会话的后台重新生成。
   */
  const triggerRegenerate = () => {
    const { t: tr } = getTr();
    const thread = snapshot?.activeThread;
    if (!thread?.conversationId) {
      setNotice(tr('cli.tui.noRegenerateConv'), 'warn');
      return;
    }
    if (typeof options.spawnWorker !== 'function') {
      setNotice(tr('cli.tui.noWorkerSpawner'), 'err');
      return;
    }
    const cid = validateConversationId(thread.conversationId);
    const cfg = loadConfig(dataDir);
    const appDataDir = thread.appDataDir || resolveConversationAppDataDir(cid, { enableCli: true, env });
    const client = thread.client || detectClientKind(appDataDir);
    const transcriptPath = thread.transcriptPath || resolveTranscriptPath(cid, appDataDir);
    const cwd = thread.cwd || '';
    saveThreadState(
      dataDir,
      cid,
      {
        client,
        status: 'generating',
        model: cfg.model,
        error: '',
        skipReason: '',
        transcriptPath,
        appDataDir,
        cwd,
        tmuxPane: thread.tmuxPane || '',
        tmuxSocket: thread.tmuxSocket || '',
        updatedAt: Date.now(),
      },
      { updateLatest: false, defaultModel: cfg.model },
    );
    options.spawnWorker(
      {
        conversationId: cid,
        dataDir,
        appDataDir,
        transcriptPath,
        cwd,
        client,
        tmuxPane: thread.tmuxPane || '',
        tmuxSocket: thread.tmuxSocket || '',
        force: true,
        fromHook: false,
        skipDelay: true,
      },
      { env },
    );
    reload();
    setNotice(tr('cli.tui.regenerateTriggered'), 'info');
  };

  return new Promise(
    /**
     * 进入备用屏幕并等待退出信号或用户按键结束 TUI 会话。
     * @param {(code: number) => void} resolve 结束回调
     */
    (resolve) => {
      const watchers = [];
      for (const watchDir of [dataDir, path.join(dataDir, 'threads')]) {
        try {
          const w = fs.watch(
            watchDir,
            /**
             * 目录发生原子写入或重命名时调度防抖刷新。
             */
            () => {
              scheduleReload();
            },
          );
          w.on(
            'error',
            /**
             * 静默忽略底层 watcher 偶发错误，由轮询兜底保证刷新。
             */
            () => {},
          );
          watchers.push(w);
        } catch {
          // 某些容器/文件系统不支持 inotify 时自动退回轮询刷新
        }
      }

      const pollTimer = setInterval(
        /**
         * 每 2 秒兜底同步一次状态，防止文件系统漏报事件。
         */
        () => {
          reload();
        },
        2000,
      );
      pollTimer.unref?.();

      /**
       * 安全恢复终端模式、清理所有监听器和定时器并退出 Promise。
       * @param {number} [exitCode=0] 退出码
       */
      const cleanup = (exitCode = 0) => {
        if (closed) {
          return;
        }
        closed = true;
        if (noticeTimer) {
          clearTimeout(noticeTimer);
        }
        if (refreshDebounce) {
          clearTimeout(refreshDebounce);
        }
        clearInterval(pollTimer);
        for (const w of watchers) {
          try {
            w.close();
          } catch {
            // 忽略关闭异常
          }
        }
        stdin.off('data', onKeyData);
        stdout.off('resize', onResize);
        process.off('SIGINT', onSignal);
        process.off('SIGTERM', onSignal);
        try {
          if (typeof stdin.setRawMode === 'function') {
            stdin.setRawMode(false);
          }
          stdin.pause();
        } catch {
          // 忽略恢复 raw-mode 异常
        }
        stdout.write(`${ANSI.cursorShow}${ANSI.altScreenOff}`);
        resolve(exitCode);
      };

      /**
       * 终端窗口尺寸变化时即时重绘画面。
       */
      const onResize = () => {
        draw();
      };

      /**
       * 捕获外部终止信号并优雅退出。
       */
      const onSignal = () => {
        cleanup(0);
      };

      /**
       * 处理终端原始键盘输入并分发 TUI 交互动作；捕获运行期异常避免未恢复终端状态。
       * @param {Buffer | string} chunk 原始按键字节流
       */
      const onKeyData = (chunk) => {
        try {
          const key = parseTuiKey(chunk);
          const suggestions = Array.isArray(snapshot?.activeThread?.suggestions)
            ? snapshot.activeThread.suggestions
            : [];
          const conversations = Array.isArray(snapshot?.conversations) ? snapshot.conversations : [];

          if (key.type === 'quit' || (key.type === 'escape' && popup)) {
            cleanup(0);
            return;
          }
          if (key.type === 'up') {
            if (suggestions.length > 0) {
              selectedIndex = (selectedIndex - 1 + suggestions.length) % suggestions.length;
              draw();
            }
            return;
          }
          if (key.type === 'down') {
            if (suggestions.length > 0) {
              selectedIndex = (selectedIndex + 1) % suggestions.length;
              draw();
            }
            return;
          }
          if (key.type === 'prev_conv' || key.type === 'next_conv') {
            if (conversations.length > 1) {
              const delta = key.type === 'prev_conv' ? 1 : -1;
              const nextIdx = (snapshot.activeIndex + delta + conversations.length) % conversations.length;
              pinnedConversationId = String(conversations[nextIdx].conversationId);
              selectedIndex = 0;
              reload();
            }
            return;
          }
          if (key.type === 'inject_selected') {
            if (runSuggestionAction(selectedIndex, { mode: 'inject' })) {
              cleanup(0);
            }
            return;
          }
          if (key.type === 'inject_index' && typeof key.index === 'number') {
            if (runSuggestionAction(key.index, { mode: 'inject' })) {
              cleanup(0);
            }
            return;
          }
          if (key.type === 'send_selected') {
            if (runSuggestionAction(selectedIndex, { mode: 'send' })) {
              cleanup(0);
            }
            return;
          }
          if (key.type === 'send_index' && typeof key.index === 'number') {
            if (runSuggestionAction(key.index, { mode: 'send' })) {
              cleanup(0);
            }
            return;
          }
          if (key.type === 'copy_selected') {
            if (runSuggestionAction(selectedIndex, { mode: 'copy' })) {
              cleanup(0);
            }
            return;
          }
          if (key.type === 'regenerate') {
            triggerRegenerate();
            return;
          }
          if (key.type === 'toggle_pause') {
            const nextEnabled = !snapshot.config.enabled;
            saveConfigPatch(dataDir, { enabled: nextEnabled });
            reload();
            const tr = getTr().t;
            setNotice(nextEnabled ? tr('cli.tui.resumed') : tr('cli.tui.paused'), 'info');
            return;
          }
          if (key.type === 'cycle_language') {
            const currentLang = String(snapshot?.config?.language || 'auto');
            const curIdx = ALLOWED_LANGUAGES.indexOf(currentLang);
            const nextLang = ALLOWED_LANGUAGES[(curIdx + 1) % ALLOWED_LANGUAGES.length];
            saveConfigPatch(dataDir, { language: nextLang });
            reload();
            const systemLocale = resolveLocale('auto', { env });
            const { locale, t: tr } = getTr();
            const label = formatLanguageLabel(nextLang, locale, systemLocale);
            setNotice(tr('cli.tui.languageSwitched', { label }), 'ok');
          }
        } catch (err) {
          setNotice(getTr().t('cli.tui.opError', { error: err instanceof Error ? err.message : String(err) }), 'err');
        }
      };

      stdout.write(`${ANSI.altScreenOn}${ANSI.cursorHide}`);
      if (typeof stdin.setRawMode === 'function') {
        stdin.setRawMode(true);
      }
      stdin.resume();
      stdin.on('data', onKeyData);
      stdout.on('resize', onResize);
      process.on('SIGINT', onSignal);
      process.on('SIGTERM', onSignal);
      draw();
    },
  );
}
