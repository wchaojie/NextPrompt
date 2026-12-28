import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { build, transform } from "esbuild";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const projectRoot = path.resolve(__dirname, "..");

const HTML_TEMPLATE_PATH = path.join(__dirname, "src", "index.html");
const CSS_PATH = path.join(__dirname, "src", "styles.css");
const ENTRY_TS_PATH = path.join(__dirname, "src", "app.ts");
const LOCALES_DIR = path.join(projectRoot, "locales");
const OUTPUT_DIR = path.join(projectRoot, "dist");
const OUTPUT_HTML_PATH = path.join(OUTPUT_DIR, "panel.html");
const MAX_BUNDLE_BYTES = 1024 * 1024;

/**
 * 读取插件 package.json 中的版本号，供前端构建期注入。
 *
 * @returns {string} 语义化版本号（如 0.2.0）
 */
function readProjectVersion() {
  const pkgPath = path.join(projectRoot, "package.json");
  const pkg = JSON.parse(readFileSync(pkgPath, "utf8"));
  const version = String(pkg?.version || "").trim();
  if (!version) {
    throw new Error(`package.json 缺少有效的 version 字段: ${pkgPath}`);
  }
  return version;
}

/**
 * 读取 locales/*.json 并仅裁剪提取前端所需的 common 与 ui 命名空间，控制单文件 HTML 体积。
 *
 * @returns {Record<string, { common: Record<string, string>, ui: Record<string, string> }>} 前端词条包映射
 */
function loadTrimmedUiLocales() {
  const result = {};
  const files = readdirSync(LOCALES_DIR)
    .filter(
      /**
       * 仅匹配 JSON 词条文件。
       * @param {string} name 文件名
       * @returns {boolean} 是否为 JSON 文件
       */
      (name) => name.endsWith(".json"),
    )
    .sort();
  for (const file of files) {
    const locale = file.slice(0, -".json".length);
    const parsed = JSON.parse(readFileSync(path.join(LOCALES_DIR, file), "utf8"));
    result[locale] = {
      common: parsed?.common && typeof parsed.common === "object" ? parsed.common : {},
      ui: parsed?.ui && typeof parsed.ui === "object" ? parsed.ui : {},
    };
  }
  return result;
}

/**
 * 安全转义内联脚本中的结束标签，防止脚本文本中意外出现 `</script>` 截断 HTML 文档。
 *
 * @param {string} code 打包后的 JavaScript 代码
 * @returns {string} 转义后的安全脚本内容
 */
function escapeInlineScript(code) {
  return code.replace(/<\/(script)/gi, "<\\/$1");
}

/**
 * 安全转义内联样式中的结束标签，防止样式文本截断 `<style>` 标签。
 *
 * @param {string} css 样式表内容
 * @returns {string} 转义后的安全样式内容
 */
function escapeInlineStyle(css) {
  return css.replace(/<\/(style)/gi, "<\\/$1");
}

/**
 * 安全替换 HTML 模板占位符，使用函数返回值避免 `$&` / `$$` 等正则替换特殊字符被误解析。
 *
 * @param {string} template HTML 模板原文
 * @param {string} placeholder 占位符文本
 * @param {string} content 要内联注入的内容
 * @returns {string} 替换后的 HTML 字符串
 */
function replacePlaceholder(template, placeholder, content) {
  if (!template.includes(placeholder)) {
    throw new Error(`HTML 模板缺少占位符: ${placeholder}`);
  }
  return template.replace(placeholder, () => content);
}

/**
 * 使用 esbuild 将前端 TypeScript 入口打包为单个浏览器 IIFE 脚本，并与样式内联产出 `dist/panel.html`。
 *
 * @returns {Promise<void>} 构建完成后的 Promise
 */
async function buildPanelHtml() {
  const htmlTemplate = readFileSync(HTML_TEMPLATE_PATH, "utf8");
  const cssContent = readFileSync(CSS_PATH, "utf8");
  const uiLocales = loadTrimmedUiLocales();
  const appVersion = readProjectVersion();

  const [jsResult, cssResult] = await Promise.all([
    build({
      entryPoints: [ENTRY_TS_PATH],
      bundle: true,
      format: "iife",
      platform: "browser",
      target: ["es2022", "chrome110"],
      minify: true,
      charset: "utf8",
      sourcemap: false,
      write: false,
      legalComments: "none",
      define: {
        "process.env.NODE_ENV": '"production"',
        __UI_LOCALES__: JSON.stringify(uiLocales),
        __APP_VERSION__: JSON.stringify(appVersion),
      },
    }),
    transform(cssContent, {
      loader: "css",
      minify: true,
      legalComments: "none",
    }),
  ]);

  const bundledFile = jsResult.outputFiles?.[0];
  if (!bundledFile) {
    throw new Error("esbuild 未产生任何输出文件");
  }

  const safeCss = escapeInlineStyle(cssResult.code.trim());
  const safeJs = escapeInlineScript(bundledFile.text);

  let finalHtml = replacePlaceholder(htmlTemplate, "/*__INLINE_CSS__*/", safeCss);
  finalHtml = replacePlaceholder(finalHtml, "/*__INLINE_JS__*/", safeJs);

  mkdirSync(OUTPUT_DIR, { recursive: true });
  writeFileSync(OUTPUT_HTML_PATH, finalHtml, "utf8");

  const byteLength = Buffer.byteLength(finalHtml, "utf8");
  if (byteLength >= MAX_BUNDLE_BYTES) {
    throw new Error(
      `构建产物 dist/panel.html 体积 (${byteLength} bytes) 达到或超过 1 MiB 限制`,
    );
  }

  const kb = (byteLength / 1024).toFixed(1);
  console.log(`[build:ui] 已生成 ${OUTPUT_HTML_PATH} (${kb} KiB / ${byteLength} bytes)`);
}

buildPanelHtml().catch(
  /**
   * 捕获构建失败并输出错误信息，以非零退出码终止进程。
   *
   * @param {unknown} error 构建异常对象
   * @returns {void}
   */
  (error) => {
    console.error("[build:ui] 构建失败:", error);
    process.exitCode = 1;
  },
);
