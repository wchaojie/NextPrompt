/**
 * 插件配置管理模块：负责数据目录解析、默认配置、模型白名单、严格校验与原子读写。
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  ALLOWED_LANGUAGES,
  LOCALE_NATIVE_NAMES,
  SUPPORTED_LOCALES,
  formatLanguageLabel,
  normalizeLanguageSetting,
  resolveLocale,
  t,
} from './i18n.mjs';

/** 默认预测模型（用户指定默认使用 Gemini Helium Low） */
export const DEFAULT_MODEL = 'gemini-helium-low';

/** 默认模型不可用时的顺序降级候选列表 */
export const FALLBACK_MODELS = [
  'gemini-helium-medium',
  'gemini-4-hydrogen-low',
];

/** 纯标题模式默认轻量模型（默认使用 Gemini Helium Low） */
export const DEFAULT_TITLE_MODEL = 'gemini-helium-low';

/** 纯标题模式默认模型不可用时的顺序降级候选列表 */
export const TITLE_FALLBACK_MODELS = [
  'gemini-4-carbon-low',
  'gemini-4-hydrogen-low',
];

/** 模型标识符安全正则，防止命令参数注入 */
export const MODEL_ID_PATTERN = /^[a-z0-9][a-z0-9._-]{1,63}$/i;

/** 供 UI 下拉展示的可选模型列表 */
export const AVAILABLE_MODELS = Object.freeze([
  Object.freeze({ id: 'gemini-helium-low', label: 'Gemini Helium (Low · 推荐)' }),
  Object.freeze({ id: 'gemini-helium-medium', label: 'Gemini Helium (Medium)' }),
  Object.freeze({ id: 'gemini-helium-high', label: 'Gemini Helium (High)' }),
  Object.freeze({ id: 'gemini-4-hydrogen-low', label: 'Gemini Hydrogen (Low · 极速)' }),
  Object.freeze({ id: 'gemini-4-carbon-low', label: 'Gemini Carbon (Low)' }),
]);

/** macOS 悬浮窗默认全局快捷键映射（空字符串表示禁用） */
export const DEFAULT_OVERLAY_SHORTCUTS = Object.freeze({
  fillSuggestion: 'cmd',
  sendSuggestion: 'rcmd+ropt',
  tabApp: 'rcmd+a',
  tabCli: 'rcmd+c',
  tabIde: 'rcmd+i',
  historyBack: 'rcmd+left',
  historyForward: 'rcmd+right',
  clearHistory: 'rcmd+backspace',
  togglePause: 'rcmd+p',
  regenerate: 'rcmd+r',
  toggleCompactMode: 'rcmd+m',
  toggleHorizontalLayout: 'rcmd+l',
  cycleAppearanceMode: 'rcmd+d',
  toggleAlwaysVisible: 'rcmd+t',
  toggleCollapsed: 'rcmd+h',
});

/** 仅配置修饰键前缀（配合数字 1/2/3）的快捷键动作键名集合 */
const MODIFIER_ONLY_SHORTCUT_KEYS = new Set([
  'fillSuggestion',
  'sendSuggestion',
]);

/** 允许的快捷键动作键名白名单 */
const ALLOWED_SHORTCUT_KEYS = new Set(Object.keys(DEFAULT_OVERLAY_SHORTCUTS));

/** 允许的快捷键修饰键 token（区分左/右 Command 与 Option） */
const ALLOWED_SHORTCUT_MODIFIERS = new Set([
  'ctrl',
  'shift',
  'cmd',
  'lcmd',
  'rcmd',
  'opt',
  'lopt',
  'ropt',
]);

/** 允许的快捷键主键 token（与 macOS HIToolbox 键码一一对应） */
const ALLOWED_SHORTCUT_KEYS_TOKENS = new Set([
  ...'abcdefghijklmnopqrstuvwxyz'.split(''),
  ...'0123456789'.split(''),
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12',
  'left', 'right', 'up', 'down',
  'backspace', 'delete', 'enter', 'space', 'tab',
  'minus', 'equal', 'bracketleft', 'bracketright', 'backslash',
  'semicolon', 'quote', 'comma', 'period', 'slash', 'grave',
]);

