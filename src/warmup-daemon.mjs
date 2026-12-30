/**
 * 单次消费型 agy stream-json 后台预热守护进程模块：
 * - 按需懒启动并保持单实例运行，监听 127.0.0.1 随机端口，使用 0600 权限状态文件与随机 Token 鉴权；
 * - 后台提前预热 1 个已过 init 阶段的 agy stream-json 空进程（“空锅”），请求到达时直接消费 1 轮即销毁，
 *   杜绝跨会话串味与上下文滚雪球，仅提交或停止事件显式预热，消费结束不再自动补热；
 * - 空锅待命超时（默认 45 秒）自动销毁且不主动续热，守护进程整体空闲超时（最长约 70 秒，空槽约 8 秒）自动清理退出；
 * - 客户端在未命中空锅、切模型或守护进程异常时毫秒级无感回退至冷启动 agy -p，绝不阻塞主流程。
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { atomicWriteJsonSync, readJsonObjectSync } from './config.mjs';
import { isProcessAlive } from './overlay.mjs';
import { tryAcquireLockSync, validateConversationId } from './storage.mjs';
import {
  predictionCommand,
  cleanupEphemeralSessions,
  findEphemeralCidsByTmpDir,
} from './predictor.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');

/** 守护进程状态文件名 */
export const WARMUP_STATE_FILE = 'warmup-daemon.json';

/** 单口空锅默认待命保鲜时长（45 秒，过期自动销毁且不主动续热） */
export const DEFAULT_SLOT_TTL_MS = 45_000;

/** 守护进程默认整体空闲退出时长（覆盖初始化及待命期） */
export const DEFAULT_IDLE_TTL_MS = 70_000;

/** 单口空锅等待 init 事件的默认超时时间（20 秒） */
export const DEFAULT_INIT_TIMEOUT_MS = 20_000;

/** HTTP 请求体大小上限（2 MB，防止异常大请求耗尽内存） */
const MAX_REQUEST_BODY_BYTES = 2 * 1024 * 1024;

/** 只为紧邻的请求保留轻量守护进程，不继续占用 agy 和它派生的 MCP。 */
const EMPTY_IDLE_MS = 8_000;

/** 预热空锅专用的无工具轻量化 Agent 名称 */
export const WARMUP_BARE_AGENT_NAME = 'next-prompt-bare';

/** 写入临时工作区的空 Agent 定义内容：关闭默认系统提示词与工具定义，大幅削减无谓输入 Token */
const WARMUP_BARE_AGENT_MARKDOWN = [
  '---',
  `name: ${WARMUP_BARE_AGENT_NAME}`,
  'description: Lightweight JSON-only assistant for next-prompt without default tools',
  'excludeDefaultComponents: true',
  'tools: []',
  '---',
  'Follow the user prompt instructions strictly and output only a single valid JSON object. Do not invoke any tools.',
  '',
].join('\n');

/**
 * 在空锅的独立临时工作目录中写入轻量化空 Agent 定义文件。
 * @param {string} tmpDir 空锅临时工作目录
 * @returns {boolean} 写入成功返回 true
 */
function writeBareAgentConfig(tmpDir) {
  try {
    const agentDir = path.join(tmpDir, '.agents', 'agents', WARMUP_BARE_AGENT_NAME);
    fs.mkdirSync(agentDir, { recursive: true });
    fs.writeFileSync(path.join(agentDir, 'agent.md'), WARMUP_BARE_AGENT_MARKDOWN, 'utf8');
    return true;
  } catch {
    return false;
  }
}

/**
 * 判断子进程 stderr 是否表明当前 agy 版本不支持 --agent 参数或自定义空 Agent。
 * 兼容 GNU 风格 `--agent` 与 Go 原生 flag 包的单横线 `-agent` 报错。
 * @param {string} stderr 子进程标准错误输出
 * @returns {boolean} 命中不兼容特征返回 true
 */
