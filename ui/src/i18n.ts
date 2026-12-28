/**
 * Antigravity Sidecar 面板前端 i18n 运行时模块：
 * - 词条由 ui/build.mjs 在构建期从 locales/<lang>.json 裁剪（仅含 common 与 ui）并内联注入；
 * - 支持自动探测浏览器/宿主语言、与后端配置热同步、以及一键刷新全部静态 data-i18n DOM 节点。
 */

/** 词条命名空间结构 */
export interface UiLocaleCatalog {
  common: Record<string, string>;
  ui: Record<string, string>;
}

/** 由 ui/build.mjs 通过 esbuild define 注入的 8 语种前端词条表 */
declare const __UI_LOCALES__: Record<string, UiLocaleCatalog>;

/** 受支持的 8 种界面语种代码 */
export const SUPPORTED_LOCALES = [
  "zh-CN",
  "zh-TW",
  "en",
  "ja",
  "ko",
  "es",
  "fr",
  "de",
] as const;

/** 受支持语种类型 */
export type SupportedLocale = (typeof SUPPORTED_LOCALES)[number];

/** 兜底回退语言 */
export const FALLBACK_LOCALE: SupportedLocale = "en";

/** 各语言母语原名 */
export const LOCALE_NATIVE_NAMES: Record<SupportedLocale, string> = {
  "zh-CN": "简体中文",
  "zh-TW": "繁體中文",
  en: "English",
  ja: "日本語",
  ko: "한국어",
  es: "Español",
  fr: "Français",
  de: "Deutsch",
};

let activeLocale: SupportedLocale = detectBrowserLocale();

/**
 * 将原始语言标签归一为受支持的 8 语种之一；未命中返回 null。
 *
 * @param {string | null | undefined} raw 原始语言标签
 * @returns {SupportedLocale | null} 规范化语种代码或 null
 */
export function normalizeLocaleTag(raw: string | null | undefined): SupportedLocale | null {
  if (!raw || typeof raw !== "string") {
    return null;
  }
  const cleaned = raw
    .trim()
    .replace(/\.[a-z0-9_-]+$/i, "")
    .replace(/@.+$/, "")
    .replace(/_/g, "-")
    .toLowerCase();
  if (!cleaned || cleaned === "c" || cleaned === "posix" || cleaned === "auto") {
    return null;
  }
  const parts = cleaned.split("-").filter(Boolean);
  if (parts.length === 0) {
    return null;
  }
  const primary = parts[0];
  if (primary === "zh") {
    const rest = new Set(parts.slice(1));
    if (rest.has("hant") || rest.has("tw") || rest.has("hk") || rest.has("mo")) {
      return "zh-TW";
    }
    return "zh-CN";
  }
  if (primary === "en") return "en";
  if (primary === "ja") return "ja";
  if (primary === "ko") return "ko";
  if (primary === "es") return "es";
  if (primary === "fr") return "fr";
  if (primary === "de") return "de";
  return null;
}

/**
 * 遍历浏览器首选语言列表（navigator.languages / navigator.language）解析默认语种，未命中兜底 en。
 *
 * @returns {SupportedLocale} 解析后的语种代码
 */
export function detectBrowserLocale(): SupportedLocale {
  const candidates: string[] = [];
  if (typeof navigator !== "undefined") {
    if (Array.isArray(navigator.languages)) {
      candidates.push(...navigator.languages);
    }
    if (typeof navigator.language === "string" && navigator.language) {
      candidates.push(navigator.language);
    }
  }
  for (const tag of candidates) {
    const matched = normalizeLocaleTag(tag);
    if (matched) {
      return matched;
    }
  }
  return FALLBACK_LOCALE;
}

/**
 * 返回当前面板生效的语种代码。
 *
 * @returns {SupportedLocale} 当前生效语种
 */
export function getActiveLocale(): SupportedLocale {
  return activeLocale;
}

/**
 * 切换当前生效语种并返回是否发生变更。
 *
 * @param {string | null | undefined} nextRaw 目标语种代码
 * @returns {boolean} 发生语种切换时返回 true
 */
export function setActiveLocale(nextRaw: string | null | undefined): boolean {
  const next = normalizeLocaleTag(nextRaw) ?? FALLBACK_LOCALE;
  if (next === activeLocale) {
    return false;
  }
  activeLocale = next;
  return true;
}

