/** 验证 Stop 在宿主转录落盘前后的等待策略，不依赖机器运行速度或真实模型。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { saveConfigPatch } from '../src/config.mjs';
import { handleHookEvent, runWorker } from '../src/hook.mjs';
import { isSubagentConversationSync } from '../src/transcript.mjs';

/** 构造独立摘要和转录，记录实际派发的任务，禁止启动真实预热和悬浮窗。 */
function fixture(level = 'top', reply = {}) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'next-prompt-wait-'));
  const conversationId = randomUUID();
  const app = path.join(dataDir, '.gemini', 'antigravity');
  const logs = path.join(app, 'brain', conversationId, '.system_generated', 'logs');
  fs.mkdirSync(logs, { recursive: true });
  const transcriptPath = path.join(logs, 'transcript.jsonl');
  const input = { type: 'USER_INPUT', content: '请检查测试结果', step_index: 1 };
  const final = { type: 'PLANNER_RESPONSE', status: 'DONE', content: '全部通过', step_index: 2, ...reply };
  fs.writeFileSync(transcriptPath, JSON.stringify(input) + '\n' + JSON.stringify(final) + '\n');
  const db = new DatabaseSync(path.join(app, 'conversation_summaries.db'));
  try {
    db.exec('CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, nesting_depth INTEGER)');
    if (level !== 'unknown') {
      db.prepare('INSERT INTO conversation_summaries VALUES (?, ?, ?)').run(conversationId, '', level === 'nested' ? 1 : 0);
    }
  } finally {
    db.close();
  }
  saveConfigPatch(dataDir, { titleEnabled: false, enabled: true, enableApp: true });
  let payload;
  const result = handleHookEvent({ hookEventName: 'Stop', conversationId, transcriptPath, fullyIdle: true }, {
    dataDir, ensureOverlay: false, ensureWarmup: false, env: {},
    /** 捕获后台任务以便在测试进程内执行。 */
    spawnWorker(task) { payload = task; },
  });
  assert.equal(isSubagentConversationSync(conversationId, app), level === 'nested');
  assert.equal(result.dispatched, level !== 'nested');
  return payload;
}

/** 只拦截落盘计时器，在短等待期间模拟追加写入，保留原有锁与模型调用流程。 */
async function measure(t, payload, append = false, options = {}) {
  const waits = [];
  const schedule = globalThis.setTimeout;
  const timer = t.mock.method(globalThis, 'setTimeout',
    /** 记录请求的等待预算，缩短测试执行时间。 */
    (callback, ms, ...args) => {
      if (ms === 80 || (ms > 500 && ms <= 800)) {
        waits.push(ms);
        if (ms === 80 && append) {
          fs.appendFileSync(payload.transcriptPath, '{"type":"PLANNER_RESPONSE","status":"DONE","content":"追加结果"}\n');
        }
        return schedule(callback, 0, ...args);
      }
      return schedule(callback, ms, ...args);
    });
  let text;
  try {
    await runWorker(payload, {
      dataDir: payload.dataDir, env: {}, ...options,
      /** 记录预测器实际收到的最后一条消息，避免请求外部服务。 */
      async predictor({ context }) {
        text = context.recent_turns.at(-1).messages.at(-1).text;
        return { suggestions: [], modelUsed: 'test', durationMs: 1 };
      },
    });
  } finally {
    timer.mock.restore();
  }
  assert.ok(text);
  return { waits, text };
}

test('顶层会话完整回复只需一次稳定性检查，显式跳过等待仍有效',
  /** 验证快速路径及手动覆盖。 */
  async (t) => {
    assert.deepEqual(await measure(t, fixture()), { waits: [80], text: '全部通过' });
    assert.deepEqual((await measure(t, fixture(), false, { settleDelayMs: 0 })).waits, []);
    assert.deepEqual((await measure(t, { ...fixture(), force: true })).waits, []);
    assert.deepEqual((await measure(t, { ...fixture(), skipDelay: true })).waits, []);
  });

test('摘要未知、上轮回复和子代理不能提前预测',
  /** 未能确认顶层时沿用原等待预算，子代理不派发。 */
  async (t) => {
    assert.equal(fixture('nested'), undefined);
    const unknown = fixture('unknown');
    assert.equal(unknown.confirmedTopLevel, false);
    const stale = fixture();
    stale.previousUpdatedAt = Date.now() + 1;
    for (const task of [unknown, stale]) {
      const { waits } = await measure(t, task);
      assert.equal(waits.length, 1);
      assert.ok(waits[0] > 500);
    }
  });

test('末行不完整、非终态、工具调用、超长行和仍在写入都保留原有等待',
  /** 追加期间禁止提前消费，模型应看到最新回复。 */
  async (t) => {
    const partial = fixture();
    fs.appendFileSync(partial.transcriptPath, '{"type":');
    for (const task of [partial, fixture('top', { status: 'RUNNING' }), fixture('top', { tool_calls: [{}] }),
      fixture('top', { content: '长'.repeat(12000) }), fixture('top', { content: '<SYSTEM_MESSAGE>内部</SYSTEM_MESSAGE>' })]) {
      const { waits } = await measure(t, task);
      assert.equal(waits[0], 80);
      assert.ok(waits[1] > 500);
    }
    const { waits, text } = await measure(t, fixture(), true);
    assert.ok(waits[1] > 500);
    assert.equal(text, '追加结果');
  });