/** 功能键集合（可不带修饰键单独绑定） */
const FUNCTION_KEY_TOKENS = new Set([
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12',
]);

/** 插件默认配置 */
export const DEFAULT_CONFIG = Object.freeze({
  language: 'auto',
  enabled: true,
  overlayEnabled: true,
  enableCombinedTitle: true,
  titleEnabled: true,
  titleEnableCli: true,
  titleModel: DEFAULT_TITLE_MODEL,
  titleAllowPbtxtFallback: true,
  model: DEFAULT_MODEL,
  suggestionCount: 3,
  recentTurns: 5,
  maxContextChars: 12000,
  modelTimeoutSeconds: 45,
  maxParallelWorkers: 2,
  quotaRefreshMinutes: 5,
  overlayOpacity: 0.78,
  overlayScale: 1.0,
  overlayGlassEnabled: true,
  overlaySyncFocusedConversation: true,
  overlayShortcuts: DEFAULT_OVERLAY_SHORTCUTS,
});

/** 受支持的配置字段白名单 */
const ALLOWED_CONFIG_KEYS = new Set([
  'language',
  'enabled',
  'overlayEnabled',
  'enableCombinedTitle',
  'titleEnabled',
  'titleEnableCli',
  'titleModel',
  'titleAllowPbtxtFallback',
  'model',
  'suggestionCount',
  'recentTurns',
  'maxContextChars',
  'modelTimeoutSeconds',
  'maxParallelWorkers',
  'quotaRefreshMinutes',
  'overlayOpacity',
  'overlayScale',
  'overlayGlassEnabled',
  'overlaySyncFocusedConversation',
  'overlayShortcuts',
  'agyBin',
]);

/**
 * 展开路径开头的波浪号为当前用户主目录。
 * @param {string} rawPath 原始路径字符串
 * @returns {string} 展开后的绝对或规范路径
 */
export function expandHome(rawPath) {
  if (typeof rawPath !== 'string') {
    return '';
  }
  const trimmed = rawPath.trim();
  if (!trimmed) {
    return '';
  }
  if (trimmed === '~') {
    return os.homedir();
  }
  if (trimmed.startsWith('~/') || trimmed.startsWith('~\\')) {
    return path.join(os.homedir(), trimmed.slice(2));
  }
  return trimmed;
}

/**
 * 判断给定路径是否指向 agy CLI 独立的 plugin_data 目录，防止桌面端与 CLI 数据分裂。
 * @param {string} rawPath 待检查路径
 * @returns {boolean} 命中 antigravity-cli/plugin_data 时返回 true
 */
export function isCliScopedPluginDataDir(rawPath) {
  const normalized = String(rawPath || '').replace(/\\/g, '/').toLowerCase();
  return normalized.includes('/.gemini/antigravity-cli/plugin_data')
    || normalized.includes('/antigravity-cli/plugin_data/');
}

/**
 * 返回默认生产环境插件数据目录的绝对路径。
 * @returns {string} 默认生产数据目录路径
 */
export function defaultProductionDataDir() {
  return path.resolve(os.homedir(), '.gemini', 'antigravity', 'plugin_data', 'next-prompt');
}

/**
 * 判断指定数据目录是否指向默认生产目录，且未被隔离环境变量覆写。
 * 用于限制自动懒迁移仅在生产环境触发，防止测试或沙盒脚本吸入宿主机数据。
 * @param {string} dataDir 当前生效的数据目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {boolean} 是默认生产目录返回 true
 */
export function isProductionDataDir(dataDir, env = process.env) {
  if (typeof env?.NEXT_PROMPT_DATA === 'string' && env.NEXT_PROMPT_DATA.trim()) {
    return false;
  }
  if (typeof env?.AGY_NEXT_PROMPT_DATA === 'string' && env.AGY_NEXT_PROMPT_DATA.trim()) {
    return false;
  }
  if (typeof env?.AGY_TITLE_DATA === 'string' && env.AGY_TITLE_DATA.trim()) {
    return false;
  }
  if (typeof dataDir !== 'string' || !dataDir.trim()) {
    return false;
  }
  return path.resolve(expandHome(dataDir)) === defaultProductionDataDir();
}

