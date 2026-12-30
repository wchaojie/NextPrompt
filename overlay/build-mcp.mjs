/** 从实际注册的 SDK 服务提取只读清单，随同业务代码打包，避免手写第二份工具定义。 */
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { build as esbuild } from 'esbuild';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { SUPPORTED_PROTOCOL_VERSIONS } from '@modelcontextprotocol/sdk/types.js';
import { createNextPromptServer, PLUGIN_ROOT as PLUGIN_PROJECT_ROOT } from '../src/mcp-server.mjs';

/** 为离线包生成双架构原生转发器，随插件分发时仍可独立验签。 */
export function buildMcpRelay(output, identity = '-') {
  execFileSync('/usr/bin/clang', [
    '-Os', '-Wall', '-Wextra', '-Werror', '-mmacosx-version-min=12.0',
    '-arch', 'arm64', '-arch', 'x86_64', path.join(PLUGIN_PROJECT_ROOT, 'overlay/mcp-relay.c'), '-o', output,
  ], { stdio: 'inherit' });
  execFileSync('/usr/bin/codesign', [
    '--force', '--sign', identity, '--identifier', 'local.agy.next-prompt.mcp-relay', output,
  ], { stdio: 'inherit' });
}

/** 在内存中完成标准握手与枚举，不启动悬浮窗、不读取用户会话。 */
export async function buildCatalog() {
  const server = createNextPromptServer({ dataDir: PLUGIN_PROJECT_ROOT });
  const client = new Client({ name: 'next-prompt-build', version: '1' });
  const [local, remote] = InMemoryTransport.createLinkedPair();
  try {
    await server.connect(remote);
    await client.connect(local);
    return {
      versions: SUPPORTED_PROTOCOL_VERSIONS,
      initialize: { capabilities: client.getServerCapabilities(), serverInfo: client.getServerVersion() },
      lists: {
        'tools/list': await client.listTools(),
        'resources/list': await client.listResources(),
        'resources/templates/list': await client.listResourceTemplates(),
        ping: {},
      },
    };
  } finally {
    await client.close();
    await server.close();
  }
}

/** 构建单文件离线入口，首次业务请求再初始化完整 SDK。 */
export async function buildMcpBundle(mcpBundleOut) {
  const catalog = await buildCatalog();
  await esbuild({
    entryPoints: [path.join(PLUGIN_PROJECT_ROOT, 'src', 'mcp-bundle.mjs')],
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
      'globalThis.__NEXT_PROMPT_CATALOG__': JSON.stringify(catalog),
      'globalThis.__NEXT_PROMPT_MCP_BUNDLE__': 'true',
    },
    banner: {
      js: 'import { createRequire as __npCreateRequire } from "node:module"; const require = __npCreateRequire(import.meta.url);',
    },
  });
}
