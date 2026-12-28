/**
 * tmux 安全注入与终端剪贴板降级模块：
 * - 负责探测 tmux 环境、校验目标 pane 存活状态与前台进程白名单；
 * - 通过命名临时缓冲区 + Bracketed Paste（paste-buffer -d -p）安全填入中文与多行提示词；
 * - 在非 tmux 环境或安全校验拒绝时，自动降级为 OSC 52（穿透 SSH）或系统剪贴板复制。
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { t } from './i18n.mjs';

/** 默认允许接收注入的前台进程名称白名单（小写） */
export const DEFAULT_ALLOWED_TMUX_COMMANDS = Object.freeze([
  'agy',
  'agy-cli',
  'antigravity',
  'antigravity-cli',
]);

/** 合法 tmux pane ID 格式（形如 %0、%12） */
const TMUX_PANE_PATTERN = /^%\d{1,12}$/;

/** OSC 52 单次写入最大原始字节数，避免超出终端缓冲上限 */
const MAX_OSC52_BYTES = 64 * 1024;

/**
 * 校验给定的 tmux pane ID 是否符合安全格式。
 * @param {unknown} paneId 待校验的 pane ID
 * @returns {boolean} 合法返回 true
 */
export function isValidTmuxPane(paneId) {
  return typeof paneId === 'string' && TMUX_PANE_PATTERN.test(paneId.trim());
}

/**
 * 从 TMUX 环境变量（形如 /tmp/tmux-1000/default,1234,0）中提取安全的 socket 绝对路径。
 * @param {unknown} tmuxEnv TMUX 环境变量原始值
 * @returns {string} 合法 socket 绝对路径或空字符串
 */
export function parseTmuxSocket(tmuxEnv) {
  if (typeof tmuxEnv !== 'string' || !tmuxEnv.trim()) {
    return '';
  }
  const socket = tmuxEnv.split(',')[0].trim();
  if (!socket.startsWith('/') || socket.length > 256 || /[\u0000-\u001F\u007F]/.test(socket)) {
    return '';
  }
  return socket;
}

/**
 * 判断目标路径是否为可执行文件。
 * @param {string} filePath 文件路径
 * @returns {boolean} 可执行返回 true
 */
function isExecutable(filePath) {
  if (!filePath) {
    return false;
  }
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) {
      return false;
    }
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * 在 PATH 与常见系统目录中查找可执行命令路径。
 * @param {string} binName 命令名（如 tmux、wl-copy）
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @param {string[]} [extraPaths=[]] 额外兜底路径
 * @returns {string} 可执行文件绝对路径，未找到返回空字符串
 */
export function findExecutable(binName, env = process.env, extraPaths = []) {
  const candidates = [];
  const pathEnv = String(env?.PATH || '');
  for (const dir of pathEnv.split(path.delimiter)) {
    if (dir) {
      candidates.push(path.join(dir, binName));
    }
  }
  candidates.push(...extraPaths);
  for (const candidate of candidates) {
    if (isExecutable(candidate)) {
      return candidate;
    }
  }
  return '';
}

/**
 * 查找可用的 tmux 可执行文件绝对路径。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} tmux 路径，未找到返回空字符串
 */
export function findTmuxBinary(env = process.env) {
  return findExecutable('tmux', env, [
    '/usr/bin/tmux',
    '/usr/local/bin/tmux',
    '/opt/homebrew/bin/tmux',
  ]);
}

/**
 * 合并默认白名单与环境变量 AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS，生成允许注入的进程名集合。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {Set<string>} 小写进程名集合
 */
export function getAllowedTmuxCommands(env = process.env) {
  const allowed = new Set(DEFAULT_ALLOWED_TMUX_COMMANDS);
  const rawExtra = typeof env?.AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS === 'string'
    ? env.AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS
    : '';
  if (rawExtra.trim()) {
    for (const part of rawExtra.split(/[,\s]+/)) {
      const norm = normalizeCommandName(part);
      if (norm) {
        allowed.add(norm);
      }
    }
  }
  return allowed;
}

/**
 * 规范化前台进程名（提取 basename、去除 login shell 前导连字符并转小写）。
 * @param {unknown} rawCommand 原始命令名
 * @returns {string} 规范化后的小写命令名
 */
export function normalizeCommandName(rawCommand) {
  if (typeof rawCommand !== 'string') {
    return '';
  }
  const trimmed = rawCommand.trim();
  if (!trimmed) {
    return '';
  }
  const base = path.basename(trimmed);
  return base.replace(/^-+/, '').toLowerCase();
}

/**
 * 判断前台进程名是否命中安全白名单。
 * @param {unknown} commandName 前台进程名
 * @param {Set<string>} [allowedSet] 允许集合，缺省使用默认白名单
 * @returns {boolean} 允许注入返回 true
 */
export function isAllowedTmuxCommand(commandName, allowedSet = new Set(DEFAULT_ALLOWED_TMUX_COMMANDS)) {
  const norm = normalizeCommandName(commandName);
  return Boolean(norm && allowedSet.has(norm));
}

/**
 * 默认同步子进程执行器（供 tmux 与剪贴板命令调用，测试中可注入 mock）。
 * @param {string} binary 可执行文件路径
 * @param {string[]} args 命令行参数数组
 * @param {{ input?: string, timeoutMs?: number, env?: NodeJS.ProcessEnv }} [options={}] 执行选项
 * @returns {{ status: number | null, stdout: string, stderr: string, error?: Error }} 执行结果
 */
export function defaultSyncRunner(binary, args, options = {}) {
  const res = spawnSync(binary, args, {
    input: typeof options.input === 'string' ? options.input : undefined,
    encoding: 'utf8',
    timeout: typeof options.timeoutMs === 'number' ? options.timeoutMs : 5000,
    env: options.env || process.env,
    windowsHide: true,
  });
  return {
    status: typeof res.status === 'number' ? res.status : null,
    stdout: String(res.stdout || ''),
    stderr: String(res.stderr || ''),
    error: res.error,
  };
}

