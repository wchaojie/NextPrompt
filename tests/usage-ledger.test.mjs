/**
 * 统一模型调用账本与 predictor 独立回退链/账本写入测试。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DEFAULT_TITLE_MODEL, loadConfig } from '../src/config.mjs';
import { recordAttempt, usageReport } from '../src/usage-ledger.mjs';
import { predictSuggestions, predictTitleOnly } from '../src/predictor.mjs';

const PLUGIN_ROOT = path.resolve(import.meta.dirname, '..');

/**
 * 创建临时测试目录并在测试结束自动清理。
 * @param {import('node:test').TestContext} t 测试上下文
 * @returns {string} 临时目录路径
 */
function makeTempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agy-usage-ledger-test-'));
  t.after(
    /** 清理临时目录。 */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

test('usage-ledger 按天记录并按总计、模型与用途精确聚合', (t) => {
  const dataDir = makeTempDir(t);
  const cid = '55555555-6666-4777-8888-999999999999';

  const a1 = recordAttempt(dataDir, { purpose: 'combined', conversationId: cid, model: 'gemini-helium-low' });
  a1.finish('completed', { input_tokens: 1200, cache_read_tokens: 400, output_tokens: 180, total_tokens: 1380 });
  // 幂等验证：重复调用 finish 不重复写入
  a1.finish('failed', { total_tokens: 999 });

  const a2 = recordAttempt(dataDir, { purpose: 'title_only', conversationId: cid, model: 'gemini-4-hydrogen-low' });
  a2.finish('completed', { input_tokens: 500, output_tokens: 60, total_tokens: 560 });

  const a3 = recordAttempt(dataDir, { purpose: 'title_only', conversationId: cid, model: 'gemini-4-hydrogen-low' });
  a3.finish('failed', null);

  const report = usageReport(dataDir, 30);
  assert.equal(report.days.length, 1);
  assert.equal(report.totals.attempts, 3);
  assert.equal(report.totals.completed, 2);
  assert.equal(report.totals.failed, 1);
  assert.equal(report.totals.input_tokens, 1700);
  assert.equal(report.totals.cache_read_tokens, 400);
  assert.equal(report.totals.output_tokens, 240);
  assert.equal(report.totals.total_tokens, 1940);
  assert.equal(report.totals.unknown_usage_attempts, 1);

  assert.equal(report.by_model['agy:gemini-helium-low'].completed, 1);
  assert.equal(report.by_model['agy:gemini-4-hydrogen-low'].attempts, 2);
  assert.equal(report.by_purpose.combined.total_tokens, 1380);
  assert.equal(report.by_purpose.title_only.failed, 1);
});

test('predictTitleOnly 默认模型不可识别时触发独立回退链，并在成功与失败时均记录账本', async (t) => {
  const dataDir = makeTempDir(t);
  const cid = '66666666-7777-4888-8999-000000000000';
  const cfg = loadConfig(dataDir);
  const triedModels = [];

  /**
   * 模拟首模型不可识别触发回退，第二个候选模型成功返回标题与用量。
   * @param {string} _bin 二进制路径
   * @param {string[]} args 参数数组
   * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 模拟进程输出
   */
  const fakeFallbackRunner = async (_bin, args) => {
    const modelIdx = args.indexOf('--model');
    const model = modelIdx >= 0 ? args[modelIdx + 1] : '';
    if (args[0] === 'conversations') {
      return { code: 0, stdout: '', stderr: '', timedOut: false };
    }
    triedModels.push(model);
    if (model === DEFAULT_TITLE_MODEL) {
      return {
        code: 1,
        stdout: '',
        stderr: 'Invalid model selection: unknown model',
        timedOut: false,
      };
    }
    return {
      code: 0,
      stdout: JSON.stringify({
        status: 'SUCCESS',
        response: JSON.stringify({ action: 'rename', title: '🛠️ 账本模块｜独立回退测试', reason: '测试回退' }),
        usage: { input_tokens: 300, output_tokens: 50, total_tokens: 350 },
      }),
      stderr: '',
      timedOut: false,
    };
  };

  const titleRes = await predictTitleOnly({
    conversationId: cid,
    context: { current_title: '', project_hint: 'demo', original_goal: '测试', recent_turns: [] },
    config: cfg,
    pluginRoot: PLUGIN_ROOT,
    dataDir,
    binary: '/usr/bin/true',
    runner: fakeFallbackRunner,
  });

  assert.equal(triedModels[0], DEFAULT_TITLE_MODEL);
  assert.equal(triedModels[1], 'gemini-4-carbon-low');
  assert.equal(titleRes.modelUsed, 'gemini-4-carbon-low');
  assert.equal(titleRes.titleCandidate.title, '🛠️ 账本模块｜独立回退测试');

  // 模拟 predictSuggestions 超时失败也必须记录失败账本
  await assert.rejects(
    predictSuggestions({
      conversationId: cid,
      context: { current_title: '', recent_turns: [] },
      config: cfg,
      pluginRoot: PLUGIN_ROOT,
      mode: 'suggest_only',
      dataDir,
      binary: '/usr/bin/true',
      /**
       * 模拟进程超时。
       * @returns {Promise<{ code: number, stdout: string, stderr: string, timedOut: boolean }>} 超时结果
       */
      runner: async (_bin, args) => {
        if (args[0] === 'conversations') {
          return { code: 0, stdout: '', stderr: '', timedOut: false };
        }
        return { code: null, stdout: '', stderr: '', timedOut: true };
      },
    }),
    /超时/,
  );

  const report = usageReport(dataDir, 7);
  assert.equal(report.totals.attempts, 2);
  assert.equal(report.totals.completed, 1);
  assert.equal(report.totals.failed, 1);
  assert.equal(report.by_model['agy:gemini-4-carbon-low'].total_tokens, 350);
  assert.equal(report.by_purpose.suggest_only.failed, 1);
});