function isBareAgentUnsupportedError(stderr) {
  const lower = String(stderr || '').toLowerCase();
  const mentionsAgentFlag = lower.includes('--agent') || /(?:^|[\s:'"`])-agent\b/.test(lower);
  return (
    (mentionsAgentFlag && (lower.includes('unknown flag') || lower.includes('flag provided but not defined')))
    || (lower.includes(WARMUP_BARE_AGENT_NAME) && (lower.includes('not found') || lower.includes('unknown agent')))
  );
}

/**
 * 返回预热守护进程状态文件的绝对路径。
 * @param {string} dataDir 插件数据目录
 * @returns {string} warmup-daemon.json 绝对路径
 */
export function getWarmupStatePath(dataDir) {
  return path.join(dataDir, WARMUP_STATE_FILE);
}

/**
 * 判断当前环境是否通过环境变量禁用了预热守护进程。
 * 除非调用方在 env 中显式传入 '0' 覆盖，否则同时尊重宿主 process.env 的禁用标记，防止单测传入 env:{} 误拉起后台进程。
 * @param {NodeJS.ProcessEnv} [env=process.env] 环境变量对象
 * @returns {boolean} 禁用返回 true
 */
export function isWarmupDisabledByEnv(env = process.env) {
  if (env?.AGY_NEXT_PROMPT_DISABLE_WARMUP === '0' || env?.NEXT_PROMPT_DISABLE_WARMUP === '0') {
    return false;
  }
  if (env?.AGY_NEXT_PROMPT_DISABLE_WARMUP === '1' || env?.NEXT_PROMPT_DISABLE_WARMUP === '1') {
    return true;
  }
  return process.env.AGY_NEXT_PROMPT_DISABLE_WARMUP === '1'
    || process.env.NEXT_PROMPT_DISABLE_WARMUP === '1';
}

/**
 * 读取预热守护进程状态文件，并校验关键字段与进程存活状态。
 * @param {string} dataDir 插件数据目录
 * @returns {{ pid: number, port: number, token: string, model: string, binary: string, startedAt: number } | null} 存活状态对象或 null
 */
export function readWarmupDaemonState(dataDir) {
  if (!dataDir) {
    return null;
  }
  const statePath = getWarmupStatePath(dataDir);
  if (!fs.existsSync(statePath)) {
    return null;
  }
  const raw = readJsonObjectSync(statePath, null);
  if (!raw || typeof raw !== 'object') {
    return null;
  }
  const pid = Number(raw.pid);
  const port = Number(raw.port);
  const token = typeof raw.token === 'string' ? raw.token.trim() : '';
  if (!Number.isInteger(pid) || pid <= 1 || !Number.isInteger(port) || port <= 0 || port > 65535 || !token) {
    return null;
  }
  if (!isProcessAlive(pid)) {
    return null;
  }
  return {
    pid,
    port,
    token,
    model: typeof raw.model === 'string' ? raw.model : '',
    binary: typeof raw.binary === 'string' ? raw.binary : '',
    startedAt: typeof raw.startedAt === 'number' ? raw.startedAt : 0,
  };
}

/**
 * 使用常数时间比较校验本地 HTTP 请求头中的鉴权 Token。
 * @param {string} expected 期望的 Token
 * @param {unknown} actual 请求头中提供的 Token
 * @returns {boolean} 校验通过返回 true
 */
function verifyToken(expected, actual) {
  if (typeof expected !== 'string' || !expected || typeof actual !== 'string' || !actual) {
    return false;
  }
  const a = Buffer.from(expected, 'utf8');
  const b = Buffer.from(actual, 'utf8');
  if (a.length !== b.length) {
    return false;
  }
  return crypto.timingSafeEqual(a, b);
}

/**
 * 以 0600 权限原子写入预热守护进程状态文件，防止同机其他用户读取本地鉴权 Token。
 * @param {string} statePath 状态文件路径
 * @param {Record<string, unknown>} payload 状态数据
 */
function writeSecureStateFile(statePath, payload) {
  atomicWriteJsonSync(statePath, payload);
  try {
    fs.chmodSync(statePath, 0o600);
  } catch {
    // 忽略不支持 POSIX 权限的文件系统异常
  }
}

/**
 * 安全删除仅属于当前守护进程 PID 的状态文件，避免误删新拉起实例的状态。
 * @param {string} statePath 状态文件路径
 * @param {number} ownerPid 期望归属的 PID
 */
function removeOwnedStateFile(statePath, ownerPid) {
  try {
    if (!fs.existsSync(statePath)) {
      return;
    }
    const current = readJsonObjectSync(statePath, null);
    if (!current || Number(current.pid) === ownerPid) {
      fs.unlinkSync(statePath);
    }
  } catch {
    // 忽略清理异常
  }
}

/**
 * 读取本地 HTTP 请求的 JSON 请求体，带字节上限保护。
 * @param {http.IncomingMessage} req HTTP 请求对象
 * @returns {Promise<Record<string, unknown>>} 解析后的 JSON 对象
 */
function readJsonBody(req) {
  return new Promise(
    /**
     * 累加请求体分片并在结束后解析 JSON。
     * @param {(value: Record<string, unknown>) => void} resolve 成功回调
     * @param {(err: Error) => void} reject 失败回调
     */
    (resolve, reject) => {
      const chunks = [];
      let totalBytes = 0;
      let tooLarge = false;

      req.on(
        'data',
        /**
         * 累加数据分片并检查体积上限。
         * @param {Buffer} chunk 数据块
         */
        (chunk) => {
          if (tooLarge) {
            return;
          }
          totalBytes += chunk.length;
          if (totalBytes > MAX_REQUEST_BODY_BYTES) {
            tooLarge = true;
            reject(new Error('REQUEST_BODY_TOO_LARGE'));
            req.destroy();
            return;
          }
          chunks.push(chunk);
        },
      );
      req.on(
        'error',
        /**
         * 透传请求流错误。
         * @param {Error} err 流错误
         */
        (err) => reject(err),
      );
      req.on(
        'end',
        /**
         * 结束接收并解析 JSON 正文。
         */
        () => {
          if (tooLarge) {
            return;
          }
          const raw = Buffer.concat(chunks).toString('utf8').trim();
          if (!raw) {
            resolve({});
            return;
          }
          try {
            const parsed = JSON.parse(raw);
            if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
              reject(new Error('INVALID_JSON_OBJECT'));
              return;
            }
            resolve(parsed);
          } catch {
            reject(new Error('INVALID_JSON'));
          }
        },
      );
    },
  );
}

/**
 * 向本地 HTTP 响应写入 JSON 内容并结束连接。
 * @param {http.ServerResponse} res HTTP 响应对象
 * @param {number} statusCode HTTP 状态码
 * @param {Record<string, unknown>} payload 响应体对象
 */
function sendJson(res, statusCode, payload) {
  if (res.writableEnded || res.destroyed) {
    return;
  }
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body, 'utf8'),
    Connection: 'close',
  });
  res.end(body);
}

/**
 * 单次消费型 agy stream-json 空锅槽位：
 * 启动后等待 init 事件进入 ready，最多承接 1 轮推理，结束后立即销毁子进程、清理临时会话与临时目录。
 */
