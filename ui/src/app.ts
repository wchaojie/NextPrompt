import {
  App,
  applyDocumentTheme,
  applyHostStyleVariables,
  type McpUiHostContext,
} from "@modelcontextprotocol/ext-apps";
import {
  LOCALE_NATIVE_NAMES,
  SUPPORTED_LOCALES,
  applyStaticI18n,
  detectBrowserLocale,
  formatAutoLanguageLabel,
  getActiveLocale,
  setActiveLocale,
  t,
  translateSkipReason,
} from "./i18n";

/** 由构建脚本从 package.json 注入的当前插件版本号 */
declare const __APP_VERSION__: string;

/** 单条下一步提示词建议结构 */
interface SuggestionItem {
  id: string;
  tag: string;
  prompt: string;
  reason?: string;
}

/** 会话列表摘要结构 */
interface ConversationSummary {
  conversationId: string;
  title: string;
  client: "desktop" | "cli" | "ide";
  status: "idle" | "generating" | "ready" | "error" | "skipped";
  updatedAt: number;
  suggestionCount: number;
}

/** 当前选中/展示会话的详细建议状态 */
interface ActiveThreadState {
  conversationId: string;
  title: string;
  titleLocked?: boolean;
  client: "desktop" | "cli" | "ide";
  status: "idle" | "generating" | "ready" | "error" | "skipped";
  suggestions: SuggestionItem[];
  model: string;
  updatedAt: number;
  durationMs?: number;
  error?: string;
  skipReason?: string;
}

/** 插件配置项结构 */
interface PluginSettings {
  language?: string;
  resolvedLanguage?: string;
  systemLanguage?: string;
  availableLanguages?: Array<{ id: string; label: string }>;
  enabled: boolean;
  enableApp?: boolean;
  enableCli?: boolean;
  enableIde?: boolean;
  overlayEnabled?: boolean;
  overlayGlassEnabled?: boolean;
  overlayOptimizeAnchorEnabled?: boolean;
  enableCombinedTitle?: boolean;
  titleEnabled?: boolean;
  titleEnableCli?: boolean;
  titleModel?: string;
  defaultTitleModel?: string;
  titleAllowPbtxtFallback?: boolean;
  model: string;
  suggestionCount: number;
  quotaRefreshMinutes?: number;
  overlayShortcuts?: Record<string, string>;
  defaultOverlayShortcuts?: Record<string, string>;
  availableModels: Array<{ id: string; label: string }>;
}

/** 悬浮窗全局快捷键单项元数据定义 */
interface ShortcutActionMeta {
  key: string;
  labelKey: string;
  modifiersOnly: boolean;
  defaultValue: string;
}

/** 与 macOS 悬浮窗及后端完全一致的 15 项全局快捷键元数据 */
const SHORTCUT_ACTION_LIST: readonly ShortcutActionMeta[] = [
  { key: "fillSuggestion", labelKey: "common.shortcut.fillSuggestion", modifiersOnly: true, defaultValue: "rcmd" },
  { key: "sendSuggestion", labelKey: "common.shortcut.sendSuggestion", modifiersOnly: true, defaultValue: "rcmd+ropt" },
  { key: "tabApp", labelKey: "common.shortcut.tabApp", modifiersOnly: false, defaultValue: "rcmd+a" },
  { key: "tabCli", labelKey: "common.shortcut.tabCli", modifiersOnly: false, defaultValue: "rcmd+c" },
  { key: "tabIde", labelKey: "common.shortcut.tabIde", modifiersOnly: false, defaultValue: "rcmd+i" },
  { key: "historyBack", labelKey: "common.shortcut.historyBack", modifiersOnly: false, defaultValue: "rcmd+left" },
  { key: "historyForward", labelKey: "common.shortcut.historyForward", modifiersOnly: false, defaultValue: "rcmd+right" },
  { key: "clearHistory", labelKey: "common.shortcut.clearHistory", modifiersOnly: false, defaultValue: "rcmd+backspace" },
  { key: "togglePause", labelKey: "common.shortcut.togglePause", modifiersOnly: false, defaultValue: "rcmd+p" },
  { key: "regenerate", labelKey: "common.shortcut.regenerate", modifiersOnly: false, defaultValue: "rcmd+r" },
  { key: "toggleCompactMode", labelKey: "common.shortcut.toggleCompactMode", modifiersOnly: false, defaultValue: "rcmd+m" },
  { key: "toggleHorizontalLayout", labelKey: "common.shortcut.toggleHorizontalLayout", modifiersOnly: false, defaultValue: "rcmd+l" },
  { key: "cycleAppearanceMode", labelKey: "common.shortcut.cycleAppearanceMode", modifiersOnly: false, defaultValue: "rcmd+d" },
  { key: "toggleAlwaysVisible", labelKey: "common.shortcut.toggleAlwaysVisible", modifiersOnly: false, defaultValue: "rcmd+t" },
  { key: "toggleCollapsed", labelKey: "common.shortcut.toggleCollapsed", modifiersOnly: false, defaultValue: "rcmd+h" },
];

/** 快捷键主键显示符号映射 */
const SHORTCUT_KEY_DISPLAY: Record<string, string> = {
  left: "←",
  right: "→",
  up: "↑",
  down: "↓",
  backspace: "⌫",
  delete: "⌦",
  enter: "↩",
  space: "Space",
  tab: "⇥",
  minus: "-",
  equal: "=",
  bracketleft: "[",
  bracketright: "]",
  backslash: "\\",
  semicolon: ";",
  quote: "'",
  comma: ",",
  period: ".",
  slash: "/",
  grave: "`",
};

/** 浏览器 KeyboardEvent.code 到规范快捷键主键 token 的映射 */
const CODE_TO_SHORTCUT_TOKEN: Record<string, string> = {
  ArrowLeft: "left",
  ArrowRight: "right",
  ArrowUp: "up",
  ArrowDown: "down",
  Backspace: "backspace",
  Delete: "delete",
  Enter: "enter",
  Space: "space",
  Tab: "tab",
  Minus: "minus",
  Equal: "equal",
  BracketLeft: "bracketleft",
  BracketRight: "bracketright",
  Backslash: "backslash",
  Semicolon: "semicolon",
  Quote: "quote",
  Comma: "comma",
  Period: "period",
  Slash: "slash",
  Backquote: "grave",
};

/** MCP Server 返回的统一面板数据载荷 */
interface PanelPayload {
  latestConversationId: string | null;
  active: ActiveThreadState | null;
  recentConversations: ConversationSummary[];
  settings: PluginSettings;
  legacyPluginWarning?: string | null;
  serverTime: number;
}

/** 卡片内联微调编辑状态 */
interface InlineEditorState {
  suggestionId: string;
  conversationId: string;
  draft: string;
  sending: boolean;
}

/** 常规轮询间隔（毫秒） */
const POLL_NORMAL_MS = 2500;
/** 生成中加快轮询间隔（毫秒） */
const POLL_GENERATING_MS = 1200;
/** 底部相对时间刷新间隔（毫秒） */
const RELATIVE_TIME_TICK_MS = 15000;
/** 轻提示默认持续时长（毫秒） */
const TOAST_DURATION_MS = 2200;

/** 按钮内联 SVG 图标集合，遵循严格 CSP 不依赖任何外部资源 */
const ICONS = {
  send: `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="22" y1="2" x2="11" y2="13" /><polygon points="22 2 15 22 11 13 2 9 22 2" /></svg>`,
  edit: `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 20h9" /><path d="M16.5 3.5a2.121 2.121 0 0 1 3 3L7 19l-4 1 1-4 12.5-12.5z" /></svg>`,
  copy: `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="13" height="13" rx="2" ry="2" /><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" /></svg>`,
  check: `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>`,
  sparkles: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3l1.9 4.9L19 9.8l-5.1 1.9L12 16.6l-1.9-4.9L5 9.8l5.1-1.9L12 3z" /><path d="M19 15l.9 2.1L22 18l-2.1.9L19 21l-.9-2.1L16 18l2.1-.9L19 15z" /></svg>`,
  alert: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="10" /><line x1="12" y1="8" x2="12" y2="12" /><line x1="12" y1="16" x2="12.01" y2="16" /></svg>`,
  pause: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="10" /><line x1="10" y1="15" x2="10" y2="9" /><line x1="14" y1="15" x2="14" y2="9" /></svg>`,
};

/** 面板 DOM 节点引用集合 */
interface DomRefs {
  autoStatusBadge: HTMLElement;
  autoStatusText: HTMLElement;
  btnRegenerate: HTMLButtonElement;
  btnDismiss: HTMLButtonElement;
  btnSettings: HTMLButtonElement;
  conversationSelect: HTMLSelectElement;
  historyBanner: HTMLElement;
  btnFollowLatest: HTMLButtonElement;
  capabilityBanner: HTMLElement;
  legacyPluginBanner: HTMLElement;
  legacyPluginBannerText: HTMLElement;
  settingsDrawer: HTMLElement;
  settingLanguage: HTMLSelectElement;
  settingEnabled: HTMLInputElement;
  settingEnableApp: HTMLInputElement;
  settingEnableCli: HTMLInputElement;
  settingEnableIde: HTMLInputElement;
  settingModel: HTMLSelectElement;
  settingCountGroup: HTMLElement;
  settingCombinedTitle: HTMLInputElement;
  settingRowTitleEnableCli: HTMLElement;
  settingTitleEnableCli: HTMLInputElement;
  settingTitleModel: HTMLSelectElement;
  settingOptimizeAnchor: HTMLInputElement;
  settingOverlayGlass: HTMLInputElement;
  settingQuotaRefresh: HTMLSelectElement;
  btnToggleShortcuts: HTMLButtonElement;
  settingShortcutsBadge: HTMLElement;
  btnResetShortcuts: HTMLButtonElement;
  settingShortcutsList: HTMLElement;
  generatingBar: HTMLElement;
  generatingText: HTMLElement;
  pendingRefreshBar: HTMLElement;
  contentRoot: HTMLElement;
  toast: HTMLElement;
  footerMeta: HTMLElement;
}

/** 前端运行时全局状态 */
const uiState = {
  connected: false,
  connectingError: null as string | null,
  canSendMessage: true,
  payload: null as PanelPayload | null,
  /** 手动选择的会话 ID；null 表示自动跟随最新会话 */
  selectedConversationId: null as string | null,
  settingsOpen: true,
  settingsSaving: false,
  shortcutsExpanded: false,
  /** 当前正在录制的快捷键动作键；null 表示未在录制 */
  recordingShortcutKey: null as string | null,
  /** 上次渲染快捷键列表时的签名，避免无变化时重绘打断录制 */
  lastShortcutsSignature: "",
  /** 实时追踪物理左右修饰键按下状态，用于在 WebView 中精确区分左/右 ⌘ 与 ⌥ */
  heldSideModifiers: new Set<string>(),
  regeneratingRequest: false,
  dismissingRequest: false,
  pollInFlight: false,
  pollTimerId: null as number | null,
  relativeTickTimerId: null as number | null,
  toastTimerId: null as number | null,
  /** 递增请求序号，防止旧轮询响应覆盖最新手动切换状态 */
  requestEpoch: 0,
  /** 服务端时间与本地时间偏移量（毫秒） */
  clockOffsetMs: 0,
  /** 上次渲染的下拉选项签名，避免无变更时重绘打断用户展开下拉框 */
  lastSelectSignature: "",
  /** 上次渲染的模型下拉选项签名 */
  lastModelOptionsSignature: "",
  /** 上次渲染的语言下拉选项签名 */
  lastLanguageOptionsSignature: "",
  /** 上次渲染的纯命名模型下拉选项签名 */
  lastTitleModelOptionsSignature: "",
  /** 上次渲染的主内容区签名，避免轮询无变化时抖动 DOM */
  lastContentSignature: "",
  /** 当前打开的内联微调编辑器状态 */
  editor: null as InlineEditorState | null,
  /** 编辑期间后台数据发生变更，待关闭编辑器后立即刷新卡片区 */
  pendingContentRender: false,
};

const APP_VERSION =
  typeof __APP_VERSION__ === "string" && __APP_VERSION__.trim()
    ? __APP_VERSION__.trim()
    : "0.0.0";

const app = new App(
  { name: "next-prompt", version: APP_VERSION },
  {},
  { autoResize: true },
);

const dom = queryDomRefs();

/**
 * 查询并校验页面必需的 DOM 节点，若缺失则提前抛出明确错误。
 *
 * @returns {DomRefs} 面板全部静态 DOM 引用
 */