/**
 * 按优先级解析插件数据目录。
 * 优先级：cliDataDir（跳过 CLI 私有目录） > NEXT_PROMPT_DATA / AGY_NEXT_PROMPT_DATA > PLUGIN_DATA（跳过 CLI 私有目录） > ~/.gemini/antigravity/plugin_data/next-prompt。
 * 这样桌面端、agy CLI、MCP 面板与 Swift 悬浮窗始终共享同一份配置与会话状态。
 * @param {string} [cliDataDir] 命令行显式传入的数据目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} 解析后的绝对数据目录路径
 */
export function resolveDataDir(cliDataDir, env = process.env) {
  const candidates = [
    { value: cliDataDir, skipCliScoped: true },
    { value: env?.NEXT_PROMPT_DATA, skipCliScoped: false },
    { value: env?.AGY_NEXT_PROMPT_DATA, skipCliScoped: false },
    { value: env?.PLUGIN_DATA, skipCliScoped: true },
  ];
  for (const item of candidates) {
    const candidate = item.value;
    if (typeof candidate === 'string') {
      const trimmed = candidate.trim();
      if (trimmed && !/\$\{[^}]+\}/.test(trimmed)) {
        if (item.skipCliScoped && isCliScopedPluginDataDir(trimmed)) {
          continue;
        }
        return path.resolve(expandHome(trimmed));
      }
    }
  }
  return defaultProductionDataDir();
}

/**
 * 校验并规范化界面语言配置项（允许 'auto' 或 8 种内置语种代码）。
 * @param {unknown} language 待校验的语言配置值
 * @returns {string} 规范化的语言配置值
 * @throws {Error} 非受支持语言值时抛出异常
 */
export function validateLanguage(language) {
  const normalized = normalizeLanguageSetting(language);
  if (!normalized) {
    throw new Error(t('backend.config.languageInvalid', { value: String(language ?? '(empty)') }));
  }
  return normalized;
}

/**
 * 校验模型标识符是否符合安全格式，防止非法字符或命令注入。
 * @param {unknown} model 待校验的模型标识
 * @returns {string} 合法的模型标识字符串
 * @throws {Error} 模型名称为空或不符合安全正则时抛出异常
 */
export function validateModelId(model) {
  if (typeof model !== 'string') {
    throw new Error(t('backend.config.modelString'));
  }
  const trimmed = model.trim();
  if (!MODEL_ID_PATTERN.test(trimmed)) {
    throw new Error(t('backend.config.modelInvalid', { value: trimmed || '(empty)' }));
  }
  return trimmed;
}

/**
 * 校验整数配置项是否在允许范围内。
 * @param {unknown} value 待校验值
 * @param {string} name 字段名
 * @param {number} min 最小值（含）
 * @param {number} max 最大值（含）
 * @returns {number} 合法整数值
 * @throws {Error} 非整数或越界时抛出异常
 */
function validateIntRange(value, name, min, max) {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < min || value > max) {
    throw new Error(t('backend.config.intRange', { name, min, max }));
  }
  return value;
}

/**
 * 校验浮点数值配置项是否在允许范围内。
 * @param {unknown} value 待校验值
 * @param {string} name 字段名
 * @param {number} min 最小值（含）
 * @param {number} max 最大值（含）
 * @returns {number} 合法浮点数值
 * @throws {Error} 非有限数值或越界时抛出异常
 */
function validateNumberRange(value, name, min, max) {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < min || value > max) {
    throw new Error(t('backend.config.numberRange', { name, min, max }));
  }
  return value;
}

/**
 * 校验并规范化单条快捷键字符串（支持空串禁用、区分左右 Command/Option）。
 * @param {unknown} value 原始快捷键字符串
 * @param {string} actionKey 动作键名
 * @param {boolean} modifiersOnly 是否仅允许修饰键（用于 1/2/3 建议操作）
 * @returns {string} 规范排序后的快捷键字符串（禁用返回 ""）
 * @throws {Error} 语法、键名或修饰键组合非法时抛出异常
 */