/**
 * 在指定语种词条中按 `namespace.key` 查找翻译模板。
 *
 * @param {SupportedLocale} locale 目标语种
 * @param {string} key 完整词条键名
 * @returns {string | null} 命中模板或 null
 */
function lookupTemplate(locale: SupportedLocale, key: string): string | null {
  const dotIdx = key.indexOf(".");
  if (dotIdx <= 0) {
    return null;
  }
  const ns = key.slice(0, dotIdx) as keyof UiLocaleCatalog;
  const subKey = key.slice(dotIdx + 1);
  const catalog = __UI_LOCALES__[locale];
  const section = catalog?.[ns];
  if (section && typeof section[subKey] === "string") {
    return section[subKey];
  }
  return null;
}

/**
 * 翻译词条并插值 `{param}` 占位符；当前语种缺失时自动回退 en。
 *
 * @param {string} key 词条键名（`common.*` 或 `ui.*`）
 * @param {Record<string, string | number>} [params] 可选插值参数
 * @returns {string} 本地化文本
 */
export function t(key: string, params?: Record<string, string | number>): string {
  let template = lookupTemplate(activeLocale, key);
  if (template === null && activeLocale !== FALLBACK_LOCALE) {
    template = lookupTemplate(FALLBACK_LOCALE, key);
  }
  if (template === null) {
    return key;
  }
  if (!params) {
    return template;
  }
  return template.replace(
    /\{([a-zA-Z0-9_]+)\}/g,
    /**
     * 替换单个命名占位符。
     *
     * @param {string} match 原匹配字符串
     * @param {string} name 参数名
     * @returns {string} 替换后的文本
     */
    (match, name) => (params[name] !== undefined && params[name] !== null ? String(params[name]) : match),
  );
}

/**
 * 将后端枚举形式的 skipReason 映射为当前语言的易读说明。
 *
 * @param {string | undefined} reason 跳过原因枚举码
 * @returns {string} 本地化描述
 */
export function translateSkipReason(reason: string | undefined): string {
  const code = (reason || "").trim();
  if (!code) {
    return "";
  }
  const key = `common.skipReason.${code}`;
  const translated = t(key);
  return translated !== key ? translated : code;
}

/**
 * 格式化 `auto` 语言选项展示文本（如 `跟随系统（简体中文）` / `Auto (English)`）。
 *
 * @param {string | undefined} systemLocale 系统解析出的语种代码
 * @returns {string} 自动选项展示文本
 */
export function formatAutoLanguageLabel(systemLocale: string | undefined): string {
  const target = normalizeLocaleTag(systemLocale) ?? activeLocale;
  const nativeName = LOCALE_NATIVE_NAMES[target] || target;
  return t("common.languageAutoWithLocale", { locale: nativeName });
}

/**
 * 扫描并更新页面中全部声明了 `data-i18n` / `data-i18n-title` / `data-i18n-aria-label` 的静态 DOM 节点，
 * 并同步更新文档根元素 `lang` 属性。
 *
 * @returns {void}
 */
export function applyStaticI18n(): void {
  if (typeof document === "undefined") {
    return;
  }
  document.documentElement.lang = activeLocale;

  document.querySelectorAll<HTMLElement>("[data-i18n]").forEach(
    /**
     * 替换静态节点的文本内容。
     *
     * @param {HTMLElement} el 目标节点
     * @returns {void}
     */
    (el) => {
      const key = el.dataset.i18n;
      if (key) {
        el.textContent = t(key);
      }
    },
  );

  document.querySelectorAll<HTMLElement>("[data-i18n-title]").forEach(
    /**
     * 替换静态节点的 title 悬停提示。
     *
     * @param {HTMLElement} el 目标节点
     * @returns {void}
     */
    (el) => {
      const key = el.dataset.i18nTitle;
      if (key) {
        el.title = t(key);
      }
    },
  );

  document.querySelectorAll<HTMLElement>("[data-i18n-aria-label]").forEach(
    /**
     * 替换静态节点的无障碍标签。
     *
     * @param {HTMLElement} el 目标节点
     * @returns {void}
     */
    (el) => {
      const key = el.dataset.i18nAriaLabel;
      if (key) {
        el.setAttribute("aria-label", t(key));
      }
    },
  );
}