function queryDomRefs(): DomRefs {
  /**
   * 按 ID 获取单个必填节点。
   *
   * @template T
   * @param {string} id DOM 元素 ID
   * @returns {T} 对应的 DOM 元素
   */
  const mustGet = <T extends HTMLElement>(id: string): T => {
    const el = document.getElementById(id);
    if (!el) {
      throw new Error(`缺少必需的 DOM 节点: #${id}`);
    }
    return el as T;
  };

  return {
    autoStatusBadge: mustGet<HTMLElement>("auto-status-badge"),
    autoStatusText: mustGet<HTMLElement>("auto-status-text"),
    btnRegenerate: mustGet<HTMLButtonElement>("btn-regenerate"),
    btnDismiss: mustGet<HTMLButtonElement>("btn-dismiss"),
    btnSettings: mustGet<HTMLButtonElement>("btn-settings"),
    conversationSelect: mustGet<HTMLSelectElement>("conversation-select"),
    historyBanner: mustGet<HTMLElement>("history-banner"),
    btnFollowLatest: mustGet<HTMLButtonElement>("btn-follow-latest"),
    capabilityBanner: mustGet<HTMLElement>("capability-banner"),
    legacyPluginBanner: mustGet<HTMLElement>("legacy-plugin-banner"),
    legacyPluginBannerText: mustGet<HTMLElement>("legacy-plugin-banner-text"),
    settingsDrawer: mustGet<HTMLElement>("settings-drawer"),
    settingLanguage: mustGet<HTMLSelectElement>("setting-language"),
    settingEnabled: mustGet<HTMLInputElement>("setting-enabled"),
    settingEnableApp: mustGet<HTMLInputElement>("setting-enable-app"),
    settingEnableCli: mustGet<HTMLInputElement>("setting-enable-cli"),
    settingEnableIde: mustGet<HTMLInputElement>("setting-enable-ide"),
    settingModel: mustGet<HTMLSelectElement>("setting-model"),
    settingCountGroup: mustGet<HTMLElement>("setting-count-group"),
    settingCombinedTitle: mustGet<HTMLInputElement>("setting-combined-title"),
    settingRowTitleEnableCli: mustGet<HTMLElement>("setting-row-title-enable-cli"),
    settingTitleEnableCli: mustGet<HTMLInputElement>("setting-title-enable-cli"),
    settingTitleModel: mustGet<HTMLSelectElement>("setting-title-model"),
    settingOptimizeAnchor: mustGet<HTMLInputElement>("setting-optimize-anchor"),
    settingOverlayGlass: mustGet<HTMLInputElement>("setting-overlay-glass"),
    settingQuotaRefresh: mustGet<HTMLSelectElement>("setting-quota-refresh"),
    btnToggleShortcuts: mustGet<HTMLButtonElement>("btn-toggle-shortcuts"),
    settingShortcutsBadge: mustGet<HTMLElement>("setting-shortcuts-badge"),
    btnResetShortcuts: mustGet<HTMLButtonElement>("btn-reset-shortcuts"),
    settingShortcutsList: mustGet<HTMLElement>("setting-shortcuts-list"),
    generatingBar: mustGet<HTMLElement>("generating-bar"),
    generatingText: mustGet<HTMLElement>("generating-text"),
    pendingRefreshBar: mustGet<HTMLElement>("pending-refresh-bar"),
    contentRoot: mustGet<HTMLElement>("content-root"),
    toast: mustGet<HTMLElement>("toast"),
    footerMeta: mustGet<HTMLElement>("footer-meta"),
  };
}

/**
 * 校验未知对象是否符合 PanelPayload 契约结构。
 *
 * @param {unknown} value 待校验的数据对象
 * @returns {value is PanelPayload} 是否为合法的面板载荷
 */
function isPanelPayload(value: unknown): value is PanelPayload {
  if (!value || typeof value !== "object") {
    return false;
  }
  const obj = value as Record<string, unknown>;
  return (
    Array.isArray(obj.recentConversations) &&
    typeof obj.settings === "object" &&
    obj.settings !== null &&
    typeof obj.serverTime === "number"
  );
}

/**
 * 从 MCP 工具调用结果中提取 PanelPayload 与可能的错误信息。
 * 优先读取 `structuredContent`，在兜底场景尝试解析文本内容中的 JSON。
 *
 * @param {unknown} result MCP `callServerTool` 或 `ontoolresult` 返回对象
 * @returns {{ payload: PanelPayload | null; errorText: string | null }} 提取出的载荷与错误说明
 */
function extractPayloadFromToolResult(result: unknown): {
  payload: PanelPayload | null;
  errorText: string | null;
} {
  if (!result || typeof result !== "object") {
    return { payload: null, errorText: null };
  }
  const record = result as Record<string, unknown>;
  const isError = Boolean(record.isError);

  if (isPanelPayload(record.structuredContent)) {
    return {
      payload: record.structuredContent,
      errorText: isError ? extractTextContent(record.content) || t("ui.errorAction") : null,
    };
  }

  const text = extractTextContent(record.content);
  if (isError) {
    return { payload: null, errorText: text || t("ui.errorToolCall") };
  }

  if (text) {
    try {
      const parsed = JSON.parse(text);
      if (isPanelPayload(parsed)) {
        return { payload: parsed, errorText: null };
      }
    } catch {
      // 非 JSON 文本内容忽略，不视为解析失败
    }
  }

  return { payload: null, errorText: null };
}

/**
 * 提取 MCP 结果 `content` 数组中的纯文本内容。
 *
 * @param {unknown} content MCP content 数组
 * @returns {string} 拼接后的文本
 */
function extractTextContent(content: unknown): string {
  if (!Array.isArray(content)) {
    return "";
  }
  return content
    .filter(
      /**
       * 过滤出类型为 text 的内容块。
       *
       * @param {unknown} item 内容块
       * @returns {boolean} 是否为文本块
       */
      (item): item is { type: "text"; text: string } =>
        Boolean(item) &&
        typeof item === "object" &&
        (item as Record<string, unknown>).type === "text" &&
        typeof (item as Record<string, unknown>).text === "string",
    )
    .map(
      /**
       * 取出文本内容。
       *
       * @param {{ text: string }} item 文本块
       * @returns {string} 文本字符串
       */
      (item) => item.text,
    )
    .join("\n")
    .trim();
}

/**
 * 将宿主提供的主题、样式变量与安全区信息同步应用到当前文档。
 *
 * @param {McpUiHostContext | undefined} ctx 宿主上下文
 * @returns {void}
 */
function applyHostContext(ctx: McpUiHostContext | undefined): void {
  if (!ctx) {
    return;
  }
  if (ctx.theme === "dark" || ctx.theme === "light") {
    applyDocumentTheme(ctx.theme);
  }
  if (ctx.styles?.variables) {
    applyHostStyleVariables(ctx.styles.variables);
  }
  if (ctx.safeAreaInsets) {
    const { top, right, bottom, left } = ctx.safeAreaInsets;
    document.body.style.paddingTop = top > 0 ? `${top}px` : "";
    document.body.style.paddingRight = right > 0 ? `${right}px` : "";
    document.body.style.paddingBottom = bottom > 0 ? `${bottom}px` : "";
    document.body.style.paddingLeft = left > 0 ? `${left}px` : "";
  }
}

/**
 * 格式化错误对象为适合向用户展示的简短中文/原文提示。
 *
 * @param {unknown} error 捕获的异常对象
 * @returns {string} 可读错误信息
 */
function formatErrorMessage(error: unknown): string {
  if (error instanceof Error && error.message) {
    return error.message;
  }
  if (typeof error === "string" && error.trim()) {
    return error.trim();
  }
  return t("ui.errorRequestFailed");
}

/**
 * 截断超长标题，避免在窄侧边栏下拉选项中撑开或难以辨认。
 *
 * @param {string} text 原始文本
 * @param {number} maxLen 最大字符长度
 * @returns {string} 截断后的文本
 */
function truncateText(text: string, maxLen: number): string {
  const clean = text.replace(/\s+/g, " ").trim();
  if (clean.length <= maxLen) {
    return clean;
  }
  return `${clean.slice(0, maxLen - 1)}…`;
}

/**
 * 将会话状态枚举转换为紧凑中文标签。
 *
 * @param {ConversationSummary["status"]} status 会话状态
 * @returns {string} 状态文案
 */
function formatStatusLabel(status: ConversationSummary["status"]): string {
  switch (status) {
    case "generating":
      return t("common.status.generating");
    case "ready":
      return t("common.status.ready");
    case "error":
      return t("common.status.error");
    case "skipped":
      return t("common.status.skipped");
    case "idle":
    default:
      return t("common.status.idle");
  }
}

/**
 * 查找模型在配置列表中的简短展示名称；若未命中则返回原模型 ID。
 *
 * @param {string} modelId 模型标识符
 * @returns {string} 模型简称
 */
function getModelDisplayLabel(modelId: string): string {
  const models = uiState.payload?.settings.availableModels ?? [];
  const matched = models.find(
    /**
     * 匹配对应 ID 的模型选项。
     *
     * @param {{ id: string; label: string }} item 模型项
     * @returns {boolean} 是否匹配
     */
    (item) => item.id === modelId,
  );
  if (matched?.label) {
    return matched.label;
  }
  return modelId || "gemini-helium-low";
}

/**
 * 将毫秒时间戳格式化为简短中文相对时间（如「刚刚」「15 秒前」）。
 *
 * @param {number} timestampMs 目标时间戳（毫秒）
 * @returns {string} 相对时间文案
 */
function formatRelativeTime(timestampMs: number): string {
  if (!timestampMs || !Number.isFinite(timestampMs)) {
    return "";
  }
  const now = Date.now() + uiState.clockOffsetMs;
  const diffSec = Math.max(0, Math.floor((now - timestampMs) / 1000));
  if (diffSec < 10) {
    return t("common.timeJustNow");
  }
  if (diffSec < 60) {
    return t("common.timeSecondsAgo", { n: diffSec });
  }
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) {
    return t("common.timeMinutesAgo", { n: diffMin });
  }
  const diffHour = Math.floor(diffMin / 60);
  if (diffHour < 24) {
    return t("common.timeHoursAgo", { n: diffHour });
  }
  const diffDay = Math.floor(diffHour / 24);
  return t("common.timeDaysAgo", { n: diffDay });
}

/**
 * 将模型耗时（毫秒）格式化为紧凑耗时字符串。
 *
 * @param {number | undefined} durationMs 耗时毫秒数
 * @returns {string} 耗时文案，无有效耗时返回空字符串
 */
function formatDuration(durationMs: number | undefined): string {
  if (typeof durationMs !== "number" || !Number.isFinite(durationMs) || durationMs <= 0) {
    return "";
  }
  if (durationMs < 1000) {
    return `${Math.round(durationMs)}ms`;
  }
  return `${(durationMs / 1000).toFixed(1)}s`;
}

/**
 * 在底部上方展示一条短暂轻提示，自动在指定时长后收起。
 *
 * @param {string} message 提示内容
 * @param {"info" | "success" | "error"} [variant="info"] 视觉语义变体
 * @returns {void}
 */
function showToast(message: string, variant: "info" | "success" | "error" = "info"): void {
  if (uiState.toastTimerId !== null) {
    window.clearTimeout(uiState.toastTimerId);
    uiState.toastTimerId = null;
  }

  dom.toast.textContent = message;
  dom.toast.className = "toast";
  if (variant === "error") {
    dom.toast.classList.add("is-error");
  } else if (variant === "success") {
    dom.toast.classList.add("is-success");
  }
  dom.toast.hidden = false;

  uiState.toastTimerId = window.setTimeout(
    /**
     * 定时隐藏轻提示浮层。
     *
     * @returns {void}
     */
    () => {
      dom.toast.hidden = true;
      uiState.toastTimerId = null;
    },
    TOAST_DURATION_MS,
  );
}

/**
 * 将文本复制到系统剪贴板：优先使用 Clipboard API，权限受限时自动降级为隐藏 textarea + execCommand。
 *
 * @param {string} text 待复制文本
 * @returns {Promise<boolean>} 复制是否成功
 */
async function copyTextToClipboard(text: string): Promise<boolean> {
  if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      // 在受限 sandbox iframe 下忽略 Clipboard API 异常并降级
    }
  }

  const fallbackArea = document.createElement("textarea");
  fallbackArea.value = text;
  fallbackArea.setAttribute("readonly", "");
  fallbackArea.style.position = "fixed";
  fallbackArea.style.top = "-9999px";
  fallbackArea.style.left = "-9999px";
  fallbackArea.style.opacity = "0";
  fallbackArea.style.pointerEvents = "none";

  const activeElement = document.activeElement as HTMLElement | null;
  document.body.appendChild(fallbackArea);
  fallbackArea.focus();
  fallbackArea.select();
  fallbackArea.setSelectionRange(0, text.length);

  let copied = false;
  try {
    copied = document.execCommand("copy");
  } catch {
    copied = false;
  } finally {
    document.body.removeChild(fallbackArea);
    if (activeElement && typeof activeElement.focus === "function") {
      activeElement.focus();
    }
  }
  return copied;
}

/**
 * 调用宿主 `sendMessage` 接口将提示词发送到当前打开的对话。
 * 会先检查宿主 `message` 能力并校验文本非空。
 *
 * @param {string} rawText 待发送的提示词文本
 * @returns {Promise<boolean>} 是否发送成功
 */
