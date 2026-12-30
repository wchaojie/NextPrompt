/** 离线包入口。宿主只枚举清单时无需在每个独立进程中初始化 SDK、校验器和预测引擎。 */
import { once } from 'node:events';
import { PassThrough } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { prepareStdio } from './mcp-stdio.mjs';
import { runShared, tryRelay } from './mcp-shared.mjs';

const catalog = globalThis.__NEXT_PROMPT_CATALOG__;
const pluginRoot = fileURLToPath(new URL('../', import.meta.url));

/** 只接受普通对象，数组、空值和无法识别的协议扩展都留给 SDK。 */
function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

/** 仅加速可确认符合协议的常见握手。复杂能力或不合规字段由 SDK 在首次响应前校验。 */
function isSimpleInit(params) {
  if (!catalog.versions.includes(params?.protocolVersion) || !isRecord(params.capabilities)
      || typeof params.clientInfo?.name !== 'string' || typeof params.clientInfo.version !== 'string'
      || Object.keys(params).length !== 3 || Object.keys(params.clientInfo).length !== 2) return false;
  for (const [key, value] of Object.entries(params.capabilities)) {
    if (!isRecord(value)) return false;
    if (key === 'roots' && typeof value.listChanged === 'boolean' && Object.keys(value).length === 1) continue;
    if (key === 'experimental' || key === 'extensions') {
      if (!Object.values(value).every(isRecord)) return false;
    } else if (Object.keys(value).length !== 0) return false;
  }
  return true;
}

/**
 * 只对普通握手和无参数枚举使用构建时清单。返回 undefined 时从当前消息开始永久交由 SDK 处理。
 * @param {Buffer} line 一条完整的协议消息
 * @param {{init?: object, ready?: object}} session 当前进程独有的握手记录
 */
function discover(line, session) {
  let request;
  try {
    request = JSON.parse(line.toString('utf8'));
  } catch {
    return undefined;
  }
  if (request?.jsonrpc !== '2.0' || typeof request.method !== 'string' || 'result' in request || 'error' in request) {
    return undefined;
  }
  const { id, method, params } = request;
  const empty = params === undefined || (isRecord(params) && Object.keys(params).length === 0);
  if (method === 'notifications/initialized' && session.init && !session.ready && id === undefined && empty) {
    session.ready = request;
    return null;
  }
  if (typeof id !== 'string' && !Number.isSafeInteger(id)) return undefined;
  if (method === 'initialize' && !session.init && isSimpleInit(params)) {
    session.init = request;
    return { jsonrpc: '2.0', id, result: { ...catalog.initialize, protocolVersion: params.protocolVersion } };
  }
  if (session.ready && empty && Object.hasOwn(catalog.lists, method)) {
    return { jsonrpc: '2.0', id, result: catalog.lists[method] };
  }
  return undefined;
}

/**
 * 接管前先回放已完成的握手，只拦截内部握手响应。后续所有数据由 SDK 原生传输层解析、验证与调度。
 * @param {string} dataDir 当前数据目录
 * @param {{init?: object, ready?: object}} session 已响应的握手
 */
