/**
 * 老版本双插件（agy-title + agy-next-prompt）数据安全懒迁移与过渡期防互锁模块。
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  DEFAULT_TITLE_MODEL,
  atomicWriteJsonSync,
  configFilePath,
  detectDefaultClientSwitches,
  expandHome,
  isProductionDataDir,
  readJsonObjectSync,
  validateConfig,
  validateModelId,
} from './config.mjs';
import { withFileLock } from './storage.mjs';
import { t } from './i18n.mjs';

/** 幂等迁移完成标记文件名 */
export const MIGRATION_MARKER_NAME = '.migrated-v1';

/**
 * 返回原 agy-title 默认数据目录路径，支持环境变量覆盖。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} 旧 agy-title 数据目录绝对路径
 */
export function defaultLegacyTitleDataDir(env = process.env) {
  const override = env?.AGY_TITLE_DATA || env?.OIL_AGY_TITLE_DATA;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  return path.resolve(os.homedir(), '.gemini', 'antigravity', 'plugin_data', 'agy-title');
}

/**
 * 返回更名前旧 agy-next-prompt 默认数据目录路径。
 * @returns {string} 旧 agy-next-prompt 数据目录绝对路径
 */
export function defaultLegacyNextPromptDataDir() {
  return path.resolve(os.homedir(), '.gemini', 'antigravity', 'plugin_data', 'agy-next-prompt');
}

/**
 * 返回 Antigravity 全局 config.json 路径，支持 AGY_GLOBAL_CONFIG_PATH 覆盖便于测试。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} 全局 config.json 绝对路径
 */
export function resolveGlobalConfigPath(env = process.env) {
  const override = env?.AGY_GLOBAL_CONFIG_PATH;
  if (typeof override === 'string' && override.trim()) {
    return path.resolve(expandHome(override));
  }
  return path.resolve(os.homedir(), '.gemini', 'config', 'config.json');
}

/**
 * 检查 Antigravity 全局 config.json 是否显式禁用了指定插件。
 * @param {string} pluginName 插件目录名
 * @param {{ globalConfigPath?: string, env?: NodeJS.ProcessEnv }} [options={}] 选项
 * @returns {boolean} 显式禁用返回 true，否则返回 false
 */
export function isPluginGloballyDisabled(pluginName, options = {}) {
  const cfgPath = options.globalConfigPath || resolveGlobalConfigPath(options.env || process.env);
  try {
    const data = readJsonObjectSync(cfgPath, {});
    const plugins = data?.plugins;
    if (!plugins || typeof plugins !== 'object' || Array.isArray(plugins)) {
      return false;
    }
    const entry = plugins[pluginName];
    return Boolean(entry && typeof entry === 'object' && entry.enabled === false);
  } catch {
    return false;
  }
}

/**
 * 探测旧版 agy-title 插件安装目录；显式设置 AGY_LEGACY_TITLE_PLUGIN_DIR 时仅探测该路径。
 * @param {{ legacyTitlePluginDir?: string | null, env?: NodeJS.ProcessEnv }} [options={}] 选项
 * @returns {string | null} 存在旧插件目录则返回绝对路径，否则返回 null
 */
export function findLegacyTitlePluginDir(options = {}) {
  if (options.legacyTitlePluginDir !== undefined) {
    if (!options.legacyTitlePluginDir) {
      return null;
    }
    const resolved = path.resolve(expandHome(String(options.legacyTitlePluginDir)));
    return fs.existsSync(resolved) && fs.statSync(resolved).isDirectory() ? resolved : null;
  }
  const env = options.env || process.env;
  if (env?.AGY_LEGACY_TITLE_PLUGIN_DIR !== undefined) {
    const trimmed = String(env.AGY_LEGACY_TITLE_PLUGIN_DIR || '').trim();
    if (!trimmed) {
      return null;
    }
    const resolved = path.resolve(expandHome(trimmed));
    return fs.existsSync(resolved) && fs.statSync(resolved).isDirectory() ? resolved : null;
  }
  const defaultDir = path.resolve(os.homedir(), '.gemini', 'config', 'plugins', 'agy-title');
  try {
    return fs.existsSync(defaultDir) && fs.statSync(defaultDir).isDirectory() ? defaultDir : null;
  } catch {
    return null;
  }
}

/**
 * 校验旧 agy-title 插件目录是否包含有效的 Stop Hook 配置。
 * @param {string} pluginDir 旧插件目录路径
 * @returns {boolean} 存在有效 Stop Hook 返回 true
 */
