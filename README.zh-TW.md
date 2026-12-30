# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | **繁體中文** | [日本語](./README.ja.md) | [한국어](./README.ko.md) | [Español](./README.es.md) | [Français](./README.fr.md) | [Deutsch](./README.de.md)

Antigravity 桌面版、IDE 與 `agy` CLI 的統一對話輔助外掛（外掛 ID：`next-prompt`，`v0.5.0`），已完整整合原 `agy-title` 的背景自動命名引擎、用量帳本與 `agy-title` Skill。每輪對話結束後，透過單一 `Stop` Hook 依主從開關自動路由**合併模式（提示詞 + 標題）／純提示詞模式／純標題模式**，並提供右側輔助欄 MCP App 面板、macOS 原生雙獨立懸浮視窗（`NextPrompt.app`）與純終端機 `tmux` 伴生 TUI。

## 核心特性

### 1. 單一 `Stop` Hook 三態統一排程與實體分倉
- **主從開關正交解耦**：提示詞預測（`enabled`，始終覆蓋桌面版、IDE 與 CLI）與對話自動命名（`titleEnabled` + `titleEnableCli`）獨立控制。預設設定下，桌面版、IDE 與 CLI 均採用**單次合併呼叫**（`prompts/combined.md` + `gemini-helium-low`）；隨時暫停提示詞後，自動命名會無縫降級為**純標題模式**（`prompts/naming.md` + `gemini-helium-low`，不寫入建議快取也不啟動懸浮視窗）持續運作。
- **完整標題保護引擎**：內建 8 類 emoji 格式驗證、外部改名自動加鎖、純確認／純問候零模型略過、舊格式標題遷移、三源重名避讓與二次重試（`combined` 模式下優先將建議寫盤為 `ready` 解除等待後再重試）、跨端 RPC 門控、SQLite 可用性 `fail-closed`、雙通道寫回，以及 Hook／Worker 雙層自動過濾子代理對話。
- **易失態與持久態實體分倉**：建議資料儲存在 `threads/` 與 `index.json`（支援於懸浮視窗一鍵清空），手動標題鎖定與指紋基線獨立儲存在 `title_states/`，一鍵清空建議快取絕不會誤解標題鎖定。
- **統一用量帳本與舊資料平滑遷移**：所有獨立輕量模型呼叫均依 UTC 日期記錄於 `usage/YYYY-MM-DD.jsonl`（不儲存對話內文）；舊雙外掛使用者升級後首次執行將自動冪等繼承舊 `agy-next-prompt`／`agy-title` 的鎖定狀態、用量與設定（不刪除舊目錄）。

### 2. 右側輔助欄面板（MCP App）
於 Antigravity 右側輔助欄開啟 **Next Prompt**（工具 `open_next_prompt`）：
- **一鍵送出**：呼叫官方 `app.sendMessage()` 直接送出至目前對話。
- **微調送出**：展開文字框微調後按 `Cmd/Ctrl + Enter` 送出（面板內按 `Tab` 可快速微調首選建議）。
- **一鍵複製**：複製到剪貼簿，方便貼回主輸入框修改。
- **對話切換與設定抽屜**：預設展開設定項目，可隨時切換自動預測、合併維護對話標題、懸浮窗毛玻璃、CLI 對話支援，以及設定介面語言、模型、額度重新整理間隔、全域快捷鍵與建議筆數（1～3 筆）。

