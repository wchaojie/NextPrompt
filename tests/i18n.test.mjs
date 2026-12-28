/**
 * 国际化（i18n）自动化测试套件：
 * 1) 校验 8 语种词条 JSON 的命名空间、键名完整性、非空性与 {placeholder} 占位符一致；
 * 2) 静态扫描 src/、ui/src/、overlay/src/ 中所有引用的词条键，防止拼写错误或漏建词条；
 * 3) 校验系统语言自动探测、脚本/地区归一、列表遍历与 en 兜底回退；
 * 4) 校验 config.mjs、cli.mjs、tui.mjs、mcp-server.mjs 与 dist/panel.html 的多语言闭环。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { PassThrough } from 'node:stream';
import {
  ALLOWED_LANGUAGES,
  FALLBACK_LOCALE,
  LOCALES_DIR,
  LOCALE_NATIVE_NAMES,
  SUPPORTED_LOCALES,
  detectSystemLocale,
  loadLocaleCatalog,
  normalizeLanguageSetting,
  normalizeLocaleTag,
  resetI18nCacheForTests,
  resolveLocale,
  t,
  translateSkipReason,
} from '../src/i18n.mjs';
import {
  buildSettingsPayload,
  loadConfig,
  saveConfigPatch,
  validateConfig,
} from '../src/config.mjs';
import { runCli } from '../src/cli.mjs';
import { displayWidth, parseTuiKey, renderTuiFrame } from '../src/tui.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');

/**
 * 提取词条模板中的全部 `{name}` 占位符名称并排序返回。
 * @param {string} text 词条模板文本
 * @returns {string[]} 去重排序后的占位符列表
 */
function extractPlaceholders(text) {
  const found = new Set();
  for (const match of String(text || '').matchAll(/\{([a-zA-Z0-9_]+)\}/g)) {
    found.add(match[1]);
  }
  return Array.from(found).sort();
}

/**
 * 递归枚举目录下匹配扩展名的全部源码文件。
 * @param {string} rootDir 起始目录
 * @param {string[]} exts 允许扩展名列表
 * @returns {string[]} 绝对文件路径列表
 */
function walkFiles(rootDir, exts) {
  const out = [];
  if (!fs.existsSync(rootDir)) {
    return out;
  }
  for (const entry of fs.readdirSync(rootDir, { withFileTypes: true })) {
    const full = path.join(rootDir, entry.name);
    if (entry.isDirectory()) {
      out.push(...walkFiles(full, exts));
    } else if (entry.isFile() && exts.some((ext) => entry.name.endsWith(ext))) {
      out.push(full);
    }
  }
  return out;
}

/**
 * 创建隔离临时目录并在测试结束自动清理。
 * @param {import('node:test').TestContext} ctx 测试上下文
 * @returns {string} 临时目录路径
 */
function makeTempDir(ctx) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'next-prompt-i18n-'));
  ctx.after(
    /**
     * 清理当前用例创建的临时目录。
     */
    () => {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  );
  return dir;
}

test('8 语种词条 JSON 命名空间、键名完整性、非空性与占位符完全对齐', () => {
  resetI18nCacheForTests();
  const baseLocale = 'zh-CN';
  const baseCatalog = loadLocaleCatalog(baseLocale, LOCALES_DIR);
  const namespaces = Object.keys(baseCatalog).sort();
  assert.deepEqual(namespaces, ['backend', 'cli', 'common', 'overlay', 'ui']);

  for (const locale of SUPPORTED_LOCALES) {
    assert.ok(LOCALE_NATIVE_NAMES[locale], `缺少母语原生名：${locale}`);
    const catalog = loadLocaleCatalog(locale, LOCALES_DIR);
    assert.deepEqual(
      Object.keys(catalog).sort(),
      namespaces,
      `${locale}.json 命名空间集合与 ${baseLocale}.json 不一致`,
    );

    for (const ns of namespaces) {
      const baseKeys = Object.keys(baseCatalog[ns]).sort();
      const targetKeys = Object.keys(catalog[ns]).sort();
      assert.deepEqual(
        targetKeys,
        baseKeys,
        `${locale}.json 的 ${ns} 命名空间键集合与 ${baseLocale}.json 不一致`,
      );

      for (const key of baseKeys) {
        const val = catalog[ns][key];
        assert.equal(typeof val, 'string', `${locale}:${ns}.${key} 必须是字符串`);
        assert.ok(val.trim().length > 0, `${locale}:${ns}.${key} 不能为空字符串`);

        const basePh = extractPlaceholders(baseCatalog[ns][key]);
        const targetPh = extractPlaceholders(val);
        assert.deepEqual(
          targetPh,
          basePh,
          `${locale}:${ns}.${key} 占位符与 ${baseLocale} 不一致（期望 ${basePh.join(',')}，实际 ${targetPh.join(',')}）`,
        );
      }
    }
  }
});

