# Next Prompt

[English](./README.md) | **简体中文** | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | [한국어](./README.ko.md) | [Español](./README.es.md) | [Français](./README.fr.md) | [Deutsch](./README.de.md)

Antigravity 桌面端、IDE 与 `agy` CLI 的统一对话辅助插件（插件 ID：`next-prompt`，`v0.6.3`），已完整整合原 `agy-title` 的后台自动命名引擎、用量账本与 `agy-title` Skill。每轮对话结束后，通过 `Stop` Hook 按主从开关自动路由**合并模式（提示词 + 标题）/ 纯提示词模式 / 纯标题模式**，并提供右侧辅助栏 MCP App 面板、macOS 原生双独立悬浮窗（`NextPrompt.app`）与纯终端 `tmux` 伴生 TUI。

## 核心特性

### 1. 按需预热与三态调度

支持 `PreInvocation` 的宿主在每轮首次模型调用前启动一个无工具的 agy 进程，不向它发送用户消息。只有 `Stop` 触发预测。首次模型调用事件缺失、会话尚未落盘或等待超过 45 秒时，停止事件会再次请求预热，已有进程可以直接使用。每次预测独占一个进程，完成即释放。不再为下一轮自动启动 agy 或附属 MCP，空槽守护进程通常在 8～10 秒后退出。未消费的槽位从就绪或最近一次续期起最多待命 45 秒。

收到 `Stop` 后，若摘要库已确认是顶层会话，后台会检查转录末尾最多 32 KiB。最近 5 秒内写入、晚于上次建议更新的完整 `DONE` 回复，在文件稳定 80 毫秒后即可开始预测。摘要缺失、仍在写入、末行过长或带有工具调用时，仍按原来的 800 毫秒窗口等待。纯标题模式保持原有时序。

macOS 上，预热和冷启动的独立推理进程通过系统沙盒跳过 `~/.gemini/config/plugins/<插件名>/mcp_config.json`，避免为纯文本预测启动插件附带的 MCP。该规则不改变宿主、全局 MCP、Hook、登录目录或 agy 自带的 `--sandbox`。系统不支持附加沙盒时自动沿用普通启动。仅对推理子进程将 Go 内存软目标设为 `112MiB`，保留更小的 `GOMEMLIMIT` 和显式 `off`。实际物理内存可高于该值。预热进程退出后才启动临时会话清理，返回建议无需等待清理。需要恢复原策略时，在宿主环境设置 `AGY_NEXT_PROMPT_DISABLE_LEAN_AGY=1` 并等已有预热进程退出。

- **主从开关正交解耦**：提示词预测（`enabled`，始终覆盖桌面端、IDE 与 CLI）与会话自动命名（`titleEnabled` + `titleEnableCli`）独立控制。默认配置下，桌面端、IDE 与 CLI 均走**单次合并调用**（`prompts/combined.md` + `gemini-helium-low`）；随时暂停提示词后，自动命名无缝降级为**纯标题模式**（`prompts/naming.md` + `gemini-helium-low`，不写建议缓存也不拉起悬浮窗）持续工作。
- **完整标题保护引擎**：完整内置 8 类 emoji 格式校验、外部改名自动加锁、纯确认/纯问候零模型跳过、旧格式标题迁移、三源重名避让与二次重试（`combined` 模式下优先将建议落盘为 `ready` 解除等待后再重试）、跨端 RPC 门控、SQLite 可用性 `fail-closed`、双通道写回，以及 Hook / Worker 双层子代理会话自动过滤。
- **易失态与持久态物理分仓**：建议数据保存在 `threads/` 与 `index.json`（支持悬浮窗一键清空），手动标题锁定与指纹基线独立保存在 `title_states/`，一键清空建议缓存绝不会误解除标题锁定。
- **统一用量账本与老数据平滑迁移**：所有独立轻量模型调用均按 UTC 日期记录至 `usage/YYYY-MM-DD.jsonl`（不存对话正文）；老双插件用户升级后首次运行自动幂等继承旧 `agy-next-prompt` / `agy-title` 的锁定状态、用量与配置（不删除旧目录）。

### 2. 右侧辅助栏面板（MCP App）
在 Antigravity 右侧辅助栏打开 **Next Prompt**（工具 `open_next_prompt`）：
- **一键发送**：调用官方 `app.sendMessage()` 直接发送到当前对话。
- **微调发送**：展开文本框微调后 `Cmd/Ctrl + Enter` 发送（面板内按 `Tab` 可快速微调首选建议）。
- **一键复制**：复制到剪贴板，便于粘贴回主输入框修改。
- **会话切换与配置抽屉**：默认展开配置项，可随时开关自动预测、合并维护会话标题、悬浮窗磨砂玻璃、CLI 会话支持，以及配置界面语言、模型、额度刷新间隔、全局快捷键与建议条数（1～3 条）。