export function normalizeShortcutValue(value, actionKey, modifiersOnly = false) {
  if (typeof value !== 'string') {
    throw new Error(t('backend.config.shortcutString', { actionKey }));
  }
  const trimmed = value.trim().toLowerCase();
  if (!trimmed) {
    return '';
  }
  const rawTokens = trimmed.split('+').map(
    /**
     * 去除单个按键 token 两侧空白。
     * @param {string} token 原始 token
     * @returns {string} 清理后的 token
     */
    (token) => token.trim(),
  );
  if (rawTokens.some((token) => !token)) {
    throw new Error(t('backend.config.shortcutFormat', { actionKey, value }));
  }

  let hasCtrl = false;
  let hasShift = false;
  let cmdKind = '';
  let optKind = '';
  let mainKey = '';

  for (const token of rawTokens) {
    if (ALLOWED_SHORTCUT_MODIFIERS.has(token)) {
      if (token === 'ctrl') {
        hasCtrl = true;
      } else if (token === 'shift') {
        hasShift = true;
      } else if (token === 'cmd' || token === 'lcmd' || token === 'rcmd') {
        if (cmdKind && cmdKind !== token) {
          throw new Error(t('backend.config.shortcutMultiCmd', { actionKey }));
        }
        cmdKind = token;
      } else if (token === 'opt' || token === 'lopt' || token === 'ropt') {
        if (optKind && optKind !== token) {
          throw new Error(t('backend.config.shortcutMultiOpt', { actionKey }));
        }
        optKind = token;
      }
      continue;
    }

    if (ALLOWED_SHORTCUT_KEYS_TOKENS.has(token)) {
      if (modifiersOnly) {
        throw new Error(t('backend.config.shortcutModifiersOnly', { actionKey }));
      }
      if (mainKey) {
        throw new Error(t('backend.config.shortcutSingleKey', { actionKey }));
      }
      mainKey = token;
      continue;
    }

    throw new Error(t('backend.config.shortcutUnsupportedKey', { actionKey, token }));
  }

  const ordered = [];
  if (hasCtrl) ordered.push('ctrl');
  if (hasShift) ordered.push('shift');
  if (cmdKind) ordered.push(cmdKind);
  if (optKind) ordered.push(optKind);

  if (modifiersOnly) {
    if (ordered.length === 0) {
      throw new Error(t('backend.config.shortcutNeedModifier', { actionKey }));
    }
    return ordered.join('+');
  }

  if (!mainKey) {
    throw new Error(t('backend.config.shortcutNeedMainKey', { actionKey }));
  }
  if (ordered.length === 0 && !FUNCTION_KEY_TOKENS.has(mainKey)) {
    throw new Error(t('backend.config.shortcutNeedModifier', { actionKey }));
  }
  ordered.push(mainKey);
  return ordered.join('+');
}

/**
 * 校验并规范化完整的悬浮窗快捷键映射，并检测重复与数字键冲突。
 * @param {unknown} raw 原始快捷键配置对象（允许缺省或仅含部分键）
 * @returns {Record<string, string>} 规范化后的完整快捷键映射
 * @throws {Error} 字段非法或存在快捷键冲突时抛出异常
 */
export function validateOverlayShortcuts(raw) {
  if (raw !== undefined && (raw === null || typeof raw !== 'object' || Array.isArray(raw))) {
    throw new Error(t('backend.config.shortcutsObject'));
  }
  const source = raw && typeof raw === 'object' ? raw : {};
  const result = {};

  for (const key of ALLOWED_SHORTCUT_KEYS) {
    const rawVal = source[key] !== undefined ? source[key] : DEFAULT_OVERLAY_SHORTCUTS[key];
    result[key] = normalizeShortcutValue(rawVal, key, MODIFIER_ONLY_SHORTCUT_KEYS.has(key));
  }

  // 检测填入建议与发送建议之间的修饰键冲突
  if (result.fillSuggestion && result.sendSuggestion && result.fillSuggestion === result.sendSuggestion) {
    throw new Error(t('backend.config.shortcutsConflictFillSend'));
  }

  // 检测 13 项普通快捷键之间的重复，以及与数字建议快捷键 1/2/3 的冲突
  const usedCombos = new Map();
  for (const key of ALLOWED_SHORTCUT_KEYS) {
    if (MODIFIER_ONLY_SHORTCUT_KEYS.has(key)) {
      continue;
    }
    const combo = result[key];
    if (!combo) {
      continue;
    }
    if (usedCombos.has(combo)) {
      throw new Error(t('backend.config.shortcutsConflictDup', { key, other: usedCombos.get(combo), combo }));
    }
    usedCombos.set(combo, key);

    const parts = combo.split('+');
    const mainKey = parts[parts.length - 1];
    const modPrefix = parts.slice(0, -1).join('+');
    if (mainKey === '1' || mainKey === '2' || mainKey === '3') {
      if (result.fillSuggestion && modPrefix === result.fillSuggestion) {
        throw new Error(t('backend.config.shortcutsConflictOverlap', { key, other: 'fillSuggestion', combo }));
      }
      if (result.sendSuggestion && modPrefix === result.sendSuggestion) {
        throw new Error(t('backend.config.shortcutsConflictOverlap', { key, other: 'sendSuggestion', combo }));
      }
    }
  }

  return result;
}

