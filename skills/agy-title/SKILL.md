---
name: agy-title
description: 管理 Antigravity 桌面端与 agy CLI 会话的后台自动命名：检查运行状态与 Hook、预览或应用会话标题、固定/解锁标题、暂停/恢复自动命名、开关 CLI 自动命名、查看模型用量与切换纯命名轻量模型。当用户要求管理 Antigravity 会话标题或配置自动命名时使用；不用于文章标题、视频标题或文件重命名，也不在普通对话结束时由主 Agent 主动调用。
license: MIT
compatibility: 支持 Antigravity 桌面端、IDE 与 agy CLI（macOS / POSIX 环境）；需要 Node.js 22.13+ 与已登录的 agy CLI。
metadata:
  version: "0.2.0"
---

# agy-title（已整合入 next-prompt）

管理 Antigravity 后台会话自动命名流程。自动命名由 `next-prompt`（Next Prompt）插件根目录的单一 `Stop` Hook 统一调度（开启提示词预测时走单次合并调用，仅开启命名或 CLI 默认场景走轻量纯命名模式）；主对话仅响应用户明确提出的检查、预览、固定、暂停、查看用量或切换模型请求。

## 定位入口

执行本 Skill 内的 `scripts/run.mjs`，它会自动定位插件根目录的 `src/cli.mjs` 并固定路由到 `title` 子命令组，不依赖固定安装目录名。下文 `<入口>` 表示该 `scripts/run.mjs` 的绝对路径。

默认会话 ID 自动读取环境变量 `$ANTIGRAVITY_CONVERSATION_ID`；需要操作其他会话时显式传入 UUID，不猜测 ID。

## 常用操作

- 检查运行环境（含 `node:sqlite` 可用性、旧插件残留、`agy` CLI 与当前会话读取）：
  `node <入口> doctor`
- 查看自动命名配置、已跟踪会话数与最近 5 条后台命名审计日志：
  `node <入口> status`
- 查看独立模型调用用量统计（含合并模式、纯提示词与纯命名多维汇总）：
  `node <入口> usage`
- 预览当前会话新标题（停在候选结果，不写入）：
  `node <入口> rename`
- 立即重命名当前会话并写回（仅在用户明确要求改名时使用）：
  `node <入口> rename --apply`
- 固定 / 解锁当前会话标题：
  `node <入口> lock`
  `node <入口> unlock`
- 暂停 / 恢复全端（含桌面端、IDE 与 CLI）自动命名（不影响下一步提示词预测，并保留 CLI 子开关偏好）：
  `node <入口> pause`
  `node <入口> resume`
- 单独开启 / 关闭 `agy` CLI 自动命名（默认开启，不影响桌面端）：
  `node <入口> configure --enable-cli`
  `node <入口> configure --no-enable-cli`
- 切换纯命名模式内置模型（默认 `gemini-4-hydrogen-low`，合并模式下仍复用提示词主模型 `model`）：
  `node <入口> configure --model gemini-4-carbon-low`
  `node <入口> configure --model gemini-4-hydrogen-low`

## 执行边界与返回状态

- `renamed`：新标题已写回并通过读回校验。`write_backend=conversation_service` 表示通过官方本地服务热更新（侧边栏即时刷新）；`write_backend=pbtxt_fallback` 表示降级写入 `annotations/<id>.pbtxt`。
- `kept` / `unchanged`：当前标题准确、无实质变化或命中纯确认/纯问候/同轮跳过，保持原样。
- `locked` / `manual_title`：标题受保护（手工改名后自动加锁，独立存放在 `title_states/` 不会被悬浮窗“清空全部数据”误删）。仅在用户明确要求恢复自动命名或覆盖手动标题时，才执行 `unlock` 后再试。
- `stale_result`：模型生成期间对话或标题已变化，自动丢弃旧结果。
- `ambiguous_title`：与同项目已有会话重名且重试后仍无法区分，保留原名。
- `sqlite_unavailable`：无本地 RPC 且当前 Node 运行时缺少免标志 `node:sqlite`，已 fail-closed 跳过改名；请升级至 Node.js >= 22.13.0。
- `deferred_to_legacy_agy_title`：检测到旧版独立 `agy-title` 插件仍处于启用态，已暂避防双跑互锁；请卸载旧版 `agy-title`。
