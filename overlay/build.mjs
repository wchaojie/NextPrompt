#!/usr/bin/env node
/**
 * macOS 原生悬浮窗构建脚本：
 * 将 `overlay/src/main.swift` 编译打包为独立 `.app` Bundle (`/Applications/NextPrompt.app`)，
 * 写入 `LSUIElement = true` 的 Info.plist 并优先使用本机固定代码签名证书签名（未配置时自动降级 ad-hoc），
 * 使 macOS 辅助功能（TCC）授权在重新编译后保持稳定不失效。
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { build as esbuild } from 'esbuild';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_PROJECT_ROOT = path.resolve(__dirname, '..');

/** 标准系统级应用程序安装路径 */
export const DEFAULT_APPLICATIONS_OVERLAY_APP_DIR = '/Applications/NextPrompt.app';

/**
 * 解析悬浮窗 .app 的目标安装目录：
 * 优先 OVERLAY_APP_PATH > /Applications/NextPrompt.app（可写时） > ~/Applications/NextPrompt.app。
 * @returns {string} 目标 .app 绝对路径
 */
function resolveOverlayAppDir() {
  const explicit = String(process.env.OVERLAY_APP_PATH || '').trim();
  if (explicit) {
    return path.resolve(explicit.startsWith('~/') ? path.join(os.homedir(), explicit.slice(2)) : explicit);
  }
  try {
    fs.accessSync('/Applications', fs.constants.W_OK);
    return DEFAULT_APPLICATIONS_OVERLAY_APP_DIR;
  } catch {
    return path.join(os.homedir(), 'Applications', 'NextPrompt.app');
  }
}

/** 悬浮窗 .app 目录路径 */
export const OVERLAY_APP_DIR = resolveOverlayAppDir();

/** 默认优先查找的本机固定自签名代码签名证书名称 */
export const DEFAULT_CODESIGN_IDENTITY = 'NextPrompt Local Code Signing';

/**
 * 探测当前 macOS 钥匙串中可用的代码签名身份；优先环境变量 OVERLAY_CODESIGN_IDENTITY，
 * 其次检测本机固定证书 DEFAULT_CODESIGN_IDENTITY，均不可用时回退 ad-hoc 签名 '-'。
 * @returns {{ identity: string, isAdhoc: boolean }} 最终签名身份与是否为 ad-hoc 标记
 */
function resolveCodesignIdentity() {
  const explicit = String(process.env.OVERLAY_CODESIGN_IDENTITY || '').trim();
  if (explicit) {
    return { identity: explicit, isAdhoc: explicit === '-' };
  }
  try {
    const out = execFileSync('/usr/bin/security', ['find-identity', '-v', '-p', 'codesigning'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    if (out.includes(`"${DEFAULT_CODESIGN_IDENTITY}"`)) {
      return { identity: DEFAULT_CODESIGN_IDENTITY, isAdhoc: false };
    }
  } catch {
    // 钥匙串不可读时安全回退 ad-hoc
  }
  return { identity: '-', isAdhoc: true };
}

/**
 * 读取插件 package.json 中的版本号作为应用版本单一真相源。
 * @returns {string} 语义化版本号（如 0.2.0）
 */
function readProjectVersion() {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(PLUGIN_PROJECT_ROOT, 'package.json'), 'utf8'));
    const version = String(pkg?.version || '').trim();
    if (version) {
      return version;
    }
  } catch {
    // 读取失败时回退默认版本
  }
  return '0.2.0';
}

/**
 * 生成 macOS .app 所需的 Info.plist 内容（启用 LSUIElement 避免占用 Dock 图标）。
 * @param {string} appVersion 当前软件版本号
 * @returns {string} XML 格式的 Info.plist 字符串
 */
function buildInfoPlist(appVersion) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>zh-Hans</string>
    <string>zh-Hant</string>
    <string>en</string>
    <string>ja</string>
    <string>ko</string>
    <string>es</string>
    <string>fr</string>
    <string>de</string>
  </array>
  <key>CFBundleExecutable</key>
  <string>NextPrompt</string>
  <key>CFBundleIdentifier</key>
  <string>local.agy.next-prompt.overlay</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>NextPrompt</string>
  <key>CFBundleDisplayName</key>
  <string>NextPrompt</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${appVersion}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
