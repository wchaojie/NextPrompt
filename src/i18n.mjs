/**
 * 多语言（i18n）核心模块：
 * - 统一维护 8 种内置语种（zh-CN / zh-TW / en / ja / ko / es / fr / de）及 auto 自动识别规则；
 * - 遍历系统首选语言列表按语种/脚本归一，全部未命中时兜底回退为 en；
 * - 从单一真相源 locales/<lang>.json 按需加载并缓存词条，支持 {param} 命名占位符插值。
 */
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

/** 词条目录绝对路径（同时兼容 src/i18n.mjs 与 esbuild 打包后的 dist/mcp-server.mjs） */
export const LOCALES_DIR = path.resolve(__dirname, '..', 'locales');

/** 全部受支持的 8 种界面语言代码（顺序即 UI 下拉展示顺序） */
export const SUPPORTED_LOCALES = Object.freeze([
  'zh-CN',
  'zh-TW',
  'en',
  'ja',
  'ko',
  'es',
  'fr',
  'de',
]);

/** config.json 的 language 字段允许值集合 */
export const ALLOWED_LANGUAGES = Object.freeze([
  'auto',
  ...SUPPORTED_LOCALES,
]);

/** 自动识别全部未命中或缺失词条时的兜底回退语言 */
export const FALLBACK_LOCALE = 'en';

/** 各语言的母语原生名称（Endonym），防止误切到陌生语言后无法切回 */
export const LOCALE_NATIVE_NAMES = Object.freeze({
  'zh-CN': '简体中文',
  'zh-TW': '繁體中文',
  en: 'English',
  ja: '日本語',
  ko: '한국어',
  es: 'Español',
  fr: 'Français',
  de: 'Deutsch',
});

/** 词条缓存（按语言代码映射解析后的 JSON 对象） */
const catalogCache = new Map();

/** macOS AppleLanguages 进程级缓存（undefined 表示尚未探测） */
let cachedAppleLanguages;

/**
 * 校验并规范化单个语言标签（兼容 BCP 47、POSIX 与 macOS AppleLanguages 格式）。
 * @param {unknown} raw 原始语言标签（如 zh_HK.UTF-8、zh-Hant-TW、en-GB、ja-JP）
 * @returns {string | null} 命中 8 语种时返回标准代码，否则返回 null
 */
export function normalizeLocaleTag(raw) {
  if (typeof raw !== 'string') {
    return null;
  }
  const cleaned = raw
    .trim()
    .replace(/\.[a-z0-9_-]+$/i, '')
    .replace(/@.+$/, '')
    .replace(/_/g, '-')
    .toLowerCase();
  if (!cleaned || cleaned === 'c' || cleaned === 'posix' || cleaned === 'auto') {
    return null;
  }

  const parts = cleaned.split('-').filter(Boolean);
  if (parts.length === 0) {
    return null;
  }
  const primary = parts[0];
  if (primary === 'zh') {
    const rest = new Set(parts.slice(1));
    if (rest.has('hant') || rest.has('tw') || rest.has('hk') || rest.has('mo')) {
      return 'zh-TW';
    }
    return 'zh-CN';
  }
  if (primary === 'en') return 'en';
  if (primary === 'ja') return 'ja';
  if (primary === 'ko') return 'ko';
  if (primary === 'es') return 'es';
  if (primary === 'fr') return 'fr';
  if (primary === 'de') return 'de';
  return null;
}

/**
 * 校验 config.json 中的 language 配置值是否合法并规范化大小写。
 * @param {unknown} value 待校验配置值
 * @returns {string | null} 返回 'auto' 或受支持的标准语种代码；非法返回 null
 */
export function normalizeLanguageSetting(value) {
  if (typeof value !== 'string') {
    return null;
  }
  const trimmed = value.trim();
  if (!trimmed) {
    return null;
  }
  if (trimmed.toLowerCase() === 'auto') {
    return 'auto';
  }
  // 严格匹配标准语种代码（允许大小写宽容，如 zh-cn -> zh-CN）
  const lower = trimmed.toLowerCase();
  for (const locale of SUPPORTED_LOCALES) {
    if (locale.toLowerCase() === lower) {
      return locale;
    }
  }
  return null;
}

/**
 * 在 macOS 上通过 `defaults read -g AppleLanguages` 读取用户系统首选语言列表（带进程级缓存与超时保护）。
 * @returns {string[]} 解析得到的系统首选语言代码数组（非 macOS 或失败时返回空数组）
 */
function readMacAppleLanguages() {
  if (cachedAppleLanguages !== undefined) {
    return cachedAppleLanguages;
  }
  if (process.platform !== 'darwin') {
    cachedAppleLanguages = [];
    return cachedAppleLanguages;
  }
  try {
    const stdout = execFileSync('/usr/bin/defaults', ['read', '-g', 'AppleLanguages'], {
      encoding: 'utf8',
      timeout: 500,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const matches = [];
    const regex = /"([^"]+)"|([A-Za-z]{2,3}(?:[-_][A-Za-z0-9]+)*)/g;
    let m;
    while ((m = regex.exec(stdout)) !== null) {
      const token = (m[1] || m[2] || '').trim();
      if (token) {
        matches.push(token);
      }
    }
    cachedAppleLanguages = matches;
  } catch {
    cachedAppleLanguages = [];
  }
  return cachedAppleLanguages;
}