/**
 * 构造带可选 `-S <socket>` 前缀的 tmux 参数列表。
 * @param {string} socket 可选 socket 路径
 * @param {string[]} rest 子命令及参数
 * @returns {string[]} 完整参数数组
 */
function withTmuxSocket(socket, rest) {
  const safeSocket = parseTmuxSocket(socket);
  return safeSocket ? ['-S', safeSocket, ...rest] : rest;
}

/**
 * 检查目标 tmux pane 是否存活以及前台进程是否在安全白名单内。
 * @param {{ pane: string, socket?: string, env?: NodeJS.ProcessEnv, tmuxBin?: string, runner?: typeof defaultSyncRunner }} options 检查选项
 * @returns {{ ok: boolean, pane: string, dead: boolean, currentCommand: string, allowed: boolean, reason?: string, detail?: string }} 检查结果
 */
export function inspectTmuxPane(options) {
  const env = options?.env || process.env;
  const localeOpts = { locale: options?.locale, env };
  const pane = typeof options?.pane === 'string' ? options.pane.trim() : '';
  if (!isValidTmuxPane(pane)) {
    return {
      ok: false,
      pane,
      dead: true,
      currentCommand: '',
      allowed: false,
      reason: 'invalid_pane',
      detail: t('cli.tmux.invalidPane', undefined, localeOpts),
    };
  }
  const tmuxBin = options?.tmuxBin || findTmuxBinary(env);
  if (!tmuxBin) {
    return {
      ok: false,
      pane,
      dead: true,
      currentCommand: '',
      allowed: false,
      reason: 'tmux_not_found',
      detail: t('cli.tmux.notFound', undefined, localeOpts),
    };
  }
  const runner = options?.runner || defaultSyncRunner;
  const args = withTmuxSocket(options?.socket || '', [
    'display-message',
    '-p',
    '-t',
    pane,
    '#{pane_dead}\t#{pane_current_command}',
  ]);
  const res = runner(tmuxBin, args, { env, timeoutMs: 3000 });
  if (res.error || res.status !== 0) {
    return {
      ok: false,
      pane,
      dead: true,
      currentCommand: '',
      allowed: false,
      reason: 'pane_unavailable',
      detail: (res.stderr || res.error?.message || t('cli.tmux.paneUnavailable', undefined, localeOpts)).trim(),
    };
  }
  const firstLine = String(res.stdout || '').split(/\r?\n/)[0] || '';
  const [deadFlag = '1', rawCmd = ''] = firstLine.split('\t');
  const dead = deadFlag.trim() !== '0';
  const currentCommand = rawCmd.trim();
  const allowed = !dead && isAllowedTmuxCommand(currentCommand, getAllowedTmuxCommands(env));
  return {
    ok: !dead,
    pane,
    dead,
    currentCommand,
    allowed,
    reason: dead ? 'pane_dead' : (allowed ? undefined : 'unsafe_pane_command'),
    detail: dead
      ? t('cli.tmux.paneDead', { pane }, localeOpts)
      : (allowed ? '' : t('cli.tmux.unsafeCommand', { pane, command: currentCommand || 'unknown' }, localeOpts)),
  };
}

/**
 * 同步短暂休眠指定毫秒数（避免阻塞事件循环以外的轻量延时，用于粘贴后发送回车）。
 * @param {number} ms 休眠毫秒数
 */
function sleepSyncMs(ms) {
  if (!Number.isFinite(ms) || ms <= 0) {
    return;
  }
  const buf = new Int32Array(new SharedArrayBuffer(4));
  Atomics.wait(buf, 0, 0, Math.min(500, Math.floor(ms)));
}

/**
 * 通过 tmux 临时缓冲区 + Bracketed Paste 将提示词安全填入目标 pane，按需发送回车。
 * @param {string} text 待填入的提示词文本
 * @param {{ pane: string, socket?: string, send?: boolean, forcePane?: boolean, sendDelayMs?: number, env?: NodeJS.ProcessEnv, tmuxBin?: string, runner?: typeof defaultSyncRunner }} options 注入选项
 * @returns {{ ok: boolean, injected: boolean, sent: boolean, pane: string, currentCommand?: string, reason?: string, detail?: string }} 注入结果
 */