async function connectSdk(dataDir, session, output, env) {
  const { createNextPromptServer } = await import('./mcp-server.mjs');
  const { StdioServerTransport } = await import('@modelcontextprotocol/sdk/server/stdio.js');
  const server = createNextPromptServer({ dataDir, pluginRoot, env });
  const input = new PassThrough();
  const transport = new StdioServerTransport(input, output);
  await server.connect(transport);
  if (session.init) {
    const send = transport.send.bind(transport);
    const replay = Promise.withResolvers();
    /** 在开放业务输入前完成内部握手，避免客户端重用请求编号时吞掉真实响应。 */
    transport.send = async (message, options) => {
      if (message.id !== session.init.id) return send(message, options);
      transport.send = send;
      if (message.error) replay.reject(new Error('MCP 握手校验失败'));
      else replay.resolve();
    };
    transport.onmessage(session.init);
    await replay.promise;
    if (session.ready) transport.onmessage(session.ready);
  }
  // 客户端关闭写端时，给已经送到 SDK 的最后一批请求留出响应时间。
  const pending = new Set();
  const receive = transport.onmessage;
  const send = transport.send.bind(transport);
  const onclose = transport.onclose;
  let closed = false;
  /** 超大消息触发 SDK 主动关闭时，停止向该连接的输入缓冲区追加字节。 */
  transport.onclose = () => {
    closed = true;
    onclose?.();
  };
  let finish;
  /** 只跟踪需回复的请求，通知和取消不建立新的等待项。 */
  transport.onmessage = (message, extra) => {
    if (message.method === 'notifications/cancelled') pending.delete(message.params?.requestId);
    if (message.method && message.id !== undefined) {
      // 为每个连接限制尚未完成的请求，防止下行堵塞时重复生成大份面板内容。
      if (output !== process.stdout && (pending.size >= 32 || pending.has(message.id))) {
        output.destroy();
        return;
      }
      pending.add(message.id);
    }
    receive(message, extra);
  };
  /** 每个连接独立跟踪编号，输出交给该连接的下行流。 */
  transport.send = async (message, options) => {
    if (output.destroyed) return;
    await send(message, options);
    if ('result' in message || 'error' in message) pending.delete(message.id);
    if (!pending.size) finish?.();
  };
  /** 半关闭时仅在有未完成请求的情况下等待，断链时立即回收。 */
  async function close() {
    if (pending.size && !output.destroyed) {
      const done = Promise.withResolvers();
      finish = done.resolve;
      const timeout = setTimeout(finish, 4000);
      output.once('close', finish);
      await done.promise;
      output.off('close', finish);
      clearTimeout(timeout);
    }
    await server.close();
    input.destroy();
  }
  /** 传输层超过最大帧长时，让调用者只终止当前协议流。 */
  function write(chunk) {
    input.write(chunk);
    if (closed) throw new Error('MCP 输入已关闭');
  }
  return { write, close };
}

/** 以字节切分换行帧，保留分片和同包后续请求。超过 64 KiB 的帧直接移交 SDK 的有界缓冲区。 */
async function serve(dataDir, source, output, env) {
  const session = {};
  let pending = Buffer.alloc(0);
  let sdk;
  try {
    for await (const chunk of source.iterator({ destroyOnReturn: false })) {
      if (sdk) {
        sdk.write(chunk);
        if (output.writableNeedDrain) await once(output, 'drain');
        continue;
      }
      pending = pending.length ? Buffer.concat([pending, chunk]) : chunk;
      while (pending.length) {
        const end = pending.indexOf(10);
        if (end < 0 && pending.length <= 65536) break;
        const response = end < 0 || end > 65536 ? undefined : discover(pending.subarray(0, end), session);
        if (response === undefined) {
          sdk = await connectSdk(dataDir, session, output, env);
          sdk.write(pending);
          pending = Buffer.alloc(0);
          break;
        }
        if (response && !output.write(JSON.stringify(response) + '\n')) {
          await once(output, 'drain');
        }
        pending = pending.subarray(end + 1);
      }
    }
  } finally {
    if (sdk) await sdk.close();
  }
}

/** 共享后台与普通宿主入口共用同一协议实现；迁移和拉起悬浮窗仍使用各自宿主的环境。 */
async function runBundle() {
  const [, , mode, target, scopedDir] = process.argv;
  if (mode === '--np-shared') return runShared(target, scopedDir, serve);
  if (mode === '--np-direct') return serve(target, process.stdin, process.stdout, JSON.parse(process.env.NP_RELAY_HEADER));
  const dataDir = await prepareStdio(pluginRoot);
  tryRelay(dataDir);
  return serve(dataDir, process.stdin, process.stdout, process.env);
}

runBundle().catch(
  /** 协议通道只写 JSON，禁止将请求内容或异常栈输出到标准输出。 */
  () => {
    process.stderr.write('[next-prompt] MCP 服务启动或传输失败\n');
    process.exitCode = 1;
  },
);