#### macOS 离线包的 MCP 进程

使用支持 `process.execve` 的 Node 时，同一用户、插件构建、Node 路径及数据目录下的连接共享一个 Node 后台。活动监视器中每条连接仍有一个轻量的 `mcp-relay`，负责标准输入输出。它们通过用户私有目录内的 Unix 套接字通信，不监听网络端口。每条连接独立处理握手、请求编号和会话环境。

最后一条连接关闭约 5 秒后，后台自动退出。后台意外退出时，宿主需要重新连接，已经发出的工具调用不会自动重放。共享模式每条连接最多允许 32 个未完成请求，超过上限或重复使用尚未完成的请求编号会关闭该连接。

升级后在宿主空闲时重新加载插件，已建立的旧连接才会切换到新版。需要排查兼容性时，可在宿主环境设置 `AGY_NEXT_PROMPT_DISABLE_SHARED=1` 并重新加载。其他平台、缺少转发器或不支持进程替换时，继续使用独立 Node 进程。

### 3. macOS 原生双独立悬浮窗（`NextPrompt.app`）
采用与 Antigravity 侧栏 Overview 一致的扁平靛灰玻璃风格、无焦点抢占面板（`NonActivatingPanel`），由两个独立记忆坐标的面板组成：
- **独立常驻无边框像素桌宠**：内置火蟹、小紫猫、小白龙、小蓝鲸 4 种像素萌宠与多套动态姿态，支持右键菜单切换物种、预览姿态与退出悬浮窗；状态变化时在头顶弹出 3 秒状态气泡；点击可展开/隐藏建议小窗口，拖拽可吸附悬浮窗边缘或独立保存位置。
- **独立建议小窗口**：
  - **顶部工具栏**：最左侧放置状态同步小 LOGO，紧跟后退/前进按钮、常驻历史页码（如 `1/4`）与清空按钮；右侧提供辅助功能授权提醒（未授权时出现）、暂停/恢复自动预测、重新生成、精简模式、主题切换、横竖向布局切换、全局置顶图钉、位置锁定、内置设置页、隐藏与关闭按钮。
  - **历史会话标题区**：位于顶部分隔线下方，按 `APP / CLI / IDE` 分类展示会话标题与时间（如 `刚刚`、`2分钟前`、`21:47`）；预测中保持原标题并高亮为橙色加粗，预测失败时在标题右侧提供重试刷新与删除按钮，并自动过滤子代理会话。
  - **快捷交互**：点击建议文本一键填充到当前输入框；超长被截断的提示词鼠标悬停时弹出完整内容气泡；右侧发送按钮一键填充并发送（`Cmd+V` + `Return`），复制图标按钮复制文本；**发送**后平滑下沉淡出自动收起小窗口，**复制**与**仅填入**继续保持悬浮窗展开；新一轮建议生成完成时自动上浮展开并切回最新会话。
  - **内置设置页**：支持配置界面语言、建议条数、预测模型、额度刷新周期、同步聚焦 APP 会话、实时磨砂玻璃与透明度、界面缩放（80%～120%）、Antigravity 插件安装状态、清空历史数据及自定义全局快捷键，页面底部展示当前软件版本号。
  - **独立分发与一键离线安装**：构建时自动将零 `node_modules` 依赖的 `plugin-bundle`（含单文件打包的 `dist/mcp-server.mjs`）打入 `NextPrompt.app/Contents/Resources/`。仅安装 `NextPrompt.app` 而未安装插件时，悬浮窗与设置页会自动提示并支持一键安装到 `~/.gemini/config/plugins/next-prompt`（同时自动探测本机稳定 `node` 绝对路径写入 `mcp_config.json`）。

#### 全局快捷键（macOS 悬浮窗）

悬浮窗通过 Quartz `CGEvent.tapCreate` 区分左右 Command 设备级修饰键。以下为默认快捷键（全部支持在悬浮窗设置页中自定义录制修改），默认统一仅拦截**右侧 `Command`**，左侧高频系统快捷键（`左 Cmd + 1 / 2 / 3 / A / C / I / R / H` 等）全部原样放行：