export function injectTextToTmuxPane(text, options) {
  const env = options?.env || process.env;
  const localeOpts = { locale: options?.locale, env };
  const promptText = typeof text === 'string' ? text : '';
  if (!promptText.trim()) {
    return {
      ok: false,
      injected: false,
      sent: false,
      pane: '',
      reason: 'empty_text',
      detail: t('cli.tmux.emptyText', undefined, localeOpts),
    };
  }

  const pane = typeof options?.pane === 'string' ? options.pane.trim() : '';
  const socket = typeof options?.socket === 'string' ? options.socket : '';
  const send = Boolean(options?.send);
  const forcePane = Boolean(options?.forcePane);
  const tmuxBin = options?.tmuxBin || findTmuxBinary(env);
  const runner = options?.runner || defaultSyncRunner;

  const inspect = inspectTmuxPane({ pane, socket, env, locale: options?.locale, tmuxBin, runner });
  if (!inspect.ok) {
    return {
      ok: false,
      injected: false,
      sent: false,
      pane,
      currentCommand: inspect.currentCommand,
      reason: inspect.reason,
      detail: inspect.detail,
    };
  }
  if (!forcePane && !inspect.allowed) {
    return {
      ok: false,
      injected: false,
      sent: false,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'unsafe_pane_command',
      detail: inspect.detail,
    };
  }

  const bufferName = `agy-np-${process.pid}`;
  const loadArgs = withTmuxSocket(socket, ['load-buffer', '-b', bufferName, '-']);
  const loadRes = runner(tmuxBin, loadArgs, { input: promptText, env, timeoutMs: 3000 });
  if (loadRes.error || loadRes.status !== 0) {
    return {
      ok: false,
      injected: false,
      sent: false,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'load_buffer_failed',
      detail: (loadRes.stderr || loadRes.error?.message || t('cli.tmux.loadBufferFailed', undefined, localeOpts)).trim(),
    };
  }

  const pasteArgs = withTmuxSocket(socket, [
    'paste-buffer',
    '-d',
    '-p',
    '-b',
    bufferName,
    '-t',
    pane,
  ]);
  const pasteRes = runner(tmuxBin, pasteArgs, { env, timeoutMs: 3000 });
  if (pasteRes.error || pasteRes.status !== 0) {
    // 尽力清理残留临时 buffer
    runner(tmuxBin, withTmuxSocket(socket, ['delete-buffer', '-b', bufferName]), { env, timeoutMs: 2000 });
    return {
      ok: false,
      injected: false,
      sent: false,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'paste_buffer_failed',
      detail: (pasteRes.stderr || pasteRes.error?.message || t('cli.tmux.pasteBufferFailed', undefined, localeOpts)).trim(),
    };
  }

  let sent = false;
  if (send) {
    const delayMs = typeof options?.sendDelayMs === 'number' ? options.sendDelayMs : 50;
    if (delayMs > 0) {
      sleepSyncMs(delayMs);
    }
    const enterArgs = withTmuxSocket(socket, ['send-keys', '-t', pane, 'Enter']);
    const enterRes = runner(tmuxBin, enterArgs, { env, timeoutMs: 3000 });
    if (enterRes.error || enterRes.status !== 0) {
      return {
        ok: false,
        injected: true,
        sent: false,
        pane,
        currentCommand: inspect.currentCommand,
        reason: 'send_enter_failed',
        detail: (enterRes.stderr || enterRes.error?.message || t('cli.tmux.sendEnterFailed', undefined, localeOpts)).trim(),
      };
    }
    sent = true;
  }

  return {
    ok: true,
    injected: true,
    sent,
    pane,
    currentCommand: inspect.currentCommand,
  };
}

/**
 * 构造终端 OSC 52 剪贴板写入转义序列（可穿透 SSH 写入本地终端剪贴板）。
 * @param {string} text 待复制的 UTF-8 文本
 * @returns {string} OSC 52 转义字符串，超长或为空返回空字符串
 */
export function buildOsc52Sequence(text) {
  if (typeof text !== 'string' || !text) {
    return '';
  }
  const buf = Buffer.from(text, 'utf8');
  if (buf.length > MAX_OSC52_BYTES) {
    return '';
  }
  return `\x1b]52;c;${buf.toString('base64')}\x07`;
}

/**
 * 将文本复制到剪贴板：优先尝试系统剪贴板命令，并在 TTY 终端下补充写入 OSC 52 穿透 SSH。
 * @param {string} text 待复制文本
 * @param {{ env?: NodeJS.ProcessEnv, platform?: string, runner?: typeof defaultSyncRunner, findBin?: typeof findExecutable, stream?: { isTTY?: boolean, write: (chunk: string) => unknown } }} [options={}] 复制选项
 * @returns {{ copied: boolean, method: string, detail?: string }} 复制结果
 */
export function copyToClipboard(text, options = {}) {
  const env = options.env || process.env;
  const localeOpts = { locale: options.locale, env };
  const content = typeof text === 'string' ? text : '';
  if (!content) {
    return { copied: false, method: 'none', detail: t('cli.tmux.copyEmpty', undefined, localeOpts) };
  }

  const platform = options.platform || process.platform;
  const runner = options.runner || defaultSyncRunner;
  const finder = options.findBin || findExecutable;
  const stream = options.stream;

  const methods = [];

  // 1) 在交互式 TTY 上写入 OSC 52，确保 SSH 远程会话也能直接写入本地剪贴板
  if (stream && stream.isTTY && typeof stream.write === 'function') {
    const osc52 = buildOsc52Sequence(content);
    if (osc52) {
      try {
        stream.write(osc52);
        methods.push('osc52');
      } catch {
        // 忽略流写入失败，继续尝试系统命令
      }
    }
  }

  // 2) 尝试本机剪贴板命令（Linux Wayland/X11 与 macOS pbcopy）
  const commandCandidates = platform === 'darwin'
    ? [{ bin: 'pbcopy', args: [] }]
    : [
      ...(env?.WAYLAND_DISPLAY ? [{ bin: 'wl-copy', args: [] }] : []),
      ...(env?.DISPLAY ? [
        { bin: 'xclip', args: ['-selection', 'clipboard'] },
        { bin: 'xsel', args: ['--clipboard', '--input'] },
      ] : []),
    ];

  for (const item of commandCandidates) {
    const binPath = finder(item.bin, env);
    if (!binPath) {
      continue;
    }
    const res = runner(binPath, item.args, { input: content, env, timeoutMs: 2500 });
    if (!res.error && res.status === 0) {
      methods.push(item.bin);
      break;
    }
  }

  if (methods.length > 0) {
    return { copied: true, method: methods.join('+') };
  }
  return {
    copied: false,
    method: 'none',
    detail: t('cli.tmux.noClipboard', undefined, localeOpts),
  };
}

