/**
 * 轻量模型调用账本模块：仅记录时间、用途、模型、用量与结果，不存储任何对话内容。
 * 按 UTC 日期分片追加写入 <dataDir>/usage/YYYY-MM-DD.jsonl，与原 agy-title 账本格式完全兼容。
 */
import fs from 'node:fs';
import path from 'node:path';

/** 允许累加的 token 用量字段白名单 */
const TOKEN_FIELDS = Object.freeze([
  'input_tokens',
  'cache_read_tokens',
  'output_tokens',
  'thinking_tokens',
  'total_tokens',
]);

/**
 * 格式化当前 UTC 时间为 YYYY-MM-DD 与 ISO 8601 秒级时间戳。
 * @param {Date} [date=new Date()] 日期对象
 * @returns {{ day: string, iso: string }} 日期分片名与 UTC 时间戳
 */
function formatUtcParts(date = new Date()) {
  const isoFull = date.toISOString();
  return {
    day: isoFull.slice(0, 10),
    iso: `${isoFull.slice(0, 19)}Z`,
  };
}

/**
 * 创建一次模型调用记录句柄；在调用结束（成功或失败）时通过 finish() 追加落盘。
 * @param {string} dataDir 插件数据目录
 * @param {{ purpose: string, conversationId: string, model: string, provider?: string }} meta 调用元数据
 * @returns {{ finish: (status: string, usage?: Record<string, unknown> | null, overrideModel?: string) => void }} 记录句柄
 */
export function recordAttempt(dataDir, meta) {
  const startedAt = Date.now();
  let finished = false;
  const provider = String(meta?.provider || 'agy');
  const defaultModel = String(meta?.model || '');
  const purpose = String(meta?.purpose || 'unknown');
  const conversationId = String(meta?.conversationId || '');

  return {
    /**
     * 完成本次模型调用并追加写入当日 JSONL 账本（幂等，仅落盘一次）。
     * @param {string} status 结果状态（如 'completed' | 'failed' | 'timeout'）
     * @param {Record<string, unknown> | null} [usage=null] 模型返回的用量统计对象
     * @param {string} [overrideModel] 实际回退生效的模型名（可选）
     */
    finish(status, usage = null, overrideModel) {
      if (finished || !dataDir) {
        return;
      }
      finished = true;
      try {
        const { day, iso } = formatUtcParts(new Date());
        const usageDir = path.join(dataDir, 'usage');
        fs.mkdirSync(usageDir, { recursive: true });
        const filePath = path.join(usageDir, `${day}.jsonl`);
        const entry = {
          time: iso,
          purpose,
          conversation_id: conversationId,
          provider,
          model: overrideModel ? String(overrideModel) : defaultModel,
          status: String(status || 'failed'),
          duration_ms: Math.max(0, Date.now() - startedAt),
          usage: (usage && typeof usage === 'object' && !Array.isArray(usage)) ? usage : {},
        };
        fs.appendFileSync(filePath, `${JSON.stringify(entry)}\n`, 'utf8');
      } catch {
        // 账本落盘异常绝不阻塞主业务链路
      }
    },
  };
}

/**
 * 创建空的统计桶对象。
 * @returns {Record<string, number>} 初始化统计桶
 */
function createEmptyBucket() {
  return {
    attempts: 0,
    completed: 0,
    failed: 0,
    input_tokens: 0,
    cache_read_tokens: 0,
    output_tokens: 0,
    thinking_tokens: 0,
    total_tokens: 0,
  };
}

/**
 * 汇总最近 N 天的独立模型调用用量报告（按总计、模型与用途多维聚合）。
 * @param {string} dataDir 插件数据目录
 * @param {number} [days=30] 统计最近天数（范围 1..365）
 * @returns {{ days: string[], totals: Record<string, number>, by_model: Record<string, Record<string, number>>, by_purpose: Record<string, Record<string, number>> }} 用量报告
 */
export function usageReport(dataDir, days = 30) {
  const limit = Math.max(1, Math.min(365, Number.isInteger(days) ? days : 30));
  const usageDir = path.join(dataDir, 'usage');
  if (!fs.existsSync(usageDir)) {
    return { days: [], totals: {}, by_model: {}, by_purpose: {} };
  }

  let files = [];
  try {
    files = fs.readdirSync(usageDir)
      .filter(
        /**
         * 仅保留按天分片的 jsonl 账本文件。
         * @param {string} name 文件名
         * @returns {boolean} 是否匹配
         */
        (name) => name.endsWith('.jsonl'),
      )
      .sort()
      .slice(-limit);
  } catch {
    return { days: [], totals: {}, by_model: {}, by_purpose: {} };
  }

  const totals = {
    ...createEmptyBucket(),
    unknown_usage_attempts: 0,
  };
  const byModel = {};
  const byPurpose = {};

  for (const fileName of files) {
    let text = '';
    try {
      text = fs.readFileSync(path.join(usageDir, fileName), 'utf8');
    } catch {
      continue;
    }
    const lines = text.split(/\r?\n/);
    for (const line of lines) {
      if (!line.trim()) {
        continue;
      }
      let item;
      try {
        item = JSON.parse(line);
      } catch {
        continue;
      }
      if (!item || typeof item !== 'object') {
        continue;
      }
      const modelKey = `${item.provider || 'agy'}:${item.model || 'unknown'}`;
      const purposeKey = String(item.purpose || 'unknown');
      if (!byModel[modelKey]) {
        byModel[modelKey] = createEmptyBucket();
      }
      if (!byPurpose[purposeKey]) {
        byPurpose[purposeKey] = createEmptyBucket();
      }
      const targets = [totals, byModel[modelKey], byPurpose[purposeKey]];
      for (const target of targets) {
        target.attempts += 1;
        if (item.status === 'completed') {
          target.completed += 1;
        } else {
          target.failed += 1;
        }
      }

      const usage = (item.usage && typeof item.usage === 'object' && !Array.isArray(item.usage))
        ? item.usage
        : null;
      const hasKnownUsage = Boolean(
        usage && ['input_tokens', 'output_tokens', 'total_tokens'].some(
          /**
           * 检查用量对象是否包含有效的整数 token 字段。
           * @param {string} key 字段名
           * @returns {boolean} 是否为合法非负整数
           */
          (key) => typeof usage[key] === 'number' && Number.isInteger(usage[key]) && usage[key] >= 0,
        ),
      );
      if (!hasKnownUsage) {
        totals.unknown_usage_attempts += 1;
        continue;
      }
      for (const field of TOKEN_FIELDS) {
        const val = usage[field];
        if (typeof val === 'number' && Number.isInteger(val) && val >= 0) {
          for (const target of targets) {
            target[field] += val;
          }
        }
      }
    }
  }

  return {
    days: files.map(
      /**
       * 去除文件后缀得到 YYYY-MM-DD 日期字符串。
       * @param {string} name 文件名
       * @returns {string} 日期字符串
       */
      (name) => name.slice(0, -'.jsonl'.length),
    ),
    totals,
    by_model: byModel,
    by_purpose: byPurpose,
  };
}