### 3. macOS 原生雙獨立懸浮視窗（`NextPrompt.app`）
採用與 Antigravity 側欄 Overview 一致的扁平靛灰玻璃風格與無焦點搶佔面板（`NonActivatingPanel`），由兩個各自記憶座標的視窗組成：
- **獨立常駐無邊框像素桌寵**：內建火蟹、小紫貓、小白龍、小藍鯨 4 種像素萌寵與多套動態姿態，支援右鍵選單切換物種、預覽姿態與結束懸浮視窗；狀態變更時於頭頂彈出 3 秒狀態氣泡；點擊可展開／收合建議視窗，拖曳可吸附視窗邊緣或獨立儲存位置。
- **獨立建議小視窗**：
  - **頂部工具列**：最左側放置狀態同步小 LOGO，緊接上一頁／下一頁按鈕、常駐歷史頁碼（如 `1/4`）與清空按鈕；右側提供輔助使用授權提醒（未授權時顯示）、暫停／恢復自動預測、重新產生、精簡模式、外觀主題切換、橫直向版面切換、全域置頂圖釘、位置鎖定、內建設定頁、收合與關閉按鈕。
  - **歷史對話標題區**：位於頂部分隔線下方，依 `APP / CLI / IDE` 分類顯示對話標題與時間（如 `剛剛`、`2分鐘前`、`21:47`）；預測中保留原標題並以橘色粗體高亮，預測失敗時於標題右側提供重試重新整理與刪除按鈕，並自動過濾子代理對話。
  - **快捷互動**：點擊建議文字即可一鍵填入輸入框；過長遭截斷的提示詞在滑鼠懸停時會彈出完整內容氣泡；右側按鈕支援一鍵填入並送出（`Cmd+V` + `Return`）或複製文字；**送出**後平滑下沉淡出自動收合小視窗，**複製**與**僅填入**則維持展開；新一輪建議產生完成時自動上浮展開並切回最新對話。
  - **內建設定頁**：支援調整介面語言、建議筆數、預測模型、額度更新週期、同步聚焦 APP 對話、即時毛玻璃與透明度、介面縮放（80%～120%）、Antigravity 外掛安裝狀態、清空歷史資料及自訂全域快捷鍵，頁面最下方顯示目前軟體版本號。
  - **獨立分發與一鍵離線安裝**：建置時自動將零 `node_modules` 相依的 `plugin-bundle`（含單檔打包的 `dist/mcp-server.mjs`）打包進 `NextPrompt.app/Contents/Resources/`。僅安裝 `NextPrompt.app` 而尚未安裝外掛時，懸浮視窗與設定頁會自動提示並支援一鍵安裝至 `~/.gemini/config/plugins/next-prompt`（同時自動偵測本機穩定 `node` 絕對路徑寫入 `mcp_config.json`）。

#### 全域快捷鍵（macOS 懸浮視窗）

懸浮視窗透過 Quartz `CGEvent.tapCreate` 區分左右硬體 `Command` 修飾鍵。以下為預設快捷鍵（全部支援於設定頁內自訂錄製修改），預設統一僅攔截**右側 `Command`**，左側常用系統快捷鍵（`左 Cmd + 1 / 2 / 3 / A / C / I / R / H` 等）全部維持原樣放行：

| 快捷鍵 | 適用 Command | 動作 | 未攔截側行為 |
| :--- | :--- | :--- | :--- |
| `右 Cmd + 1 / 2 / 3` | 僅右 `Command` | 填入目前清單第 `1 / 2 / 3` 筆（不自動送出，維持展開） | 左 `Cmd + 1 / 2 / 3` 維持原樣 |
| `右 Cmd + A / C / I` | 僅右 `Command` | 切換至 `APP / CLI / IDE` 分頁（收合時自動展開） | 左 `Cmd + A / C / I` 維持原樣 |
| `右 Cmd + ← / →` | 僅右 `Command` | 瀏覽目前分類較舊／較新的歷史紀錄 | 左 `Cmd + ← / →` 行首／行尾 |
| `右 Cmd + Delete (⌫)` | 僅右 `Command` | 彈出清空目前分類歷史的確認氣泡（需再次確認） | 左 `Cmd + ⌫` 刪除整行 |
| `右 Cmd + P` | 僅右 `Command` | 暫停／恢復背景自動預測 | 左 `Cmd + P` 列印／命令面板 |
| `右 Cmd + R` | 僅右 `Command` | 重新產生目前對話建議 | 左 `Cmd + R` 重新整理 |
| `右 Cmd + M` | 僅右 `Command` | 切換精簡模式（僅 1 筆／展開完整清單） | 左 `Cmd + M` 最小化 |
| `右 Cmd + L` | 僅右 `Command` | 切換橫／直向版面（橫向時左側直排分頁 + 底部單行額度） | 左 `Cmd + L` 聚焦網址列 |
| `右 Cmd + D` | 僅右 `Command` | 循環切換外觀模式（跟隨系統／淺色／深色） | 左 `Cmd + D` 書籤／多重游標 |
| `右 Cmd + T` | 僅右 `Command` | 切換全域置頂圖釘（跨桌面常駐／跟隨 Antigravity） | 左 `Cmd + T` 新增分頁 |
| `右 Cmd + H` | 僅右 `Command` | 收合／展開懸浮視窗 | 左 `Cmd + H` 隱藏應用程式 |

