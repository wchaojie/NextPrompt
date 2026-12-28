# Changelog

All notable changes to `next-prompt` will be documented in this file.

## [v0.3.2] - 2026-12-28

### ✨ 新增功能

- **next-prompt**: 新增「加载中立即切 Tab」配置开关与 8 语种词条 (`5b6b81e`)

### 🐛 问题修复

- **overlay**: 修复同名 fork 会话在 AGY APP 中切换时浮窗不跟随的问题 (`7aa403c`)

## [v0.3.1] - 2026-12-28

### ✨ 新增功能

- **overlay**: 首次安装默认定位至屏幕右下角并开启桌宠顶部吸附 (`99b3c95`)
- **overlay**: Tab 红点移至文字前方并将顶栏 Logo 替换为 Google Antigravity 图标 (`c7658e3`)
- **overlay**: 多 Tab 跨端预测加载中暂不抢切，待成功或失败后再切换 (`a221b64`)
- **overlay**: 支持启动自动更新内置插件与设置页手动一键更新 (`831f6132`)

## [v0.3.0] - 2026-12-28

### ✨ 新增功能

- **overlay**: 支持三端开关、宿主归档删除同步与开发/正式版构建信息展示 (`79dcafd`)
- **ui**: 侧边栏设置面板接入三端客户端开关并同步快捷键配置 (`e95c0ff`)
- **next-prompt**: 支持三端平等开关、宿主归档删除同步并调整默认填充快捷键 (`2f16f65`)
- **i18n**: 补充三端客户端开关与版本构建信息悬停提示的 8 语种词条 (`6f4837e`)
- **overlay**: 底部 Gemini 与 Claude 配额栏支持整行悬停展示额度详情 (`1df04fd`)
- **overlay**: 建议卡片置灰时序号圆标切换为绿底白字对勾 (`a2c7252`)
- **overlay**: 调整置顶按钮顺位、缩小标签计数徽章并支持建议卡片操作后置灰 (`4096b4b`)
- **overlay**: 支持 IDE 多窗口精准聚焦并优化客户端标签计数徽章 (`139bc53`)
- **overlay**: 悬浮窗支持 8 语言国际化并修复多桌面下点击标题切换会话 (`7b47a30`)
- **ui**: 侧边栏面板支持 8 语言热切换并优化设置抽屉布局 (`9bd511a`)
- **i18n**: 新增 8 语言单源词典与后端、CLI、TUI 及 MCP 国际化支持 (`585b738`)
- **overlay**: 支持超长被截断提示词在鼠标悬停时弹出完整内容 (`36fbcaa`)
- **overlay**: 改名 NextPrompt.app 安装至 /Applications 并支持离线一键安装与四萌宠图标 (`687aa22`)

### 🐛 问题修复

- **overlay**: 桌宠上方确认气泡扣除画布顶部透明留白 (`838f5a0`)
- **next-prompt**: 在 Hook 与 Worker 双层拦截子代理会话并补齐回归测试 (`d172798`)

### ♻️ 代码重构

- **next-prompt**: MCP 服务与前端面板改为从 package.json 动态读取版本号 (`4fc33c4`)
- **next-prompt**: 将插件重命名为 next-prompt / Next Prompt 并支持老数据平滑懒迁移 (`09fc977`)

### 📝 文档更新

- **next-prompt**: 同步 8 语种文档中的默认右侧 Command 快捷键说明 (`98e5e8a`)
- **next-prompt**: 补齐 8 语种 README、添加开源协议并统一插件 Logo 资源 (`8c16985`)
- 同步两份 README 的四萌宠桌宠、设置页、快捷键录制与测试目录说明 (`2c70a4c`)
- 更新根目录与 next-prompt README，补充离线一键安装与悬浮窗新特性说明 (`ff401b9`)