/**
 * 优先安全注入到目标 tmux pane；若不可注入（无 tmux、pane 失效或进程被安全拦截）则自动降级复制到剪贴板。
 * @param {string} text 待填入文本
 * @param {{ pane?: string, socket?: string, send?: boolean, forcePane?: boolean, sendDelayMs?: number, env?: NodeJS.ProcessEnv, locale?: string, tmuxBin?: string, runner?: typeof defaultSyncRunner, findBin?: typeof findExecutable, stream?: { isTTY?: boolean, write: (chunk: string) => unknown } }} [options={}] 执行选项
 * @returns {{ ok: boolean, action: 'sent' | 'injected' | 'copied' | 'failed', pane: string, currentCommand?: string, method?: string, reason?: string, detail?: string }} 执行结果
 */
export function injectOrFallbackCopy(text, options = {}) {
  const localeOpts = { locale: options.locale, env: options.env || process.env };
  const pane = typeof options.pane === 'string' ? options.pane.trim() : '';
  if (isValidTmuxPane(pane)) {
    const injected = injectTextToTmuxPane(text, { ...options, pane });
    if (injected.ok) {
      return {
        ok: true,
        action: injected.sent ? 'sent' : 'injected',
        pane: injected.pane,
        currentCommand: injected.currentCommand,
      };
    }
    const copied = copyToClipboard(text, options);
    if (copied.copied) {
      return {
        ok: true,
        action: 'copied',
        pane,
        currentCommand: injected.currentCommand,
        method: copied.method,
        reason: injected.reason,
        detail: t('cli.tmux.fallbackCopied', {
          detail: injected.detail || t('cli.tmux.injectLimited', undefined, localeOpts),
          method: copied.method,
        }, localeOpts),
      };
    }
    return {
      ok: false,
      action: 'failed',
      pane,
      currentCommand: injected.currentCommand,
      reason: injected.reason,
      detail: injected.detail || copied.detail || t('cli.tmux.injectAndCopyFailed', undefined, localeOpts),
    };
  }

  const copied = copyToClipboard(text, options);
  if (copied.copied) {
    return {
      ok: true,
      action: 'copied',
      pane: '',
      method: copied.method,
      reason: 'no_tmux_pane',
      detail: t('cli.tmux.noPaneCopied', { method: copied.method }, localeOpts),
    };
  }
  return {
    ok: false,
    action: 'failed',
    pane: '',
    reason: 'no_tmux_pane',
    detail: copied.detail || t('cli.tmux.noPaneNoClipboard', undefined, localeOpts),
  };
}

/**
 * 汇总当前运行环境的 tmux 支持状态，供 doctor 自检使用。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {{ installed: boolean, binary: string, inTmux: boolean, currentPane: string, socket: string, allowedCommands: string[] }} tmux 状态摘要
 */
export function getTmuxEnvironmentStatus(env = process.env) {
  const binary = findTmuxBinary(env);
  const currentPane = isValidTmuxPane(env?.TMUX_PANE) ? String(env.TMUX_PANE).trim() : '';
  const socket = parseTmuxSocket(env?.TMUX);
  return {
    installed: Boolean(binary),
    binary,
    inTmux: Boolean(currentPane && socket),
    currentPane,
    socket,
    allowedCommands: Array.from(getAllowedTmuxCommands(env)),
  };
}

/** 盒绘或分隔水平边框线判定正则（去除空白后全由水平线/拐角字符构成且至少 4 个字符） */
const TMUX_HORIZONTAL_BORDER_PATTERN = /^[\u2500-\u257F\-_=~]{4,}$/;

/** 常见 CLI 输入提示符前缀（如 > / ❯ / › / »） */
const TMUX_PROMPT_PREFIX_PATTERN = /^\s*([>❯›»])(?:\s+(.*)|\s*)$/;

/** 明显属于输入框占位符或底部快捷键提示条的文案模式 */
const TMUX_UI_HINT_PATTERNS = [
  /^(?:type|enter)\s+(?:a\s+|your\s+)?(?:message|prompt|question)\b/i,
  /^ask\s+(?:anything|a\s+follow-?up|me\s+anything)\b/i,
  /^(?:press\s+)?enter\s+to\s+send\b/i,
  /^(?:shift\+enter|ctrl\+[a-z]|esc\s+to\s+cancel|\?\s+for\s+(?:shortcuts|help))/i,
  /^(?:请输入|输入你的|按\s*enter\s*发送|按回车发送)/i,
];

/**
 * 判断一行终端抓屏文本是否为水平边框或分隔线。
 * @param {string} line 原始单行文本
 * @returns {boolean} 是水平边框线返回 true
 */
function isHorizontalBorderLine(line) {
  const compact = String(line || '').replace(/\s+/g, '');
  return TMUX_HORIZONTAL_BORDER_PATTERN.test(compact);
}

/**
 * 剥离单行文本左右两侧可能存在的盒绘竖边框（│ / ┃ / ║）。
 * @param {string} line 原始单行文本
 * @returns {{ text: string, hasBorder: boolean }} 剥离后的文本与是否包含竖边框
 */
function stripBoxSideBorders(line) {
  const raw = String(line || '');
  const trimmedEnd = raw.replace(/\s+$/, '');
  const leftMatch = /^\s*[│┃║]\s?/.exec(trimmedEnd);
  const rightMatch = /\s?[│┃║]$/.exec(trimmedEnd);
  if (!leftMatch && !rightMatch) {
    return { text: trimmedEnd, hasBorder: false };
  }
  let inner = trimmedEnd;
  if (leftMatch) {
    inner = inner.slice(leftMatch[0].length);
  }
  if (rightMatch) {
    inner = inner.replace(/\s?[│┃║]$/, '');
  }
  return { text: inner.replace(/\s+$/, ''), hasBorder: true };
}

/**
 * 尝试剥离行首的 CLI 输入提示符前缀（如 `> `、`❯ `、`› `）。
 * @param {string} line 原始单行文本
 * @returns {{ matched: boolean, content: string }} 匹配状态与去除前缀后的正文
 */