async function sendPromptToHost(rawText: string): Promise<boolean> {
  const text = rawText.trim();
  if (!text) {
    showToast(t("ui.toastPromptEmpty"), "error");
    return false;
  }
  if (!uiState.canSendMessage) {
    showToast(t("ui.toastSendUnsupported"), "error");
    return false;
  }

  try {
    const result = await app.sendMessage({
      role: "user",
      content: [{ type: "text", text }],
    });
    if (result?.isError) {
      showToast(t("ui.toastHostRejected"), "error");
      return false;
    }
    showToast(t("ui.toastSent"), "success");
    return true;
  } catch (error) {
    showToast(t("ui.toastSendFailed", { error: formatErrorMessage(error) }), "error");
    return false;
  }
}

/**
 * 按最新配置同步前端生效语种；当语种发生变化时刷新静态 DOM 与各区域缓存签名实现热切换。
 *
 * @param {PluginSettings | undefined} settings 后端返回的最新设置对象
 * @returns {boolean} 语种是否发生切换
 */
function syncUiLocaleFromSettings(settings: PluginSettings | undefined): boolean {
  const targetLocale = settings?.resolvedLanguage
    || (settings?.language && settings.language !== "auto" ? settings.language : detectBrowserLocale());
  const changed = setActiveLocale(targetLocale);
  if (changed) {
    applyStaticI18n();
    uiState.lastSelectSignature = "";
    uiState.lastShortcutsSignature = "";
    uiState.lastContentSignature = "";
    uiState.lastLanguageOptionsSignature = "";
  }
  return changed;
}

/**
 * 应用最新的 PanelPayload 数据，并局部更新各区域 UI，确保编辑态下不丢失用户输入。
 *
 * @param {PanelPayload} payload 服务端返回的最新面板载荷
 * @returns {void}
 */
function applyPayload(payload: PanelPayload): void {
  uiState.payload = payload;
  uiState.connectingError = null;
  if (typeof payload.serverTime === "number" && Number.isFinite(payload.serverTime)) {
    uiState.clockOffsetMs = payload.serverTime - Date.now();
  }
  const localeChanged = syncUiLocaleFromSettings(payload.settings);

  // 若手动选中的会话已不在最近列表中且当前 active 也不匹配，则回退为自动跟随最新
  if (uiState.selectedConversationId) {
    const existsInRecent = payload.recentConversations.some(
      /**
       * 判断指定会话是否仍在最近会话列表中。
       *
       * @param {ConversationSummary} item 会话摘要
       * @returns {boolean} 是否存在
       */
      (item) => item.conversationId === uiState.selectedConversationId,
    );
    const matchesActive =
      payload.active?.conversationId === uiState.selectedConversationId;
    if (!existsInRecent && !matchesActive) {
      uiState.selectedConversationId = null;
    }
  }

  renderHeader();
  renderSettingsDrawer();
  renderGeneratingBar();
  renderContentArea(localeChanged && !uiState.editor);
  renderFooter();
  scheduleNextPoll();
}

/**
 * 计算主内容区数据的轻量签名，用于判断建议卡片区是否需要重新渲染。
 *
 * @returns {string} 内容签名字符串
 */
function computeContentSignature(): string {
  if (!uiState.connected && uiState.connectingError) {
    return `conn-err:${uiState.connectingError}`;
  }
  const payload = uiState.payload;
  if (!payload) {
    return "loading";
  }
  const active = payload.active;
  return JSON.stringify({
    locale: getActiveLocale(),
    canSend: uiState.canSendMessage,
    regenerating: uiState.regeneratingRequest,
    enabled: payload.settings.enabled,
    suggestionCount: payload.settings.suggestionCount,
    convId: active?.conversationId ?? null,
    status: active?.status ?? "none",
    error: active?.error ?? "",
    skipReason: active?.skipReason ?? "",
    suggestions: active?.suggestions ?? [],
  });
}

/**
 * 渲染顶部粘性控制栏（状态徽章、工具按钮、会话选择器与历史/能力提示条）。
 *
 * @returns {void}
 */
function renderHeader(): void {
  const payload = uiState.payload;
  const enabled = payload ? payload.settings.enabled : true;
  const active = payload?.active ?? null;
  const isGenerating = uiState.regeneratingRequest || active?.status === "generating";
  const hasSuggestions = Boolean(active && active.suggestions.length > 0);

  // 自动预测状态徽章
  dom.autoStatusBadge.classList.toggle("is-on", enabled);
  dom.autoStatusBadge.classList.toggle("is-paused", !enabled);
  dom.autoStatusText.textContent = enabled ? t("ui.autoOn") : t("ui.autoPaused");

  // 顶部操作按钮状态
  dom.btnRegenerate.classList.toggle("is-spinning", isGenerating);
  dom.btnRegenerate.disabled = !uiState.connected || isGenerating;
  dom.btnRegenerate.title = isGenerating ? t("ui.regenerateBusyTitle") : t("ui.regenerateTitle");

  dom.btnDismiss.disabled =
    !uiState.connected || !hasSuggestions || uiState.dismissingRequest || isGenerating;

  dom.btnSettings.classList.toggle("is-active", uiState.settingsOpen);
  dom.btnSettings.setAttribute("aria-expanded", String(uiState.settingsOpen));

  // 会话选择器仅在选项列表变化时重建，防止轮询打断展开中的原生下拉菜单
  const recent = payload?.recentConversations ?? [];
  const selectSignature = JSON.stringify({
    locale: getActiveLocale(),
    latestId: payload?.latestConversationId ?? null,
    items: recent.map(
      /**
       * 生成用于比对会话下拉项变化的精简对象。
       *
       * @param {ConversationSummary} item 会话摘要
       * @returns {{ id: string; title: string; client: string; status: string }} 精简结构
       */
      (item) => ({
        id: item.conversationId,
        title: item.title,
        client: item.client,
        status: item.status,
      }),
    ),
  });

  if (selectSignature !== uiState.lastSelectSignature) {
    uiState.lastSelectSignature = selectSignature;
    const fragment = document.createDocumentFragment();

    const autoOpt = document.createElement("option");
    autoOpt.value = "";
    const latestItem = recent.find(
      /**
       * 查找最新会话摘要以在首选项展示简洁上下文。
       *
       * @param {ConversationSummary} item 会话摘要
       * @returns {boolean} 是否为最新会话
       */
      (item) => item.conversationId === payload?.latestConversationId,
    );
    autoOpt.textContent = latestItem
      ? t("ui.followLatestWithTitle", {
          title: truncateText(latestItem.title || t("common.unnamedConversation"), 22),
        })
      : t("ui.followLatestDefault");
    fragment.appendChild(autoOpt);

    for (const item of recent) {
      const opt = document.createElement("option");
      opt.value = item.conversationId;
      const clientTag = item.client === "cli"
        ? "[CLI] "
        : (item.client === "ide" ? "[IDE] " : "");
      const titleText = truncateText(item.title || t("common.unnamedConversation"), 24);
      const statusText = formatStatusLabel(item.status);
      opt.textContent = `${clientTag}${titleText} · ${statusText}`;
      fragment.appendChild(opt);
    }

    dom.conversationSelect.replaceChildren(fragment);
  }

  const desiredValue = uiState.selectedConversationId ?? "";
  if (dom.conversationSelect.value !== desiredValue) {
    dom.conversationSelect.value = desiredValue;
  }

  // 查看历史会话时的温和提示条
  const isViewingHistory = Boolean(
    uiState.selectedConversationId &&
      payload?.latestConversationId &&
      uiState.selectedConversationId !== payload.latestConversationId,
  );
  dom.historyBanner.hidden = !isViewingHistory;

  // 当前视图不支持 message 能力时显示温和说明
  dom.capabilityBanner.hidden = !uiState.connected || uiState.canSendMessage;
}

/**
 * 渲染可折叠内联设置抽屉，同步总开关、模型列表、建议条数分段与 CLI 开关。
 *
 * @returns {void}
 */
function renderSettingsDrawer(): void {
  dom.settingsDrawer.hidden = !uiState.settingsOpen;

  // 在尚未收到后端 payload 前也先按当前前端语种本地化静态下拉与分段控件，避免未连接首屏残留中文
  Array.from(dom.settingQuotaRefresh.options).forEach(
    /**
     * 按当前语言刷新所有预设刷新间隔文案。
     * @param {HTMLOptionElement} opt 下拉选项
     * @returns {void}
     */
    (opt) => {
      const mins = Number.parseInt(opt.value, 10);
      if (Number.isInteger(mins)) {
        opt.textContent = t("common.minutesUnit", { n: mins });
      }
    },
  );
  dom.settingCountGroup.querySelectorAll<HTMLButtonElement>(".seg-btn").forEach(
    /**
     * 按当前语言刷新建议条数分段按钮文案。
     * @param {HTMLButtonElement} btn 分段按钮元素
     * @returns {void}
     */
    (btn) => {
      const count = Number(btn.dataset.count);
      if (Number.isInteger(count)) {
        btn.textContent = t("ui.settingCountOption", { n: count });
      }
    },
  );

  const settings = uiState.payload?.settings;
  if (!settings) {
    const autoOpt = dom.settingLanguage.querySelector<HTMLOptionElement>('option[value="auto"]');
    if (autoOpt) {
      autoOpt.textContent = formatAutoLanguageLabel(undefined);
    }
    return;
  }

  // 语言下拉选择器（母语原生名 + 首项展示当前自动解析结果）
  const langOptions =
    settings.availableLanguages && settings.availableLanguages.length > 0
      ? settings.availableLanguages
      : [
          { id: "auto", label: formatAutoLanguageLabel(settings.systemLanguage) },
          ...SUPPORTED_LOCALES.map(
            /**
             * 生成兜底语言选项。
             * @param {string} code 语种代码
             * @returns {{ id: string; label: string }} 语言选项
             */
            (code) => ({ id: code, label: LOCALE_NATIVE_NAMES[code] || code }),
          ),
        ];
  const langSig = `${getActiveLocale()}|${JSON.stringify(langOptions)}`;
  if (langSig !== uiState.lastLanguageOptionsSignature) {
    uiState.lastLanguageOptionsSignature = langSig;
    const langFrag = document.createDocumentFragment();
    for (const item of langOptions) {
      const opt = document.createElement("option");
      opt.value = item.id;
      opt.textContent = item.label;
      langFrag.appendChild(opt);
    }
    dom.settingLanguage.replaceChildren(langFrag);
  }
  const desiredLang = settings.language || "auto";
  if (dom.settingLanguage.value !== desiredLang) {
    dom.settingLanguage.value = desiredLang;
  }
  dom.settingLanguage.disabled = uiState.settingsSaving || !uiState.connected;

  dom.settingEnabled.checked = settings.enabled;
  dom.settingEnabled.disabled = uiState.settingsSaving || !uiState.connected;

  const enableApp = settings.enableApp !== false;
  const enableCli = Boolean(settings.enableCli);
  const enableIde = Boolean(settings.enableIde);
  const enabledClientCount = Number(enableApp) + Number(enableCli) + Number(enableIde);
  const minOneTip = t("ui.settingClientMinOne");

  dom.settingEnableApp.checked = enableApp;
  const appLocked = enableApp && enabledClientCount <= 1;
  dom.settingEnableApp.disabled = uiState.settingsSaving || !uiState.connected || appLocked;
  dom.settingEnableApp.title = appLocked ? minOneTip : "";

  dom.settingEnableCli.checked = enableCli;
  const cliLocked = enableCli && enabledClientCount <= 1;
  dom.settingEnableCli.disabled = uiState.settingsSaving || !uiState.connected || cliLocked;
  dom.settingEnableCli.title = cliLocked ? minOneTip : "";

  dom.settingEnableIde.checked = enableIde;
  const ideLocked = enableIde && enabledClientCount <= 1;
  dom.settingEnableIde.disabled = uiState.settingsSaving || !uiState.connected || ideLocked;
  dom.settingEnableIde.title = ideLocked ? minOneTip : "";

  const titleEnabled = settings.titleEnabled !== undefined
    ? settings.titleEnabled
    : settings.enableCombinedTitle !== false;
  dom.settingCombinedTitle.checked = titleEnabled;
  dom.settingCombinedTitle.disabled = uiState.settingsSaving || !uiState.connected;

  // CLI 总开关关闭时隐藏「CLI 自动命名」配置行，保持界面与生效规则一致
  dom.settingRowTitleEnableCli.hidden = !enableCli;
  dom.settingTitleEnableCli.checked = settings.titleEnableCli !== false;
  dom.settingTitleEnableCli.disabled = uiState.settingsSaving || !uiState.connected || !titleEnabled || !enableCli;

  const legacyWarning = uiState.payload?.legacyPluginWarning || "";
  dom.legacyPluginBanner.hidden = !legacyWarning;
  if (legacyWarning) {
    dom.legacyPluginBannerText.textContent = legacyWarning;
  }

  dom.settingOptimizeAnchor.checked = settings.overlayOptimizeAnchorEnabled !== false;
  dom.settingOptimizeAnchor.disabled = uiState.settingsSaving || !uiState.connected;

  dom.settingOverlayGlass.checked = settings.overlayGlassEnabled !== false;
  dom.settingOverlayGlass.disabled = uiState.settingsSaving || !uiState.connected;

  const refreshMin = String(settings.quotaRefreshMinutes ?? 3);
  const hasRefreshOption = Array.from(dom.settingQuotaRefresh.options).some(
    /**
     * 检查下拉选项中是否已包含当前额度刷新间隔。
     * @param {HTMLOptionElement} opt 下拉选项
     * @returns {boolean} 是否包含
     */
    (opt) => opt.value === refreshMin,
  );
  if (!hasRefreshOption) {
    const customOpt = document.createElement("option");
    customOpt.value = refreshMin;
    customOpt.textContent = t("common.minutesUnit", { n: refreshMin });
    dom.settingQuotaRefresh.appendChild(customOpt);
  }
  dom.settingQuotaRefresh.value = refreshMin;
  dom.settingQuotaRefresh.disabled = uiState.settingsSaving || !uiState.connected;

  const models =
    settings.availableModels && settings.availableModels.length > 0
      ? settings.availableModels
      : [{ id: settings.model || "gemini-helium-low", label: settings.model || "gemini-helium-low" }];

  const hasCurrentModel = models.some(
    /**
     * 检查当前模型是否已包含在可选模型列表中。
     *
     * @param {{ id: string; label: string }} item 模型项
     * @returns {boolean} 是否包含
     */
    (item) => item.id === settings.model,
  );
  const normalizedModels = hasCurrentModel
    ? models
    : [{ id: settings.model, label: settings.model }, ...models];

  const modelSig = JSON.stringify(normalizedModels);
  if (modelSig !== uiState.lastModelOptionsSignature) {
    uiState.lastModelOptionsSignature = modelSig;
    const fragment = document.createDocumentFragment();
    for (const model of normalizedModels) {
      const opt = document.createElement("option");
      opt.value = model.id;
      opt.textContent = model.label;
      fragment.appendChild(opt);
    }
    dom.settingModel.replaceChildren(fragment);
  }
  if (dom.settingModel.value !== settings.model) {
    dom.settingModel.value = settings.model;
  }
  dom.settingModel.disabled = uiState.settingsSaving || !uiState.connected;

  const currentTitleModel = settings.titleModel || settings.defaultTitleModel || "gemini-helium-low";
  const hasCurrentTitleModel = models.some(
    /**
     * 检查纯命名轻量模型是否已在可选列表中。
     * @param {{ id: string; label: string }} item 模型项
     * @returns {boolean} 是否包含
     */
    (item) => item.id === currentTitleModel,
  );
  const normalizedTitleModels = hasCurrentTitleModel
    ? models
    : [{ id: currentTitleModel, label: currentTitleModel }, ...models];
  const titleModelSig = JSON.stringify(normalizedTitleModels);
  if (titleModelSig !== uiState.lastTitleModelOptionsSignature) {
    uiState.lastTitleModelOptionsSignature = titleModelSig;
    const titleFrag = document.createDocumentFragment();
    for (const model of normalizedTitleModels) {
      const opt = document.createElement("option");
      opt.value = model.id;
      opt.textContent = model.label;
      titleFrag.appendChild(opt);
    }
    dom.settingTitleModel.replaceChildren(titleFrag);
  }
  if (dom.settingTitleModel.value !== currentTitleModel) {
    dom.settingTitleModel.value = currentTitleModel;
  }
  dom.settingTitleModel.disabled = uiState.settingsSaving || !uiState.connected || !titleEnabled;

  const buttons = dom.settingCountGroup.querySelectorAll<HTMLButtonElement>(".seg-btn");
  buttons.forEach(
    /**
     * 同步每枚建议条数分段按钮的选中与禁用状态。
     *
     * @param {HTMLButtonElement} btn 分段按钮元素
     * @returns {void}
     */
    (btn) => {
      const count = Number(btn.dataset.count);
      const isSelected = count === settings.suggestionCount;
      btn.textContent = t("ui.settingCountOption", { n: count });
      btn.classList.toggle("is-active", isSelected);
      btn.setAttribute("aria-checked", String(isSelected));
      btn.disabled = uiState.settingsSaving || !uiState.connected;
    },
  );

  renderShortcutsSettings(settings);
}

