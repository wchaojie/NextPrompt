/**
 * macOS 原生悬浮窗进程管理模块：
 * 负责检查构建产物、单实例存活检测、按配置非阻塞拉起或优雅终止 NextPrompt.app。
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

/** 标准系统级应用程序安装路径 */
export const SYSTEM_OVERLAY_APP_PATH = '/Applications/NextPrompt.app';

/**
 * 在给定的 .app Bundle 目录下解析主可执行文件路径：
 * 优先匹配与 .app 同名的可执行文件（如 NextPrompt.app/Contents/MacOS/NextPrompt），
 * 向后兼容旧包名称 NextPromptOverlay。
 * @param {string} appPath .app Bundle 目录路径
 * @returns {string} 可执行文件绝对路径
 */
function resolveOverlayBinaryInBundle(appPath) {
  const baseName = path.basename(appPath, '.app') || 'NextPrompt';
  const primary = path.join(appPath, 'Contents', 'MacOS', baseName);
  if (fs.existsSync(primary)) {
    return primary;
  }
  const legacy = path.join(appPath, 'Contents', 'MacOS', 'NextPromptOverlay');
  if (fs.existsSync(legacy)) {
    return legacy;
  }
  return primary;
}

/**
 * 按优先级解析悬浮窗 .app Bundle 绝对路径：
 * 1) 环境变量 OVERLAY_APP_PATH；
 * 2) /Applications/NextPrompt.app（已安装时优先）；
 * 3) ~/Applications/NextPrompt.app（已安装时次优先）；
 * 4) 向后兼容旧版 /Applications/NextPromptOverlay.app 与 ~/Applications/NextPromptOverlay.app；
 * 5) 回退插件目录内 overlay/NextPrompt.app 或 overlay/NextPromptOverlay.app。
 * @param {string} pluginRoot 插件根目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} NextPrompt.app 路径
 */
export function getOverlayAppPath(pluginRoot, env = process.env) {
  const explicit = typeof env?.OVERLAY_APP_PATH === 'string' ? env.OVERLAY_APP_PATH.trim() : '';
  if (explicit) {
    return path.resolve(explicit.startsWith('~/') ? path.join(os.homedir(), explicit.slice(2)) : explicit);
  }
  const homeApps = path.join(os.homedir(), 'Applications');
  const candidates = [
    SYSTEM_OVERLAY_APP_PATH,
    path.join(homeApps, 'NextPrompt.app'),
    '/Applications/NextPromptOverlay.app',
    path.join(homeApps, 'NextPromptOverlay.app'),
    path.join(pluginRoot, 'overlay', 'NextPrompt.app'),
    path.join(pluginRoot, 'overlay', 'NextPromptOverlay.app'),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(resolveOverlayBinaryInBundle(candidate))) {
      return candidate;
    }
  }
  return SYSTEM_OVERLAY_APP_PATH;
}

/**
 * 返回悬浮窗 .app 内部主可执行文件绝对路径。
 * @param {string} pluginRoot 插件根目录
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {string} 可执行文件路径
 */
export function getOverlayBinaryPath(pluginRoot, env = process.env) {
  return resolveOverlayBinaryInBundle(getOverlayAppPath(pluginRoot, env));
}

/**
 * 返回悬浮窗 PID 锁文件路径。
 * @param {string} dataDir 插件数据目录
 * @returns {string} overlay.pid 路径
 */
export function getOverlayPidPath(dataDir) {
  return path.join(dataDir, 'overlay.pid');
}

/**
 * 判断当前操作系统是否支持 macOS 原生悬浮窗。
 * @param {string} [platform=process.platform] 平台标识
 * @returns {boolean} macOS 返回 true
 */
export function isOverlaySupported(platform = process.platform) {
  return platform === 'darwin';
}

/**
 * 读取 overlay.pid 中记录的正整数 PID；不存在或无效返回 null。
 * @param {string} dataDir 插件数据目录
 * @returns {number | null} PID 或 null
 */
export function readOverlayPid(dataDir) {
  const pidPath = getOverlayPidPath(dataDir);
  if (!fs.existsSync(pidPath)) {
    return null;
  }
  try {
    const raw = fs.readFileSync(pidPath, 'utf8').trim();
    const pid = Number.parseInt(raw, 10);
    return Number.isInteger(pid) && pid > 1 ? pid : null;
  } catch {
    return null;
  }
}

/**
 * 检测给定 PID 对应的进程是否仍然存活。
 * @param {number | null} pid 进程 ID
 * @returns {boolean} 存活返回 true
 */
export function isProcessAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 1) {
    return false;
  }
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    // EPERM 说明进程存在但无权发信号，仍视为存活
    return Boolean(err && err.code === 'EPERM');
  }
}

/**
 * 检查悬浮窗是否正在运行。
 * @param {string} dataDir 插件数据目录
 * @returns {boolean} 正在运行返回 true
 */
export function isOverlayRunning(dataDir) {
  const pid = readOverlayPid(dataDir);
  return isProcessAlive(pid);
}

/**
 * 汇总悬浮窗的平台支持、构建状态与运行态信息。
 * @param {string} dataDir 插件数据目录
 * @param {string} pluginRoot 插件根目录
 * @returns {{ supported: boolean, built: boolean, running: boolean, pid: number | null, appPath: string }} 状态对象
 */