`;
}

/**
 * 递归收集指定目录下的全部 .swift 源文件，并按相对路径字典序稳定排序。
 * @param {string} rootDir Swift 源码根目录
 * @returns {string[]} 绝对路径数组
 */
function collectSwiftSourceFiles(rootDir) {
  /** @type {string[]} */
  const collected = [];
  /**
   * 深度优先遍历目录收集 .swift 文件。
   * @param {string} currentDir 当前目录路径
   */
  const walk = (currentDir) => {
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });
    for (const entry of entries) {
      const fullPath = path.join(currentDir, entry.name);
      if (entry.isDirectory()) {
        walk(fullPath);
      } else if (entry.isFile() && entry.name.endsWith('.swift')) {
        collected.push(fullPath);
      }
    }
  };
  walk(rootDir);
  collected.sort(
    /**
     * 按相对路径字典序稳定排序，保证多次构建的编译输入顺序一致。
     * @param {string} a 路径 A
     * @param {string} b 路径 B
     * @returns {number} 排序比较值
     */
    (a, b) => path.relative(rootDir, a).localeCompare(path.relative(rootDir, b)),
  );
  return collected;
}

/**
 * 递归复制目录（排除测试与隐藏临时文件），用于组装离线可分发的 plugin-bundle。
 * @param {string} srcDir 源目录
 * @param {string} dstDir 目标目录
 */
function copyDirectoryRecursive(srcDir, dstDir) {
  if (!fs.existsSync(srcDir)) {
    return;
  }
  fs.mkdirSync(dstDir, { recursive: true });
  for (const entry of fs.readdirSync(srcDir, { withFileTypes: true })) {
    if (entry.name.startsWith('.')) {
      continue;
    }
    const srcPath = path.join(srcDir, entry.name);
    const dstPath = path.join(dstDir, entry.name);
    if (entry.isDirectory()) {
      copyDirectoryRecursive(srcPath, dstPath);
    } else if (entry.isFile()) {
      fs.copyFileSync(srcPath, dstPath);
    }
  }
}

/**
 * 在 .app Resources 中组装零 node_modules 依赖的离线插件包（plugin-bundle）：
 * - 使用 esbuild 将 src/mcp-server.mjs 打包为单文件 dist/mcp-server.mjs；
 * - 复制 plugin.json、hooks.json、prompts/、skills/、src/、assets/logo.png 与 dist/panel.html；
 * - 生成指向 dist/mcp-server.mjs 的 mcp_config.json 与最小 package.json（保留 type: module）。
 * @param {string} resourcesDir NextPrompt.app/Contents/Resources 目录
 * @returns {Promise<{ bundleDir: string, mcpSizeKiB: string }>} 打包结果
 */
async function buildEmbeddedPluginBundle(resourcesDir) {
  const bundleDir = path.join(resourcesDir, 'plugin-bundle');
  fs.rmSync(bundleDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(bundleDir, 'dist'), { recursive: true });

  // 若前端面板尚未构建则先触发构建
  const panelHtmlSrc = path.join(PLUGIN_PROJECT_ROOT, 'dist', 'panel.html');
  if (!fs.existsSync(panelHtmlSrc)) {
    execFileSync(process.execPath, [path.join(PLUGIN_PROJECT_ROOT, 'ui', 'build.mjs')], {
      cwd: PLUGIN_PROJECT_ROOT,
      stdio: 'inherit',
    });
  }

  // 单文件打包 MCP Server（消除对 node_modules 的运行时依赖）
  const mcpBundleOut = path.join(bundleDir, 'dist', 'mcp-server.mjs');
  await esbuild({
    entryPoints: [path.join(PLUGIN_PROJECT_ROOT, 'src', 'mcp-server.mjs')],
    bundle: true,
    format: 'esm',
    platform: 'node',
    target: 'node22',
    minify: true,
    sourcemap: false,
    legalComments: 'none',
    outfile: mcpBundleOut,
    external: ['node:*'],
    define: {
      'globalThis.__NEXT_PROMPT_MCP_BUNDLE__': 'true',
    },
    banner: {
      js: 'import { createRequire as __npCreateRequire } from "node:module"; const require = __npCreateRequire(import.meta.url);',
    },
  });

  // 复制静态清单、脚本、提示词、Skill 与已构建面板 HTML
  for (const relFile of ['plugin.json', 'hooks.json', path.join('assets', 'logo.png'), path.join('dist', 'panel.html')]) {
    const srcPath = path.join(PLUGIN_PROJECT_ROOT, relFile);
    if (!fs.existsSync(srcPath)) {
      throw new Error(`缺少内置插件包必需文件：${srcPath}`);
    }
    const dstPath = path.join(bundleDir, relFile);
    fs.mkdirSync(path.dirname(dstPath), { recursive: true });
    fs.copyFileSync(srcPath, dstPath);
  }

  for (const relDir of ['prompts', 'skills', 'src', 'locales']) {
    copyDirectoryRecursive(path.join(PLUGIN_PROJECT_ROOT, relDir), path.join(bundleDir, relDir));
  }

  // 写入最小 package.json（仅声明 ESM 与引擎版本，不含开发依赖）
  const origPkg = JSON.parse(fs.readFileSync(path.join(PLUGIN_PROJECT_ROOT, 'package.json'), 'utf8'));
  const bundlePkg = {
    name: origPkg.name || 'next-prompt',
    version: origPkg.version || '0.2.0',
    private: true,
    type: 'module',
    engines: origPkg.engines || { node: '>=22.13.0' },
  };
  fs.writeFileSync(path.join(bundleDir, 'package.json'), `${JSON.stringify(bundlePkg, null, 2)}\n`, 'utf8');

  // 写入指向单文件 dist/mcp-server.mjs 的 mcp_config.json（安装器会按本机稳定 node 路径替换 command）
  const bundleMcpConfig = {
    mcpServers: {
      next_prompt: {
        command: 'node',
        args: [
          '${PLUGIN_ROOT}/dist/mcp-server.mjs',
          '--data-dir=${PLUGIN_DATA}',
        ],
      },
    },
  };
  fs.writeFileSync(path.join(bundleDir, 'mcp_config.json'), `${JSON.stringify(bundleMcpConfig, null, 2)}\n`, 'utf8');

  const mcpSizeKiB = (fs.statSync(mcpBundleOut).size / 1024).toFixed(1);
  return { bundleDir, mcpSizeKiB };
}

/**
 * 编译 Swift 源码、内置离线插件包并打包签名 NextPrompt.app。
 * @returns {Promise<void>} 构建完成
 */
async function buildOverlayApp() {
  if (process.platform !== 'darwin') {
    process.stdout.write('[build:overlay] 非 macOS 平台，跳过原生悬浮窗编译。\n');
    return;
  }

  const srcDir = path.join(__dirname, 'src');
  const swiftFiles = collectSwiftSourceFiles(srcDir);
  if (swiftFiles.length === 0) {
    throw new Error(`未在 ${srcDir} 找到任何 .swift 源文件`);
  }
  const contentsDir = path.join(OVERLAY_APP_DIR, 'Contents');
  const macosDir = path.join(contentsDir, 'MacOS');
  const resourcesDir = path.join(contentsDir, 'Resources');
  const outBin = path.join(macosDir, 'NextPrompt');
  const plistPath = path.join(contentsDir, 'Info.plist');
  const appVersion = readProjectVersion();

  fs.mkdirSync(macosDir, { recursive: true });
  fs.mkdirSync(resourcesDir, { recursive: true });
  fs.writeFileSync(plistPath, buildInfoPlist(appVersion), 'utf8');

  // 将反重力单色模板 Logo 与应用图标打包进 .app Resources
  const logoSrc = path.join(__dirname, 'assets', 'antigravity-logo-template.png');
  const logoDst = path.join(resourcesDir, 'antigravity-logo-template.png');
  if (fs.existsSync(logoSrc)) {
    fs.copyFileSync(logoSrc, logoDst);
  }
  const iconSrc = path.join(__dirname, 'assets', 'AppIcon.icns');
  const iconDst = path.join(resourcesDir, 'AppIcon.icns');
  if (fs.existsSync(iconSrc)) {
    fs.copyFileSync(iconSrc, iconDst);
  }

  // 同步复制多语言词条目录至 .app Resources/locales，供原生 Swift 悬浮窗运行时热加载
  const localesSrc = path.join(PLUGIN_PROJECT_ROOT, 'locales');
  const localesDst = path.join(resourcesDir, 'locales');
  fs.rmSync(localesDst, { recursive: true, force: true });
  copyDirectoryRecursive(localesSrc, localesDst);

  // 组装零 node_modules 依赖的离线插件包到 Resources/plugin-bundle
  const { mcpSizeKiB } = await buildEmbeddedPluginBundle(resourcesDir);

  execFileSync(
    '/usr/bin/swiftc',
    [
      '-O',
      '-framework', 'Cocoa',
      '-framework', 'ApplicationServices',
      ...swiftFiles,
      '-o', outBin,
    ],
    { stdio: 'inherit' },
  );

  // 优先使用固定本地代码签名证书，使 designated requirement 绑定证书而非每次构建变化的 cdhash
  const { identity, isAdhoc } = resolveCodesignIdentity();
  execFileSync(
    '/usr/bin/codesign',
    [
      '--force',
      '--sign', identity,
      '--identifier', 'local.agy.next-prompt.overlay',
      OVERLAY_APP_DIR,
    ],
    { stdio: 'inherit' },
  );

  // 刷新 LaunchServices 图标与包元数据缓存，确保访达与系统设置立即可见最新图标
  try {
    execFileSync(
      '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister',
      ['-f', OVERLAY_APP_DIR],
      { stdio: 'ignore' },
    );
  } catch {
    // 缓存刷新失败不影响正常使用
  }

  const stat = fs.statSync(outBin);
  const kib = (stat.size / 1024).toFixed(1);
  const signNote = isAdhoc
    ? '签名方式：ad-hoc（未检测到本机固定证书，每次重编译需刷新辅助功能授权）'
    : `签名方式：固定证书 "${identity}"`;
  process.stdout.write(
    `[build:overlay] 已编译 ${swiftFiles.length} 个 Swift 文件并安装至 ${OVERLAY_APP_DIR} (${kib} KiB，内置 MCP 包 ${mcpSizeKiB} KiB) | ${signNote}\n`,
  );
}

buildOverlayApp().catch(
  /**
   * 捕获构建异常并输出到 stderr，以非零退出码结束。
   * @param {unknown} err 构建错误
   */
  (err) => {
    console.error('[build:overlay] 构建失败:', err);
    process.exitCode = 1;
  },
);