class WarmSlot {
  /**
   * 构造并立即启动一个预热空锅子进程。
   * @param {{ binary: string, model: string, useBareAgent?: boolean, initTimeoutMs?: number, slotTtlMs?: number, env?: NodeJS.ProcessEnv, onExpired?: (slot: WarmSlot) => void, onClosed?: (slot: WarmSlot) => void, onBareAgentUnsupported?: () => void }} options 槽位选项
   */
  constructor(options) {
    this.id = crypto.randomBytes(6).toString('hex');
    this.binary = options.binary;
    this.model = options.model;
    this.useBareAgent = options.useBareAgent !== false;
    this.initTimeoutMs = typeof options.initTimeoutMs === 'number' && options.initTimeoutMs > 0
      ? options.initTimeoutMs
      : DEFAULT_INIT_TIMEOUT_MS;
    this.slotTtlMs = typeof options.slotTtlMs === 'number' && options.slotTtlMs > 0
      ? options.slotTtlMs
      : DEFAULT_SLOT_TTL_MS;
    this.baseEnv = options.env || process.env;
    this.onExpired = options.onExpired;
    this.onClosed = options.onClosed;
    this.onBareAgentUnsupported = options.onBareAgentUnsupported;

    /** @type {'warming' | 'ready' | 'leased' | 'destroyed'} */
    this.state = 'warming';
    this.createdAt = Date.now();
    this.readyAt = 0;
    this.ephemeralCid = '';
    this.stdoutBuf = '';
    this.stderr = '';
    this.cleanedUp = false;
    this.tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'next-prompt-warm-'));

    this._initTimer = null;
    this._ttlTimer = null;
    this._turnTimer = null;
    this._pendingTurn = null;
    this._initResolve = null;
    this._initReject = null;

    this.initPromise = new Promise(
      /**
       * 保存 init 阶段的兑现与拒绝句柄。
       * @param {() => void} resolve 就绪回调
       * @param {(err: Error) => void} reject 失败回调
       */
      (resolve, reject) => {
        this._initResolve = resolve;
        this._initReject = reject;
      },
    );
    // 防止无人等待时 init 失败触发未处理 Promise 拒绝
    this.initPromise.catch(
      /** 静默吞掉无订阅时的 init 拒绝 */
      () => {},
    );

    this._spawnChild();
  }

  /**
   * 派生 agy stream-json 子进程并绑定事件监听；启用空 Agent 时在独立临时目录生成无工具配置。
   */
  _spawnChild() {
    const bareAgentReady = this.useBareAgent && writeBareAgentConfig(this.tmpDir);
    this.bareAgentActive = bareAgentReady;
    const args = [
      ...(bareAgentReady ? ['--agent', WARMUP_BARE_AGENT_NAME] : []),
      '--input-format', 'stream-json',
      '--output-format', 'stream-json',
      '--model', this.model,
      '--disable-slash-commands',
      '--sandbox',
    ];
    try {
      const command = predictionCommand(this.binary, args, this.baseEnv);
      this.child = spawn(command.binary, command.args, {
        cwd: this.tmpDir,
        env: command.env,
        stdio: ['pipe', 'pipe', 'pipe'],
        windowsHide: true,
      });
    } catch (err) {
      this._failInit(err instanceof Error ? err : new Error(String(err)));
      this.destroy();
      return;
    }

    this._initTimer = setTimeout(
      /** 空锅预热超过 initTimeoutMs 仍未就绪则判定初始化超时并销毁 */
      () => {
        if (this.state === 'warming') {
          this._failInit(new Error('WARM_INIT_TIMEOUT'));
          this.destroy();
        }
      },
      this.initTimeoutMs,
    );
    this._initTimer.unref();

    this.child.stdout.setEncoding('utf8');
    this.child.stderr.setEncoding('utf8');

    this.child.stdout.on(
      'data',
      /**
       * 按行解析 agy stream-json 输出事件。
       * @param {string} chunk 标准输出片段
       */
      (chunk) => {
        this._handleStdoutChunk(chunk);
      },
    );
    this.child.stderr.on(
      'data',
      /**
       * 收集有限长度的标准错误用于失败诊断。
       * @param {string} chunk 错误输出片段
       */
      (chunk) => {
        if (this.stderr.length < 4000) {
          this.stderr += chunk.slice(0, 4000 - this.stderr.length);
        }
      },
    );
    this.child.on(
      'error',
      /**
       * 处理子进程启动或通信错误。
       * @param {Error} err 进程错误
       */
      (err) => {
        this._failInit(err);
        this._rejectTurn(err);
        this.destroy();
      },
    );
    this.child.on(
      'close',
      /**
       * 处理子进程提前退出或正常关闭；先销毁并释放槽位引用，若检测到旧版 agy 不支持空 Agent 再通知守护进程立即降级重热。
       * @param {number | null} code 退出码
       */
      (code) => {
        const bareUnsupported = this.bareAgentActive && !this.readyAt && isBareAgentUnsupportedError(this.stderr);
        const errMsg = this.stderr.trim().slice(0, 240) || `exit=${code}`;
        this._failInit(new Error(`WARM_PROCESS_EXITED:${errMsg}`));
        this._rejectTurn(new Error(`WARM_TURN_EXITED:${errMsg}`));
        this.destroy();
        if (bareUnsupported && typeof this.onBareAgentUnsupported === 'function') {
          this.onBareAgentUnsupported();
        }
      },
    );
  }

  /**
   * 消费标准输出分片并逐行解析 NDJSON 事件。
   * @param {string} chunk 新到达的 stdout 文本
   */
  _handleStdoutChunk(chunk) {
    this.stdoutBuf += chunk;
    let newlineIdx;
    while ((newlineIdx = this.stdoutBuf.indexOf('\n')) >= 0) {
      const line = this.stdoutBuf.slice(0, newlineIdx).trim();
      this.stdoutBuf = this.stdoutBuf.slice(newlineIdx + 1);
      if (!line) {
        continue;
      }
      let obj;
      try {
        obj = JSON.parse(line);
      } catch {
        continue;
      }
      if (!obj || typeof obj !== 'object') {
        continue;
      }
      if (typeof obj.conversation_id === 'string' && obj.conversation_id.trim()) {
        try {
          this.ephemeralCid = validateConversationId(obj.conversation_id);
        } catch {
          // 忽略非 UUID 会话标识
        }
      }
      if (obj.event === 'init') {
        this._markReady();
      } else if (obj.event === 'result') {
        const resultObj = (obj.result && typeof obj.result === 'object' && !Array.isArray(obj.result))
          ? obj.result
          : obj;
        if (typeof resultObj.conversation_id === 'string' && resultObj.conversation_id.trim()) {
          try {
            this.ephemeralCid = validateConversationId(resultObj.conversation_id);
          } catch {
            // 忽略非 UUID
          }
        }
        this._resolveTurn({
          status: resultObj.status || obj.status || '',
          conversation_id: this.ephemeralCid || resultObj.conversation_id || obj.conversation_id || '',
          response: typeof resultObj.response === 'string' ? resultObj.response : '',
          error: typeof resultObj.error === 'string' ? resultObj.error : '',
          usage: (resultObj.usage && typeof resultObj.usage === 'object' && !Array.isArray(resultObj.usage))
            ? resultObj.usage
            : {},
        });
      }
    }
  }

  /**
   * 标记空锅已完成初始化进入 ready 状态，并启动待命保鲜定时器。
   */
  _markReady() {
    if (this._initTimer) {
      clearTimeout(this._initTimer);
      this._initTimer = null;
    }
    if (this.state === 'warming') {
      this.state = 'ready';
      this.readyAt = Date.now();
      this._ttlTimer = setTimeout(
        /** 待命空锅超过保鲜 TTL 后自动销毁，防止闲置期间持有过期会话或内存 */
        () => {
          if (this.state === 'ready') {
            this.destroy();
            if (typeof this.onExpired === 'function') {
              this.onExpired(this);
            }
          }
        },
        this.slotTtlMs,
      );
      this._ttlTimer.unref();
    }
    if (this._initResolve) {
      const resolve = this._initResolve;
      this._initResolve = null;
      this._initReject = null;
      resolve();
    }
  }

  /** 停止事件可能紧靠过期时间，给已就绪的进程留出等待会话落盘的时间。 */
  refreshStandby() {
    if (this.state === 'ready') {
      this._ttlTimer?.refresh();
    }
  }

  /**
   * 在初始化阶段遇到错误时拒绝 initPromise。
   * @param {Error} err 初始化错误
   */
  _failInit(err) {
    if (this._initTimer) {
      clearTimeout(this._initTimer);
      this._initTimer = null;
    }
    if (this._initReject) {
      const reject = this._initReject;
      this._initResolve = null;
      this._initReject = null;
      reject(err);
    }
  }

  /**
   * 兑现当前挂起的单轮推理结果。
   * @param {Record<string, unknown>} envelope 标准化结果信封
   */
  _resolveTurn(envelope) {
    if (this._turnTimer) {
      clearTimeout(this._turnTimer);
      this._turnTimer = null;
    }
    if (this._pendingTurn) {
      const { resolve } = this._pendingTurn;
      this._pendingTurn = null;
      resolve(envelope);
    }
  }

  /**
   * 拒绝当前挂起的单轮推理请求。
   * @param {Error} err 失败原因
   */
  _rejectTurn(err) {
    if (this._turnTimer) {
      clearTimeout(this._turnTimer);
      this._turnTimer = null;
    }
    if (this._pendingTurn) {
      const { reject } = this._pendingTurn;
      this._pendingTurn = null;
      reject(err);
    }
  }

  /**
   * 领用当前空锅并执行唯一一轮推理；无论结果如何，结束后立即销毁子进程与临时资源。
   * @param {{ prompt: string, timeoutSeconds: number, excludeId?: string, abortSignal?: AbortSignal }} params 单轮调用参数
   * @returns {Promise<Record<string, unknown>>} 模型输出信封对象
   */
  async executeOnce(params) {
    if (this.state !== 'ready' && this.state !== 'warming') {
      throw new Error('SLOT_NOT_AVAILABLE');
    }
    const wasWarming = this.state === 'warming';
    this.state = 'leased';
    if (this._ttlTimer) {
      clearTimeout(this._ttlTimer);
      this._ttlTimer = null;
    }

    const timeoutMs = Math.max(5, Math.floor(Number(params.timeoutSeconds) || 45)) * 1000;
    const deadline = Date.now() + timeoutMs;

    /**
     * 监听上游请求取消（如客户端断开连接），立即中止本轮推理并销毁空锅。
     */
    const onAbort = () => {
      this._rejectTurn(new Error('CLIENT_ABORTED'));
      this.destroy({ excludeId: params.excludeId });
    };
    if (params.abortSignal) {
      if (params.abortSignal.aborted) {
        this.destroy({ excludeId: params.excludeId });
        throw new Error('CLIENT_ABORTED');
      }
      params.abortSignal.addEventListener('abort', onAbort, { once: true });
    }

    try {
      if (wasWarming) {
        const waitMs = Math.max(100, deadline - Date.now());
        let timer;
        try {
          await Promise.race([
            this.initPromise,
            new Promise(
              /** 领用未就绪进程时，初始化和推理共用同一个截止时间。 */
              (_resolve, reject) => {
                timer = setTimeout(
                  /** 超时交由外层销毁进程。 */
                  () => reject(new Error('TURN_TIMEOUT')),
                  waitMs,
                );
                timer.unref();
              },
            ),
          ]);
        } finally {
          clearTimeout(timer);
        }
      }

      const remainingMs = deadline - Date.now();
      if (remainingMs <= 100) {
        throw new Error('TURN_TIMEOUT');
      }
      if (!this.child || !this.child.stdin || this.child.stdin.destroyed) {
        throw new Error('SLOT_STDIN_CLOSED');
      }

      const turnPromise = new Promise(
        /**
         * 注册单轮结果等待句柄并设置剩余预算超时。
         * @param {(value: Record<string, unknown>) => void} resolve 成功回调
         * @param {(err: Error) => void} reject 失败回调
         */
        (resolve, reject) => {
          this._pendingTurn = { resolve, reject };
          this._turnTimer = setTimeout(
            /** 单轮推理超时后拒绝等待并销毁子进程 */
            () => {
              this._rejectTurn(new Error('TURN_TIMEOUT'));
              this.destroy({ excludeId: params.excludeId });
            },
            remainingMs,
          );
          this._turnTimer.unref();
        },
      );

      const line = `${JSON.stringify({ event: 'user', message: { content: params.prompt } })}\n`;
      this.child.stdin.write(line);
      return await turnPromise;
    } finally {
      if (params.abortSignal) {
        params.abortSignal.removeEventListener('abort', onAbort);
      }
      this.destroy({ excludeId: params.excludeId });
    }
  }

  /**
   * 销毁空锅子进程，同步清理临时目录并异步清理临时会话。
   * @param {{ excludeId?: string }} [options={}] 清理选项
   */
  destroy(options = {}) {
    if (this.cleanedUp) {
      return;
    }
    this.cleanedUp = true;
    this.state = 'destroyed';
    this._failInit(new Error('SLOT_CLOSED'));
    this._rejectTurn(new Error('SLOT_CLOSED'));

    if (this._ttlTimer) {
      clearTimeout(this._ttlTimer);
      this._ttlTimer = null;
    }

    const child = this.child;
    if (child) {
      try {
        if (child.stdin && !child.stdin.destroyed) {
          child.stdin.end();
        }
      } catch {
        // 忽略 stdin 关闭异常
      }
      if (child.exitCode === null && child.signalCode === null && !child.killed) {
        try {
          child.kill('SIGTERM');
        } catch {
          // 忽略 SIGTERM 异常
        }
        const killTimer = setTimeout(
          /** SIGTERM 未能及时退出时强制 SIGKILL 防止残留进程 */
          () => {
            if (child.exitCode === null && child.signalCode === null) {
              try {
                child.kill('SIGKILL');
              } catch {
                // 忽略强制终止异常
              }
            }
          },
          1500,
        );
        killTimer.unref();
      }
      try {
        child.stdout?.destroy();
        child.stderr?.destroy();
      } catch {
        // 忽略已关闭的管道
      }
    }

    // 推理结果照常立即返回。保留子进程句柄直到退出，避免清理命令和 agy 同时驻留。
    if (child?.pid && child.exitCode === null && child.signalCode === null) {
      child.once(
        'exit',
        /** 等系统释放推理进程，再使用相同的会话排除规则执行清理。 */
        () => this._cleanupSession(options.excludeId),
      );
    } else {
      this._cleanupSession(options.excludeId);
    }

    try {
      fs.rmSync(this.tmpDir, { recursive: true, force: true });
    } catch {
      // 忽略临时目录清理异常（子进程退出后可能释放句柄）
      if (child) {
        child.once(
          'exit',
          /** 子进程完全退出后补删临时目录 */
          () => {
            try {
              fs.rmSync(this.tmpDir, { recursive: true, force: true });
            } catch {
              // 忽略二次删除异常
            }
          },
        );
      }
    }

    if (typeof this.onClosed === 'function') {
      this.onClosed(this);
    }
  }

  /**
   * 清理一次性预测会话；初始化失败时按临时目录反查，始终排除宿主会话。
   * @param {string} [excludeId] 需要保留的宿主会话编号
   */
  _cleanupSession(excludeId) {
    // 异步清理本次空锅产生的临时会话，绝不阻塞调用返回
    const tmpDirName = path.basename(this.tmpDir);
    if (this.ephemeralCid) {
      cleanupEphemeralSessions(this.binary, [this.ephemeralCid], {
        excludeId,
      });
    } else {
      void findEphemeralCidsByTmpDir(tmpDirName, excludeId || '')
        .then(
          /**
           * 异步拿到反查的临时会话 ID 后执行后台清理。
           * @param {string[]} cids 临时会话 UUID 列表
           */
          (cids) => {
            cleanupEphemeralSessions(this.binary, cids, {
              excludeId,
            });
          },
        )
        .catch(
          /** 忽略反查清理异常 */
          () => {},
        );
    }
  }
}

