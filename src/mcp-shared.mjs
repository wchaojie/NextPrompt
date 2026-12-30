/** macOS 离线包按用户、插件版本、Node 运行时和数据目录复用一个本地服务。 */
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';

const entry = fileURLToPath(import.meta.url);
const relay = path.join(path.dirname(entry), 'mcp-relay');
const keys = new Set([
  'HOME', 'USER', 'LOGNAME', 'PATH', 'TMPDIR', 'SHELL', 'LANG', 'LANGUAGE', 'LC_ALL', 'LC_MESSAGES',
  'TERM', 'TERM_PROGRAM', 'TERM_SESSION_ID', 'TMUX', 'TMUX_PANE', '__CFBundleIdentifier',
  'ITERM_SESSION_ID', 'GHOSTTY_RESOURCES_DIR', 'WEZTERM_PANE', 'KITTY_WINDOW_ID', 'WARP_IS_LOCAL_SHELL_SESSION',
  'XDG_CONFIG_HOME', 'PLUGIN_DATA', 'PLUGIN_ROOT', 'OVERLAY_APP_PATH', 'AGY_GLOBAL_CONFIG_PATH',
  'AGY_LEGACY_TITLE_PLUGIN_DIR', 'AGY_LEGACY_NEXT_PROMPT_PLUGIN_DIR', 'AGY_TITLE_DATA', 'OIL_AGY_TITLE_DATA',
  'ANTIGRAVITY_CONVERSATION_ID', 'ANTIGRAVITY_CSRF_TOKEN', 'ANTIGRAVITY_LS_ADDRESS',
  'ANTIGRAVITY_APP_DATA_DIR', 'ANTIGRAVITY_AGENT',
]);

/** 仅传递业务依赖的环境，避免把无关凭证或运行时注入选项带给共享服务。 */
function sessionEnv(source) {
  const env = {};
  for (const [key, value] of Object.entries(source)) {
    if (typeof value === 'string' && (keys.has(key) || /^(AGY_)?NEXT_PROMPT_[A-Z0-9_]+$/.test(key))) {
      env[key] = value;
    }
  }
  return env;
}

/** 兼容原有 node 命令行。只在尚未读取 stdin 时替换进程，不支持替换的环境走原有独立服务。 */
export function tryRelay(dataDir) {
  if (process.platform !== 'darwin' || typeof process.execve !== 'function'
      || process.env.AGY_NEXT_PROMPT_DISABLE_SHARED === '1') return;
  try {
    fs.accessSync(relay, fs.constants.X_OK);
    const uid = process.getuid();
    const dir = '/private/tmp/np-mcp-' + uid;
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    const stat = fs.lstatSync(dir);
    if (!stat.isDirectory() || stat.uid !== uid || (stat.mode & 0o077)) return;
    const script = fs.statSync(entry, { bigint: true });
    const scope = [entry, String(script.ino), String(script.mtimeNs), process.execPath, dataDir, process.env.HOME];
    const key = createHash('sha256').update(JSON.stringify(scope)).digest('hex').slice(0, 32);
    const env = sessionEnv(process.env);
    const header = JSON.stringify(env) + '\n';
    if (Buffer.byteLength(header) > 65536) return;
    process.execve(relay, [relay, process.execPath, entry, dataDir, path.join(dir, key)], {
      HOME: env.HOME || '/', PATH: '/usr/bin:/bin', TMPDIR: env.TMPDIR || '/tmp', NP_RELAY_HEADER: header,
    });
  } catch {
    // 旧版 Node、不可执行的跨平台包或临时目录不可用时仍能提供全部功能。
  }
}

/** 连接首行由本机转发器写入，不经过 MCP 解析器，也不允许客户端切换数据目录。 */
async function acceptSession(socket, dataDir, serve) {
  let env;
  let first = Buffer.alloc(0);
  for await (const chunk of socket.iterator({ destroyOnReturn: false })) {
    first = first.length ? Buffer.concat([first, chunk]) : chunk;
    const end = first.indexOf(10);
    if (end < 0 && first.length <= 65536) continue;
    if (end < 0 || end > 65536) throw new Error('会话环境超限');
    env = sessionEnv(JSON.parse(first.toString('utf8', 0, end)));
    if (first.length > end + 1) socket.unshift(first.subarray(end + 1));
    socket.setTimeout(0);
    break;
  }
  if (env) await serve(dataDir, socket, socket, env);
}

/** 每条连接独立运行协议状态机。最后一个连接关闭后短暂留驻，合并宿主的重连突发。 */
export function runShared(endpoint, dataDir, serve) {
  let active = 0;
  let timer;
  /** 只在无活动连接时停止接入，监听器关闭后由 Node 清理自身创建的套接字。 */
  function scheduleExit() {
    timer = setTimeout(
      /** 计时期间若有新客户端则已撤销本次退出。 */
      () => { if (!active) server.close(); }, 5000,
    );
  }
  const server = net.createServer({ allowHalfOpen: true },
    /** 把异常限制在当前连接；长时间不提交首行的客户端不占用常驻名额。 */
    (socket) => {
      clearTimeout(timer);
      active++;
      socket.on('error', /** 异常断开时释放连接。 */ () => socket.destroy());
      socket.once('close', /** 仅在最后一个客户端离开后开始倒计时。 */ () => {
        if (--active === 0) scheduleExit();
      });
      socket.setTimeout(5000, /** 限制握手等待时间。 */ () => socket.destroy());
      acceptSession(socket, dataDir, serve).then(
        /** 等待下行缓冲区写完再关闭。 */
        () => socket.end(),
        /** 不将协议内容写入系统日志。 */
        () => socket.destroy(),
      );
    },
  );
  /** 退出时先停止监听，避免旧端点继续接受连接。 */
  process.once('SIGTERM', () => {
    server.close();
    process.exit(0);
  });
  server.maxConnections = 128;
  server.listen(endpoint);
  scheduleExit();
}