function hasValidLegacyTitleHook(pluginDir) {
  const hooksPath = path.join(pluginDir, 'hooks.json');
  if (!fs.existsSync(hooksPath)) {
    return false;
  }
  try {
    const data = readJsonObjectSync(hooksPath, {});
    const entry = data?.['agy-title'];
    return Boolean(entry && typeof entry === 'object' && Array.isArray(entry.Stop) && entry.Stop.length > 0);
  } catch {
    return false;
  }
}

/**
 * 精确检测过渡期旧 agy-title 是否会与本轮标题写入发生并发双跑，避免无锁互锁，同时杜绝互相让位死局。
 * 规则：
 * 1) 仅当旧 agy-title 已安装、含有效 Stop Hook、未被全局禁用、且其自身 config.json 对当前端处于启用态时才可能冲突；
 * 2) 当本插件沿用目录名 agy-next-prompt 且处于 combined 模式（CLI 端需 enableCli=true）时，
 *    旧 agy-title 的 next_prompt_handoff_reason 会主动让位，此时本插件绝不退让；
 * 3) 当本插件走 title_only 模式（或更改了插件目录名）时，旧 agy-title 不会让位，本插件暂避标题写回。
 * @param {{ mode: 'combined' | 'suggest_only' | 'title_only', client: 'desktop' | 'cli' | 'ide', config: Record<string, unknown>, currentPluginDirName?: string, legacyTitlePluginDir?: string | null, legacyTitleDataDir?: string, globalConfigPath?: string, env?: NodeJS.ProcessEnv }} params 检测参数
 * @returns {{ defer: boolean, reason: string, legacyPluginDir: string | null }} 检测结果
 */
export function detectLegacyTitleConflict(params) {
  const env = params.env || process.env;
  const legacyPluginDir = findLegacyTitlePluginDir({
    legacyTitlePluginDir: params.legacyTitlePluginDir,
    env,
  });
  if (!legacyPluginDir || !hasValidLegacyTitleHook(legacyPluginDir)) {
    return { defer: false, reason: '', legacyPluginDir: null };
  }
  if (isPluginGloballyDisabled('agy-title', { globalConfigPath: params.globalConfigPath, env })) {
    return { defer: false, reason: '', legacyPluginDir };
  }

  // 读取旧 agy-title 自身配置，若旧插件已被 pause 或关闭对应端，绝不向已暂停插件退让
  const legacyDataDir = params.legacyTitleDataDir || defaultLegacyTitleDataDir(env);
  let legacyCfg = {};
  try {
    legacyCfg = readJsonObjectSync(path.join(legacyDataDir, 'config.json'), {});
  } catch {
    legacyCfg = {};
  }
  if (legacyCfg.enabled === false) {
    return { defer: false, reason: '', legacyPluginDir };
  }
  if (params.client === 'cli' && legacyCfg.enable_cli === false) {
    return { defer: false, reason: '', legacyPluginDir };
  }

  // 判断旧 agy-title 是否会主动让位给本插件
  const currentDirName = params.currentPluginDirName || 'next-prompt';
  const legacyWillYield = currentDirName === 'agy-next-prompt'
    && params.mode === 'combined'
    && params.config?.enabled !== false
    && params.config?.enableCombinedTitle !== false
    && (params.client !== 'cli' || params.config?.enableCli === true);

  if (legacyWillYield) {
    return { defer: false, reason: '', legacyPluginDir };
  }

  return {
    defer: true,
    reason: 'deferred_to_legacy_agy_title',
    legacyPluginDir,
  };
}

/**
 * 检查是否存在未卸载的旧版 agy-title 或更名前旧版 agy-next-prompt 插件，供 doctor 与 MCP 面板生成卸载提醒。
 * @param {{ legacyTitlePluginDir?: string | null, legacyNextPromptPluginDir?: string | null, globalConfigPath?: string, env?: NodeJS.ProcessEnv }} [options={}] 选项
 * @returns {{ installed: boolean, active: boolean, skillConflict: boolean, pluginDir: string | null, legacyNextPromptInstalled: boolean, legacyNextPromptDir: string | null, warning: string | null }} 检测结果
 */