> 註：`×`（結束懸浮視窗程式）為避免誤觸關閉，刻意不綁定全域快捷鍵。

> 說明：
> - 全域按鍵監聽需授予「輔助使用」權限（部分 macOS 版本的主動 `.keyDown` Tap 亦可能需要「輸入監控」權限）；授予輔助使用後無需重啟即可生效，若另行授予「輸入監控」則需重啟一次懸浮視窗。
> - 觸發填入時會自動等待實體 `Command` 放開（最長 `250ms`），避免干擾後續 `Cmd+A / Cmd+V`，並忽略長按自動重複事件。

### 4. 多語系介面支援（8 種語言）
- macOS 懸浮視窗、右側輔助欄 MCP App 面板、CLI 與 `tmux` 伴生 TUI 全面支援 **English (`en`)、简体中文 (`zh-CN`)、繁體中文 (`zh-TW`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`)、Deutsch (`de`)** 8 種介面語言。
- 預設為 `language: "auto"`，自動偵測系統／終端語言（未符合時回退英文），並支援於右側設定抽屜、macOS 懸浮視窗設定頁、CLI（`config --language <語言碼>`）或 `tmux` TUI 內按 `L` 鍵即時熱切換，無需重新啟動。

## 系統需求與安裝

系統需求：
- **Node.js `>= 22.13.0`**（免旗標支援內建 `node:sqlite`，用於子代理過濾、同專案重名檢查、IDE 對話識別與逾時暫存清理）
- **平台範圍**：macOS／POSIX Shell 環境（原生懸浮視窗支援 macOS 12.0+ Apple Silicon 與 Intel）
- 已登入的 `agy` CLI 與 Antigravity 桌面版
- 從原始碼建置 macOS 原生懸浮視窗需安裝 Xcode Command Line Tools（`/usr/bin/swiftc` 與 `/usr/bin/codesign`）

### 方式 A：直接下載 GitHub Release 離線安裝包（推薦）

前往 [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases) 下載對應平台發行檔：

- **macOS（Apple Silicon & Intel 通用版）**：
  1. 下載 `NextPrompt-v0.5.0-macos-universal.dmg`（或 `.zip`），開啟後將 `NextPrompt.app` 拖入 `/Applications`。
  2. 開源發行版尚未經 Apple 公證，首次開啟若出現「無法驗證開發者」或「已損毀」提示，可先移除下載隔離屬性再啟動：
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. 啟動後點擊介面上的 **「一鍵安裝」**，自動將內建零 `node_modules` 外掛包部署至 `~/.gemini/config/plugins/next-prompt`，重新啟動或重載 Antigravity 即可生效。

- **Linux / Debian（`tmux`）或手動離線部署**：
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.5.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### 方式 B：從原始碼建置安裝

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # 僅 macOS 需要，預設安裝至 /Applications/NextPrompt.app 並內建離線外掛包
```

安裝至 Antigravity 全域外掛目錄（任選其一）：

```bash
# 方式 1：命令列安裝
agy plugin install .
# 方式 2：直接複製完整目錄（含已建置的 dist/ 與 node_modules/）
cp -R . ~/.gemini/config/plugins/next-prompt
# 方式 3（macOS 推薦）：開啟 /Applications/NextPrompt.app 並點擊「一鍵安裝」完成離線部署（零 node_modules 相依）
```

### Node 路徑提示（`fnm` / `nvm` 使用者）

透過 GUI 啟動的 Antigravity 宿主環境可能未載入 Shell 初始化設定的 `fnm`／`nvm` 路徑。若啟用外掛後 MCP Server 啟動失敗，請將已安裝目錄內 `mcp_config.json` 的 `"command": "node"` 改為本機穩定的 `node` 絕對路徑（例如 `~/.local/share/fnm/aliases/default/bin/node`，避免填寫暫時性 multishell 路徑）。macOS 一鍵安裝會自動完成此設定。

### macOS 輔助使用權限（一鍵填入／自動送出）

1. 未授權時將自動降級為複製到剪貼簿，並在頂部工具列顯示橘色盾牌提醒與授權入口。
2. 前往「系統設定 → 隱私權與安全性 → 輔助使用」（及視需求前往「輸入監控」）新增並勾選 `/Applications/NextPrompt.app`。
3. 建置腳本會優先使用本機固定程式碼簽署憑證 `"NextPrompt Local Code Signing"`（亦可透過 `OVERLAY_CODESIGN_IDENTITY` 指定），使重新編譯後權限持續有效；未設定憑證時回退 ad-hoc 簽署，重編後需重新勾選一次。

## 常用 CLI 指令

統一入口為 `src/cli.mjs`（`src/hook.mjs` 同時保留所有舊子指令的向後相容透傳，既有 `~/.tmux.conf` 熱鍵無需修改）：

```bash
node ./src/cli.mjs doctor               # 檢查環境（含 sqliteOk、舊外掛殘留）、模型、設定、tmux 與懸浮視窗狀態
node ./src/cli.mjs status               # 檢視最近對話、預測與已追蹤標題狀態
node ./src/cli.mjs suggest <對話ID> --force   # 強制重新產生指定對話建議
node ./src/cli.mjs config --overlay false  # 純終端機 Linux/Debian 關閉懸浮視窗
node ./src/cli.mjs config --language zh-TW  # 設定介面語言（auto|zh-CN|zh-TW|en|ja|ko|es|fr|de）
node ./src/cli.mjs tui                  # 啟動純終端機伴生 TUI（常駐分割模式）
node ./src/cli.mjs tui --popup --pane %3 # 以浮窗模式啟動並綁定目標 tmux pane
node ./src/cli.mjs inject 1 --pane %3   # 將第 1 筆建議安全填入目標 tmux pane（加 --send 同時送出）
node ./src/cli.mjs overlay start        # 啟動 macOS 原生懸浮視窗
node ./src/cli.mjs overlay stop         # 停止 macOS 原生懸浮視窗
node ./src/cli.mjs overlay status       # 檢視懸浮視窗執行狀態

# 對話自動命名管理（亦可透過內建 skills/agy-title 以自然語言觸發）
node ./src/cli.mjs title status         # 檢視命名設定、已追蹤數與最近 5 筆稽核紀錄
node ./src/cli.mjs title usage          # 依總計、模型與用途彙整近 30 天獨立模型用量
node ./src/cli.mjs title rename         # 預覽目前對話新標題（加 --apply 寫回）
node ./src/cli.mjs title lock           # 固定目前對話標題（unlock 解鎖）
node ./src/cli.mjs title pause          # 暫停全端自動命名（resume 恢復，保留 CLI 偏好）
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian 純終端機 `tmux` 伴生 TUI 用法

在無桌面環境的 Debian／Linux 伺服器或 SSH 工作流程中，可搭配 `tmux` 使用伴生 TUI（零原生編譯相依）：

1. 開啟 CLI 自動預測並關閉 macOS 懸浮視窗：
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. 依需求選擇常駐分割或熱鍵彈窗（`tmux >= 3.2`，寫入 `~/.tmux.conf` 後重新載入）：
   ```bash
   # 底部常駐分割
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # 零佔屏熱鍵彈窗與免切焦點填入
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **切換介面語言**：於 TUI 畫面按 `L` 鍵即可循環切換支援的介面語言。
   - **安全保護與降級**：注入前會驗證目標 pane 存活且前景程序為 `agy`（可透過 `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` 擴充白名單，或加 `--force-pane` 略過檢查）；若已退回 Shell 或不在 `tmux` 中，自動降級為 OSC 52（穿透 SSH 寫入本機剪貼簿）或 `wl-copy`/`xclip`。

## 目錄結構

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 開源授權條款
├── README.md               # 預設英文說明文件
├── README.zh-CN.md         # 簡體中文說明文件
├── README.zh-TW.md         # 繁體中文說明文件
├── README.ja.md            # 日文說明文件
├── README.ko.md            # 韓文說明文件
├── README.es.md            # 西班牙文說明文件
├── README.fr.md            # 法文說明文件
├── README.de.md            # 德文說明文件
├── plugin.json             # 外掛清單
├── hooks.json              # Stop 生命週期掛鉤設定
├── mcp_config.json         # MCP Server 設定（服務名稱 next-prompt_next_prompt）
├── package.json            # 相依套件與建置／測試腳本
├── assets/logo.png         # 外掛圖示
├── locales/                # 8 種語言統一單源 JSON 詞典（zh-CN/zh-TW/en/ja/ko/es/fr/de）
├── prompts/
│   ├── combined.md         # 標題 + 下一步提示詞單次合併提示規則
│   ├── suggest.md          # 純提示詞預測規則
│   └── naming.md           # 純標題命名規則
├── skills/
│   └── agy-title/          # 內建對話自動命名管理 Skill
├── src/
│   ├── config.mjs          # 統一扁平設定、定向同步與模型白名單
│   ├── i18n.mjs            # 系統語言偵測、回退與翻譯引擎
│   ├── migration.mjs       # 安全冪等懶遷移與舊 agy-title 退讓偵測
│   ├── usage-ledger.mjs    # 獨立輕量模型用量帳本
│   ├── hook.mjs            # Stop Hook、三態路由、背景 worker 與舊指令透傳
│   ├── cli.mjs             # 統一 CLI 入口（含 title 管理子指令群組）
│   ├── predictor.mjs       # 沙盒隔離 agy CLI 呼叫器（三模式與獨立回退）
│   ├── title-sync.mjs      # 完整標題引擎、title_states/ 分倉與雙通道寫回
│   ├── storage.mjs         # 對話索引（最多 20 筆）、檔案鎖與狀態寫盤
│   ├── transcript.mjs      # transcript.jsonl 解析、去重指紋與子代理過濾
│   ├── overlay.mjs         # macOS 懸浮視窗程序生命週期管理
│   ├── tmux.mjs            # Linux/Debian tmux 安全注入與剪貼簿降級
│   ├── tui.mjs             # 純終端機伴生 TUI（常駐分割／popup 浮窗）
│   └── mcp-server.mjs      # MCP stdio 服務與 ui:// 資源託管
├── ui/
│   ├── build.mjs           # esbuild 單檔打包腳本 -> dist/panel.html
│   └── src/                # 右側輔助欄 MCP App 前端原始碼（HTML/CSS/TS，含 i18n）
├── overlay/
│   ├── build.mjs           # Swift 編譯、離線 plugin-bundle 打包與簽署腳本 -> NextPrompt.app
│   ├── assets/             # 四萌寵同框應用程式圖示（AppIcon.icns）與模板 Logo 資源
│   └── src/                # macOS 原生雙獨立懸浮視窗原始碼（main.swift + Core/ 含 I18n 與 PluginInstaller + Views/ + Controller/）
└── tests/
    ├── backend.test.mjs        # 後端主流程、懸浮視窗同步與 MCP stdio 協定測試
    ├── i18n.test.mjs           # 8 語系鍵齊性、靜態引用掃描、回退與 UI/TUI 國際化測試
    ├── title-engine.test.mjs   # 標題引擎、三態門控、懶遷移與子代理攔截測試
    ├── tui-tmux.test.mjs       # 純終端機伴生 TUI 與 tmux 安全注入測試
    └── usage-ledger.test.mjs   # 輕量模型用量帳本記錄與彙整測試
```

## 開發與測試

```bash
npm run build:ui
npm run build:overlay
npm test
```

單元測試預設注入 `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1`，測試期間不會啟動真實桌面懸浮視窗。執行期設定與快取資料儲存於 `~/.gemini/antigravity/plugin_data/next-prompt/`。

## 開源授權與致謝

- 本專案依 [GNU General Public License v3.0](./LICENSE)（GPL-3.0）條款開源。
- macOS 懸浮視窗四萌寵像素骨架與動作資料源自 [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism)（GPL-3.0），特此致謝。