/**
 * 将规范快捷键字符串格式化为面向用户的紧凑符号（如 rcmd+r -> 右⌘R、cmd -> ⌘1-3）。
 *
 * @param {string} raw 规范快捷键字符串（空串表示禁用）
 * @param {boolean} modifiersOnly 是否为 1/2/3 数字建议修饰键项
 * @returns {string} 展示文案
 */
function formatShortcutDisplay(raw: string, modifiersOnly: boolean): string {
  const trimmed = raw.trim().toLowerCase();
  if (!trimmed) {
    return t("common.shortcutUnset");
  }
  const leftPrefix = t("common.shortcutLeft");
  const rightPrefix = t("common.shortcutRight");
  const tokens = trimmed.split("+").filter(Boolean);
  // 双击单个修饰键（如 rcmd+rcmd）统一展示为「右⌘×2」或「R⌘×2」
  if (!modifiersOnly && tokens.length === 2 && tokens[0] === tokens[1]) {
    const modMap: Record<string, string> = {
      ctrl: "⌃",
      shift: "⇧",
      cmd: "⌘",
      lcmd: `${leftPrefix}⌘`,
      rcmd: `${rightPrefix}⌘`,
      opt: "⌥",
      lopt: `${leftPrefix}⌥`,
      ropt: `${rightPrefix}⌥`,
    };
    if (modMap[tokens[0]]) {
      return `${modMap[tokens[0]]}×2`;
    }
  }
  let out = "";
  for (const token of tokens) {
    if (token === "ctrl") {
      out += "⌃";
    } else if (token === "shift") {
      out += "⇧";
    } else if (token === "cmd") {
      out += "⌘";
    } else if (token === "lcmd") {
      out += `${leftPrefix}⌘`;
    } else if (token === "rcmd") {
      out += `${rightPrefix}⌘`;
    } else if (token === "opt") {
      out += "⌥";
    } else if (token === "lopt") {
      out += `${leftPrefix}⌥`;
    } else if (token === "ropt") {
      out += `${rightPrefix}⌥`;
    } else {
      out += SHORTCUT_KEY_DISPLAY[token] ?? token.toUpperCase();
    }
  }
  return modifiersOnly ? `${out}1-3` : out;
}

/**
 * 读取当前完整快捷键映射（缺失字段自动回退默认值）。
 *
 * @param {PluginSettings | undefined} settings 当前配置对象
 * @returns {Record<string, string>} 15 项完整快捷键映射
 */
function getEffectiveShortcuts(settings: PluginSettings | undefined): Record<string, string> {
  const result: Record<string, string> = {};
  const defaults = settings?.defaultOverlayShortcuts ?? {};
  const current = settings?.overlayShortcuts ?? {};
  for (const meta of SHORTCUT_ACTION_LIST) {
    const val = current[meta.key];
    result[meta.key] = typeof val === "string" ? val : (defaults[meta.key] ?? meta.defaultValue);
  }
  return result;
}

/**
 * 从浏览器 KeyboardEvent 解析规范快捷键字符串（借助 heldSideModifiers 区分左右 ⌘ / ⌥）。
 *
 * @param {KeyboardEvent} event 键盘按下事件
 * @param {boolean} modifiersOnly 是否仅提取修饰键（用于 1/2/3 建议项）
 * @returns {string | null} 规范快捷键字符串；无效组合返回 null
 */
function parseKeyboardEventToShortcut(event: KeyboardEvent, modifiersOnly: boolean): string | null {
  const code = event.code;
  // 忽略纯修饰键自身按下
  if (
    code === "MetaLeft" ||
    code === "MetaRight" ||
    code === "AltLeft" ||
    code === "AltRight" ||
    code === "ControlLeft" ||
    code === "ControlRight" ||
    code === "ShiftLeft" ||
    code === "ShiftRight"
  ) {
    return null;
  }

  let mainToken: string | null = null;
  if (/^Key[A-Z]$/.test(code)) {
    mainToken = code.slice(3).toLowerCase();
  } else if (/^Digit[0-9]$/.test(code)) {
    mainToken = code.slice(5);
  } else if (/^F([1-9]|1[0-2])$/.test(code)) {
    mainToken = code.toLowerCase();
  } else if (CODE_TO_SHORTCUT_TOKEN[code]) {
    mainToken = CODE_TO_SHORTCUT_TOKEN[code];
  }
  if (!mainToken) {
    return null;
  }

  const mods: string[] = [];
  if (event.ctrlKey) {
    mods.push("ctrl");
  }
  if (event.shiftKey) {
    mods.push("shift");
  }
  if (event.metaKey) {
    const hasLeft = uiState.heldSideModifiers.has("MetaLeft");
    const hasRight = uiState.heldSideModifiers.has("MetaRight");
    if (hasRight && !hasLeft) {
      mods.push("rcmd");
    } else if (hasLeft && !hasRight) {
      mods.push("lcmd");
    } else {
      mods.push("cmd");
    }
  }
  if (event.altKey) {
    const hasLeft = uiState.heldSideModifiers.has("AltLeft");
    const hasRight = uiState.heldSideModifiers.has("AltRight");
    if (hasRight && !hasLeft) {
      mods.push("ropt");
    } else if (hasLeft && !hasRight) {
      mods.push("lopt");
    } else {
      mods.push("opt");
    }
  }

  if (modifiersOnly) {
    return mods.length > 0 ? mods.join("+") : null;
  }

  const isFunctionKey = /^f([1-9]|1[0-2])$/.test(mainToken);
  if (mods.length === 0 && !isFunctionKey) {
    return null;
  }
  return [...mods, mainToken].join("+");
}

/**
 * 根据当前三端开关状态过滤设置页可见的快捷键条目：
 * 开启客户端数 >= 2 时仅保留已启用端对应的 Tab 切换快捷键，仅开启 1 个端时隐藏全部 3 项 Tab 快捷键。
 *
 * @param {PluginSettings} settings 当前插件设置
 * @returns {ShortcutActionMeta[]} 可见的快捷键元数据列表
 */
function getVisibleShortcutActions(settings: PluginSettings): ShortcutActionMeta[] {
  const enableApp = settings.enableApp !== false;
  const enableCli = Boolean(settings.enableCli);
  const enableIde = Boolean(settings.enableIde);
  const showTabs = (Number(enableApp) + Number(enableCli) + Number(enableIde)) >= 2;

  return SHORTCUT_ACTION_LIST.filter(
    /**
     * 按客户端开启状态过滤 Tab 切换快捷键。
     * @param {ShortcutActionMeta} meta 快捷键项定义
     * @returns {boolean} 是否应在设置页展示
     */
    (meta) => {
      if (meta.key === "tabApp") {
        return showTabs && enableApp;
      }
      if (meta.key === "tabCli") {
        return showTabs && enableCli;
      }
      if (meta.key === "tabIde") {
        return showTabs && enableIde;
      }
      return true;
    },
  );
}

/**
 * 渲染插件管理面板设置抽屉底部的全局快捷键配置区块。
 *
 * @param {PluginSettings} settings 当前已加载的插件设置
 * @returns {void}
 */