/**
 * 启动本地预热守护 HTTP 服务（单实例、单槽单次消费、带空锅 TTL 与整体空闲自动退出）。
 * @param {{ dataDir: string, binary: string, model: string, slotTtlMs?: number, idleTtlMs?: number, initTimeoutMs?: number, env?: NodeJS.ProcessEnv, exitOnShutdown?: boolean }} options 启动参数
 * @returns {Promise<{ port: number, token: string, pid: number, statePath: string, server: http.Server, close: () => Promise<void> }>} 服务句柄
 */
export async function startWarmupDaemonServer(options) {
  const dataDir = path.resolve(options.dataDir);
  fs.mkdirSync(dataDir, { recursive: true });
  const statePath = getWarmupStatePath(dataDir);
  const env = options.env || process.env;
  const slotTtlMs = typeof options.slotTtlMs === 'number' && options.slotTtlMs > 0
    ? options.slotTtlMs
    : DEFAULT_SLOT_TTL_MS;
  const idleTtlMs = typeof options.idleTtlMs === 'number' && options.idleTtlMs > 0
    ? options.idleTtlMs
    : DEFAULT_IDLE_TTL_MS;
  const initTimeoutMs = typeof options.initTimeoutMs === 'number' && options.initTimeoutMs > 0
    ? options.initTimeoutMs
    : DEFAULT_INIT_TIMEOUT_MS;

  const token = crypto.randomBytes(32).toString('hex');
  const startedAt = Date.now();
  let targetBinary = String(options.binary || '').trim();
  let targetModel = String(options.model || '').trim();
  let lastActivityAt = Date.now();
  let activeTurns = 0;
  let bareAgentSupported = options.useBareAgent !== false;
  let shuttingDown = false;
  /** @type {WarmSlot | null} */
  let standbySlot = null;
  /** @type {Set<WarmSlot>} */
  const leasedSlots = new Set();
  let idleCheckTimer = null;

  /**
   * 启动一口新的待命空锅（若当前已有同配置待命/预热槽位或守护进程正在退出则跳过）。
   */
  const startStandbyWarmup = () => {
    // /ensure、并发未命中和切模型都经过此处。执行期间不再派生第二组进程。
    if (shuttingDown || activeTurns > 0 || !targetBinary || !targetModel) {
      return;
    }
    if (standbySlot && (standbySlot.state === 'warming' || standbySlot.state === 'ready')) {
      return;
    }
    const slot = new WarmSlot({
      binary: targetBinary,
      model: targetModel,
      useBareAgent: bareAgentSupported,
      initTimeoutMs,
      slotTtlMs,
      env,
      /**
       * 当旧版 agy 不支持空 Agent 时，关闭空 Agent 开关并立即降级重热标准 stream-json 空锅。
       */
      onBareAgentUnsupported: () => {
        if (bareAgentSupported) {
          bareAgentSupported = false;
          // 只在尚未领用时降级一次，已领用的调用由冷启动接手。
          startStandbyWarmup();
        }
      },
      /**
       * 单锅待命过期后仅清空槽位引用，不主动续热，避免静置期间反复循环创建临时会话。
       * @param {WarmSlot} expiredSlot 过期槽位
       */
      onExpired: (expiredSlot) => {
        if (standbySlot === expiredSlot) {
          standbySlot = null;
        }
      },
      /**
       * 槽位销毁后清理引用，等待下一次显式预热。
       * @param {WarmSlot} closedSlot 已关闭槽位
       */
      onClosed: (closedSlot) => {
        leasedSlots.delete(closedSlot);
        if (standbySlot === closedSlot) {
          standbySlot = null;
        }
      },
    });
    standbySlot = slot;
  };

  /**
   * 销毁当前待命空锅并更新目标模型/二进制路径，随后立即预热新空锅。
   * @param {string} nextBinary 新的 agy 可执行路径
   * @param {string} nextModel 新的目标模型标识
   */
  const switchTargetAndWarm = (nextBinary, nextModel) => {
    const changed = (nextBinary && nextBinary !== targetBinary) || (nextModel && nextModel !== targetModel);
    if (nextBinary) {
      targetBinary = nextBinary;
    }
    if (nextModel) {
      targetModel = nextModel;
    }
    if (changed) {
      if (standbySlot) {
        const oldSlot = standbySlot;
        standbySlot = null;
        oldSlot.destroy();
      }
      // 更新状态文件中的当前目标模型，方便外部状态查看
      const addr = server.address();
      if (addr && typeof addr === 'object') {
        writeSecureStateFile(statePath, {
          pid: process.pid,
          port: addr.port,
          token,
          model: targetModel,
          binary: targetBinary,
          startedAt,
        });
      }
    }
    if (standbySlot) {
      standbySlot.refreshStandby();
    } else {
      startStandbyWarmup();
    }
  };

  const server = http.createServer(
    /**
     * 处理本地受鉴权的 /health、/ensure、/invoke、/shutdown 请求。
     * @param {http.IncomingMessage} req 请求对象
     * @param {http.ServerResponse} res 响应对象
     */
    async (req, res) => {
      if (shuttingDown) {
        sendJson(res, 503, { ok: false, code: 'DAEMON_SHUTTING_DOWN' });
        return;
      }
      if (!verifyToken(token, req.headers['x-next-prompt-token'])) {
        sendJson(res, 401, { ok: false, code: 'UNAUTHORIZED' });
        return;
      }

      const urlPath = String(req.url || '').split('?')[0];

      if (req.method === 'GET' && urlPath === '/health') {
        sendJson(res, 200, {
          ok: true,
          pid: process.pid,
          binary: targetBinary,
          targetModel,
          bareAgent: bareAgentSupported,
          slotState: standbySlot ? standbySlot.state : 'empty',
          slotModel: standbySlot ? standbySlot.model : '',
          slotReadyAgeMs: (standbySlot && standbySlot.readyAt > 0) ? (Date.now() - standbySlot.readyAt) : 0,
          activeTurns,
          uptimeMs: Date.now() - startedAt,
          idleMs: Date.now() - lastActivityAt,
        });
        return;
      }

      if (req.method === 'POST' && urlPath === '/shutdown') {
        sendJson(res, 200, { ok: true, shuttingDown: true });
        void shutdownDaemon();
        return;
      }

      if (req.method === 'POST' && urlPath === '/ensure') {
        try {
          const body = await readJsonBody(req);
          lastActivityAt = Date.now();
          const reqBinary = typeof body.binary === 'string' && body.binary.trim() ? body.binary.trim() : targetBinary;
          const reqModel = typeof body.model === 'string' && body.model.trim() ? body.model.trim() : targetModel;
          switchTargetAndWarm(reqBinary, reqModel);
          sendJson(res, 200, {
            ok: true,
            targetModel,
            slotState: standbySlot ? standbySlot.state : 'empty',
          });
        } catch (err) {
          sendJson(res, 400, { ok: false, code: err instanceof Error ? err.message : 'BAD_REQUEST' });
        }
        return;
      }

      if (req.method === 'POST' && urlPath === '/invoke') {
        let body;
        try {
          body = await readJsonBody(req);
        } catch (err) {
          sendJson(res, 400, { ok: false, code: err instanceof Error ? err.message : 'BAD_REQUEST' });
          return;
        }

        lastActivityAt = Date.now();
        const reqBinary = typeof body.binary === 'string' && body.binary.trim() ? body.binary.trim() : targetBinary;
        const reqModel = typeof body.model === 'string' && body.model.trim() ? body.model.trim() : '';
        const prompt = typeof body.prompt === 'string' ? body.prompt : '';
        const timeoutSeconds = Number(body.timeoutSeconds) || 45;
        const excludeId = typeof body.excludeId === 'string' ? body.excludeId : '';

        if (!reqModel || !prompt || !reqBinary) {
          sendJson(res, 400, { ok: false, code: 'MISSING_PARAMS' });
          return;
        }

        // 若没有待命/预热槽位，只回退冷启动，避免同时派生一套用不到的进程
        if (!standbySlot || (standbySlot.state !== 'ready' && standbySlot.state !== 'warming')) {
          sendJson(res, 503, { ok: false, code: 'NO_WARM_SLOT' });
          return;
        }

        // 若目标模型或 agy 路径不匹配，保留其他请求的待命进程，由调用方冷启动
        if (standbySlot.model !== reqModel || standbySlot.binary !== reqBinary) {
          sendJson(res, 503, { ok: false, code: 'MODEL_MISMATCH' });
          return;
        }

        const leased = standbySlot;
        const hitMode = leased.state;
        standbySlot = null;
        leasedSlots.add(leased);
        activeTurns += 1;

        const abortController = new AbortController();
        /**
         * 上游 HTTP 连接中途断开时，触发 AbortSignal 立即中止子进程推理。
         */
        const onReqClose = () => {
          if (!res.writableEnded) {
            abortController.abort();
          }
        };
        res.on('close', onReqClose);

        try {
          const envelope = await leased.executeOnce({
            prompt,
            timeoutSeconds,
            excludeId,
            abortSignal: abortController.signal,
          });
          lastActivityAt = Date.now();
          sendJson(res, 200, {
            ok: true,
            hit: hitMode,
            envelope,
          });
        } catch (err) {
          lastActivityAt = Date.now();
          const msg = err instanceof Error ? err.message : String(err);
          if (msg === 'TURN_TIMEOUT') {
            sendJson(res, 504, { ok: false, code: 'TURN_TIMEOUT' });
          } else if (msg === 'CLIENT_ABORTED') {
            // 客户端已断开，无需写响应
          } else {
            // 预热进程异常（如 init 失败或中途崩溃），交回 503 让调用方无感回退冷启动
            sendJson(res, 503, { ok: false, code: 'WARM_EXEC_FAILED', detail: msg });
          }
        } finally {
          res.off('close', onReqClose);
          leasedSlots.delete(leased);
          activeTurns = Math.max(0, activeTurns - 1);
        }
        return;
      }

      sendJson(res, 404, { ok: false, code: 'NOT_FOUND' });
    },
  );

  /**
   * 优雅关闭守护进程：销毁所有待命与执行中槽位、清理状态文件并关闭 HTTP 服务。
   * @returns {Promise<void>} 关闭完成
   */
  const shutdownDaemon = async () => {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;
    if (idleCheckTimer) {
      clearInterval(idleCheckTimer);
      idleCheckTimer = null;
    }
    if (standbySlot) {
      const slot = standbySlot;
      standbySlot = null;
      slot.destroy();
    }
    for (const slot of Array.from(leasedSlots)) {
      slot.destroy();
    }
    leasedSlots.clear();
    removeOwnedStateFile(statePath, process.pid);
    await new Promise(
      /**
       * 关闭本地 HTTP 监听套接字并主动断开空闲连接，避免拖慢守护进程退出。
       * @param {() => void} resolve 关闭回调
       */
      (resolve) => {
        server.close(() => resolve());
        if (typeof server.closeAllConnections === 'function') {
          server.closeAllConnections();
        }
      },
    );
    if (options.exitOnShutdown) {
      process.exitCode = 0;
    }
  };

  await new Promise(
    /**
     * 仅绑定本机回环地址随机端口，拒绝局域网或外部连接。
     * @param {() => void} resolve 监听就绪回调
     * @param {(err: Error) => void} reject 监听失败回调
     */
    (resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', () => {
        server.off('error', reject);
        resolve();
      });
    },
  );

  // 写状态文件前持有短绑定锁二次复核，杜绝高并发下同一 dataDir 同时启动两个守护进程
  const bindLock = tryAcquireLockSync(dataDir, 'warmup-daemon-bind', { staleMs: 15_000 });
  if (!bindLock.acquired) {
    await new Promise(
      /** 等待极短间隔后复核是否有其他实例已接管 */
      (resolve) => setTimeout(resolve, 120),
    );
  }
  try {
    const existingOwner = readWarmupDaemonState(dataDir);
    if (existingOwner && existingOwner.pid !== process.pid) {
      await new Promise(
        /** 已有存活实例接管时立即关闭当前冗余监听并返回 null */
        (resolve) => server.close(() => resolve()),
      );
      if (options.exitOnShutdown) {
        process.exitCode = 0;
      }
      return null;
    }
    const addr = server.address();
    const port = (addr && typeof addr === 'object') ? addr.port : 0;
    writeSecureStateFile(statePath, {
      pid: process.pid,
      port,
      token,
      model: targetModel,
      binary: targetBinary,
      startedAt,
    });
  } finally {
    bindLock.release();
  }

  const addr = server.address();
  const port = (addr && typeof addr === 'object') ? addr.port : 0;

  // 启动首口待命空锅
  startStandbyWarmup();

  // 定期巡检空闲时长，超时自动退出释放内存
  const checkIntervalMs = Math.max(50, Math.min(EMPTY_IDLE_MS / 4, Math.floor(idleTtlMs / 4)));
  idleCheckTimer = setInterval(
    /** 检查守护进程是否连续空闲超过 idleTtlMs */
    () => {
      if (shuttingDown || activeTurns > 0) {
        return;
      }
      const limit = standbySlot ? idleTtlMs : Math.min(idleTtlMs, EMPTY_IDLE_MS);
      if (Date.now() - lastActivityAt >= limit) {
        void shutdownDaemon();
      }
    },
    checkIntervalMs,
  );
  idleCheckTimer.unref();

  return {
    port,
    token,
    pid: process.pid,
    statePath,
    server,
    close: shutdownDaemon,
  };
}

