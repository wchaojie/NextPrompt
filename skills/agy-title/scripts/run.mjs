#!/usr/bin/env node
/**
 * agy-title Skill 统一入口脚本：自动定位插件根目录的 src/cli.mjs，并将参数固定转发至 title 子命令组。
 */
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..', '..', '..');
const CLI_ENTRY = path.join(PLUGIN_ROOT, 'src', 'cli.mjs');

/**
 * 加载根目录统一 CLI 并执行 title 子命令组。
 * @returns {Promise<number>} 进程退出码
 */
async function main() {
  const { runCli } = await import(CLI_ENTRY);
  const rawArgs = process.argv.slice(2);
  const forwarded = rawArgs[0] === 'title' ? rawArgs : ['title', ...rawArgs];
  return runCli(forwarded);
}

main()
  .then(
    /**
     * 设置进程退出码。
     * @param {number} code 退出码
     */
    (code) => {
      process.exitCode = code;
    },
  )
  .catch(
    /**
     * 兜底输出异常并返回非零退出码。
     * @param {Error} err 未捕获异常
     */
    (err) => {
      process.stderr.write(`${err instanceof Error ? err.message : String(err)}\n`);
      process.exitCode = 1;
    },
  );