/**
 * 将原始配置与默认配置合并并执行完整字段校验。
 * @param {Record<string, unknown>} [raw={}] 原始配置对象
 * @returns {Record<string, unknown>} 校验通过的规范配置对象
 * @throws {Error} 任意字段类型或范围不合法时抛出异常
 */
export function validateConfig(raw = {}) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new Error(t('backend.config.mustBeObject'));
  }
  const merged = { ...DEFAULT_CONFIG };
  for (const [key, value] of Object.entries(raw)) {
    if (ALLOWED_CONFIG_KEYS.has(key) && value !== undefined) {
      merged[key] = value;
    }
  }

  // 兼容旧磁盘配置：缺失 titleEnabled 时回退读取 enableCombinedTitle，反之亦然
  const hasExplicitTitleEnabled = raw.titleEnabled !== undefined;
  const hasExplicitCombinedTitle = raw.enableCombinedTitle !== undefined;
  if (!hasExplicitTitleEnabled && hasExplicitCombinedTitle) {
    merged.titleEnabled = raw.enableCombinedTitle;
  } else if (hasExplicitTitleEnabled && !hasExplicitCombinedTitle) {
    merged.enableCombinedTitle = raw.titleEnabled;
  } else if (hasExplicitTitleEnabled && hasExplicitCombinedTitle) {
    merged.enableCombinedTitle = raw.titleEnabled;
  }

  const boolFields = [
    'enabled',
    'overlayEnabled',
    'enableCombinedTitle',
    'titleEnabled',
    'titleEnableCli',
    'titleAllowPbtxtFallback',
    'overlayGlassEnabled',
    'overlaySyncFocusedConversation',
  ];
  for (const field of boolFields) {
    if (typeof merged[field] !== 'boolean') {
      throw new Error(t('backend.config.mustBeBoolean', { name: field }));
    }
  }

  const normalized = {
    language: validateLanguage(merged.language),
    enabled: merged.enabled,
    overlayEnabled: merged.overlayEnabled,
    enableCombinedTitle: merged.titleEnabled,
    titleEnabled: merged.titleEnabled,
    titleEnableCli: merged.titleEnableCli,
    titleModel: validateModelId(merged.titleModel),
    titleAllowPbtxtFallback: merged.titleAllowPbtxtFallback,
    overlayGlassEnabled: merged.overlayGlassEnabled,
    overlaySyncFocusedConversation: merged.overlaySyncFocusedConversation,
    model: validateModelId(merged.model),
    suggestionCount: validateIntRange(merged.suggestionCount, 'suggestionCount', 1, 3),
    recentTurns: validateIntRange(merged.recentTurns, 'recentTurns', 2, 8),
    maxContextChars: validateIntRange(merged.maxContextChars, 'maxContextChars', 2000, 40000),
    modelTimeoutSeconds: validateIntRange(merged.modelTimeoutSeconds, 'modelTimeoutSeconds', 5, 180),
    maxParallelWorkers: validateIntRange(merged.maxParallelWorkers, 'maxParallelWorkers', 1, 8),
    quotaRefreshMinutes: validateIntRange(merged.quotaRefreshMinutes, 'quotaRefreshMinutes', 1, 60),
    overlayOpacity: validateNumberRange(merged.overlayOpacity, 'overlayOpacity', 0.3, 1.0),
    overlayScale: validateNumberRange(merged.overlayScale, 'overlayScale', 0.8, 1.2),
    overlayShortcuts: validateOverlayShortcuts(merged.overlayShortcuts),
  };

  if (merged.agyBin !== undefined && merged.agyBin !== null && merged.agyBin !== '') {
    if (typeof merged.agyBin !== 'string' || !merged.agyBin.trim()) {
      throw new Error(t('backend.config.agyBinNonEmpty'));
    }
    normalized.agyBin = merged.agyBin.trim();
  }

  return normalized;
}