/**
 * 向运行中的本地预热守护进程发起受鉴权的 HTTP JSON 请求。
 * @param {{ port: number, token: string }} state 守护进程连接状态
 * @param {{ method: 'GET' | 'POST', path: string, body?: Record<string, unknown>, timeoutMs?: number, unref?: boolean }} reqOpts 请求参数
 * @returns {Promise<{ statusCode: number, data: Record<string, unknown> }>} HTTP 响应状态码与 JSON 对象
 */
function requestDaemonJson(state, reqOpts) {
  return new Promise(
    /**
     * 建立 loopback HTTP 请求并读取完整 JSON 响应。
     * @param {(value: { statusCode: number, data: Record<string, unknown> }) => void} resolve 成功回调
     * @param {(err: Error) => void} reject 失败回调
     */
    (resolve, reject) => {
      const payload = reqOpts.body !== undefined ? JSON.stringify(reqOpts.body) : '';
      const headers = {
        'x-next-prompt-token': state.token,
        Connection: 'close',
      };
      if (reqOpts.body !== undefined) {
        headers['Content-Type'] = 'application/json; charset=utf-8';
        headers['Content-Length'] = Buffer.byteLength(payload, 'utf8');
      }
      const req = http.request(
        {
          host: '127.0.0.1',
          port: state.port,
          method: reqOpts.method,
          path: reqOpts.path,
          headers,
        },
        /**
         * 收集响应正文并解析为 JSON 对象。
         * @param {http.IncomingMessage} res 响应对象
         */
        (res) => {
          const chunks = [];
          res.on(
            'data',
            /**
             * 收集响应字节块。
             * @param {Buffer} chunk 字节块
             */
            (chunk) => chunks.push(chunk),
          );
          res.on(
            'end',
            /** 解析完整响应并兑现 Promise */
            () => {
              const raw = Buffer.concat(chunks).toString('utf8').trim();
              let data = {};
              if (raw) {
                try {
                  data = JSON.parse(raw);
                } catch {
                  data = { raw };
                }
              }
              resolve({ statusCode: res.statusCode || 0, data });
            },
          );
        },
      );
      if (reqOpts.unref) {
        req.once(
          'finish',
          /** 等请求体已写入套接字再解除引用，短生命周期的 Hook 无须等待响应。 */
          () => req.socket?.unref(),
        );
      }
      const timeoutMs = typeof reqOpts.timeoutMs === 'number' && reqOpts.timeoutMs > 0 ? reqOpts.timeoutMs : 2000;
      req.setTimeout(
        timeoutMs,
        /** 请求超时主动销毁连接 */
        () => {
          req.destroy(new Error('DAEMON_REQUEST_TIMEOUT'));
        },
      );
      req.on(
        'error',
        /** 透传网络连接错误 */
        (err) => reject(err),
      );
      if (reqOpts.body !== undefined) {
        req.write(payload);
      }
      req.end();
    },
  );
}