function renderShortcutsSettings(settings: PluginSettings): void {
  const shortcuts = getEffectiveShortcuts(settings);
  const visibleActions = getVisibleShortcutActions(settings);
  if (
    uiState.recordingShortcutKey &&
    !visibleActions.some(
      /**
       * 检查当前录制中的快捷键是否仍在可见列表中。
       * @param {ShortcutActionMeta} meta 快捷键项定义
       * @returns {boolean} 是否可见
       */
      (meta) => meta.key === uiState.recordingShortcutKey,
    )
  ) {
    uiState.recordingShortcutKey = null;
  }

  const modifiedCount = visibleActions.filter(
    /**
     * 判断单条快捷键是否已偏离默认值。
     * @param {ShortcutActionMeta} meta 快捷键项定义
     * @returns {boolean} 是否已自定义
     */
    (meta) => shortcuts[meta.key] !== meta.defaultValue,
  ).length;

  dom.btnToggleShortcuts.setAttribute("aria-expanded", String(uiState.shortcutsExpanded));
  dom.settingShortcutsList.hidden = !uiState.shortcutsExpanded;
  dom.settingShortcutsBadge.hidden = modifiedCount === 0;
  dom.settingShortcutsBadge.textContent = modifiedCount > 0 ? t("ui.settingShortcutsModifiedCount", { count: modifiedCount }) : "";
  dom.btnResetShortcuts.disabled = modifiedCount === 0 || uiState.settingsSaving || !uiState.connected;

  if (!uiState.shortcutsExpanded) {
    return;
  }

  const visibleKeySig = visibleActions.map(
    /**
     * 提取可见快捷键键名用于渲染缓存签名。
     * @param {ShortcutActionMeta} meta 快捷键项定义
     * @returns {string} 快捷键键名
     */
    (meta) => meta.key,
  ).join(",");
  const sig = `${getActiveLocale()}|v=${visibleKeySig}|${JSON.stringify(shortcuts)}|rec=${uiState.recordingShortcutKey ?? ""}|dis=${uiState.settingsSaving || !uiState.connected}`;
  if (sig === uiState.lastShortcutsSignature) {
    return;
  }
  uiState.lastShortcutsSignature = sig;

  const disabled = uiState.settingsSaving || !uiState.connected;
  const fragment = document.createDocumentFragment();

  for (const meta of visibleActions) {
    const rawVal = shortcuts[meta.key] ?? meta.defaultValue;
    const isRecording = uiState.recordingShortcutKey === meta.key;
    const isModified = rawVal !== meta.defaultValue;

    const row = document.createElement("div");
    row.className = "shortcut-item-row";

    const label = document.createElement("span");
    label.className = "shortcut-item-label";
    label.textContent = t(meta.labelKey);
    row.appendChild(label);

    const controls = document.createElement("div");
    controls.className = "shortcut-item-controls";

    const recordBtn = document.createElement("button");
    recordBtn.type = "button";
    recordBtn.className = "shortcut-record-btn";
    if (!rawVal && !isRecording) {
      recordBtn.classList.add("is-empty");
    }
    if (isRecording) {
      recordBtn.classList.add("is-recording");
    }
    recordBtn.disabled = disabled;
    recordBtn.textContent = isRecording
      ? (meta.modifiersOnly ? t("ui.recordPromptModifiers") : t("ui.recordPromptCombo"))
      : formatShortcutDisplay(rawVal, meta.modifiersOnly);
    recordBtn.title = isRecording
      ? t("ui.recordHintRecording")
      : (meta.modifiersOnly
        ? t("ui.recordHintModifiers")
        : t("ui.recordHintCombo"));
    recordBtn.dataset.shortcutAction = "record";
    recordBtn.dataset.shortcutKey = meta.key;
    controls.appendChild(recordBtn);

    if (rawVal.includes("lcmd") || rawVal.includes("rcmd")) {
      const anyCmdBtn = document.createElement("button");
      anyCmdBtn.type = "button";
      anyCmdBtn.className = "shortcut-mini-btn";
      anyCmdBtn.disabled = disabled;
      anyCmdBtn.textContent = "⌘";
      anyCmdBtn.title = t("ui.recordAnyCmdTitle");
      anyCmdBtn.dataset.shortcutAction = "anycmd";
      anyCmdBtn.dataset.shortcutKey = meta.key;
      controls.appendChild(anyCmdBtn);
    }

    if (isModified) {
      const resetOneBtn = document.createElement("button");
      resetOneBtn.type = "button";
      resetOneBtn.className = "shortcut-mini-btn";
      resetOneBtn.disabled = disabled;
      resetOneBtn.textContent = "↺";
      resetOneBtn.title = t("ui.recordResetOneTitle", {
        shortcut: formatShortcutDisplay(meta.defaultValue, meta.modifiersOnly),
      });
      resetOneBtn.dataset.shortcutAction = "reset";
      resetOneBtn.dataset.shortcutKey = meta.key;
      controls.appendChild(resetOneBtn);
    }

    if (rawVal) {
      const clearBtn = document.createElement("button");
      clearBtn.type = "button";
      clearBtn.className = "shortcut-mini-btn";
      clearBtn.disabled = disabled;
      clearBtn.textContent = "×";
      clearBtn.title = t("ui.recordClearTitle");
      clearBtn.dataset.shortcutAction = "clear";
      clearBtn.dataset.shortcutKey = meta.key;
      controls.appendChild(clearBtn);
    }

    row.appendChild(controls);
    fragment.appendChild(row);
  }

  dom.settingShortcutsList.replaceChildren(fragment);
}

/**
 * 渲染主区域顶部的生成中状态条及编辑期后台更新提示条。
 *
 * @returns {void}
 */
function renderGeneratingBar(): void {
  const payload = uiState.payload;
  const active = payload?.active ?? null;
  const isGenerating = uiState.regeneratingRequest || active?.status === "generating";

  if (isGenerating) {
    const modelId = active?.model || payload?.settings.model || "gemini-helium-low";
    const modelLabel = getModelDisplayLabel(modelId);
    dom.generatingText.textContent = t("ui.generatingWithModel", { model: modelLabel });
    dom.generatingBar.hidden = false;
  } else {
    dom.generatingBar.hidden = true;
  }

  dom.pendingRefreshBar.hidden = !(uiState.editor && uiState.pendingContentRender);
}

/**
 * 渲染主内容区（建议卡片、骨架屏、空态或错误态）。
 * 当存在打开中的内联微调编辑器且非强制刷新时，跳过重建 DOM 以保护用户正在输入的草稿。
 *
 * @param {boolean} force 是否强制重建卡片区（例如关闭编辑器后）
 * @returns {void}
 */
function renderContentArea(force: boolean): void {
  const nextSignature = computeContentSignature();
  if (!force && nextSignature === uiState.lastContentSignature) {
    return;
  }

  // 编辑态下收到新数据时暂存刷新，绝不销毁正在输入的 textarea
  if (uiState.editor && !force) {
    uiState.pendingContentRender = true;
    renderGeneratingBar();
    return;
  }

  uiState.lastContentSignature = nextSignature;
  uiState.pendingContentRender = false;
  renderGeneratingBar();

  // 未连接且连接出错时的降级态
  if (!uiState.connected && uiState.connectingError) {
    dom.contentRoot.replaceChildren(
      buildStateCard({
        iconHtml: ICONS.alert,
        isError: true,
        title: t("ui.emptyDisconnectedTitle"),
        description: uiState.connectingError,
      }),
    );
    return;
  }

  const payload = uiState.payload;
  if (!payload) {
    dom.contentRoot.replaceChildren(buildSkeletonList(3));
    return;
  }

  const active = payload.active;
  const isGenerating = uiState.regeneratingRequest || active?.status === "generating";

  // 生成中：若有旧建议则半透明保留展示，否则展示骨架卡片
  if (isGenerating) {
    if (active && active.suggestions.length > 0) {
      dom.contentRoot.replaceChildren(
        buildSuggestionList(active.conversationId, active.suggestions, true),
      );
    } else {
      const count = Math.min(3, Math.max(1, payload.settings.suggestionCount || 3));
      dom.contentRoot.replaceChildren(buildSkeletonList(count));
    }
    return;
  }

  // 错误态
  if (active?.status === "error") {
    dom.contentRoot.replaceChildren(
      buildStateCard({
        iconHtml: ICONS.alert,
        isError: true,
        title: t("ui.emptyErrorTitle"),
        description: active.error || t("ui.emptyErrorFallback"),
        primaryAction: {
          label: t("ui.btnRetry"),
          onClick:
            /**
             * 触发错误态下的重新生成操作。
             *
             * @returns {void}
             */
            () => {
              void handleRegenerate();
            },
        },
      }),
    );
    return;
  }

  // 就绪且存在建议卡片
  if (active && active.status === "ready" && active.suggestions.length > 0) {
    dom.contentRoot.replaceChildren(
      buildSuggestionList(active.conversationId, active.suggestions, false),
    );
    return;
  }

  // 自动预测已关闭且当前无建议时，提供一键开启按钮
  if (!payload.settings.enabled) {
    dom.contentRoot.replaceChildren(
      buildStateCard({
        iconHtml: ICONS.pause,
        isError: false,
        title: t("ui.emptyPausedTitle"),
        description: t("ui.emptyPausedDesc"),
        primaryAction: {
          label: t("ui.btnEnableAuto"),
          onClick:
            /**
             * 一键重新开启自动预测总开关。
             *
             * @returns {void}
             */
            () => {
              void handleUpdateSettings({ enabled: true });
            },
        },
      }),
    );
    return;
  }

  // 本轮对话被跳过时的温和引导
  if (active?.status === "skipped") {
    dom.contentRoot.replaceChildren(
      buildStateCard({
        iconHtml: ICONS.sparkles,
        isError: false,
        title: t("ui.emptySkippedTitle"),
        description:
          translateSkipReason(active.skipReason) ||
          t("ui.emptySkippedDesc"),
        primaryAction: {
          label: t("ui.btnManualGenerate"),
          onClick:
            /**
             * 在跳过态下手动触发生成。
             *
             * @returns {void}
             */
            () => {
              void handleRegenerate();
            },
        },
      }),
    );
    return;
  }

  // 默认空闲/无会话引导态
  dom.contentRoot.replaceChildren(
    buildStateCard({
      iconHtml: ICONS.sparkles,
      isError: false,
      title: t("ui.emptyIdleTitle"),
      description: t("ui.emptyIdleDesc"),
      primaryAction: active
        ? {
            label: t("ui.btnGenerateNow"),
            onClick:
              /**
               * 在空态下手动触发一次建议生成。
               *
               * @returns {void}
               */
              () => {
                void handleRegenerate();
              },
          }
        : undefined,
    }),
  );
}

/**
 * 构建指定数量的骨架占位卡片列表。
 *
 * @param {number} count 骨架卡片数量
 * @returns {HTMLElement} 骨架容器节点
 */
function buildSkeletonList(count: number): HTMLElement {
  const wrap = document.createElement("div");
  wrap.className = "suggestion-list";

  for (let i = 0; i < count; i += 1) {
    const card = document.createElement("div");
    card.className = "skeleton-card";
    card.setAttribute("aria-hidden", "true");

    const line1 = document.createElement("div");
    line1.className = "skeleton-line w-35";

    const line2 = document.createElement("div");
    line2.className = "skeleton-line h-13 w-92";

    const line3 = document.createElement("div");
    line3.className = "skeleton-line h-13 w-76";

    card.append(line1, line2, line3);
    wrap.appendChild(card);
  }
  return wrap;
}

/**
 * 构建空态或错误态通用引导卡片。
 *
 * @param {object} config 卡片配置
 * @param {string} config.iconHtml 内联 SVG 图标
 * @param {boolean} config.isError 是否以错误样式呈现
 * @param {string} config.title 标题文案
 * @param {string} config.description 详细说明文案
 * @param {{ label: string; onClick: () => void }} [config.primaryAction] 可选主操作按钮
 * @returns {HTMLElement} 状态卡片节点
 */
function buildStateCard(config: {
  iconHtml: string;
  isError: boolean;
  title: string;
  description: string;
  primaryAction?: { label: string; onClick: () => void };
}): HTMLElement {
  const card = document.createElement("section");
  card.className = config.isError ? "state-card is-error" : "state-card";

  const iconWrap = document.createElement("div");
  iconWrap.className = "state-icon";
  iconWrap.innerHTML = config.iconHtml;

  const title = document.createElement("h2");
  title.className = "state-title";
  title.textContent = config.title;

  const desc = document.createElement("p");
  desc.className = "state-desc";
  desc.textContent = config.description;

  card.append(iconWrap, title, desc);

  if (config.primaryAction) {
    const actions = document.createElement("div");
    actions.className = "state-actions";

    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "btn btn-primary";
    btn.textContent = config.primaryAction.label;
    btn.addEventListener("click", config.primaryAction.onClick);

    actions.appendChild(btn);
    card.appendChild(actions);
  }

  return card;
}

/**
 * 构建建议卡片列表，每张卡片支持一键发送、内联微调发送和复制。
 *
 * @param {string} conversationId 所属会话 ID
 * @param {SuggestionItem[]} suggestions 建议条目数组
 * @param {boolean} isStale 是否为生成新建议期间半透明保留的旧建议
 * @returns {HTMLElement} 建议卡片列表容器
 */
function buildSuggestionList(
  conversationId: string,
  suggestions: SuggestionItem[],
  isStale: boolean,
): HTMLElement {
  const list = document.createElement("div");
  list.className = isStale ? "suggestion-list is-stale" : "suggestion-list";

  suggestions.forEach(
    /**
     * 渲染单条建议卡片。
     *
     * @param {SuggestionItem} item 建议对象
     * @param {number} index 0 起始序号
     * @returns {void}
     */
    (item, index) => {
      list.appendChild(buildSuggestionCard(conversationId, item, index));
    },
  );

  return list;
}

/**
 * 构建单条建议卡片 DOM，绑定一键发送、内联微调与复制事件。
 *
 * @param {string} conversationId 所属会话 ID
 * @param {SuggestionItem} item 建议内容
 * @param {number} index 卡片索引（0 为首选推荐）
 * @returns {HTMLElement} 建议卡片节点
 */