/**
 * 以同目录临时文件 + rename 的方式原子写入 JSON 文件，防止并发读写损坏。
 * @param {string} filePath 目标文件路径
 * @param {unknown} data 待序列化的 JSON 数据
 */
export function atomicWriteJsonSync(filePath, data) {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true });
  const tempName = `.${path.basename(filePath)}.${process.pid}.${crypto.randomBytes(6).toString('hex')}.tmp`;
  const tempPath = path.join(dir, tempName);
  const content = `${JSON.stringify(data, null, 2)}\n`;
  let fd = null;
  try {
    fd = fs.openSync(tempPath, 'wx', 0o600);
    fs.writeFileSync(fd, content, 'utf8');
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = null;
    fs.renameSync(tempPath, filePath);
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        // 忽略关闭句柄异常
      }
    }
    if (fs.existsSync(tempPath)) {
      try {
        fs.unlinkSync(tempPath);
      } catch {
        // 忽略临时文件清理异常
      }
    }
  }
}

/**
 * 安全读取 JSON 对象文件；文件不存在时返回默认值。
 * @param {string} filePath 目标文件路径
 * @param {Record<string, unknown>} [fallback={}] 文件不存在时的默认对象
 * @returns {Record<string, unknown>} 解析得到的对象
 * @throws {Error} 文件内容不是合法 JSON 对象时抛出异常
 */
export function readJsonObjectSync(filePath, fallback = {}) {
  if (!fs.existsSync(filePath)) {
    return { ...fallback };
  }
  const text = fs.readFileSync(filePath, 'utf8');
  if (!text.trim()) {
    return { ...fallback };
  }
  const parsed = JSON.parse(text);
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error(t('backend.config.jsonMustBeObject', { path: filePath }));
  }
  return parsed;
}

/**
 * 返回指定数据目录下的配置文件路径。
 * @param {string} dataDir 插件数据目录
 * @returns {string} config.json 的绝对路径
 */
export function configFilePath(dataDir) {
  return path.join(dataDir, 'config.json');
}

/**
 * 从数据目录加载并校验插件配置；配置文件不存在时返回默认配置。
 * @param {string} dataDir 插件数据目录
 * @returns {Record<string, unknown>} 校验后的完整配置对象
 */
export function loadConfig(dataDir) {
  const filePath = configFilePath(dataDir);
  if (!fs.existsSync(filePath)) {
    return {
      ...DEFAULT_CONFIG,
      overlayShortcuts: { ...DEFAULT_OVERLAY_SHORTCUTS },
    };
  }
  const raw = readJsonObjectSync(filePath, {});
  return validateConfig(raw);
}

/**
 * 将部分配置补丁合并到现有配置，校验通过后原子落盘。
 * @param {string} dataDir 插件数据目录
 * @param {Record<string, unknown>} patch 需要更新的配置字段
 * @returns {Record<string, unknown>} 更新后的完整配置对象
 */