| 快捷键 | 适用 Command | 动作 | 未拦截侧行为 |
| :--- | :--- | :--- | :--- |
| `右 Cmd + 1 / 2 / 3` | 仅右 `Command` | 填入当前列表第 `1 / 2 / 3` 条（不自动发送，保持悬浮窗展开） | 左 `Cmd + 1 / 2 / 3` 保持原样 |
| `右 Cmd + A / C / I` | 仅右 `Command` | 切换至 `APP / CLI / IDE` 标签（折叠时自动展开） | 左 `Cmd + A / C / I` 保持原样 |
| `右 Cmd + ← / →` | 仅右 `Command` | 翻看当前分类更早 / 更新的历史记录 | 左 `Cmd + ← / →` 保持行首/行尾 |
| `右 Cmd + Delete (⌫)` | 仅右 `Command` | 弹出清空当前分类历史确认气泡（需再次确认） | 左 `Cmd + ⌫` 保持删整行 |
| `右 Cmd + P` | 仅右 `Command` | 暂停 / 恢复后台自动预测 | 左 `Cmd + P` 保持打印/命令面板 |
| `右 Cmd + R` | 仅右 `Command` | 重新生成当前会话建议 | 左 `Cmd + R` 保持刷新 |
| `右 Cmd + M` | 仅右 `Command` | 切换精简模式（仅 1 条 / 展开 3 条） | 左 `Cmd + M` 保持最小化 |
| `右 Cmd + L` | 仅右 `Command` | 切换横/竖向布局（横向时左侧竖向 Tab + 底部单行额度） | 左 `Cmd + L` 保持聚焦地址栏 |
| `右 Cmd + D` | 仅右 `Command` | 循环切换外观模式（跟随系统 / 明亮 / 暗黑） | 左 `Cmd + D` 保持书签/多光标 |
| `右 Cmd + T` | 仅右 `Command` | 切换全局置顶图钉（跨桌面常驻 / 跟随 Antigravity） | 左 `Cmd + T` 保持新建标签 |
| `右 Cmd + H` | 仅右 `Command` | 折叠 / 展开悬浮窗 | 左 `Cmd + H` 保持隐藏应用 |

> 注：`×`（关闭悬浮窗进程）为避免误触退出，刻意不绑定全局快捷键。

> 说明：
> - 全局按键监听依赖「辅助功能」权限（部分 macOS 版本下主动 `.keyDown` Tap 还可能需同时开启「输入监控」权限）；辅助功能授权完成后无需重启悬浮窗即可生效，若额外授予「输入监控」权限则需重启一次悬浮窗。
> - 触发填入时会自动等待物理 `Command` 松开（最长 `250ms`），避免干扰后续 `Cmd+A / Cmd+V`；长按自动重复事件会被吞掉以防连发。