export function inspectLegacyPlugins(options = {}) {
  const env = options.env || process.env;
  const legacyDir = findLegacyTitlePluginDir({
    legacyTitlePluginDir: options.legacyTitlePluginDir,
    env,
  });

  // 同时检测更名前遗留的 ~/.gemini/config/plugins/agy-next-prompt（含悬空软链接）
  const legacyNpPath = options.legacyNextPromptPluginDir !== undefined
    ? (options.legacyNextPromptPluginDir ? path.resolve(expandHome(String(options.legacyNextPromptPluginDir))) : null)
    : (env?.AGY_LEGACY_NEXT_PROMPT_PLUGIN_DIR !== undefined
      ? (String(env.AGY_LEGACY_NEXT_PROMPT_PLUGIN_DIR || '').trim()
        ? path.resolve(expandHome(String(env.AGY_LEGACY_NEXT_PROMPT_PLUGIN_DIR).trim()))
        : null)
      : path.resolve(os.homedir(), '.gemini', 'config', 'plugins', 'agy-next-prompt'));

  let legacyNpInstalled = false;
  if (legacyNpPath) {
    try {
      fs.lstatSync(legacyNpPath);
      legacyNpInstalled = true;
    } catch {
      legacyNpInstalled = false;
    }
  }
  const legacyNpActive = legacyNpInstalled && !isPluginGloballyDisabled('agy-next-prompt', {
    globalConfigPath: options.globalConfigPath,
    env,
  });

  const disabled = legacyDir
    ? isPluginGloballyDisabled('agy-title', { globalConfigPath: options.globalConfigPath, env })
    : true;
  const active = Boolean(legacyDir) && !disabled && hasValidLegacyTitleHook(legacyDir);
  const skillConflict = Boolean(legacyDir) && !disabled && fs.existsSync(path.join(legacyDir, 'skills', 'agy-title', 'SKILL.md'));

  const localeOpts = {
    locale: options.locale,
    language: options.language ?? options.config?.language,
    env,
  };
  const warnings = [];
  if (active || skillConflict) {
    warnings.push(t('backend.migration.legacyTitle', undefined, localeOpts));
  }
  if (legacyNpActive) {
    warnings.push(t('backend.migration.legacyNextPrompt', undefined, localeOpts));
  }

  const sep = t('backend.migration.warningSep', undefined, localeOpts);
  const end = t('backend.migration.warningEnd', undefined, localeOpts);

  return {
    installed: Boolean(legacyDir),
    active,
    skillConflict,
    pluginDir: legacyDir,
    legacyNextPromptInstalled: legacyNpInstalled,
    legacyNextPromptDir: legacyNpInstalled ? legacyNpPath : null,
    warning: warnings.length > 0 ? `${warnings.join(sep)}${end}` : null,
  };
}

/**
 * 排他复制单个文件（目标已存在时不覆写，绝不删除源文件）。
 * @param {string} srcPath 源文件路径
 * @param {string} dstPath 目标文件路径
 * @returns {boolean} 新复制成功返回 true
 */
function copyFileExclusive(srcPath, dstPath) {
  if (!fs.existsSync(srcPath) || fs.existsSync(dstPath)) {
    return false;
  }
  try {
    fs.mkdirSync(path.dirname(dstPath), { recursive: true });
    const content = fs.readFileSync(srcPath);
    const fd = fs.openSync(dstPath, 'wx', 0o600);
    try {
      fs.writeFileSync(fd, content);
    } finally {
      fs.closeSync(fd);
    }
    return true;
  } catch {
    return false;
  }
}

/**
 * 以排他方式复制目录中指定扩展名的文件（目标文件已存在时不覆写，不删除源文件）。
 * @param {string} srcDir 源目录
 * @param {string} dstDir 目标目录
 * @param {string} ext 文件后缀（含点号，如 '.json'）
 * @returns {number} 实际新复制的文件数量
 */
function copyFilesExclusive(srcDir, dstDir, ext) {
  if (!fs.existsSync(srcDir)) {
    return 0;
  }
  let entries;
  try {
    entries = fs.readdirSync(srcDir, { withFileTypes: true });
  } catch {
    return 0;
  }
  fs.mkdirSync(dstDir, { recursive: true });
  let copied = 0;
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith(ext)) {
      continue;
    }
    const srcPath = path.join(srcDir, entry.name);
    const dstPath = path.join(dstDir, entry.name);
    if (fs.existsSync(dstPath)) {
      continue;
    }
    try {
      const content = fs.readFileSync(srcPath);
      const fd = fs.openSync(dstPath, 'wx', 0o600);
      try {
        fs.writeFileSync(fd, content);
      } finally {
        fs.closeSync(fd);
      }
      copied += 1;
    } catch (err) {
      // 目标文件已被并发进程抢先创建时跳过，不覆写
      if (err && err.code === 'EEXIST') {
        continue;
      }
    }
  }
  return copied;
}

