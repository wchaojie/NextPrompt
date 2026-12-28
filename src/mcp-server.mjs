#!/usr/bin/env node
/**
 * Antigravity 下一步提示词插件 MCP Server：
 * - 提供 `ui://next-prompt/panel.html` MCP App 资源；
 * - 注册公开入口工具 `open_next_prompt`（绑定右侧 aux_pane）；
 * - 注册 App-only 工具：`get_suggestions`、`regenerate_suggestions`、`update_settings`、`dismiss_suggestions`。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { isClientEnabled, loadConfig, resolveDataDir, saveConfigPatch } from './config.mjs';
import {
  buildPanelPayload,
  dismissThreadSuggestions,
  readIndex,
  readThreadState,
  saveThreadState,
  syncIndexWithHostState,
  validateConversationId,
} from './storage.mjs';
import { detectClientKind, resolveConversationAppDataDir, resolveTranscriptPath } from './transcript.mjs';
import { spawnWorkerDetached } from './hook.mjs';
import { resolveTitleDataDir, setTitleLockState } from './title-sync.mjs';
import { inspectLegacyPlugins, migrateLegacyDataIfNeeded } from './migration.mjs';
import { ensureOverlayRunning, syncOverlayWithConfig } from './overlay.mjs';
import { createTranslator, resolveLocale, t, translateSkipReason } from './i18n.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

/** 插件根目录绝对路径 */
export const PLUGIN_ROOT = path.resolve(__dirname, '..');

/** MCP App 面板资源 URI */
export const PANEL_RESOURCE_URI = 'ui://next-prompt/panel.html';

/** MCP App HTML MIME 类型 */
export const PANEL_MIME_TYPE = 'text/html;profile=mcp-app';

/**
 * 从插件根目录的 package.json（回退 plugin.json）读取当前语义化版本号。
 * 源码模式与单文件打包模式（dist/mcp-server.mjs）均位于插件根下一级目录，可直接复用。
 * @param {string} pluginRoot 插件根目录绝对路径
 * @returns {string} 插件版本号
 */
export function readPluginVersion(pluginRoot) {
  for (const filename of ['package.json', 'plugin.json']) {
    try {
      const filePath = path.join(pluginRoot, filename);
      if (!fs.existsSync(filePath)) {
        continue;
      }
      const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
      const version = String(parsed?.version || '').trim();
      if (version) {
        return version;
      }
    } catch {
      // 尝试下一个清单文件
    }
  }
  return '0.0.0';
}

/**
 * 从命令行参数中解析 `--data-dir=...` 或 `--data-dir <path>`。
 * @param {string[]} argv 命令行参数切片
 * @returns {string | undefined} 解析出的数据目录参数或 undefined
 */
export function parseDataDirArg(argv) {
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg.startsWith('--data-dir=')) {
      return arg.slice('--data-dir='.length);
    }
    if (arg === '--data-dir' && argv[i + 1]) {
      return argv[i + 1];
    }
  }
  return undefined;
}

/**
 * 读取面板 HTML 资源；若构建产物尚不存在，返回友好降级 HTML 而不抛出未捕获异常。
 * @param {string} pluginRoot 插件根目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} HTML 文本内容
 */
export function loadPanelHtml(pluginRoot, env = process.env, locale) {
  const targetPath = (typeof env?.AGY_NEXT_PROMPT_PANEL_HTML === 'string' && env.AGY_NEXT_PROMPT_PANEL_HTML.trim())
    ? env.AGY_NEXT_PROMPT_PANEL_HTML.trim()
    : path.join(pluginRoot, 'dist', 'panel.html');
  try {
    if (fs.existsSync(targetPath) && fs.statSync(targetPath).isFile()) {
      return fs.readFileSync(targetPath, 'utf8');
    }
  } catch {
    // 读取异常时走降级提示 HTML
  }
  const activeLocale = resolveLocale(locale || 'auto', { env });
  const title = t('backend.mcp.panelNotBuiltTitle', undefined, { locale: activeLocale });
  const body = t('backend.mcp.panelNotBuiltBody', undefined, { locale: activeLocale });
  return [
    '<!doctype html>',
    `<html lang="${activeLocale}">`,
    '<head><meta charset="utf-8"><title>Next Prompt</title></head>',
    '<body style="font-family:system-ui,sans-serif;padding:16px;color:#333;">',
    `<h3>${title}</h3>`,
    `<p>${body}</p>`,
    '</body>',
    '</html>',
  ].join('\n');
}