export function saveConfigPatch(dataDir, patch) {
  if (!patch || typeof patch !== 'object' || Array.isArray(patch)) {
    throw new Error(t('backend.config.patchMustBeObject'));
  }
  const current = loadConfig(dataDir);
  const nextRaw = { ...current };
  const hasPatchTitleEnabled = patch.titleEnabled !== undefined;
  const hasPatchCombinedTitle = patch.enableCombinedTitle !== undefined;
  for (const [key, value] of Object.entries(patch)) {
    if (!ALLOWED_CONFIG_KEYS.has(key) || value === undefined) {
      continue;
    }
    if (key === 'overlayShortcuts' && value && typeof value === 'object' && !Array.isArray(value)) {
      nextRaw.overlayShortcuts = {
        ...DEFAULT_OVERLAY_SHORTCUTS,
        ...(current.overlayShortcuts || {}),
        ...value,
      };
    } else {
      nextRaw[key] = value;
    }
  }
  // 按本次 patch 显式传入的键定向同步 titleEnabled 与兼容别名 enableCombinedTitle，避免旧值反向覆写
  if (hasPatchTitleEnabled) {
    nextRaw.enableCombinedTitle = nextRaw.titleEnabled;
  } else if (hasPatchCombinedTitle) {
    nextRaw.titleEnabled = nextRaw.enableCombinedTitle;
  }
  const validated = validateConfig(nextRaw);
  atomicWriteJsonSync(configFilePath(dataDir), validated);
  return validated;
}

/**
 * 根据目标语种生成本地化的可选模型标签列表。
 * @param {string} locale 生效语种代码
 * @returns {Array<{ id: string, label: string }>} 模型选项列表
 */
export function buildLocalizedAvailableModels(locale) {
  const rec = t('common.modelRecommended', undefined, { locale });
  const fast = t('common.modelFast', undefined, { locale });
  return [
    { id: 'gemini-helium-low', label: `Gemini Helium (Low · ${rec})` },
    { id: 'gemini-helium-medium', label: 'Gemini Helium (Medium)' },
    { id: 'gemini-helium-high', label: 'Gemini Helium (High)' },
    { id: 'gemini-4-hydrogen-low', label: `Gemini Hydrogen (Low · ${fast})` },
    { id: 'gemini-4-carbon-low', label: 'Gemini Carbon (Low)' },
  ];
}

/**
 * 构造返回给前端面板的 settings 字段结构。
 * @param {Record<string, unknown>} config 已校验的插件配置
 * @param {{ env?: NodeJS.ProcessEnv }} [options={}] 可选环境注入
 * @returns {Record<string, unknown>} 符合 PanelPayload 契约的 settings 对象
 */
export function buildSettingsPayload(config, options = {}) {
  const titleEnabled = config.titleEnabled !== undefined
    ? Boolean(config.titleEnabled)
    : config.enableCombinedTitle !== false;
  const language = normalizeLanguageSetting(config.language) || 'auto';
  const systemLocale = resolveLocale('auto', options);
  const resolvedLanguage = language === 'auto' ? systemLocale : language;
  return {
    language,
    resolvedLanguage,
    systemLanguage: systemLocale,
    availableLanguages: ALLOWED_LANGUAGES.map(
      /**
       * 生成包含母语原生名与自动项标签的语言选项条目。
       * @param {string} code 语言配置值
       * @returns {{ id: string, label: string }} 语言选项
       */
      (code) => ({
        id: code,
        label: code === 'auto'
          ? formatLanguageLabel('auto', resolvedLanguage, systemLocale)
          : (LOCALE_NATIVE_NAMES[code] || code),
      }),
    ),
    enabled: Boolean(config.enabled),
    overlayEnabled: config.overlayEnabled !== false,
    overlayGlassEnabled: config.overlayGlassEnabled !== false,
    enableCombinedTitle: titleEnabled,
    titleEnabled,
    titleEnableCli: config.titleEnableCli !== false,
    titleModel: String(config.titleModel || DEFAULT_TITLE_MODEL),
    titleAllowPbtxtFallback: config.titleAllowPbtxtFallback !== false,
    defaultTitleModel: DEFAULT_TITLE_MODEL,
    model: String(config.model),
    suggestionCount: Number(config.suggestionCount),
    quotaRefreshMinutes: Number(config.quotaRefreshMinutes ?? 5),
    overlayShortcuts: {
      ...DEFAULT_OVERLAY_SHORTCUTS,
      ...(config.overlayShortcuts && typeof config.overlayShortcuts === 'object' ? config.overlayShortcuts : {}),
    },
    defaultOverlayShortcuts: { ...DEFAULT_OVERLAY_SHORTCUTS },
    availableModels: buildLocalizedAvailableModels(resolvedLanguage),
  };
}