/**
 * 推导并合并旧双插件配置到统一扁平配置（按迁移前实际生效态计算布尔开关；缺省三端字段时沿用本机安装探测兜底）。
 * @param {Record<string, unknown> | null} oldNp 旧 agy-next-prompt 配置对象（不存在为 null）
 * @param {Record<string, unknown> | null} oldTitle 旧 agy-title 配置对象（不存在为 null）
 * @param {{ env?: NodeJS.ProcessEnv, detectedClients?: { enableApp: boolean, enableCli: boolean, enableIde: boolean } }} [options={}] 可选环境与探测注入
 * @returns {Record<string, unknown>} 合并并校验后的目标配置对象
 */
export function mergeLegacyConfigs(oldNp, oldTitle, options = {}) {
  const oldNpExists = oldNp !== null && typeof oldNp === 'object';
  const oldTitleExists = oldTitle !== null && typeof oldTitle === 'object';
  const base = oldNpExists ? { ...oldNp } : {};

  // 仅当新字段尚未写入过目标配置时，按旧双插件实际生效态推导
  if (base.titleEnabled === undefined) {
    const legacyNpTitleActive = oldNpExists
      && base.enabled !== false
      && base.enableCombinedTitle !== false;
    const legacyTitleActive = oldTitleExists && oldTitle.enabled !== false;

    let titleEnabled = true;
    if (oldNpExists || oldTitleExists) {
      titleEnabled = legacyNpTitleActive || legacyTitleActive;
    }

    let titleEnableCli = true;
    const legacyNpCliTitleActive = legacyNpTitleActive && base.enableCli === true;
    if (!titleEnabled && oldTitleExists) {
      // 暂停状态下保留用户原 enable_cli 偏好，因主开关 titleEnabled=false 不会复活 CLI
      titleEnableCli = oldTitle.enable_cli !== false;
    } else if (titleEnabled && oldTitleExists) {
      // 同时计入旧 agy-next-prompt 在 CLI 端已开启的合并模式，避免旧 agy-title 暂停态反盖 CLI 合并命名
      titleEnableCli = legacyNpCliTitleActive || (oldTitle.enabled !== false && oldTitle.enable_cli !== false);
    } else if (titleEnabled && oldNpExists) {
      titleEnableCli = legacyNpCliTitleActive;
    }

    base.titleEnabled = titleEnabled;
    base.enableCombinedTitle = titleEnabled;
    if (base.titleEnableCli === undefined) {
      base.titleEnableCli = titleEnableCli;
    }
  }

  if (base.titleModel === undefined && oldTitleExists && typeof oldTitle.model === 'string' && oldTitle.model.trim()) {
    try {
      base.titleModel = validateModelId(oldTitle.model);
    } catch {
      base.titleModel = DEFAULT_TITLE_MODEL;
    }
  }
  if (base.titleAllowPbtxtFallback === undefined && oldTitleExists && typeof oldTitle.allow_pbtxt_fallback === 'boolean') {
    base.titleAllowPbtxtFallback = oldTitle.allow_pbtxt_fallback;
  }

  const hasExplicitClientSwitches = base.enableApp !== undefined
    || base.enableCli !== undefined
    || base.enableIde !== undefined;
  const detectedClients = !hasExplicitClientSwitches
    ? (options?.detectedClients || detectDefaultClientSwitches({ env: options?.env }))
    : undefined;

  return validateConfig(base, { detectedClients });
}

/**
 * 执行一次幂等的老用户数据懒迁移（仅默认生产目录触发，带排他锁与等锁同步，不删除旧源目录）。
 * 同时兼容从旧 agy-next-prompt 与旧 agy-title 继承配置、建议历史、标题锁、用量账本与悬浮窗状态。
 * @param {string} dataDir 目标插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv, forceAllowMigration?: boolean, legacyTitleDataDir?: string, legacyNextPromptDataDir?: string }} [options={}] 迁移选项
 * @returns {Promise<{ migrated: boolean, reason: string, copiedTitleStates?: number, copiedUsageFiles?: number, copiedThreads?: number }>} 迁移结果摘要
 */