/**
 * 根据当前 PanelPayload 生成简明本地化摘要文本，用于工具返回中的 text 内容块。
 * @param {Record<string, unknown>} payload 面板数据结构
 * @param {string} [locale] 目标语种代码
 * @returns {string} 本地化摘要
 */
function formatPanelSummary(payload, locale) {
  const activeLocale = locale || payload?.settings?.resolvedLanguage || 'en';
  const tr = createTranslator(activeLocale).t;
  const active = payload?.active;
  if (!active) {
    return tr('backend.mcp.summaryEmpty');
  }
  const titlePart = active.title
    ? tr('backend.mcp.titleQuoted', { title: active.title })
    : tr('common.conversationShort', { id: active.conversationId.slice(0, 8) });
  if (active.status === 'ready' && Array.isArray(active.suggestions) && active.suggestions.length > 0) {
    return tr('backend.mcp.summaryReady', {
      title: titlePart,
      count: active.suggestions.length,
      model: active.model,
    });
  }
  if (active.status === 'generating') {
    return tr('backend.mcp.summaryGenerating', {
      title: titlePart,
      model: active.model,
    });
  }
  if (active.status === 'error') {
    return tr('backend.mcp.summaryError', {
      title: titlePart,
      error: active.error || tr('common.unknownError'),
    });
  }
  if (active.status === 'skipped') {
    return tr('backend.mcp.summarySkipped', {
      title: titlePart,
      reason: translateSkipReason(active.skipReason, activeLocale),
    });
  }
  return tr('backend.mcp.summaryIdle', { title: titlePart });
}

/**
 * 创建并配置完整的 Next Prompt MCP Server 实例。
 * @param {{ dataDir: string, pluginRoot?: string, env?: NodeJS.ProcessEnv, spawnWorker?: typeof spawnWorkerDetached }} options 服务端配置选项
 * @returns {McpServer} 已注册资源与全部工具的 McpServer 实例
 */