function stripPromptPrefix(line) {
  const raw = String(line || '');
  const m = TMUX_PROMPT_PREFIX_PATTERN.exec(raw);
  if (!m) {
    return { matched: false, content: raw };
  }
  return { matched: true, content: String(m[2] || '').replace(/\s+$/, '') };
}

/**
 * 判断文本是否明显属于空输入框占位符或底部快捷键提示栏，避免误当作用户草稿。
 * @param {string} text 待判断文本
 * @returns {boolean} 命中占位符或状态提示模式返回 true
 */
function isLikelyUiHintLine(text) {
  const trimmed = String(text || '').trim();
  if (!trimmed) {
    return false;
  }
  return TMUX_UI_HINT_PATTERNS.some(
    /**
     * 逐条匹配内置占位符与状态栏正则。
     * @param {RegExp} pattern 提示文案正则
     * @returns {boolean} 命中返回 true
     */
    (pattern) => pattern.test(trimmed),
  );
}

/**
 * 从 `tmux capture-pane -p -J` 的抓屏输出中精准提取当前 CLI 输入框内的草稿文本。
 * 仅当光标位于可识别的盒绘输入框或提示符输入区时才提取，绝不把上方历史对话或 AI 回复误抓为草稿。
 * @param {string} captureText `tmux capture-pane -p -J` 输出文本
 * @param {{ cursorX?: number, cursorY?: number }} [options={}] 可选光标坐标元数据
 * @returns {{ text: string, lineCount: number }} 提取到的草稿正文与逻辑行数
 */
export function extractPromptDraftFromTmuxCapture(captureText, options = {}) {
  const raw = typeof captureText === 'string' ? captureText : '';
  if (!raw.trim()) {
    return { text: '', lineCount: 0 };
  }
  const lines = raw.replace(/\r\n?/g, '\n').split('\n');
  let anchorIndex = -1;
  if (Number.isInteger(options.cursorY) && options.cursorY >= 0 && options.cursorY < lines.length) {
    anchorIndex = options.cursorY;
  } else {
    for (let i = lines.length - 1; i >= 0; i -= 1) {
      if (lines[i].trim()) {
        anchorIndex = i;
        break;
      }
    }
  }
  if (anchorIndex < 0) {
    return { text: '', lineCount: 0 };
  }

  /**
   * 规整提取出的多行草稿：去掉首尾空白行并过滤纯占位符/底部状态提示。
   * @param {string[]} rawLines 候选文本行数组
   * @returns {{ text: string, lineCount: number }} 规范化后的草稿文本与行数
   */
  const finalizeExtractedLines = (rawLines) => {
    const cleaned = rawLines.map(
      /**
       * 去除行尾多余空白，保留行首有意义缩进。
       * @param {string} item 单行文本
       * @returns {string} 处理后的单行文本
       */
      (item) => String(item || '').replace(/\s+$/, ''),
    );
    while (cleaned.length > 0 && !cleaned[0].trim()) {
      cleaned.shift();
    }
    while (cleaned.length > 0 && !cleaned[cleaned.length - 1].trim()) {
      cleaned.pop();
    }
    if (cleaned.length === 0) {
      return { text: '', lineCount: 0 };
    }
    if (cleaned.length === 1 && isLikelyUiHintLine(cleaned[0])) {
      return { text: '', lineCount: 0 };
    }
    const joined = cleaned.join('\n').trim();
    if (!joined || isLikelyUiHintLine(joined)) {
      return { text: '', lineCount: 0 };
    }
    return { text: joined, lineCount: cleaned.length };
  };

  // 1) 优先识别盒绘边框输入框（常见于 TUI / agy CLI 底部输入区）
  let topBorderIdx = -1;
  const maxBoxLookback = Math.max(0, anchorIndex - 12);
  for (let i = anchorIndex - 1; i >= maxBoxLookback; i -= 1) {
    if (isHorizontalBorderLine(lines[i])) {
      topBorderIdx = i;
      break;
    }
  }
  if (topBorderIdx >= 0 && !isHorizontalBorderLine(lines[anchorIndex])) {
    let bottomBorderIdx = -1;
    const maxBoxLookahead = Math.min(lines.length - 1, anchorIndex + 10);
    for (let i = anchorIndex + 1; i <= maxBoxLookahead; i += 1) {
      if (isHorizontalBorderLine(lines[i])) {
        bottomBorderIdx = i;
        break;
      }
    }
    const anchorStripped = stripBoxSideBorders(lines[anchorIndex]);
    if (bottomBorderIdx > topBorderIdx || anchorStripped.hasBorder) {
      const endIdx = bottomBorderIdx > topBorderIdx ? bottomBorderIdx - 1 : anchorIndex;
      const boxLines = [];
      let strippedFirstPrompt = false;
      for (let i = topBorderIdx + 1; i <= endIdx; i += 1) {
        const inner = stripBoxSideBorders(lines[i]).text;
        if (!strippedFirstPrompt && inner.trim()) {
          const promptRes = stripPromptPrefix(inner);
          strippedFirstPrompt = true;
          boxLines.push(promptRes.matched ? promptRes.content : inner.replace(/^\s+/, ''));
        } else {
          boxLines.push(inner.replace(/^\s{1,2}/, ''));
        }
      }
      return finalizeExtractedLines(boxLines);
    }
  }

  // 2) 回退识别无边框提示符输入行（如 `> 草稿`、`❯ 草稿` 及紧随续行）
  let promptIdx = -1;
  const maxPromptLookback = Math.max(0, anchorIndex - 12);
  for (let i = anchorIndex; i >= maxPromptLookback; i -= 1) {
    const line = lines[i];
    if (isHorizontalBorderLine(line)) {
      break;
    }
    if (i < anchorIndex && !line.trim()) {
      break;
    }
    const stripped = stripBoxSideBorders(line).text;
    if (stripPromptPrefix(stripped).matched) {
      promptIdx = i;
      break;
    }
  }

  if (promptIdx >= 0) {
    const collected = [];
    const first = stripPromptPrefix(stripBoxSideBorders(lines[promptIdx]).text);
    collected.push(first.content);
    const maxForward = Math.min(lines.length - 1, Math.max(anchorIndex, promptIdx) + 8);
    for (let i = promptIdx + 1; i <= maxForward; i += 1) {
      const line = lines[i];
      if (!line.trim() || isHorizontalBorderLine(line)) {
        break;
      }
      const stripped = stripBoxSideBorders(line).text;
      if (stripPromptPrefix(stripped).matched || isLikelyUiHintLine(stripped)) {
        break;
      }
      collected.push(stripped.replace(/^\s{1,2}/, ''));
    }
    return finalizeExtractedLines(collected);
  }

  return { text: '', lineCount: 0 };
}