export function getOverlayStatus(dataDir, pluginRoot, env = process.env) {
  const supported = isOverlaySupported();
  const appPath = getOverlayAppPath(pluginRoot, env);
  const binPath = getOverlayBinaryPath(pluginRoot, env);
  const built = supported && fs.existsSync(binPath);
  const pid = readOverlayPid(dataDir);
  const running = isProcessAlive(pid);
  return {
    supported,
    built,
    running,
    pid: running ? pid : null,
    appPath,
  };
}

/**
 * 确保原生悬浮窗处于运行状态；若平台不支持、未构建或已在运行则安全跳过。
 * @param {string} dataDir 插件数据目录
 * @param {string} pluginRoot 插件根目录
 * @param {{ nodeBin?: string, env?: NodeJS.ProcessEnv, spawner?: typeof spawn }} [options={}] 启动选项
 * @returns {{ started: boolean, reason?: string, pid?: number | null }} 启动结果
 */
export function ensureOverlayRunning(dataDir, pluginRoot, options = {}) {
  const env = options.env || process.env;
  // 真实拉起系统进程时（未注入 mock spawner），兜底尊重宿主进程环境变量 AGY_NEXT_PROMPT_DISABLE_OVERLAY=1，防止单测传入 env:{} 意外拉起真实桌面悬浮窗
  const disabledByCallEnv = env?.NEXT_PROMPT_DISABLE_OVERLAY === '1'
    || env?.AGY_NEXT_PROMPT_DISABLE_OVERLAY === '1';
  const disabledByProcessEnv = !options.spawner && (
    process.env.NEXT_PROMPT_DISABLE_OVERLAY === '1'
    || process.env.AGY_NEXT_PROMPT_DISABLE_OVERLAY === '1'
  );
  if (disabledByCallEnv || disabledByProcessEnv) {
    return { started: false, reason: 'disabled_by_env' };
  }
  if (!isOverlaySupported()) {
    return { started: false, reason: 'unsupported_platform' };
  }
  const binPath = getOverlayBinaryPath(pluginRoot, env);
  if (!fs.existsSync(binPath)) {
    return { started: false, reason: 'not_built' };
  }
  const existingPid = readOverlayPid(dataDir);
  if (isProcessAlive(existingPid)) {
    return { started: false, reason: 'already_running', pid: existingPid };
  }

  fs.mkdirSync(dataDir, { recursive: true });
  const appPath = getOverlayAppPath(pluginRoot, env);
  const nodeBin = options.nodeBin || process.execPath;
  const spawner = options.spawner || spawn;
  const overlayArgs = ['--data-dir', dataDir, '--plugin-root', pluginRoot, '--node-bin', nodeBin];

  // 真实 macOS .app Bundle 优先通过 LaunchServices（/usr/bin/open -g -n -a）独立拉起，
  // 避免 fork/exec 继承 Antigravity IDE / 终端等上游宿主的 TCC 责任进程，导致已授权 NextPrompt 仍报无辅助功能权限
  const infoPlistPath = path.join(appPath, 'Contents', 'Info.plist');
  const openBin = '/usr/bin/open';
  const useLaunchServices = options.useLaunchServices !== false
    && fs.existsSync(infoPlistPath)
    && fs.existsSync(openBin);

  const launchCommand = useLaunchServices ? openBin : binPath;
  const launchArgs = useLaunchServices
    ? ['-g', '-n', '-a', appPath, '--args', ...overlayArgs]
    : overlayArgs;

  const child = spawner(
    launchCommand,
    launchArgs,
    {
      detached: true,
      stdio: 'ignore',
      env: options.env || process.env,
    },
  );
  if (child && typeof child.unref === 'function') {
    child.unref();
  }
  return { started: true, pid: child?.pid ?? null, viaLaunchServices: useLaunchServices };
}

/**
 * 优雅停止正在运行的悬浮窗进程并清理过期的 PID 文件。
 * @param {string} dataDir 插件数据目录
 * @returns {{ stopped: boolean, pid: number | null }} 停止结果
 */
export function stopOverlay(dataDir) {
  const pid = readOverlayPid(dataDir);
  let stopped = false;
  if (pid && pid !== process.pid && isProcessAlive(pid)) {
    try {
      process.kill(pid, 'SIGTERM');
      stopped = true;
    } catch {
      stopped = false;
    }
  }
  const pidPath = getOverlayPidPath(dataDir);
  if (fs.existsSync(pidPath)) {
    try {
      fs.unlinkSync(pidPath);
    } catch {
      // 忽略清理异常
    }
  }
  return { stopped, pid };
}

/**
 * 根据插件配置中的 overlayEnabled 同步启停桌面悬浮窗。
 * @param {string} dataDir 插件数据目录
 * @param {string} pluginRoot 插件根目录
 * @param {{ overlayEnabled?: boolean }} config 插件配置
 * @param {{ nodeBin?: string, env?: NodeJS.ProcessEnv, spawner?: typeof spawn }} [options={}] 启动选项
 * @returns {Record<string, unknown>} 同步执行结果
 */
export function syncOverlayWithConfig(dataDir, pluginRoot, config, options = {}) {
  if (config?.overlayEnabled === false) {
    return { action: 'stop', ...stopOverlay(dataDir) };
  }
  return { action: 'start', ...ensureOverlayRunning(dataDir, pluginRoot, options) };
}