test('静态扫描 src/、ui/src/、overlay/src/ 引用的全部词条键均存在于词条库中', () => {
  const baseCatalog = loadLocaleCatalog('zh-CN', LOCALES_DIR);
  const allValidKeys = new Set();
  for (const [ns, section] of Object.entries(baseCatalog)) {
    for (const subKey of Object.keys(section)) {
      allValidKeys.add(`${ns}.${subKey}`);
    }
  }

  const files = [
    ...walkFiles(path.join(PLUGIN_ROOT, 'src'), ['.mjs']),
    ...walkFiles(path.join(PLUGIN_ROOT, 'ui', 'src'), ['.ts', '.html']),
    ...walkFiles(path.join(PLUGIN_ROOT, 'overlay', 'src'), ['.swift']),
  ];

  const referenced = new Set();
  const patterns = [
    /\b(?:t|tr)\(\s*['"`]((?:common|ui|overlay|backend|cli)\.[a-zA-Z0-9_.-]+)['"`]/g,
    /\bL\(\s*"((?:common|ui|overlay|backend|cli)\.[a-zA-Z0-9_.-]+)"/g,
    /data-i18n(?:-[a-z-]+)?="((?:common|ui|overlay|backend|cli)\.[a-zA-Z0-9_.-]+)"/g,
    /labelKey:\s*"((?:common|ui|overlay|backend|cli)\.[a-zA-Z0-9_.-]+)"/g,
  ];

  for (const file of files) {
    const content = fs.readFileSync(file, 'utf8');
    for (const pattern of patterns) {
      for (const m of content.matchAll(pattern)) {
        referenced.add(m[1]);
      }
    }
  }

  assert.ok(referenced.size >= 150, `扫描到的词条键数量过少（${referenced.size}）`);
  const missing = Array.from(referenced).filter(
    /**
     * 过滤掉缺失于词条表的键。
     * @param {string} key 词条键名
     * @returns {boolean} 缺失返回 true
     */
    (key) => !allValidKeys.has(key),
  );
  assert.deepEqual(missing, [], `存在未定义的词条键：${missing.join(', ')}`);
});

test('系统语言归一、首选列表遍历匹配与 en 兜底回退', () => {
  // 简繁中文地区与脚本归一
  assert.equal(normalizeLocaleTag('zh-CN'), 'zh-CN');
  assert.equal(normalizeLocaleTag('zh_SG.UTF-8'), 'zh-CN');
  assert.equal(normalizeLocaleTag('zh-Hans-US'), 'zh-CN');
  assert.equal(normalizeLocaleTag('zh-TW'), 'zh-TW');
  assert.equal(normalizeLocaleTag('zh-HK'), 'zh-TW');
  assert.equal(normalizeLocaleTag('zh-MO'), 'zh-TW');
  assert.equal(normalizeLocaleTag('zh-Hant-HK'), 'zh-TW');

  // 其他 6 语种区域变体归一
  assert.equal(normalizeLocaleTag('en-GB'), 'en');
  assert.equal(normalizeLocaleTag('en_US.UTF-8'), 'en');
  assert.equal(normalizeLocaleTag('ja-JP'), 'ja');
  assert.equal(normalizeLocaleTag('ko-KR'), 'ko');
  assert.equal(normalizeLocaleTag('es-MX'), 'es');
  assert.equal(normalizeLocaleTag('fr-CA'), 'fr');
  assert.equal(normalizeLocaleTag('de-AT@euro'), 'de');

  // POSIX 与未覆盖语言返回 null
  assert.equal(normalizeLocaleTag('C'), null);
  assert.equal(normalizeLocaleTag('POSIX'), null);
  assert.equal(normalizeLocaleTag('ru-RU'), null);
  assert.equal(normalizeLocaleTag('ar-SA'), null);

  // 首选列表顺序遍历与兜底 en
  assert.equal(detectSystemLocale({ systemLocales: ['ru-RU', 'pt-BR', 'ja-JP'] }), 'ja');
  assert.equal(detectSystemLocale({ systemLocales: ['ru-RU', 'ar-SA'] }), FALLBACK_LOCALE);
  assert.equal(detectSystemLocale({ systemLocales: ['C', 'POSIX'] }), FALLBACK_LOCALE);

  // 环境变量优先与 AppleLanguages 回退
  assert.equal(
    detectSystemLocale({ env: { LANG: 'ko_KR.UTF-8' }, readAppleLanguages: () => ['fr-FR'] }),
    'ko',
  );
  assert.equal(
    detectSystemLocale({ env: {}, readAppleLanguages: () => ['ru-RU', 'de-DE'] }),
    'de',
  );
  assert.equal(
    detectSystemLocale({ env: { LANG: 'C.UTF-8' }, readAppleLanguages: () => ['zh-Hans-CN'] }),
    'zh-CN',
  );

  // resolveLocale 手动语言优先于系统语言
  assert.equal(resolveLocale('fr', { systemLocales: ['zh-CN'] }), 'fr');
  assert.equal(resolveLocale('auto', { systemLocales: ['es-ES'] }), 'es');
  assert.equal(normalizeLanguageSetting('zh-cn'), 'zh-CN');
  assert.equal(normalizeLanguageSetting('AUTO'), 'auto');
  assert.equal(normalizeLanguageSetting('ru'), null);

  // skipReason 本地化映射
  assert.equal(translateSkipReason('disabled', 'en'), 'Auto-predict is paused');
  assert.equal(translateSkipReason('disabled', 'zh-CN'), '自动预测已暂停');
  assert.equal(t('ui.btnSend', undefined, { locale: 'de' }), 'Senden');
});

test('config.mjs language 校验、持久化与 buildSettingsPayload 多语言契约', (ctx) => {
  const dataDir = makeTempDir(ctx);
  const initial = loadConfig(dataDir);
  assert.equal(initial.language, 'auto');

  const updated = saveConfigPatch(dataDir, { language: 'ja' });
  assert.equal(updated.language, 'ja');
  assert.equal(loadConfig(dataDir).language, 'ja');

  // 允许大小写宽容输入并自动规范化
  const normalized = validateConfig({ language: 'zh-tw' });
  assert.equal(normalized.language, 'zh-TW');

  // 拒绝不支持的语言代码
  assert.throws(
    /** 验证非法语言配置被拒绝 */
    () => validateConfig({ language: 'pt-BR' }),
  );

  // 验证 buildSettingsPayload 返回母语选项与本地化模型标签
  const payload = buildSettingsPayload(
    { ...initial, language: 'auto' },
    { env: { NEXT_PROMPT_LANG: 'en-US' } },
  );
  assert.equal(payload.language, 'auto');
  assert.equal(payload.resolvedLanguage, 'en');
  assert.equal(payload.availableLanguages.length, ALLOWED_LANGUAGES.length);
  assert.equal(payload.availableLanguages[0].id, 'auto');
  assert.ok(payload.availableLanguages[0].label.includes('English'));
  assert.equal(
    payload.availableLanguages.find((x) => x.id === 'zh-TW')?.label,
    '繁體中文',
  );
  assert.ok(payload.availableModels[0].label.includes('Rec.'));
});

test('CLI --language 持久化与 TUI 多语言渲染及 L 键识别', async (ctx) => {
  const dataDir = makeTempDir(ctx);
  let outText = '';
  const stdout = new PassThrough();
  stdout.on(
    'data',
    /**
     * 收集 CLI 标准输出。
     * @param {Buffer} chunk 输出片段
     */
    (chunk) => {
      outText += chunk.toString('utf8');
    },
  );
  const stderr = new PassThrough();

  const code = await runCli(['config', '--language', 'fr', '--data-dir', dataDir], {
    stdout,
    stderr,
    env: { ...process.env },
  });
  assert.equal(code, 0);
  const parsed = JSON.parse(outText);
  assert.equal(parsed.config.language, 'fr');
  assert.equal(loadConfig(dataDir).language, 'fr');

  // 验证 TUI L/l 按键解析
  assert.deepEqual(parseTuiKey('l'), { type: 'cycle_language' });
  assert.deepEqual(parseTuiKey('L'), { type: 'cycle_language' });

  // 验证 TUI 按配置语种渲染不同语言界面
  const enFrame = renderTuiFrame({
    snapshot: {
      config: { enabled: true, language: 'en', model: 'gemini-helium-low' },
      conversations: [],
      activeIndex: 0,
      activeThread: null,
      matchedBy: 'none',
      effectivePane: '',
    },
    selectedIndex: 0,
    columns: 100,
    rows: 10,
  });
  assert.ok(enFrame.includes('Copy mode'));
  assert.ok(enFrame.includes('L Lang'));

  const jaFrame = renderTuiFrame({
    snapshot: {
      config: { enabled: false, language: 'ja', model: 'gemini-helium-low' },
      conversations: [],
      activeIndex: 0,
      activeThread: null,
      matchedBy: 'none',
      effectivePane: '',
    },
    selectedIndex: 0,
    columns: 100,
    rows: 10,
  });
  assert.ok(jaFrame.includes('一時停止'));
  assert.ok(jaFrame.includes('L 言語'));

  // 校验 8 语种 TUI 底栏在常规与 popup 模式下均不超过 80 列，防止快捷键被截断
  for (const loc of SUPPORTED_LOCALES) {
    for (const enabled of [true, false]) {
      for (const popup of [false, true]) {
        const pause = t(enabled ? 'cli.tui.pauseHint' : 'cli.tui.resumeHint', undefined, { locale: loc });
        const exit = t(popup ? 'cli.tui.closeHint' : 'cli.tui.quitHint', undefined, { locale: loc });
        const lang = t('cli.tui.langHint', undefined, { locale: loc });
        const footer = t('cli.tui.footer', { pause, lang, exit }, { locale: loc });
        assert.ok(
          displayWidth(footer) <= 80,
          `[${loc}] TUI 底栏超出 80 列 (${displayWidth(footer)}): ${footer}`,
        );
      }
    }
  }
});

test('构建产物 dist/panel.html 体积安全且内联全部 8 语种与语言选择器', () => {
  const htmlPath = path.join(PLUGIN_ROOT, 'dist', 'panel.html');
  assert.ok(fs.existsSync(htmlPath), 'dist/panel.html 应当已构建生成');
  const html = fs.readFileSync(htmlPath, 'utf8');
  assert.ok(Buffer.byteLength(html, 'utf8') < 1024 * 1024, 'dist/panel.html 体积必须小于 1 MiB');
  assert.ok(html.includes('id="setting-language"'), 'dist/panel.html 必须包含语言下拉选择器');
  for (const locale of SUPPORTED_LOCALES) {
    assert.ok(html.includes(LOCALE_NATIVE_NAMES[locale]), `dist/panel.html 缺少语种原名：${locale}`);
  }
});