/**
 * 以脱离父进程的后台方式确保预热守护进程处于运行状态（若已运行则可顺带刷新保活，绝不阻塞调用方）。
 * @param {{ dataDir: string, binary: string, model: string, env?: NodeJS.ProcessEnv, nodeBin?: string, spawner?: typeof spawn }} options 启动选项
 * @returns {{ started: boolean, reason: string, pid?: number | null }} 启动结果摘要
 */
export function ensureWarmupDaemonRunning(options) {
  const env = options.env || process.env;
  if (isWarmupDisabledByEnv(env)) {
    return { started: false, reason: 'disabled_by_env' };
  }
  const dataDir = options.dataDir ? path.resolve(options.dataDir) : '';
  const binary = typeof options.binary === 'string' ? options.binary.trim() : '';
  const model = typeof options.model === 'string' ? options.model.trim() : '';
  if (!dataDir || !binary || !model) {
    return { started: false, reason: 'missing_params' };
  }

  const existing = readWarmupDaemonState(dataDir);
  if (existing) {
    // 同模型也可能已消费或过期，每次显式请求都通知后台，已有槽位只续期。
    void requestDaemonJson(existing, {
      method: 'POST',
      path: '/ensure',
      body: { binary, model },
      timeoutMs: 800,
      unref: true,
    }).catch(
      /** 本地通信失败时由预测调用冷启动。 */
      () => {},
    );
    return { started: false, reason: 'already_running', pid: existing.pid };
  }

  // 短持启动锁 + 启动中标记文件避免并发请求在守护进程尚未写出状态文件前重复派生多个实例
  const lock = tryAcquireLockSync(dataDir, 'warmup-daemon-start', { staleMs: 10_000 });
  if (!lock.acquired) {
    return { started: false, reason: 'starting_by_other' };
  }
  try {
    const doubleCheck = readWarmupDaemonState(dataDir);
    if (doubleCheck) {
      return { started: false, reason: 'already_running', pid: doubleCheck.pid };
    }
    const startingMarkerPath = path.join(dataDir, 'locks', 'warmup-daemon-starting.json');
    const startingInfo = readJsonObjectSync(startingMarkerPath, null);
    if (
      startingInfo
      && Number.isInteger(Number(startingInfo.pid))
      && typeof startingInfo.startedAt === 'number'
      && Date.now() - startingInfo.startedAt < 5000
      && isProcessAlive(Number(startingInfo.pid))
    ) {
      return { started: false, reason: 'starting_by_other', pid: Number(startingInfo.pid) };
    }

    fs.mkdirSync(dataDir, { recursive: true });
    const nodeBin = options.nodeBin || process.execPath;
    const spawner = options.spawner || spawn;
    const child = spawner(
      nodeBin,
      [
        __filename,
        'serve',
        '--data-dir', dataDir,
        '--binary', binary,
        '--model', model,
      ],
      {
        cwd: PLUGIN_ROOT,
        env: { ...env },
        detached: true,
        stdio: 'ignore',
        windowsHide: true,
      },
    );
    if (child && typeof child.pid === 'number' && child.pid > 1) {
      try {
        atomicWriteJsonSync(startingMarkerPath, { pid: child.pid, startedAt: Date.now() });
      } catch {
        // 忽略启动中标记写入失败
      }
    }
    if (child && typeof child.on === 'function') {
      child.on(
        'error',
        /** 忽略守护进程派生错误 */
        () => {},
      );
    }
    if (child && typeof child.unref === 'function') {
      child.unref();
    }
    return { started: true, reason: 'spawned', pid: child?.pid ?? null };
  } finally {
    lock.release();
  }
}