/**
 * 扫描当前 tmux 服务器中所有存活且前台进程命中安全白名单的 pane，按活跃度与工作区匹配度返回最佳目标。
 * @param {{ socket?: string, preferredPane?: string, preferredCwd?: string, env?: NodeJS.ProcessEnv, locale?: string, tmuxBin?: string, runner?: typeof defaultSyncRunner }} [options={}] 扫描选项
 * @returns {{ ok: boolean, pane: string, socket: string, currentCommand: string, cwd: string, reason?: string, detail?: string }} 定位结果
 */
export function findActiveAllowedTmuxPane(options = {}) {
  const env = options.env || process.env;
  const localeOpts = { locale: options.locale, env };
  const tmuxBin = options.tmuxBin || findTmuxBinary(env);
  if (!tmuxBin) {
    return {
      ok: false,
      pane: '',
      socket: '',
      currentCommand: '',
      cwd: '',
      reason: 'tmux_not_found',
      detail: t('cli.tmux.notFound', undefined, localeOpts),
    };
  }
  const socket = parseTmuxSocket(options.socket || env?.TMUX || '');
  const runner = options.runner || defaultSyncRunner;
  const args = withTmuxSocket(socket, [
    'list-panes',
    '-a',
    '-F',
    '#{pane_id}\t#{pane_active}\t#{window_active}\t#{session_attached}\t#{pane_dead}\t#{pane_current_command}\t#{pane_current_path}',
  ]);
  const res = runner(tmuxBin, args, { env, timeoutMs: 3000 });
  if (res.error || res.status !== 0) {
    return {
      ok: false,
      pane: '',
      socket,
      currentCommand: '',
      cwd: '',
      reason: 'no_allowed_pane',
      detail: (res.stderr || res.error?.message || t('cli.tmux.noAllowedPane', undefined, localeOpts)).trim(),
    };
  }

  const allowedSet = getAllowedTmuxCommands(env);
  const preferredPane = typeof options.preferredPane === 'string' ? options.preferredPane.trim() : '';
  const preferredCwd = typeof options.preferredCwd === 'string' ? options.preferredCwd.trim() : '';
  const candidates = [];

  for (const rawLine of String(res.stdout || '').split(/\r?\n/)) {
    if (!rawLine.trim()) {
      continue;
    }
    const [paneId = '', paneActive = '0', winActive = '0', attached = '0', deadFlag = '1', rawCmd = '', rawPath = ''] = rawLine.split('\t');
    const pane = paneId.trim();
    const dead = deadFlag.trim() !== '0';
    const currentCommand = rawCmd.trim();
    const paneCwd = rawPath.trim();
    if (dead || !isValidTmuxPane(pane) || !isAllowedTmuxCommand(currentCommand, allowedSet)) {
      continue;
    }
    let score = 0;
    if (preferredPane && pane === preferredPane) {
      score += 1000;
    }
    if (attached.trim() !== '0') {
      score += 100;
    }
    if (winActive.trim() === '1') {
      score += 50;
    }
    if (paneActive.trim() === '1') {
      score += 25;
    }
    if (preferredCwd && paneCwd && (paneCwd === preferredCwd || paneCwd.startsWith(`${preferredCwd}/`) || preferredCwd.startsWith(`${paneCwd}/`))) {
      score += 15;
    }
    candidates.push({ pane, currentCommand, cwd: paneCwd, score });
  }

  if (candidates.length === 0) {
    return {
      ok: false,
      pane: '',
      socket,
      currentCommand: '',
      cwd: '',
      reason: 'no_allowed_pane',
      detail: t('cli.tmux.noAllowedPane', undefined, localeOpts),
    };
  }

  candidates.sort(
    /**
     * 按综合匹配分降序排序，优先选中当前附着且激活的白名单 pane。
     * @param {{ score: number }} a 候选项 A
     * @param {{ score: number }} b 候选项 B
     * @returns {number} 排序差值
     */
    (a, b) => b.score - a.score,
  );
  const best = candidates[0];
  return {
    ok: true,
    pane: best.pane,
    socket,
    currentCommand: best.currentCommand,
    cwd: best.cwd,
  };
}

/**
 * 安全读取指定或当前活跃白名单 tmux pane 中正在编辑的提示词输入行。
 * @param {{ pane?: string, socket?: string, preferredCwd?: string, forcePane?: boolean, env?: NodeJS.ProcessEnv, locale?: string, tmuxBin?: string, runner?: typeof defaultSyncRunner }} [options={}] 读取选项
 * @returns {{ ok: boolean, source: 'tmux_input', text: string, lineCount: number, pane: string, socket: string, currentCommand: string, cwd: string, reason?: string, detail?: string }} 读取结果
 */