export function createNextPromptServer(options) {
  const dataDir = options.dataDir;
  const pluginRoot = options.pluginRoot || PLUGIN_ROOT;
  const env = options.env || process.env;
  const spawner = options.spawnWorker || spawnWorkerDetached;
  const overlaySync = options.syncOverlay || syncOverlayWithConfig;

  const server = new McpServer({
    name: 'next-prompt',
    version: readPluginVersion(pluginRoot),
  });

  /**
   * 解析当前配置生效的语种代码。
   * @returns {string} 标准语种代码
   */
  const getCurrentLocale = () => {
    try {
      const cfg = loadConfig(dataDir, { env });
      return resolveLocale(cfg.language, { env });
    } catch {
      return resolveLocale('auto', { env });
    }
  };

  /**
   * 构造包含旧插件冲突提醒的统一 PanelPayload。
   * @param {string} [conversationId] 可选会话 UUID
   * @returns {Record<string, unknown>} 面板载荷
   */
  const buildPayloadWithWarnings = (conversationId) => {
    const locale = getCurrentLocale();
    const legacy = inspectLegacyPlugins({ env, locale });
    return buildPanelPayload(dataDir, {
      conversationId,
      legacyPluginWarning: legacy.warning,
      env,
    });
  };

  server.registerResource(
    'next-prompt-panel',
    PANEL_RESOURCE_URI,
    {
      title: 'Next Prompt',
      description: 'Antigravity 下一步提示词推荐右侧辅助栏 UI',
      mimeType: PANEL_MIME_TYPE,
      _meta: {
        ui: {
          prefersBorder: false,
        },
      },
    },
    /**
     * 读取并返回面板 HTML 资源内容。
     * @param {URL} uri 请求的资源 URI
     * @returns {Promise<{ contents: Array<Record<string, unknown>> }>} 资源响应结构
     */
    async (uri) => ({
      contents: [
        {
          uri: uri.toString(),
          mimeType: PANEL_MIME_TYPE,
          text: loadPanelHtml(pluginRoot, env, getCurrentLocale()),
          _meta: {
            ui: {
              prefersBorder: false,
            },
          },
        },
      ],
    }),
  );

  server.registerTool(
    'open_next_prompt',
    {
      title: '打开 Next Prompt 面板',
      description: '打开右侧辅助栏展示当前或指定会话的下一步提示词预测结果与快捷操作。',
      inputSchema: {
        conversationId: z.string().optional(),
      },
      _meta: {
        ui: {
          resourceUri: PANEL_RESOURCE_URI,
        },
        'com.google.antigravity/ui': {
          entrypoints: [
            { type: 'aux_pane', title: 'Next Prompt' },
          ],
        },
      },
    },
    /**
     * 返回最新或指定会话的面板数据并触发宿主渲染辅助栏视图。
     * @param {{ conversationId?: string }} args 工具入参
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const payload = buildPayloadWithWarnings(args?.conversationId);
      return {
        content: [{ type: 'text', text: formatPanelSummary(payload, getCurrentLocale()) }],
        structuredContent: payload,
      };
    },
  );

  server.registerTool(
    'get_suggestions',
    {
      title: '获取下一步提示词状态',
      description: '供面板轮询或切换会话时读取最新的建议列表与设置。',
      inputSchema: {
        conversationId: z.string().optional(),
      },
      _meta: {
        ui: {
          visibility: ['app'],
        },
      },
    },
    /**
     * 读取指定或最新会话的完整 PanelPayload。
     * @param {{ conversationId?: string }} args 工具入参
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const payload = buildPayloadWithWarnings(args?.conversationId);
      return {
        content: [{ type: 'text', text: 'ok' }],
        structuredContent: payload,
      };
    },
  );

  server.registerTool(
    'regenerate_suggestions',
    {
      title: '重新生成下一步提示词',
      description: '强制为目标会话异步触发一次后台重新预测，并立即返回 generating 状态。',
      inputSchema: {
        conversationId: z.string().optional(),
        force: z.boolean().optional(),
      },
      _meta: {
        ui: {
          visibility: ['app'],
        },
      },
    },
    /**
     * 标记目标会话为 generating 并以 detached 方式派生后台 worker 执行重算。
     * @param {{ conversationId?: string, force?: boolean }} args 工具入参
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const config = loadConfig(dataDir, { env });
      const rawIndex = readIndex(dataDir);
      let rawTarget = (typeof args?.conversationId === 'string' && args.conversationId.trim())
        ? args.conversationId.trim()
        : '';
      if (!rawTarget) {
        // 与 buildPanelPayload 保持一致：先过滤宿主已归档与已删除会话，再从已开启客户端中选最新活跃目标
        const { activeIndex } = syncIndexWithHostState(dataDir, rawIndex);
        const enabledRecent = Object.values(activeIndex.conversations)
          .filter(
            /**
             * 仅在已开启客户端的活跃历史会话中选取默认重算目标。
             * @param {Record<string, unknown>} item 索引会话摘要
             * @returns {boolean} 对应端已启用返回 true
             */
            (item) => isClientEnabled(item.client, config),
          )
          .sort(
            /**
             * 按更新时间降序排列候选会话。
             * @param {Record<string, unknown>} a 前一项
             * @param {Record<string, unknown>} b 后一项
             * @returns {number} 排序差值
             */
            (a, b) => Number(b.updatedAt || 0) - Number(a.updatedAt || 0),
          );
        const latestEntry = activeIndex.latestConversationId
          ? activeIndex.conversations[activeIndex.latestConversationId]
          : null;
        if (latestEntry && isClientEnabled(latestEntry.client, config)) {
          rawTarget = activeIndex.latestConversationId;
        } else {
          rawTarget = enabledRecent[0]?.conversationId || '';
        }
      }
      if (!rawTarget) {
        const payload = buildPayloadWithWarnings();
        return {
          content: [{ type: 'text', text: t('backend.mcp.noRegenerateTarget', undefined, { locale: getCurrentLocale() }) }],
          structuredContent: payload,
        };
      }

      const cid = validateConversationId(rawTarget);
      const existing = readThreadState(dataDir, cid);
      const appDataDir = existing?.appDataDir || resolveConversationAppDataDir(cid, { enableCli: true, env });
      const client = existing?.client || detectClientKind(appDataDir);
      const transcriptPath = existing?.transcriptPath || resolveTranscriptPath(cid, appDataDir);
      const cwd = existing?.cwd || '';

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
          appDataDir,
          cwd,
          updatedAt: Date.now(),
        },
        { updateLatest: true, defaultModel: config.model },
      );

      const workerPayload = {
        conversationId: cid,
        dataDir,
        appDataDir,
        transcriptPath,
        cwd,
        client,
        force: args?.force ?? true,
        fromHook: false,
        skipDelay: true,
      };
      spawner(workerPayload, { env });

      const payload = buildPayloadWithWarnings(cid);
      return {
        content: [{ type: 'text', text: t('backend.mcp.regenerateTriggered', undefined, { locale: getCurrentLocale() }) }],
        structuredContent: payload,
      };
    },
  );

  server.registerTool(
    'update_settings',
    {
      title: '更新插件配置',
      description: '更新开关、自动命名配置、预测模型或建议条数配置，并返回最新面板数据。',
      inputSchema: {
        language: z.string().optional(),
        enabled: z.boolean().optional(),
        enableApp: z.boolean().optional(),
        enableCli: z.boolean().optional(),
        enableIde: z.boolean().optional(),
        overlayEnabled: z.boolean().optional(),
        overlayGlassEnabled: z.boolean().optional(),
        enableCombinedTitle: z.boolean().optional(),
        titleEnabled: z.boolean().optional(),
        titleEnableCli: z.boolean().optional(),
        titleModel: z.string().optional(),
        titleAllowPbtxtFallback: z.boolean().optional(),
        model: z.string().optional(),
        suggestionCount: z.number().int().min(1).max(3).optional(),
        quotaRefreshMinutes: z.number().int().min(1).max(60).optional(),
        overlayShortcuts: z.record(z.string(), z.string()).optional(),
        conversationId: z.string().optional(),
      },
      _meta: {
        ui: {
          visibility: ['app'],
        },
      },
    },
    /**
     * 校验并保存配置补丁，随后同步桌面悬浮窗状态并返回更新后的 PanelPayload。
     * @param {{ language?: string, enabled?: boolean, enableApp?: boolean, enableCli?: boolean, enableIde?: boolean, overlayEnabled?: boolean, overlayGlassEnabled?: boolean, enableCombinedTitle?: boolean, titleEnabled?: boolean, titleEnableCli?: boolean, titleModel?: string, titleAllowPbtxtFallback?: boolean, model?: string, suggestionCount?: number, quotaRefreshMinutes?: number, overlayShortcuts?: Record<string, string>, conversationId?: string }} args 配置补丁
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const updated = saveConfigPatch(dataDir, {
        language: args?.language,
        enabled: args?.enabled,
        enableApp: args?.enableApp,
        enableCli: args?.enableCli,
        enableIde: args?.enableIde,
        overlayEnabled: args?.overlayEnabled,
        overlayGlassEnabled: args?.overlayGlassEnabled,
        enableCombinedTitle: args?.enableCombinedTitle,
        titleEnabled: args?.titleEnabled,
        titleEnableCli: args?.titleEnableCli,
        titleModel: args?.titleModel,
        titleAllowPbtxtFallback: args?.titleAllowPbtxtFallback,
        model: args?.model,
        suggestionCount: args?.suggestionCount,
        quotaRefreshMinutes: args?.quotaRefreshMinutes,
        overlayShortcuts: args?.overlayShortcuts,
      }, { env });
      if (typeof args?.overlayEnabled === 'boolean') {
        try {
          overlaySync(dataDir, pluginRoot, updated, { env });
        } catch {
          // 悬浮窗启停异常不影响设置保存返回
        }
      }
      const payload = buildPayloadWithWarnings(args?.conversationId);
      return {
        content: [{ type: 'text', text: t('backend.mcp.settingsUpdated', undefined, { locale: getCurrentLocale() }) }],
        structuredContent: payload,
      };
    },
  );

  server.registerTool(
    'toggle_title_lock',
    {
      title: '锁定或解锁会话标题',
      description: '在会话互斥锁保护下切换指定会话的标题锁定状态，防止自动命名覆盖手动标题。',
      inputSchema: {
        conversationId: z.string(),
        locked: z.boolean(),
      },
      _meta: {
        ui: {
          visibility: ['app'],
        },
      },
    },
    /**
     * 在会话锁内更新 title_states/<cid>.json 的锁定状态并返回最新 PanelPayload。
     * @param {{ conversationId: string, locked: boolean }} args 工具入参
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const cid = validateConversationId(args.conversationId);
      const existing = readThreadState(dataDir, cid);
      const appDataDir = existing?.appDataDir || resolveConversationAppDataDir(cid, { enableCli: true, env });
      const titleDataDir = resolveTitleDataDir(env, dataDir);
      const locale = getCurrentLocale();
      await setTitleLockState(titleDataDir, cid, Boolean(args.locked), {
        lockDataDir: dataDir,
        appDataDir,
        env,
        reason: t('backend.mcp.lockReasonPanel', undefined, { locale }),
      });
      const payload = buildPayloadWithWarnings(cid);
      return {
        content: [{
          type: 'text',
          text: args.locked
            ? t('backend.mcp.titleLocked', undefined, { locale })
            : t('backend.mcp.titleUnlocked', undefined, { locale }),
        }],
        structuredContent: payload,
      };
    },
  );

  server.registerTool(
    'dismiss_suggestions',
    {
      title: '清空当前会话建议',
      description: '清空指定会话的推荐列表并将状态重置为 idle。',
      inputSchema: {
        conversationId: z.string(),
      },
      _meta: {
        ui: {
          visibility: ['app'],
        },
      },
    },
    /**
     * 清空指定会话的建议列表并返回最新 PanelPayload。
     * @param {{ conversationId: string }} args 工具入参
     * @returns {Promise<{ content: Array<{ type: 'text', text: string }>, structuredContent: Record<string, unknown> }>} 工具返回
     */
    async (args) => {
      const cid = validateConversationId(args.conversationId);
      dismissThreadSuggestions(dataDir, cid);
      const payload = buildPayloadWithWarnings(cid);
      return {
        content: [{ type: 'text', text: t('backend.mcp.dismissed', undefined, { locale: getCurrentLocale() }) }],
        structuredContent: payload,
      };
    },
  );

  return server;
}

