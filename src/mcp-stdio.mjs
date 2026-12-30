/** 源码与离线包共用的启动逻辑，不在此处静态加载 MCP SDK 和工具依赖。 */
import { loadConfig, resolveDataDir } from './config.mjs';
import { migrateLegacyDataIfNeeded } from './migration.mjs';
import { ensureOverlayRunning } from './overlay.mjs';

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
 * 初始化迁移与悬浮窗，返回本实例的数据目录。
 * @param {string} pluginRoot 插件根目录
 */
export async function prepareStdio(pluginRoot) {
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
      ensureOverlayRunning(dataDir, pluginRoot);
    }
  } catch {
    // 忽略悬浮窗启动异常，保证 MCP Server 稳定接入宿主
  }
  return dataDir;
}