/**
 * 清除内部缓存（仅用于单元测试环境重置）。
 */
export function resetI18nCacheForTests() {
  catalogCache.clear();
  cachedAppleLanguages = undefined;
}

/**
 * 收集当前运行环境的系统首选语言候选列表（按优先级排序）。
 * 优先级：显式覆盖环境变量 NEXT_PROMPT_LANG > LANGUAGE/LC_ALL/LC_MESSAGES/LANG > macOS AppleLanguages > Intl 默认区域。
 * @param {{ env?: NodeJS.ProcessEnv, systemLocales?: string[], readAppleLanguages?: () => string[] }} [options={}] 可选环境注入
 * @returns {string[]} 原始语言候选标签数组
 */
export function detectSystemLanguageCandidates(options = {}) {
  if (Array.isArray(options.systemLocales)) {
    return options.systemLocales;
  }
  const env = options.env || process.env;
  const candidates = [];

  /**
   * 将可能以冒号分隔的环境变量值拆解并推入候选列表。
   * @param {unknown} rawVal 环境变量原始值
   */
  const pushEnv = (rawVal) => {
    if (typeof rawVal !== 'string' || !rawVal.trim()) {
      return;
    }
    for (const part of rawVal.split(':')) {
      const trimmed = part.trim();
      if (trimmed) {
        candidates.push(trimmed);
      }
    }
  };

  pushEnv(env?.NEXT_PROMPT_LANG);
  pushEnv(env?.LANGUAGE);
  pushEnv(env?.LC_ALL);
  pushEnv(env?.LC_MESSAGES);
  pushEnv(env?.LANG);

  // 仅当环境变量尚未命中任何受支持语种时（例如未设置或仅为 C / POSIX / UTF-8），
  // 再补充读取 macOS AppleLanguages，确保与原生悬浮窗 Locale.preferredLanguages 一致
  const hasMatchedEnvLocale = candidates.some(
    /**
     * 检查环境变量候选列表中是否已命中任一受支持语种。
     * @param {string} rawTag 候选语言标签
     * @returns {boolean} 已命中返回 true
     */
    (rawTag) => normalizeLocaleTag(rawTag) !== null,
  );
  if (!hasMatchedEnvLocale) {
    const appleReader = typeof options.readAppleLanguages === 'function'
      ? options.readAppleLanguages
      : readMacAppleLanguages;
    const appleList = appleReader();
    if (Array.isArray(appleList) && appleList.length > 0) {
      candidates.push(...appleList);
    }
  }

  try {
    const intlLocale = Intl.DateTimeFormat().resolvedOptions().locale;
    if (intlLocale) {
      candidates.push(intlLocale);
    }
  } catch {
    // 忽略 Intl 环境异常
  }

  return candidates;
}

/**
 * 遍历系统首选语言列表并解析为受支持的 8 语种之一，全部未命中时兜底回退为 en。
 * @param {{ env?: NodeJS.ProcessEnv, systemLocales?: string[], readAppleLanguages?: () => string[] }} [options={}] 可选环境注入
 * @returns {string} 受支持的标准语种代码
 */
export function detectSystemLocale(options = {}) {
  const candidates = detectSystemLanguageCandidates(options);
  for (const raw of candidates) {
    const matched = normalizeLocaleTag(raw);
    if (matched) {
      return matched;
    }
  }
  return FALLBACK_LOCALE;
}

/**
 * 将配置中的 language（'auto' 或具体语种）解析为最终生效的标准语种代码。
 * @param {unknown} languageSetting 配置中的 language 字段值
 * @param {{ env?: NodeJS.ProcessEnv, systemLocales?: string[], readAppleLanguages?: () => string[] }} [options={}] 可选环境注入
 * @returns {string} 最终生效的标准语种代码
 */
export function resolveLocale(languageSetting = 'auto', options = {}) {
  const normalized = normalizeLanguageSetting(languageSetting);
  if (normalized && normalized !== 'auto') {
    return normalized;
  }
  return detectSystemLocale(options);
}

/**
 * 读取并缓存指定语种的 JSON 词条文件；文件缺失或解析失败时返回空对象。
 * @param {string} locale 标准语种代码
 * @param {string} [localesDir=LOCALES_DIR] 词条目录路径
 * @returns {Record<string, Record<string, string>>} 分命名空间的词条对象
 */
export function loadLocaleCatalog(locale, localesDir = LOCALES_DIR) {
  const cacheKey = `${localesDir}::${locale}`;
  if (catalogCache.has(cacheKey)) {
    return catalogCache.get(cacheKey);
  }
  const filePath = path.join(localesDir, `${locale}.json`);
  try {
    const text = fs.readFileSync(filePath, 'utf8');
    const parsed = JSON.parse(text);
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      catalogCache.set(cacheKey, parsed);
      return parsed;
    }
  } catch {
    // 读取失败时返回空词条，调用方会自动回退到 en
  }
  const empty = {};
  catalogCache.set(cacheKey, empty);
  return empty;
}