function buildSuggestionCard(
  conversationId: string,
  item: SuggestionItem,
  index: number,
): HTMLElement {
  const isRecommended = index === 0;
  const card = document.createElement("article");
  card.className = isRecommended
    ? "suggestion-card is-recommended"
    : "suggestion-card";
  card.dataset.suggestionId = item.id;
  card.dataset.suggestionIndex = String(index);

  // 头部：序号徽章 + 场景标签 + 首选推荐胶囊
  const header = document.createElement("div");
  header.className = "card-header";

  const headerLeft = document.createElement("div");
  headerLeft.className = "card-header-left";

  const indexBadge = document.createElement("span");
  indexBadge.className = "index-badge";
  indexBadge.textContent = String(index + 1);
  headerLeft.appendChild(indexBadge);

  if (item.tag) {
    const tagPill = document.createElement("span");
    tagPill.className = "tag-pill";
    tagPill.textContent = item.tag;
    tagPill.title = item.tag;
    headerLeft.appendChild(tagPill);
  }

  header.appendChild(headerLeft);

  if (isRecommended) {
    const recommendPill = document.createElement("span");
    recommendPill.className = "recommend-pill";
    recommendPill.textContent = t("common.recommendedBadge");
    header.appendChild(recommendPill);
  }

  card.appendChild(header);

  // 可选简短预测理由
  if (item.reason && item.reason.trim()) {
    const reasonEl = document.createElement("p");
    reasonEl.className = "card-reason";
    reasonEl.textContent = item.reason.trim();
    card.appendChild(reasonEl);
  }

  // 提示词正文
  const promptEl = document.createElement("p");
  promptEl.className = "card-prompt";
  promptEl.textContent = item.prompt;
  card.appendChild(promptEl);

  // 底部操作栏
  const actions = document.createElement("div");
  actions.className = "card-actions";

  // 1. 一键发送主按钮
  const sendBtn = document.createElement("button");
  sendBtn.type = "button";
  sendBtn.className = "btn btn-primary";
  sendBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnSend")}</span>`;
  if (!uiState.canSendMessage) {
    sendBtn.disabled = true;
    sendBtn.title = t("ui.btnSendUnsupportedTitle");
  } else {
    sendBtn.title = t("ui.btnSendTitle");
  }
  sendBtn.addEventListener(
    "click",
    /**
     * 处理卡片一键发送点击事件，提供发送中与已发送状态反馈。
     *
     * @returns {Promise<void>}
     */
    async () => {
      if (sendBtn.disabled) {
        return;
      }
      sendBtn.disabled = true;
      sendBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnSending")}</span>`;

      const ok = await sendPromptToHost(item.prompt);
      if (ok) {
        sendBtn.classList.add("is-sent");
        sendBtn.innerHTML = `${ICONS.check}<span>${t("ui.btnSent")}</span>`;
        window.setTimeout(
          /**
           * 短暂展示已发送反馈后恢复按钮默认态。
           *
           * @returns {void}
           */
          () => {
            sendBtn.classList.remove("is-sent");
            sendBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnSend")}</span>`;
            sendBtn.disabled = !uiState.canSendMessage;
          },
          1800,
        );
      } else {
        sendBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnSend")}</span>`;
        sendBtn.disabled = !uiState.canSendMessage;
      }
    },
  );

  // 2. 微调发送次按钮
  const tweakBtn = document.createElement("button");
  tweakBtn.type = "button";
  tweakBtn.className = "btn btn-secondary";
  tweakBtn.innerHTML = `${ICONS.edit}<span>${t("ui.btnTweak")}</span>`;
  tweakBtn.title = t("ui.btnTweakTitle", { index: index + 1 });
  tweakBtn.addEventListener(
    "click",
    /**
     * 打开当前卡片的内联微调编辑器。
     *
     * @returns {void}
     */
    () => {
      openInlineEditor(conversationId, item);
    },
  );

  // 3. 复制轻量按钮
  const copyBtn = document.createElement("button");
  copyBtn.type = "button";
  copyBtn.className = "btn btn-ghost";
  copyBtn.innerHTML = `${ICONS.copy}<span>${t("ui.btnCopy")}</span>`;
  copyBtn.title = t("ui.btnCopyTitle");
  copyBtn.addEventListener(
    "click",
    /**
     * 复制当前提示词并提供短暂已复制反馈。
     *
     * @returns {Promise<void>}
     */
    async () => {
      const copied = await copyTextToClipboard(item.prompt);
      if (!copied) {
        showToast(t("ui.toastCopyFailed"), "error");
        return;
      }
      copyBtn.classList.add("is-copied");
      copyBtn.innerHTML = `${ICONS.check}<span>${t("ui.btnCopied")}</span>`;
      window.setTimeout(
        /**
         * 恢复复制按钮默认样式与文案。
         *
         * @returns {void}
         */
        () => {
          copyBtn.classList.remove("is-copied");
          copyBtn.innerHTML = `${ICONS.copy}<span>${t("ui.btnCopy")}</span>`;
        },
        1600,
      );
    },
  );

  actions.append(sendBtn, tweakBtn, copyBtn);
  card.appendChild(actions);

  return card;
}

/**
 * 根据文本内容自动调整内联编辑框高度，避免出现多余滚动条。
 *
 * @param {HTMLTextAreaElement} textarea 文本域元素
 * @returns {void}
 */
function autoGrowTextarea(textarea: HTMLTextAreaElement): void {
  textarea.style.height = "auto";
  const nextHeight = Math.min(220, Math.max(74, textarea.scrollHeight + 2));
  textarea.style.height = `${nextHeight}px`;
}

/**
 * 按建议 ID 查找对应的卡片 DOM 节点，避免依赖 `CSS.escape` 转义特殊字符。
 *
 * @param {string} suggestionId 建议唯一 ID
 * @returns {HTMLElement | null} 匹配的卡片元素
 */
function findSuggestionCardElement(suggestionId: string): HTMLElement | null {
  const cards = dom.contentRoot.querySelectorAll<HTMLElement>("article[data-suggestion-id]");
  for (const card of cards) {
    if (card.dataset.suggestionId === suggestionId) {
      return card;
    }
  }
  return null;
}

/**
 * 在指定建议卡片内平滑展开微调编辑器，预填文本并把光标定位到末尾。
 *
 * @param {string} conversationId 所属会话 ID
 * @param {SuggestionItem} item 目标建议条目
 * @returns {void}
 */
function openInlineEditor(conversationId: string, item: SuggestionItem): void {
  // 若已打开同一张卡片的编辑器，直接重新聚焦
  if (
    uiState.editor &&
    uiState.editor.suggestionId === item.id &&
    uiState.editor.conversationId === conversationId
  ) {
    const existingCard = findSuggestionCardElement(item.id);
    const existingInput = existingCard?.querySelector<HTMLTextAreaElement>(".editor-textarea");
    if (existingInput) {
      existingInput.focus();
      const end = existingInput.value.length;
      existingInput.setSelectionRange(end, end);
      return;
    }
  }

  // 若正在编辑另一张卡片，先清理旧的编辑 DOM（不触发整页重绘）
  teardownActiveEditorDom();

  const card = findSuggestionCardElement(item.id);
  if (!card) {
    return;
  }

  uiState.editor = {
    suggestionId: item.id,
    conversationId,
    draft: item.prompt,
    sending: false,
  };

  card.classList.add("is-editing");
  const promptEl = card.querySelector<HTMLElement>(".card-prompt");
  const actionsEl = card.querySelector<HTMLElement>(".card-actions");
  if (promptEl) {
    promptEl.hidden = true;
  }
  if (actionsEl) {
    actionsEl.hidden = true;
  }

  const editorWrap = document.createElement("div");
  editorWrap.className = "inline-editor";

  const textarea = document.createElement("textarea");
  textarea.className = "editor-textarea";
  textarea.value = item.prompt;
  textarea.setAttribute("aria-label", t("ui.editTextareaAria"));

  const editorFooter = document.createElement("div");
  editorFooter.className = "editor-footer";

  const hint = document.createElement("span");
  hint.className = "editor-hint";
  hint.textContent = uiState.canSendMessage
    ? t("ui.editHintSend")
    : t("ui.editHintCancelOnly");

  const editorActions = document.createElement("div");
  editorActions.className = "editor-actions";

  const cancelBtn = document.createElement("button");
  cancelBtn.type = "button";
  cancelBtn.className = "btn btn-secondary";
  cancelBtn.textContent = t("common.cancel");

  const confirmBtn = document.createElement("button");
  confirmBtn.type = "button";
  confirmBtn.className = "btn btn-primary";
  if (uiState.canSendMessage) {
    confirmBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnConfirmSend")}</span>`;
  } else {
    confirmBtn.innerHTML = `${ICONS.copy}<span>${t("ui.btnCopyEdited")}</span>`;
    confirmBtn.title = t("ui.btnCopyEditedTitle");
  }

  /**
   * 提交微调后的文本：支持直接发送时调用宿主 sendMessage，否则降级复制到剪贴板。
   *
   * @returns {Promise<void>}
   */
  const submitEditedPrompt = async (): Promise<void> => {
    if (!uiState.editor || uiState.editor.sending) {
      return;
    }
    const text = textarea.value.trim();
    if (!text) {
      showToast(t("ui.toastPromptEmpty"), "error");
      textarea.focus();
      return;
    }

    if (!uiState.canSendMessage) {
      const copied = await copyTextToClipboard(text);
      if (copied) {
        showToast(t("ui.toastCopiedEdited"), "success");
        closeInlineEditor();
      } else {
        showToast(t("ui.toastCopyEditedFailed"), "error");
      }
      return;
    }

    uiState.editor.sending = true;
    textarea.disabled = true;
    cancelBtn.disabled = true;
    confirmBtn.disabled = true;
    confirmBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnSending")}</span>`;

    const ok = await sendPromptToHost(text);
    if (ok) {
      closeInlineEditor();
      return;
    }

    if (uiState.editor) {
      uiState.editor.sending = false;
    }
    textarea.disabled = false;
    cancelBtn.disabled = false;
    confirmBtn.disabled = false;
    confirmBtn.innerHTML = `${ICONS.send}<span>${t("ui.btnConfirmSend")}</span>`;
    textarea.focus();
  };

  textarea.addEventListener(
    "input",
    /**
     * 同步草稿内容并自适应调整编辑框高度。
     *
     * @returns {void}
     */
    () => {
      if (uiState.editor) {
        uiState.editor.draft = textarea.value;
      }
      autoGrowTextarea(textarea);
    },
  );

  textarea.addEventListener(
    "keydown",
    /**
     * 监听编辑框内快捷键：Cmd/Ctrl+Enter 提交，Esc 取消编辑。
     *
     * @param {KeyboardEvent} event 键盘事件
     * @returns {void}
     */
    (event) => {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        closeInlineEditor();
        return;
      }
      if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
        event.preventDefault();
        event.stopPropagation();
        void submitEditedPrompt();
      }
    },
  );

  cancelBtn.addEventListener(
    "click",
    /**
     * 取消内联微调并收起编辑框。
     *
     * @returns {void}
     */
    () => {
      closeInlineEditor();
    },
  );

  confirmBtn.addEventListener(
    "click",
    /**
     * 点击确认发送或复制修改后的提示词。
     *
     * @returns {void}
     */
    () => {
      void submitEditedPrompt();
    },
  );

  editorActions.append(cancelBtn, confirmBtn);
  editorFooter.append(hint, editorActions);
  editorWrap.append(textarea, editorFooter);
  card.appendChild(editorWrap);

  // 聚焦并将光标精准定位到文本末尾
  autoGrowTextarea(textarea);
  textarea.focus();
  const textLen = textarea.value.length;
  textarea.setSelectionRange(textLen, textLen);
  card.scrollIntoView({ block: "nearest", behavior: "smooth" });
}

/**
 * 仅移除当前已挂载的内联编辑器 DOM 并恢复对应卡片的正常展示态。
 *
 * @returns {void}
 */
function teardownActiveEditorDom(): void {
  const editingCard = dom.contentRoot.querySelector<HTMLElement>(
    ".suggestion-card.is-editing",
  );
  if (!editingCard) {
    return;
  }
  editingCard.classList.remove("is-editing");
  const editorWrap = editingCard.querySelector(".inline-editor");
  if (editorWrap) {
    editorWrap.remove();
  }
  const promptEl = editingCard.querySelector<HTMLElement>(".card-prompt");
  const actionsEl = editingCard.querySelector<HTMLElement>(".card-actions");
  if (promptEl) {
    promptEl.hidden = false;
  }
  if (actionsEl) {
    actionsEl.hidden = false;
  }
}

/**
 * 关闭内联微调编辑器；若编辑期间后台有新建议到达，立刻刷新卡片区。
 *
 * @returns {void}
 */
function closeInlineEditor(): void {
  teardownActiveEditorDom();
  uiState.editor = null;

  if (uiState.pendingContentRender) {
    renderContentArea(true);
  } else {
    renderGeneratingBar();
  }
}

/**
 * 渲染底部状态栏元信息（模型简称、上次更新相对时间与耗时）。
 *
 * @returns {void}
 */