export function readPromptFromTmuxPane(options = {}) {
  const env = options.env || process.env;
  const localeOpts = { locale: options.locale, env };
  const tmuxBin = options.tmuxBin || findTmuxBinary(env);
  const runner = options.runner || defaultSyncRunner;
  const forcePane = Boolean(options.forcePane);
  let socket = parseTmuxSocket(options.socket || env?.TMUX || '');

  if (!tmuxBin) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane: '',
      socket,
      currentCommand: '',
      cwd: '',
      reason: 'tmux_not_found',
      detail: t('cli.tmux.notFound', undefined, localeOpts),
    };
  }

  let pane = typeof options.pane === 'string' ? options.pane.trim() : '';
  if (pane) {
    const inspect = inspectTmuxPane({ pane, socket, env, locale: options.locale, tmuxBin, runner });
    if (!inspect.ok) {
      return {
        ok: false,
        source: 'tmux_input',
        text: '',
        lineCount: 0,
        pane,
        socket,
        currentCommand: inspect.currentCommand,
        cwd: '',
        reason: inspect.reason,
        detail: inspect.detail,
      };
    }
    if (!forcePane && !inspect.allowed) {
      return {
        ok: false,
        source: 'tmux_input',
        text: '',
        lineCount: 0,
        pane,
        socket,
        currentCommand: inspect.currentCommand,
        cwd: '',
        reason: 'unsafe_pane_command',
        detail: inspect.detail,
      };
    }
  } else {
    const envPane = isValidTmuxPane(env?.TMUX_PANE) ? String(env.TMUX_PANE).trim() : '';
    const found = findActiveAllowedTmuxPane({
      socket,
      preferredPane: envPane,
      preferredCwd: options.preferredCwd,
      env,
      locale: options.locale,
      tmuxBin,
      runner,
    });
    if (!found.ok) {
      return {
        ok: false,
        source: 'tmux_input',
        text: '',
        lineCount: 0,
        pane: '',
        socket: found.socket || socket,
        currentCommand: '',
        cwd: '',
        reason: found.reason,
        detail: found.detail,
      };
    }
    pane = found.pane;
    socket = found.socket || socket;
  }

  const metaArgs = withTmuxSocket(socket, [
    'display-message',
    '-p',
    '-t',
    pane,
    '#{pane_dead}\t#{pane_current_command}\t#{cursor_x}\t#{cursor_y}\t#{pane_in_mode}\t#{pane_current_path}',
  ]);
  const metaRes = runner(tmuxBin, metaArgs, { env, timeoutMs: 3000 });
  if (metaRes.error || metaRes.status !== 0) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand: '',
      cwd: '',
      reason: 'pane_unavailable',
      detail: (metaRes.stderr || metaRes.error?.message || t('cli.tmux.paneUnavailable', undefined, localeOpts)).trim(),
    };
  }
  const metaLine = String(metaRes.stdout || '').split(/\r?\n/)[0] || '';
  const [deadFlag = '1', rawCmd = '', rawCursorX = '', rawCursorY = '', inModeFlag = '0', rawPath = ''] = metaLine.split('\t');
  const dead = deadFlag.trim() !== '0';
  const currentCommand = rawCmd.trim();
  const cwd = rawPath.trim();
  if (dead) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand,
      cwd,
      reason: 'pane_dead',
      detail: t('cli.tmux.paneDead', { pane }, localeOpts),
    };
  }
  if (!forcePane && !isAllowedTmuxCommand(currentCommand, getAllowedTmuxCommands(env))) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand,
      cwd,
      reason: 'unsafe_pane_command',
      detail: t('cli.tmux.unsafeCommand', { pane, command: currentCommand || 'unknown' }, localeOpts),
    };
  }
  if (inModeFlag.trim() === '1') {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand,
      cwd,
      reason: 'in_copy_mode',
      detail: t('cli.tmux.inCopyMode', { pane }, localeOpts),
    };
  }

  const captureArgs = withTmuxSocket(socket, ['capture-pane', '-p', '-J', '-t', pane]);
  const captureRes = runner(tmuxBin, captureArgs, { env, timeoutMs: 3000 });
  if (captureRes.error || captureRes.status !== 0) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand,
      cwd,
      reason: 'capture_failed',
      detail: (captureRes.stderr || captureRes.error?.message || t('cli.tmux.captureFailed', undefined, localeOpts)).trim(),
    };
  }

  const cursorX = Number.parseInt(rawCursorX.trim(), 10);
  const cursorY = Number.parseInt(rawCursorY.trim(), 10);
  const extracted = extractPromptDraftFromTmuxCapture(captureRes.stdout, {
    cursorX: Number.isNaN(cursorX) ? undefined : cursorX,
    cursorY: Number.isNaN(cursorY) ? undefined : cursorY,
  });
  if (!extracted.text) {
    return {
      ok: false,
      source: 'tmux_input',
      text: '',
      lineCount: 0,
      pane,
      socket,
      currentCommand,
      cwd,
      reason: 'empty_prompt',
      detail: t('cli.tmux.emptyPrompt', { pane }, localeOpts),
    };
  }

  return {
    ok: true,
    source: 'tmux_input',
    text: extracted.text,
    lineCount: extracted.lineCount,
    pane,
    socket,
    currentCommand,
    cwd,
  };
}

/**
 * 先安全清空目标 tmux pane 当前输入行（单行发 C-e C-u，多行按原行数逐行清理），再通过 Bracketed Paste 填入替换文本。
 * @param {string} text 待替换写入的提示词文本
 * @param {{ pane: string, socket?: string, clearLines?: number, clearDelayMs?: number, send?: boolean, forcePane?: boolean, sendDelayMs?: number, env?: NodeJS.ProcessEnv, locale?: string, tmuxBin?: string, runner?: typeof defaultSyncRunner }} options 替换选项
 * @returns {{ ok: boolean, injected: boolean, sent: boolean, clearedLines: number, pane: string, currentCommand?: string, reason?: string, detail?: string }} 替换结果
 */