/**
 * 在词条对象中按 "namespace.key" 查找原始翻译模板。
 * @param {Record<string, Record<string, string>>} catalog 词条对象
 * @param {string} fullKey 完整键名（如 "backend.config.modelString"）
 * @returns {string | null} 命中的模板字符串或 null
 */
function lookupTemplate(catalog, fullKey) {
  const dotIdx = fullKey.indexOf('.');
  if (dotIdx <= 0) {
    return null;
  }
  const ns = fullKey.slice(0, dotIdx);
  const subKey = fullKey.slice(dotIdx + 1);
  const section = catalog?.[ns];
  if (section && typeof section === 'object' && typeof section[subKey] === 'string') {
    return section[subKey];
  }
  return null;
}

/**
 * 将模板中的 `{param}` 占位符替换为具体值。
 * @param {string} template 原始翻译模板
 * @param {Record<string, unknown>} [params] 占位符参数表
 * @returns {string} 插值后的文本
 */
export function interpolate(template, params) {
  if (!params || typeof params !== 'object') {
    return template;
  }
  return template.replace(
    /\{([a-zA-Z0-9_]+)\}/g,
    /**
     * 替换单个命名占位符；参数缺失时保留原占位符便于排查。
     * @param {string} match 完整匹配串
     * @param {string} key 占位符键名
     * @returns {string} 替换后的字符串
     */
    (match, key) => (params[key] !== undefined && params[key] !== null ? String(params[key]) : match),
  );
}

/**
 * 翻译指定键名的词条（缺失时自动回退 en，再缺失返回原键名）。
 * @param {string} key 完整词条键名（形如 `namespace.key`）
 * @param {Record<string, unknown>} [params] 可选插值参数
 * @param {{ locale?: string, language?: string, config?: { language?: string }, env?: NodeJS.ProcessEnv, systemLocales?: string[], localesDir?: string }} [options={}] 语种选项
 * @returns {string} 本地化后的文本
 */
export function t(key, params, options = {}) {
  const locale = options.locale
    ? resolveLocale(options.locale, options)
    : resolveLocale(options.language ?? options.config?.language ?? 'auto', options);
  const dir = options.localesDir || LOCALES_DIR;

  let template = lookupTemplate(loadLocaleCatalog(locale, dir), key);
  if (template === null && locale !== FALLBACK_LOCALE) {
    template = lookupTemplate(loadLocaleCatalog(FALLBACK_LOCALE, dir), key);
  }
  if (template === null) {
    return key;
  }
  return interpolate(template, params);
}

/**
 * 创建一个绑定特定语种（或配置）的便捷翻译函数。
 * @param {string | { language?: string }} [localeOrConfig='auto'] 语种代码、'auto' 或配置对象
 * @param {{ env?: NodeJS.ProcessEnv, systemLocales?: string[], localesDir?: string }} [options={}] 环境选项
 * @returns {{ locale: string, t: (key: string, params?: Record<string, unknown>) => string }} 包含生效语种与翻译函数的对象
 */
export function createTranslator(localeOrConfig = 'auto', options = {}) {
  const setting = typeof localeOrConfig === 'string'
    ? localeOrConfig
    : (localeOrConfig?.language ?? 'auto');
  const locale = resolveLocale(setting, options);
  return {
    locale,
    /**
     * 使用当前绑定的语种翻译词条。
     * @param {string} key 词条键名
     * @param {Record<string, unknown>} [params] 插值参数
     * @returns {string} 本地化文本
     */
    t: (key, params) => t(key, params, { locale, localesDir: options.localesDir }),
  };
}

/**
 * 将后端枚举形式的 skipReason 映射为当前语言的易读说明。
 * @param {string} [reason] 跳过原因枚举码
 * @param {string} [locale] 目标语种代码
 * @returns {string} 本地化后的跳过原因
 */
export function translateSkipReason(reason, locale) {
  const code = String(reason || '').trim() || 'unspecified';
  const key = `common.skipReason.${code}`;
  const resolved = t(key, undefined, { locale });
  if (resolved !== key) {
    return resolved;
  }
  return code;
}

/**
 * 返回指定语言在下拉列表中的展示名（母语原名；auto 时附带当前解析语种）。
 * @param {string} langCode 配置项语言值（'auto' 或 8 语种代码）
 * @param {string} [uiLocale] 当前界面生效语种
 * @param {string} [resolvedAutoLocale] auto 模式下解析到的系统语种
 * @returns {string} 展示文案
 */
export function formatLanguageLabel(langCode, uiLocale, resolvedAutoLocale) {
  if (langCode === 'auto') {
    const autoTarget = resolvedAutoLocale || uiLocale || FALLBACK_LOCALE;
    const nativeTarget = LOCALE_NATIVE_NAMES[autoTarget] || autoTarget;
    return t('common.languageAutoWithLocale', { locale: nativeTarget }, { locale: uiLocale || autoTarget });
  }
  return LOCALE_NATIVE_NAMES[langCode] || langCode;
}