function renderFooter(): void {
  if (!uiState.connected) {
    dom.footerMeta.textContent = uiState.connectingError ? t("ui.footerDisconnected") : t("ui.footerConnecting");
    return;
  }

  const payload = uiState.payload;
  if (!payload) {
    dom.footerMeta.textContent = t("ui.footerLoading");
    return;
  }

  const active = payload.active;
  const modelId = active?.model || payload.settings.model || "gemini-helium-low";
  const parts: string[] = [getModelDisplayLabel(modelId)];

  if (active?.updatedAt) {
    const rel = formatRelativeTime(active.updatedAt);
    if (rel) {
      parts.push(rel);
    }
  }

  const durationText = formatDuration(active?.durationMs);
  if (durationText) {
    parts.push(durationText);
  }

  dom.footerMeta.textContent = parts.join(" · ");
}

/**
 * 拉取当前选中会话（或自动跟随最新会话）的下一步提示词建议。
 * 内置单飞防重入保护，并按请求序号忽略过期的并发返回。
 *
 * @param {{ silent?: boolean; forceEpoch?: boolean }} [options] 拉取选项
 * @returns {Promise<void>}
 */
async function fetchSuggestions(options?: {
  silent?: boolean;
  forceEpoch?: boolean;
}): Promise<void> {
  if (!uiState.connected) {
    return;
  }
  if (uiState.pollInFlight && !options?.forceEpoch) {
    return;
  }

  const epoch = options?.forceEpoch ? ++uiState.requestEpoch : uiState.requestEpoch;
  uiState.pollInFlight = true;

  try {
    const args: Record<string, unknown> = {};
    if (uiState.selectedConversationId) {
      args.conversationId = uiState.selectedConversationId;
    }

    const result = await app.callServerTool({
      name: "get_suggestions",
      arguments: args,
    });

    if (epoch !== uiState.requestEpoch) {
      return;
    }

    const { payload, errorText } = extractPayloadFromToolResult(result);
    if (payload) {
      applyPayload(payload);
    } else if (errorText && !options?.silent) {
      showToast(errorText, "error");
    }
  } catch (error) {
    if (!options?.silent) {
      showToast(t("ui.toastFetchFailed", { error: formatErrorMessage(error) }), "error");
    }
  } finally {
    uiState.pollInFlight = false;
    scheduleNextPoll();
  }
}

/**
 * 清除当前轮询定时器。
 *
 * @returns {void}
 */
function clearPollTimer(): void {
  if (uiState.pollTimerId !== null) {
    window.clearTimeout(uiState.pollTimerId);
    uiState.pollTimerId = null;
  }
}

/**
 * 按当前会话状态与页面可见性安排下一次智能轮询：
 * 页面隐藏时暂停；生成中为 1200ms；平时为 2500ms。
 *
 * @returns {void}
 */
function scheduleNextPoll(): void {
  clearPollTimer();
  if (!uiState.connected || document.hidden) {
    return;
  }

  const isGenerating =
    uiState.regeneratingRequest || uiState.payload?.active?.status === "generating";
  const delay = isGenerating ? POLL_GENERATING_MS : POLL_NORMAL_MS;

  uiState.pollTimerId = window.setTimeout(
    /**
     * 触发定时静默轮询刷新。
     *
     * @returns {void}
     */
    () => {
      uiState.pollTimerId = null;
      void fetchSuggestions({ silent: true });
    },
    delay,
  );
}

/**
 * 手动触发重新生成下一步提示词。
 *
 * @returns {Promise<void>}
 */
async function handleRegenerate(): Promise<void> {
  const isGenerating =
    uiState.regeneratingRequest || uiState.payload?.active?.status === "generating";
  if (!uiState.connected || isGenerating) {
    return;
  }

  uiState.regeneratingRequest = true;
  const epoch = ++uiState.requestEpoch;
  renderHeader();
  renderGeneratingBar();
  renderContentArea(false);

  try {
    const args: Record<string, unknown> = { force: true };
    if (uiState.selectedConversationId) {
      args.conversationId = uiState.selectedConversationId;
    } else if (uiState.payload?.active?.conversationId) {
      args.conversationId = uiState.payload.active.conversationId;
    }

    const result = await app.callServerTool({
      name: "regenerate_suggestions",
      arguments: args,
    });

    if (epoch !== uiState.requestEpoch) {
      return;
    }

    const { payload, errorText } = extractPayloadFromToolResult(result);
    if (payload) {
      applyPayload(payload);
    }
    if (errorText) {
      showToast(errorText, "error");
    }
  } catch (error) {
    showToast(t("ui.toastRegenerateFailed", { error: formatErrorMessage(error) }), "error");
  } finally {
    uiState.regeneratingRequest = false;
    renderHeader();
    renderGeneratingBar();
    renderContentArea(false);
    scheduleNextPoll();
  }
}

/**
 * 清空当前展示会话的建议列表。
 *
 * @returns {Promise<void>}
 */
async function handleDismissSuggestions(): Promise<void> {
  const active = uiState.payload?.active;
  if (!uiState.connected || !active || uiState.dismissingRequest) {
    return;
  }

  uiState.dismissingRequest = true;
  const epoch = ++uiState.requestEpoch;
  renderHeader();

  try {
    const result = await app.callServerTool({
      name: "dismiss_suggestions",
      arguments: { conversationId: active.conversationId },
    });

    if (epoch !== uiState.requestEpoch) {
      return;
    }

    // 清空建议时若编辑器打开在当前会话上，先安全关闭避免悬空
    if (uiState.editor?.conversationId === active.conversationId) {
      teardownActiveEditorDom();
      uiState.editor = null;
      uiState.pendingContentRender = false;
    }

    const { payload, errorText } = extractPayloadFromToolResult(result);
    if (payload) {
      applyPayload(payload);
      showToast(t("ui.toastDismissed"), "info");
    } else if (errorText) {
      showToast(errorText, "error");
    }
  } catch (error) {
    showToast(t("ui.toastDismissFailed", { error: formatErrorMessage(error) }), "error");
  } finally {
    uiState.dismissingRequest = false;
    renderHeader();
  }
}

/**
 * 保存插件设置变更并立即同步最新面板状态。
 *
 * @param {Partial<Pick<PluginSettings, "enabled" | "model" | "suggestionCount">>} patch 待更新的设置字段
 * @returns {Promise<void>}
 */
async function handleUpdateSettings(
  patch: Partial<
    Pick<
      PluginSettings,
      | "language"
      | "enabled"
      | "enableApp"
      | "enableCli"
      | "enableIde"
      | "overlayEnabled"
      | "overlayGlassEnabled"
      | "overlayOptimizeAnchorEnabled"
      | "enableCombinedTitle"
      | "titleEnabled"
      | "titleEnableCli"
      | "titleModel"
      | "model"
      | "suggestionCount"
      | "quotaRefreshMinutes"
      | "overlayShortcuts"
    >
  >,
): Promise<void> {
  if (!uiState.connected || uiState.settingsSaving) {
    return;
  }

  uiState.settingsSaving = true;
  const epoch = ++uiState.requestEpoch;
  renderSettingsDrawer();

  try {
    const args: Record<string, unknown> = { ...patch };
    if (uiState.selectedConversationId) {
      args.conversationId = uiState.selectedConversationId;
    }
    const result = await app.callServerTool({
      name: "update_settings",
      arguments: args,
    });

    if (epoch !== uiState.requestEpoch) {
      return;
    }

    const { payload, errorText } = extractPayloadFromToolResult(result);
    if (payload) {
      applyPayload(payload);
      showToast(t("ui.toastSettingsSaved"), "success");
    } else if (errorText) {
      showToast(errorText, "error");
    }
  } catch (error) {
    showToast(t("ui.toastSettingsSaveFailed", { error: formatErrorMessage(error) }), "error");
  } finally {
    uiState.settingsSaving = false;
    renderSettingsDrawer();
    renderHeader();
  }
}

/**
 * 切换查看的来源会话并立刻刷新建议数据。
 *
 * @param {string | null} conversationId 目标会话 ID；null 表示自动跟随最新
 * @returns {void}
 */
function handleConversationChange(conversationId: string | null): void {
  uiState.selectedConversationId = conversationId;
  if (uiState.editor) {
    teardownActiveEditorDom();
    uiState.editor = null;
    uiState.pendingContentRender = false;
  }
  renderHeader();
  void fetchSuggestions({ silent: false, forceEpoch: true });
}

/**
 * 判断当前键盘事件的目标元素是否为可输入控件，避免输入时误触发面板快捷键。
 *
 * @param {EventTarget | null} target 事件目标节点
 * @returns {boolean} 是否处于输入控件内
 */
function isEditableTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) {
    return false;
  }
  const tagName = target.tagName;
  if (tagName === "TEXTAREA" || tagName === "INPUT" || tagName === "SELECT") {
    return true;
  }
  return target.isContentEditable;
}

/**
 * 绑定所有静态 DOM 交互事件、页面可见性监听与面板级键盘快捷键。
 *
 * @returns {void}
 */