export async function migrateLegacyDataIfNeeded(dataDir, options = {}) {
  const env = options.env || process.env;
  if (!options.forceAllowMigration && !isProductionDataDir(dataDir, env)) {
    return { migrated: false, reason: 'non_production_dir' };
  }

  const markerPath = path.join(dataDir, MIGRATION_MARKER_NAME);
  if (fs.existsSync(markerPath)) {
    return { migrated: false, reason: 'already_migrated' };
  }

  const lockRes = await withFileLock(
    dataDir,
    'migrate-v1',
    /**
     * 在迁移互斥锁内执行配置合并、状态文件与账本排他复制并写入完成标记。
     * @returns {{ migrated: boolean, reason: string, copiedTitleStates: number, copiedUsageFiles: number, copiedThreads: number }} 迁移结果
     */
    () => {
      if (fs.existsSync(markerPath)) {
        return {
          migrated: false,
          reason: 'already_migrated',
          copiedTitleStates: 0,
          copiedUsageFiles: 0,
          copiedThreads: 0,
        };
      }

      const legacyTitleDir = options.legacyTitleDataDir || defaultLegacyTitleDataDir(env);
      const legacyNpDir = options.legacyNextPromptDataDir !== undefined
        ? options.legacyNextPromptDataDir
        : defaultLegacyNextPromptDataDir();
      const targetCfgPath = configFilePath(dataDir);
      const legacyNpCfgPath = legacyNpDir ? path.join(legacyNpDir, 'config.json') : '';
      const legacyTitleCfgPath = path.join(legacyTitleDir, 'config.json');

      const hasTargetCfg = fs.existsSync(targetCfgPath);
      const hasLegacyNpDir = Boolean(legacyNpDir)
        && path.resolve(legacyNpDir) !== path.resolve(dataDir)
        && fs.existsSync(legacyNpDir);
      const hasLegacyNpCfg = hasLegacyNpDir && fs.existsSync(legacyNpCfgPath);
      const hasLegacyTitleCfg = fs.existsSync(legacyTitleCfgPath);
      const hasLegacyTitleDir = fs.existsSync(legacyTitleDir);

      let oldNp = null;
      if (hasTargetCfg) {
        try {
          oldNp = readJsonObjectSync(targetCfgPath, {});
        } catch {
          oldNp = null;
        }
      } else if (hasLegacyNpCfg) {
        try {
          oldNp = readJsonObjectSync(legacyNpCfgPath, {});
        } catch {
          oldNp = null;
        }
      }

      let oldTitle = null;
      if (hasLegacyTitleCfg) {
        try {
          oldTitle = readJsonObjectSync(legacyTitleCfgPath, {});
        } catch {
          oldTitle = null;
        }
      }

      // 只要存在任一旧配置，即按生效态合并并原子落盘（透传 env 执行本机安装探测兜底）
      if (oldNp !== null || oldTitle !== null) {
        const mergedCfg = mergeLegacyConfigs(oldNp, oldTitle, { env });
        atomicWriteJsonSync(targetCfgPath, mergedCfg);
      }

      let copiedTitleStates = 0;
      let copiedUsageFiles = 0;
      let copiedThreads = 0;

      // 优先无损继承更名前 agy-next-prompt 目录的建议、索引、悬浮窗布局、标题分仓与账本
      if (hasLegacyNpDir) {
        copyFileExclusive(path.join(legacyNpDir, 'index.json'), path.join(dataDir, 'index.json'));
        copyFileExclusive(path.join(legacyNpDir, 'overlay-state.json'), path.join(dataDir, 'overlay-state.json'));
        copiedThreads += copyFilesExclusive(path.join(legacyNpDir, 'threads'), path.join(dataDir, 'threads'), '.json');
        copiedTitleStates += copyFilesExclusive(path.join(legacyNpDir, 'title_states'), path.join(dataDir, 'title_states'), '.json');
        copiedUsageFiles += copyFilesExclusive(path.join(legacyNpDir, 'usage'), path.join(dataDir, 'usage'), '.jsonl');
        copyFilesExclusive(path.join(legacyNpDir, 'logs'), path.join(dataDir, 'logs'), '.jsonl');
      }

      // 再从旧 agy-title 补充尚未迁移的标题状态与账本（排他复制不覆盖）
      if (hasLegacyTitleDir) {
        copiedTitleStates += copyFilesExclusive(path.join(legacyTitleDir, 'threads'), path.join(dataDir, 'title_states'), '.json');
        copiedUsageFiles += copyFilesExclusive(path.join(legacyTitleDir, 'usage'), path.join(dataDir, 'usage'), '.jsonl');
      }

      atomicWriteJsonSync(markerPath, {
        version: 1,
        migratedAt: new Date().toISOString(),
        legacyNextPromptDir: hasLegacyNpDir ? legacyNpDir : null,
        legacyTitleDir: hasLegacyTitleDir ? legacyTitleDir : null,
        copiedThreads,
        copiedTitleStates,
        copiedUsageFiles,
      });

      return {
        migrated: true,
        reason: 'completed',
        copiedThreads,
        copiedTitleStates,
        copiedUsageFiles,
      };
    },
    { waitMs: 10_000, staleMs: 60_000, retryIntervalMs: 40 },
  );

  if (!lockRes.acquired) {
    return { migrated: false, reason: 'lock_timeout' };
  }
  return lockRes.value;
}