/**
 * 作为独立进程启动 MCP Server 并接入 stdio 传输层。
 * @returns {Promise<void>} 服务连接启动完成
 */
async function startStdioServer() {
  const cliDataDir = parseDataDirArg(process.argv.slice(2));
  const dataDir = resolveDataDir(cliDataDir);
  try {
    await migrateLegacyDataIfNeeded(dataDir);
  } catch {
    // 忽略懒迁移异常，保证 MCP Server 稳定启动
  }
  try {
    const cfg = loadConfig(dataDir);
    if (cfg.overlayEnabled) {
      ensureOverlayRunning(dataDir, PLUGIN_ROOT);
    }
  } catch {
    // 忽略悬浮窗启动异常，保证 MCP Server 稳定接入宿主
  }
  const server = createNextPromptServer({ dataDir, pluginRoot: PLUGIN_ROOT });
  const transport = new StdioServerTransport();
  await server.connect(transport);
}

/**
 * 判断当前模块是否作为 MCP Server 主入口直接执行（兼容通过符号链接目录启动）。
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

if (isDirectCliEntry(__filename)) {
  startStdioServer().catch(
    /**
     * 捕获 MCP 服务启动异常并输出到 stderr（不污染 stdio 协议流）。
     * @param {Error} err 启动异常
     */
    (err) => {
      process.stderr.write(`[next-prompt] MCP server failed: ${err instanceof Error ? err.stack || err.message : String(err)}\n`);
      process.exitCode = 1;
    },
  );
}