function bindDomEvents(): void {
  dom.btnRegenerate.addEventListener(
    "click",
    /**
     * 点击顶部重新生成按钮。
     *
     * @returns {void}
     */
    () => {
      void handleRegenerate();
    },
  );

  dom.btnDismiss.addEventListener(
    "click",
    /**
     * 点击顶部清空建议按钮。
     *
     * @returns {void}
     */
    () => {
      void handleDismissSuggestions();
    },
  );

  dom.btnSettings.addEventListener(
    "click",
    /**
     * 展开或收起内联设置抽屉。
     *
     * @returns {void}
     */
    () => {
      uiState.settingsOpen = !uiState.settingsOpen;
      if (!uiState.settingsOpen) {
        uiState.recordingShortcutKey = null;
      }
      renderHeader();
      renderSettingsDrawer();
    },
  );

  dom.conversationSelect.addEventListener(
    "change",
    /**
     * 处理来源会话下拉选择变更。
     *
     * @returns {void}
     */
    () => {
      const value = dom.conversationSelect.value.trim();
      handleConversationChange(value ? value : null);
    },
  );

  dom.btnFollowLatest.addEventListener(
    "click",
    /**
     * 点击历史提示条中的「切回最新」按钮。
     *
     * @returns {void}
     */
    () => {
      handleConversationChange(null);
    },
  );

  dom.settingLanguage.addEventListener(
    "change",
    /**
     * 处理界面语言下拉选择变更，持久化至 config.json 并实时热切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ language: dom.settingLanguage.value });
    },
  );

  dom.settingEnabled.addEventListener(
    "change",
    /**
     * 处理自动预测总开关切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ enabled: dom.settingEnabled.checked });
    },
  );

  /**
   * 校验并提交单个客户端开关（APP / CLI / IDE）变更：仅发送本次点击的单字段补丁，
   * 避免并发修改时用本地缓存覆盖悬浮窗刚刚保存的其他端开关；最终由后端校验至少保留 1 端。
   *
   * @param {"enableApp" | "enableCli" | "enableIde"} field 目标客户端配置字段
   * @param {HTMLInputElement} input 对应的复选框元素
   * @returns {void}
   */
  const handleClientSwitchChange = (
    field: "enableApp" | "enableCli" | "enableIde",
    input: HTMLInputElement,
  ): void => {
    const nextApp = field === "enableApp" ? input.checked : dom.settingEnableApp.checked;
    const nextCli = field === "enableCli" ? input.checked : dom.settingEnableCli.checked;
    const nextIde = field === "enableIde" ? input.checked : dom.settingEnableIde.checked;
    if (!nextApp && !nextCli && !nextIde) {
      input.checked = true;
      showToast(t("ui.settingClientMinOne"), "error");
      return;
    }
    void handleUpdateSettings({
      [field]: input.checked,
    });
  };

  dom.settingEnableApp.addEventListener(
    "change",
    /**
     * 处理开启 APP 开关切换。
     *
     * @returns {void}
     */
    () => {
      handleClientSwitchChange("enableApp", dom.settingEnableApp);
    },
  );

  dom.settingEnableCli.addEventListener(
    "change",
    /**
     * 处理开启 CLI 开关切换。
     *
     * @returns {void}
     */
    () => {
      handleClientSwitchChange("enableCli", dom.settingEnableCli);
    },
  );

  dom.settingEnableIde.addEventListener(
    "change",
    /**
     * 处理开启 IDE 开关切换。
     *
     * @returns {void}
     */
    () => {
      handleClientSwitchChange("enableIde", dom.settingEnableIde);
    },
  );

  dom.settingModel.addEventListener(
    "change",
    /**
     * 处理预测模型下拉变更。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ model: dom.settingModel.value });
    },
  );

  dom.settingCombinedTitle.addEventListener(
    "change",
    /**
     * 处理自动维护会话标题主开关切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({
        titleEnabled: dom.settingCombinedTitle.checked,
      });
    },
  );

  dom.settingTitleEnableCli.addEventListener(
    "change",
    /**
     * 处理 CLI 自动命名开关切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({
        titleEnableCli: dom.settingTitleEnableCli.checked,
      });
    },
  );

  dom.settingTitleModel.addEventListener(
    "change",
    /**
     * 处理纯命名轻量模型下拉变更。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ titleModel: dom.settingTitleModel.value });
    },
  );

  dom.settingOptimizeAnchor.addEventListener(
    "change",
    /**
     * 处理输入框跟随优化图标开关切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ overlayOptimizeAnchorEnabled: dom.settingOptimizeAnchor.checked });
    },
  );

  dom.settingOverlayGlass.addEventListener(
    "change",
    /**
     * 处理悬浮窗磨砂玻璃开关切换。
     *
     * @returns {void}
     */
    () => {
      void handleUpdateSettings({ overlayGlassEnabled: dom.settingOverlayGlass.checked });
    },
  );

  dom.settingQuotaRefresh.addEventListener(
    "change",
    /**
     * 处理额度自动刷新间隔下拉选择变更。
     *
     * @returns {void}
     */
    () => {
      const minutes = Number.parseInt(dom.settingQuotaRefresh.value, 10);
      if (Number.isInteger(minutes) && minutes >= 1 && minutes <= 60) {
        void handleUpdateSettings({ quotaRefreshMinutes: minutes });
      }
    },
  );

  dom.btnToggleShortcuts.addEventListener(
    "click",
    /**
     * 展开或收起全局快捷键配置列表，收起时自动终止正在进行的录制。
     *
     * @returns {void}
     */
    () => {
      uiState.shortcutsExpanded = !uiState.shortcutsExpanded;
      if (!uiState.shortcutsExpanded) {
        uiState.recordingShortcutKey = null;
      }
      renderSettingsDrawer();
    },
  );

  dom.btnResetShortcuts.addEventListener(
    "click",
    /**
     * 一键将全部 15 项全局快捷键恢复为默认值并同步落盘。
     *
     * @returns {void}
     */
    () => {
      uiState.recordingShortcutKey = null;
      const defaults: Record<string, string> = {};
      for (const meta of SHORTCUT_ACTION_LIST) {
        defaults[meta.key] = meta.defaultValue;
      }
      void handleUpdateSettings({ overlayShortcuts: defaults });
    },
  );

  dom.settingShortcutsList.addEventListener(
    "click",
    /**
     * 事件委托处理快捷键列表中的录制、切换任意 ⌘、单项复位与清除禁用按钮点击。
     *
     * @param {MouseEvent} event 点击事件
     * @returns {void}
     */
    (event) => {
      const btn = (event.target as HTMLElement | null)?.closest<HTMLButtonElement>(
        "button[data-shortcut-action]",
      );
      if (!btn || btn.disabled) {
        return;
      }
      const action = btn.dataset.shortcutAction;
      const key = btn.dataset.shortcutKey;
      if (!action || !key) {
        return;
      }
      const meta = SHORTCUT_ACTION_LIST.find(
        /**
         * 查找目标快捷键项元数据。
         * @param {ShortcutActionMeta} item 元数据项
         * @returns {boolean} 是否匹配
         */
        (item) => item.key === key,
      );
      if (!meta) {
        return;
      }

      if (action === "record") {
        uiState.recordingShortcutKey = uiState.recordingShortcutKey === key ? null : key;
        renderSettingsDrawer();
        return;
      }

      uiState.recordingShortcutKey = null;
      if (action === "clear") {
        void handleUpdateSettings({ overlayShortcuts: { [key]: "" } });
      } else if (action === "reset") {
        void handleUpdateSettings({ overlayShortcuts: { [key]: meta.defaultValue } });
      } else if (action === "anycmd") {
        const current = getEffectiveShortcuts(uiState.payload?.settings)[key] ?? "";
        const nextVal = current
          .split("+")
          .map(
            /**
             * 将左右限定 Command 规范替换为不限左右的 cmd。
             * @param {string} tok 修饰键或主键 token
             * @returns {string} 替换后的 token
             */
            (tok) => (tok === "lcmd" || tok === "rcmd" ? "cmd" : tok),
          )
          .join("+");
        void handleUpdateSettings({ overlayShortcuts: { [key]: nextVal } });
      }
    },
  );

  window.addEventListener(
    "keyup",
    /**
     * 松开左右修饰键时从实时追踪集合中移除，防止状态残留。
     *
     * @param {KeyboardEvent} event 键盘抬起事件
     * @returns {void}
     */
    (event) => {
      uiState.heldSideModifiers.delete(event.code);
    },
  );

  window.addEventListener(
    "blur",
    /**
     * 面板失焦时清空物理修饰键追踪集合并退出快捷键录制态。
     *
     * @returns {void}
     */
    () => {
      uiState.heldSideModifiers.clear();
      if (uiState.recordingShortcutKey) {
        uiState.recordingShortcutKey = null;
        renderSettingsDrawer();
      }
    },
  );

  dom.settingCountGroup.addEventListener(
    "click",
    /**
     * 处理建议条数分段按钮点击事件（1 / 2 / 3 条）。
     *
     * @param {MouseEvent} event 点击事件
     * @returns {void}
     */
    (event) => {
      const target = (event.target as HTMLElement | null)?.closest<HTMLButtonElement>(
        ".seg-btn",
      );
      if (!target || target.disabled) {
        return;
      }
      const nextCount = Number(target.dataset.count);
      if (![1, 2, 3].includes(nextCount)) {
        return;
      }
      if (uiState.payload?.settings.suggestionCount === nextCount) {
        return;
      }
      void handleUpdateSettings({ suggestionCount: nextCount });
    },
  );

  document.addEventListener(
    "visibilitychange",
    /**
     * 监听页面可见性：隐藏时暂停轮询，恢复可见时立刻刷新一次。
     *
     * @returns {void}
     */
    () => {
      if (document.hidden) {
        clearPollTimer();
      } else if (uiState.connected) {
        void fetchSuggestions({ silent: true });
      }
    },
  );

  document.addEventListener(
    "keydown",
    /**
     * 处理全局快捷键录制拦截与面板级键盘快捷键（Tab / 1-3 微调，r 重新生成）。
     *
     * @param {KeyboardEvent} event 键盘事件
     * @returns {void}
     */
    (event) => {
      if (
        event.code === "MetaLeft" ||
        event.code === "MetaRight" ||
        event.code === "AltLeft" ||
        event.code === "AltRight"
      ) {
        uiState.heldSideModifiers.add(event.code);
      }

      if (uiState.recordingShortcutKey) {
        const targetKey = uiState.recordingShortcutKey;
        const meta = SHORTCUT_ACTION_LIST.find(
          /**
           * 匹配正在录制的快捷键项元数据。
           * @param {ShortcutActionMeta} item 元数据项
           * @returns {boolean} 是否匹配
           */
          (item) => item.key === targetKey,
        );
        if (!meta) {
          uiState.recordingShortcutKey = null;
          renderSettingsDrawer();
          return;
        }
        event.preventDefault();
        event.stopPropagation();

        if (event.key === "Escape") {
          uiState.recordingShortcutKey = null;
          renderSettingsDrawer();
          return;
        }
        if (
          event.code === "Backspace" &&
          !event.metaKey &&
          !event.ctrlKey &&
          !event.altKey &&
          !event.shiftKey
        ) {
          uiState.recordingShortcutKey = null;
          void handleUpdateSettings({ overlayShortcuts: { [targetKey]: "" } });
          return;
        }

        const parsed = parseKeyboardEventToShortcut(event, meta.modifiersOnly);
        if (!parsed) {
          if (
            event.code !== "MetaLeft" &&
            event.code !== "MetaRight" &&
            event.code !== "AltLeft" &&
            event.code !== "AltRight" &&
            event.code !== "ControlLeft" &&
            event.code !== "ControlRight" &&
            event.code !== "ShiftLeft" &&
            event.code !== "ShiftRight"
          ) {
            showToast(
              meta.modifiersOnly ? t("ui.recordNeedModifiers") : t("ui.recordNeedModifierOrFn"),
              "error",
            );
          }
          return;
        }

        uiState.recordingShortcutKey = null;
        void handleUpdateSettings({ overlayShortcuts: { [targetKey]: parsed } });
        return;
      }

      if (event.metaKey || event.ctrlKey || event.altKey) {
        return;
      }
      if (isEditableTarget(event.target)) {
        return;
      }

      const active = uiState.payload?.active;
      const suggestions = active?.suggestions ?? [];

      if (event.key === "Tab" && !event.shiftKey) {
        const inSettings =
          event.target instanceof Node && dom.settingsDrawer.contains(event.target);
        if (!inSettings && active && suggestions.length > 0) {
          event.preventDefault();
          openInlineEditor(active.conversationId, suggestions[0]);
        }
        return;
      }

      if (event.key === "1" || event.key === "2" || event.key === "3") {
        const idx = Number(event.key) - 1;
        if (active && suggestions[idx]) {
          event.preventDefault();
          openInlineEditor(active.conversationId, suggestions[idx]);
        }
        return;
      }

      if (event.key === "r" || event.key === "R") {
        event.preventDefault();
        void handleRegenerate();
      }
    },
  );
}

/**
 * 在调用 `app.connect()` 之前注册 MCP Apps 全部生命周期事件回调。
 * 遵循规范确保不错过握手后立即到达的初始工具参数、工具结果与主题上下文通知。
 *
 * @returns {void}
 */
function registerAppHandlers(): void {
  app.ontoolinput =
    /**
     * 接收宿主传递的工具调用输入参数；若包含指定会话 ID 则提前同步。
     *
     * @param {{ arguments?: Record<string, unknown> }} params 工具输入参数
     * @returns {void}
     */
    (params) => {
      const convId = params?.arguments?.conversationId;
      if (typeof convId === "string" && convId.trim()) {
        uiState.selectedConversationId = convId.trim();
        renderHeader();
      }
    };

  app.ontoolresult =
    /**
     * 接收宿主转发的初始或推送工具结果，解析并刷新面板界面。
     *
     * @param {unknown} params 工具结果通知载荷
     * @returns {void}
     */
    (params) => {
      const { payload, errorText } = extractPayloadFromToolResult(params);
      if (payload) {
        applyPayload(payload);
      } else if (errorText) {
        showToast(errorText, "error");
      }
    };

  app.ontoolcancelled =
    /**
     * 处理宿主取消工具执行的通知，重置本地进行中状态。
     *
     * @param {{ reason?: string }} params 取消原因载荷
     * @returns {void}
     */
    (params) => {
      uiState.regeneratingRequest = false;
      uiState.dismissingRequest = false;
      uiState.settingsSaving = false;
      renderHeader();
      renderSettingsDrawer();
      renderGeneratingBar();
      if (params?.reason) {
        showToast(t("ui.toastActionCancelled", { reason: params.reason }), "info");
      }
    };

  app.onhostcontextchanged =
    /**
     * 响应宿主主题、样式变量或安全区变更，实时同步到文档。
     *
     * @param {McpUiHostContext} ctx 增量宿主上下文
     * @returns {void}
     */
    (ctx) => {
      applyHostContext(ctx);
    };
}

/**
 * 启动相对时间定时刷新器，仅局部更新底部状态栏文案而不影响主内容区。
 *
 * @returns {void}
 */
function startRelativeTimeTicker(): void {
  if (uiState.relativeTickTimerId !== null) {
    window.clearInterval(uiState.relativeTickTimerId);
  }
  uiState.relativeTickTimerId = window.setInterval(
    /**
     * 周期刷新底部状态栏的相对时间显示。
     *
     * @returns {void}
     */
    () => {
      if (!document.hidden) {
        renderFooter();
      }
    },
    RELATIVE_TIME_TICK_MS,
  );
}

/**
 * 面板启动入口：绑定 DOM 事件、先注册 MCP App 回调再建立宿主连接，并启动首次数据拉取与轮询。
 *
 * @returns {Promise<void>}
 */
async function bootstrap(): Promise<void> {
  applyStaticI18n();
  bindDomEvents();
  registerAppHandlers();
  renderHeader();
  renderSettingsDrawer();
  renderFooter();
  renderContentArea(true);
  startRelativeTimeTicker();

  try {
    await app.connect();
    uiState.connected = true;
    uiState.connectingError = null;

    applyHostContext(app.getHostContext());
    uiState.canSendMessage = Boolean(app.getHostCapabilities()?.message);

    renderHeader();
    renderSettingsDrawer();
    renderFooter();
    renderContentArea(true);

    // 若握手后尚未通过 ontoolresult 拿到数据，立即主动拉取一次
    if (!uiState.payload) {
      await fetchSuggestions({ silent: false, forceEpoch: true });
    } else {
      scheduleNextPoll();
    }
  } catch (error) {
    uiState.connected = false;
    uiState.connectingError = t("ui.errorConnectFailed", { error: formatErrorMessage(error) });
    renderHeader();
    renderFooter();
    renderContentArea(true);
  }
}

void bootstrap();