### 4. 多语言国际化（8 种语言）
- macOS 悬浮窗、右侧辅助栏 MCP App 面板、CLI 与 `tmux` 伴生 TUI 全面支持 **English (`en`)、简体中文 (`zh-CN`)、繁體中文 (`zh-TW`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`)、Deutsch (`de`)** 8 种界面语言。
- 默认 `language: "auto"`，自动检测系统/终端语言（未匹配时回退英文），并支持在右侧设置抽屉、macOS 悬浮窗设置页、CLI（`config --language <语言码>`）或 `tmux` TUI 内按 `L` 键即时热切换，无需重启。

## 依赖与安装

依赖：
- **Node.js `>= 22.13.0`**（免标志支持内置 `node:sqlite`，用于子代理过滤、同项目重名查询、IDE 会话识别与超时临时会话清理）
- **平台范围**：macOS / POSIX Shell 环境（原生悬浮窗支持 macOS 12.0+ Apple Silicon 与 Intel）
- 已登录的 `agy` CLI 与 Antigravity 桌面端
- 从源码构建 macOS 原生悬浮窗需要 Xcode Command Line Tools（`/usr/bin/swiftc` 与 `/usr/bin/codesign`）

### 方式 A：直接下载 GitHub Release 离线包（推荐）

前往 [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases) 下载对应平台发行包：

- **macOS（Apple Silicon & Intel 通用版）**：
  1. 下载 `NextPrompt-v0.6.3-macos-universal.dmg`（或 `.zip`），打开后将 `NextPrompt.app` 拖入 `/Applications`。
  2. 开源发行版暂未经过 Apple 公证，首次打开如提示“无法验证开发者”或“已损坏”，可先移除下载隔离属性再启动：
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. 启动后点击界面上的 **「一键安装」**，自动将内置零 `node_modules` 插件包部署到 `~/.gemini/config/plugins/next-prompt`，重启或重载 Antigravity 即可生效。

- **Linux / Debian（`tmux`）或手动离线部署**：
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.6.3.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### 方式 B：从源码构建安装

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # 仅 macOS 需要，默认安装到 /Applications/NextPrompt.app 并内置离线插件包
```

安装到 Antigravity 全局插件目录（任选其一）：

```bash
# 方式 1：命令行安装
agy plugin install .
# 方式 2：直接复制完整目录（含已构建的 dist/ 与 node_modules/）
cp -R . ~/.gemini/config/plugins/next-prompt
# 方式 3（macOS 推荐）：直接打开 /Applications/NextPrompt.app，按界面提示点击「一键安装」即可离线部署（零 node_modules 依赖）
```

### Node 路径提示（`fnm` / `nvm` 用户）

GUI 启动的 Antigravity 宿主环境可能不包含由 shell 初始化注入的 `fnm` / `nvm` 路径。若启用插件后 MCP Server 启动失败，请将已安装目录内 `mcp_config.json` 的 `"command": "node"` 替换为本机稳定的 `node` 绝对路径（例如 `~/.local/share/fnm/aliases/default/bin/node`），注意不要填临时 multishell 路径。通过 macOS 一键安装会自动完成该配置。

### macOS 辅助功能权限（一键填充 / 自动发送）

悬浮窗的一键填充与自动发送依赖 macOS 辅助功能权限：
1. 未授权时自动降级为复制到剪贴板，并在顶栏出现橙色盾牌图标与「去授权」入口。
2. 在「系统设置 → 隐私与安全性 → 辅助功能」（以及按需「输入监控」）中添加并勾选 `/Applications/NextPrompt.app`。
3. 构建脚本会自动优先使用本机固定代码签名证书 `"NextPrompt Local Code Signing"`（也可通过 `OVERLAY_CODESIGN_IDENTITY` 指定），使重新编译后权限持续有效；未配置证书时回退 ad-hoc 签名，重编译后需在辅助功能中删旧重加一次。

## 常用 CLI 命令

统一入口为 `src/cli.mjs`（同时 `src/hook.mjs` 保留对全部原有子命令的向后兼容透传，既有 `~/.tmux.conf` 热键无需修改）：

```bash
node ./src/cli.mjs doctor               # 检查环境（含 sqliteOk、旧插件残留）、模型、配置、tmux 与悬浮窗状态
node ./src/cli.mjs status               # 查看最近会话、预测与已跟踪标题状态
node ./src/cli.mjs suggest <会话ID> --force   # 强制重新生成指定会话建议
node ./src/cli.mjs config --overlay false  # 纯终端 Linux/Debian 关闭桌面悬浮窗
node ./src/cli.mjs config --language zh-CN  # 设置界面语言（auto|zh-CN|zh-TW|en|ja|ko|es|fr|de）
node ./src/cli.mjs tui                  # 启动纯终端伴生 TUI（常驻分屏模式）
node ./src/cli.mjs tui --popup --pane %3 # 以浮窗模式启动并绑定目标 tmux pane
node ./src/cli.mjs inject 1 --pane %3   # 将第 1 条建议安全填入目标 tmux pane（加 --send 同时发送）
node ./src/cli.mjs overlay start        # 启动 macOS 原生悬浮窗
node ./src/cli.mjs overlay stop         # 停止 macOS 原生悬浮窗
node ./src/cli.mjs overlay status       # 查看悬浮窗运行状态

# 会话自动命名管理（同时可通过内置 skills/agy-title 自然语言触发）
node ./src/cli.mjs title status         # 查看命名配置、已跟踪数与最近 5 条审计日志
node ./src/cli.mjs title usage          # 按总计、模型与用途汇总近 30 天独立模型用量
node ./src/cli.mjs title rename         # 预览当前会话新标题（加 --apply 写回）
node ./src/cli.mjs title lock           # 固定当前会话标题（unlock 解锁）
node ./src/cli.mjs title pause          # 暂停全端自动命名（resume 恢复，保留 CLI 偏好）
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian 纯终端 `tmux` 伴生 TUI 用法

在无桌面环境的 Debian / Linux 服务器上，可配合 `tmux` 启用伴生 TUI（零额外编译依赖，SSH 远程同样适用）：

1. 开启 CLI 自动预测并关闭 macOS 悬浮窗：
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. 按需选择以下任意方式使用：
   - **底部常驻分屏**：
     ```bash
     tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
     ```
   - **零占屏热键弹窗（`tmux >= 3.2`）与免切焦点填入**（写入 `~/.tmux.conf` 后重载）：
     ```tmux
     bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
     bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
     bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
     bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
     ```
   - **切换界面语言**：在 TUI 内按 `L` 键可循环切换支持的界面语言。
   - **安全保护与降级**：注入前会校验目标 pane 存活且前台进程为 `agy`（可通过 `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` 扩展白名单，或传 `--force-pane` 跳过进程校验）；若已退出到 Shell 或不在 `tmux` 中，会自动降级为 OSC 52（穿透 SSH 写入本地剪贴板）或 `wl-copy`/`xclip` 复制。

## 目录结构

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 开源协议
├── README.md               # 默认英文文档
├── README.zh-CN.md         # 简体中文文档
├── README.zh-TW.md         # 繁体中文文档
├── README.ja.md            # 日文文档
├── README.ko.md            # 韩文文档
├── README.es.md            # 西班牙文文档
├── README.fr.md            # 法文文档
├── README.de.md            # 德文文档
├── plugin.json             # 插件清单
├── hooks.json              # Stop 生命周期钩子配置
├── mcp_config.json         # MCP Server 配置（服务名 next-prompt_next_prompt）
├── package.json            # 依赖与构建/测试脚本
├── assets/logo.png         # 插件图标
├── locales/                # 8 种语言统一单源 JSON 词典（zh-CN/zh-TW/en/ja/ko/es/fr/de）
├── prompts/
│   ├── combined.md         # 标题 + 下一步提示词单次合并提示词规则
│   ├── suggest.md          # 纯提示词预测规则（关闭自动命名时使用）
│   └── naming.md           # 纯标题模式命名规则（停用提示词或 CLI 默认命名时使用）
├── skills/
│   └── agy-title/          # 内置会话自动命名管理 Skill（调用 src/cli.mjs title）
├── src/
│   ├── config.mjs          # 统一扁平配置、定向同步与模型白名单
│   ├── i18n.mjs            # 系统语言检测、回退与翻译引擎
│   ├── migration.mjs       # 生产目录安全懒迁移与旧 agy-title 精确退让检测
│   ├── usage-ledger.mjs    # 统一轻量模型调用用量账本
│   ├── hook.mjs            # Stop Hook、三态路由、后台 worker 与旧子命令透传
│   ├── cli.mjs             # 统一 CLI 入口（含 title 管理子命令组）
│   ├── predictor.mjs       # 沙箱隔离 agy CLI 调用（支持三模式与独立回退）
│   ├── title-sync.mjs      # 完整标题引擎、物理分仓（title_states/）与双通道写回
│   ├── storage.mjs         # 会话索引（最多 20 条）、文件锁与状态落盘
│   ├── transcript.mjs      # transcript.jsonl 解析、去重指纹与防递归过滤
│   ├── overlay.mjs         # macOS 悬浮窗进程生命周期管理
│   ├── tmux.mjs            # Linux/Debian tmux 安全注入与剪贴板降级
│   ├── tui.mjs             # 纯终端伴生 TUI（常驻分屏 / popup 浮窗）
│   └── mcp-server.mjs      # MCP stdio 服务与 ui:// 资源托管
├── ui/
│   ├── build.mjs           # esbuild 单文件打包脚本 -> dist/panel.html
│   └── src/                # 右侧辅助栏 MCP App 前端源码（HTML/CSS/TS，含 i18n）
├── overlay/
│   ├── build.mjs           # Swift 多文件编译、离线 plugin-bundle 打包与代码签名脚本 -> NextPrompt.app
│   ├── assets/             # 四萌宠同框应用图标（AppIcon.icns）与模板 Logo 资源
│   └── src/                # macOS 原生双独立悬浮窗源码（main.swift + Core/ 含 I18n 与 PluginInstaller + Views/ + Controller/）
└── tests/
    ├── backend.test.mjs        # 后端主流程、悬浮窗同步与 MCP stdio 协议测试
    ├── i18n.test.mjs           # 8 语言键齐性、静态引用扫描、回退与 UI/TUI 国际化测试
    ├── title-engine.test.mjs   # 标题引擎、三态门控、懒迁移与子代理拦截测试
    ├── tui-tmux.test.mjs       # 纯终端伴生 TUI 与 tmux 安全注入测试
    └── usage-ledger.test.mjs   # 轻量模型用量账本记录与聚合测试
```

## 开发与测试

```bash
npm run build:ui
npm run build:overlay
npm test
```

单测默认注入 `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1`，不会在测试过程中拉起真实桌面悬浮窗。运行时配置与缓存数据位于 `~/.gemini/antigravity/plugin_data/next-prompt/`。

## 开源协议与致谢

- 本项目基于 [GNU General Public License v3.0](./LICENSE)（GPL-3.0）开源。
- macOS 悬浮窗四宠像素骨架与动作数据源自 [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism)（GPL-3.0），在此致谢。