/**
 * 通过运行中的本地预热守护进程尝试执行单次模型调用：
 * - 若命中待命/预热中的同模型空锅，返回 `{ hit: true, envelope }`；
 * - 若超时，返回 `{ hit: true, timedOut: true }`；
 * - 若守护进程未启动、未命中空锅或通信失败，立即返回 `{ hit: false, reason }`，
 *   让调用方无感回退至原有冷启动路径。
 * @param {{ dataDir: string, binary: string, model: string, prompt: string, timeoutSeconds: number, excludeId?: string, env?: NodeJS.ProcessEnv }} params 调用参数
 * @returns {Promise<{ hit: boolean, hitMode?: string, timedOut?: boolean, envelope?: Record<string, unknown>, reason?: string }>} 调用结果
 */
export async function tryInvokeViaWarmupDaemon(params) {
  const env = params.env || process.env;
  if (isWarmupDisabledByEnv(env) || !params.dataDir) {
    return { hit: false, reason: 'disabled_or_no_datadir' };
  }
  const state = readWarmupDaemonState(params.dataDir);
  if (!state) {
    return { hit: false, reason: 'daemon_not_running' };
  }

  const timeoutSec = Math.max(5, Math.floor(Number(params.timeoutSeconds) || 45));
  try {
    const resp = await requestDaemonJson(state, {
      method: 'POST',
      path: '/invoke',
      body: {
        binary: params.binary,
        model: params.model,
        prompt: params.prompt,
        timeoutSeconds: timeoutSec,
        excludeId: params.excludeId || '',
      },
      timeoutMs: (timeoutSec + 5) * 1000,
    });
    if (resp.statusCode === 200 && resp.data?.ok && resp.data.envelope) {
      return {
        hit: true,
        hitMode: typeof resp.data.hit === 'string' ? resp.data.hit : 'ready',
        envelope: resp.data.envelope,
      };
    }
    if (resp.statusCode === 504 || resp.data?.code === 'TURN_TIMEOUT') {
      return { hit: true, timedOut: true, reason: 'timeout' };
    }
    return {
      hit: false,
      reason: String(resp.data?.code || `http_${resp.statusCode}`),
    };
  } catch (err) {
    return {
      hit: false,
      reason: err instanceof Error ? err.message : 'daemon_request_failed',
    };
  }
}