export function replacePromptInTmuxPane(text, options) {
  const env = options?.env || process.env;
  const localeOpts = { locale: options?.locale, env };
  const promptText = typeof text === 'string' ? text : '';
  if (!promptText.trim()) {
    return {
      ok: false,
      injected: false,
      sent: false,
      clearedLines: 0,
      pane: '',
      reason: 'empty_text',
      detail: t('cli.tmux.emptyText', undefined, localeOpts),
    };
  }

  const pane = typeof options?.pane === 'string' ? options.pane.trim() : '';
  const socket = typeof options?.socket === 'string' ? options.socket : '';
  const send = Boolean(options?.send);
  const forcePane = Boolean(options?.forcePane);
  const tmuxBin = options?.tmuxBin || findTmuxBinary(env);
  const runner = options?.runner || defaultSyncRunner;
  const rawClearLines = options?.clearLines === undefined ? 1 : Number(options.clearLines);
  const clearLines = Number.isFinite(rawClearLines)
    ? Math.max(0, Math.min(20, Math.floor(rawClearLines)))
    : 1;

  const inspect = inspectTmuxPane({ pane, socket, env, locale: options?.locale, tmuxBin, runner });
  if (!inspect.ok) {
    return {
      ok: false,
      injected: false,
      sent: false,
      clearedLines: 0,
      pane,
      currentCommand: inspect.currentCommand,
      reason: inspect.reason,
      detail: inspect.detail,
    };
  }
  if (!forcePane && !inspect.allowed) {
    return {
      ok: false,
      injected: false,
      sent: false,
      clearedLines: 0,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'unsafe_pane_command',
      detail: inspect.detail,
    };
  }

  // 1) 在写入前按原草稿行数发送 Ctrl+E / Ctrl+U 清空旧输入，避免新旧文本拼接
  if (clearLines > 0) {
    const clearKeys = ['C-e', 'C-u'];
    for (let i = 1; i < clearLines; i += 1) {
      clearKeys.push('BSpace', 'C-e', 'C-u');
    }
    const clearArgs = withTmuxSocket(socket, ['send-keys', '-t', pane, ...clearKeys]);
    const clearRes = runner(tmuxBin, clearArgs, { env, timeoutMs: 3000 });
    if (clearRes.error || clearRes.status !== 0) {
      return {
        ok: false,
        injected: false,
        sent: false,
        clearedLines: 0,
        pane,
        currentCommand: inspect.currentCommand,
        reason: 'clear_line_failed',
        detail: (clearRes.stderr || clearRes.error?.message || t('cli.tmux.clearFailed', undefined, localeOpts)).trim(),
      };
    }
    const clearDelayMs = typeof options?.clearDelayMs === 'number' ? options.clearDelayMs : 25;
    if (clearDelayMs > 0) {
      sleepSyncMs(clearDelayMs);
    }
  }

  // 2) 通过独立临时命名缓冲区 + Bracketed Paste 填入新提示词，避免污染用户 tmux 剪贴板
  const bufferName = `agy-np-opt-${process.pid}`;
  const loadArgs = withTmuxSocket(socket, ['load-buffer', '-b', bufferName, '-']);
  const loadRes = runner(tmuxBin, loadArgs, { input: promptText, env, timeoutMs: 3000 });
  if (loadRes.error || loadRes.status !== 0) {
    return {
      ok: false,
      injected: false,
      sent: false,
      clearedLines: clearLines,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'load_buffer_failed',
      detail: (loadRes.stderr || loadRes.error?.message || t('cli.tmux.loadBufferFailed', undefined, localeOpts)).trim(),
    };
  }

  const pasteArgs = withTmuxSocket(socket, [
    'paste-buffer',
    '-d',
    '-p',
    '-b',
    bufferName,
    '-t',
    pane,
  ]);
  const pasteRes = runner(tmuxBin, pasteArgs, { env, timeoutMs: 3000 });
  if (pasteRes.error || pasteRes.status !== 0) {
    runner(tmuxBin, withTmuxSocket(socket, ['delete-buffer', '-b', bufferName]), { env, timeoutMs: 2000 });
    return {
      ok: false,
      injected: false,
      sent: false,
      clearedLines: clearLines,
      pane,
      currentCommand: inspect.currentCommand,
      reason: 'paste_buffer_failed',
      detail: (pasteRes.stderr || pasteRes.error?.message || t('cli.tmux.pasteBufferFailed', undefined, localeOpts)).trim(),
    };
  }

  let sent = false;
  if (send) {
    const delayMs = typeof options?.sendDelayMs === 'number' ? options.sendDelayMs : 50;
    if (delayMs > 0) {
      sleepSyncMs(delayMs);
    }
    const enterArgs = withTmuxSocket(socket, ['send-keys', '-t', pane, 'Enter']);
    const enterRes = runner(tmuxBin, enterArgs, { env, timeoutMs: 3000 });
    if (enterRes.error || enterRes.status !== 0) {
      return {
        ok: false,
        injected: true,
        sent: false,
        clearedLines: clearLines,
        pane,
        currentCommand: inspect.currentCommand,
        reason: 'send_enter_failed',
        detail: (enterRes.stderr || enterRes.error?.message || t('cli.tmux.sendEnterFailed', undefined, localeOpts)).trim(),
      };
    }
    sent = true;
  }

  return {
    ok: true,
    injected: true,
    sent,
    clearedLines: clearLines,
    pane,
    currentCommand: inspect.currentCommand,
  };
}