/**
 * 查询预热守护进程当前运行状态与空锅健康信息。
 * @param {string} dataDir 插件数据目录
 * @param {{ env?: NodeJS.ProcessEnv }} [options={}] 查询选项
 * @returns {Promise<{ enabled: boolean, running: boolean, pid: number | null, port: number | null, targetModel: string, slotState: string, slotModel: string, slotReadyAgeMs: number, activeTurns: number, uptimeMs: number, idleMs: number }>} 守护进程状态摘要
 */
export async function getWarmupDaemonStatus(dataDir, options = {}) {
  const env = options.env || process.env;
  const enabled = !isWarmupDisabledByEnv(env);
  const state = readWarmupDaemonState(dataDir);
  if (!state) {
    return {
      enabled,
      running: false,
      pid: null,
      port: null,
      targetModel: '',
      slotState: 'empty',
      slotModel: '',
      slotReadyAgeMs: 0,
      activeTurns: 0,
      uptimeMs: 0,
      idleMs: 0,
    };
  }
  try {
    const resp = await requestDaemonJson(state, {
      method: 'GET',
      path: '/health',
      timeoutMs: 1200,
    });
    if (resp.statusCode === 200 && resp.data?.ok) {
      return {
        enabled,
        running: true,
        pid: state.pid,
        port: state.port,
        targetModel: String(resp.data.targetModel || state.model || ''),
        bareAgent: Boolean(resp.data.bareAgent),
        slotState: String(resp.data.slotState || 'empty'),
        slotModel: String(resp.data.slotModel || ''),
        slotReadyAgeMs: Number(resp.data.slotReadyAgeMs || 0),
        activeTurns: Number(resp.data.activeTurns || 0),
        uptimeMs: Number(resp.data.uptimeMs || 0),
        idleMs: Number(resp.data.idleMs || 0),
      };
    }
  } catch {
    // 探测失败回退为非运行态
  }
  return {
    enabled,
    running: false,
    pid: null,
    port: null,
    targetModel: '',
    bareAgent: false,
    slotState: 'empty',
    slotModel: '',
    slotReadyAgeMs: 0,
    activeTurns: 0,
    uptimeMs: 0,
    idleMs: 0,
  };
}

/**
 * 优雅停止运行中的预热守护进程（优先发 /shutdown 通知其清理空锅，失败时兜底 SIGTERM 并移除状态文件）。
 * @param {string} dataDir 插件数据目录
 * @returns {Promise<{ stopped: boolean, pid: number | null }>} 停止结果
 */
export async function stopWarmupDaemon(dataDir) {
  const statePath = getWarmupStatePath(dataDir);
  const state = readWarmupDaemonState(dataDir);
  if (!state) {
    if (fs.existsSync(statePath)) {
      try {
        fs.unlinkSync(statePath);
      } catch {
        // 忽略清理异常
      }
    }
    return { stopped: false, pid: null };
  }

  let stopped = false;
  try {
    const resp = await requestDaemonJson(state, {
      method: 'POST',
      path: '/shutdown',
      body: {},
      timeoutMs: 1500,
    });
    stopped = resp.statusCode === 200;
  } catch {
    stopped = false;
  }

  if (!stopped && state.pid !== process.pid && isProcessAlive(state.pid)) {
    try {
      process.kill(state.pid, 'SIGTERM');
      stopped = true;
    } catch {
      stopped = false;
    }
    removeOwnedStateFile(statePath, state.pid);
  }
  return { stopped, pid: state.pid };
}

/**
 * 解析守护进程 CLI 启动参数。
 * @param {string[]} argv 命令行参数数组
 * @returns {{ command: string, flags: Record<string, string> }} 解析结果
 */
function parseDaemonArgs(argv) {
  const command = argv[0] || '';
  const flags = {};
  for (let i = 1; i < argv.length; i += 1) {
    const token = argv[i];
    if (!token.startsWith('--')) {
      continue;
    }
    const key = token.slice(2);
    const next = argv[i + 1];
    if (next !== undefined && !next.startsWith('--')) {
      flags[key] = next;
      i += 1;
    }
  }
  return { command, flags };
}

/**
 * 判断当前模块是否作为独立进程主入口直接运行。
 * @param {string} modulePath 当前模块路径
 * @returns {boolean} 作为主入口执行时返回 true
 */
function isDirectEntry(modulePath) {
  if (!process.argv[1]) {
    return false;
  }
  /**
   * 规范化符号链接为物理绝对路径。
   * @param {string} p 待解析路径
   * @returns {string} 物理绝对路径
   */
  const real = (p) => {
    try {
      return fs.realpathSync(p);
    } catch {
      return path.resolve(p);
    }
  };
  return real(process.argv[1]) === real(modulePath);
}

if (isDirectEntry(__filename)) {
  const { command, flags } = parseDaemonArgs(process.argv.slice(2));
  if (command === 'serve') {
    const dataDir = flags['data-dir'] || '';
    const binary = flags.binary || '';
    const model = flags.model || '';
    if (!dataDir || !binary || !model) {
      process.exitCode = 1;
    } else {
      startWarmupDaemonServer({
        dataDir,
        binary,
        model,
        exitOnShutdown: true,
      })
        .then(
          /**
           * 注册系统终止信号处理，确保进程被 SIGTERM/SIGINT 关闭时清理空锅与状态文件。
           * @param {{ close: () => Promise<void> }} handle 守护进程句柄
           */
          (handle) => {
            if (!handle) {
              return;
            }
            /**
             * 触发守护进程优雅关闭。
             */
            const onSignal = () => {
              void handle.close();
            };
            process.once('SIGTERM', onSignal);
            process.once('SIGINT', onSignal);
          },
        )
        .catch(
          /**
           * 启动异常时设置非零退出码。
           */
          () => {
            process.exitCode = 1;
          },
        );
    }
  }
}
