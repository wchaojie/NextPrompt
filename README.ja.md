# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | **日本語** | [한국어](./README.ko.md) | [Español](./README.es.md) | [Français](./README.fr.md) | [Deutsch](./README.de.md)

Antigravity デスクトップ版、IDE、`agy` CLI 向けの統合アシスタントプラグイン（プラグイン ID：`next-prompt`、`v0.2.0`）です。**次の一手プロンプト予測**と**バックグラウンド会話タイトル自動命名エンジン**（使用量台帳および内蔵 `agy-title` Skill を含む）を単一の Node.js プラグインに統合しています。各会話ターンの終了時に単一の `Stop` Hook が主従トグルに応じて**統合モード（予測 + タイトル）／予測のみモード／タイトルのみモード**を自動ルーティングし、サイドバー MCP App パネル、macOS ネイティブ独立フローティングウィンドウ（`NextPrompt.app`）、ターミナル向け `tmux` コンパニオン TUI を提供します。

## 主な機能

### 1. 単一 `Stop` Hook による 3 モード自動ルーティングと物理分離ストレージ
- **直交する主従トグル制御**：プロンプト予測（`enabled`、デスクトップ／IDE／CLI を常に一括監視）と会話タイトル自動命名（`titleEnabled` + `titleEnableCli`）を独立して制御できます。デフォルトではデスクトップ／IDE／CLI いずれも**1 回の統合呼び出し**（`prompts/combined.md` + `gemini-helium-low`）で動作し、予測を一時停止しても自動命名は**タイトルのみモード**（`prompts/naming.md` + `gemini-helium-low`、提案キャッシュ書き込みやフローティングウィンドウ起動なし）へシームレスにフォールバックします。
- **完全なタイトル保護エンジン**：8 カテゴリ絵文字フォーマット検証、手動リネーム時の自動ロック、単純な確認／挨拶のモデル呼び出しスキップ、旧形式タイトル移行、3 ソース重複回避と再試行（`combined` モードでは先に提案を `ready` として保存し UI 待機を解除）、クロスエンド RPC ゲーティング、SQLite `fail-closed`、デュアルチャネル書き戻し、さらに Hook／Worker 二層でのサブエージェント会話自動除外を備えています。
- **揮発データと永続データの物理分離**：提案キャッシュは `threads/` と `index.json`（フローティングウィンドウからワンクリック削除可能）に保存し、手動タイトルロックとベースラインは `title_states/` に分離保存するため、履歴消去でピン留めタイトルが解除されることはありません。
- **統合使用量台帳とべき等マイグレーション**：独立した軽量モデル呼び出しはすべて UTC 日付ごとに `usage/YYYY-MM-DD.jsonl` へ記録されます（会話本文は保存しません）。旧 `agy-next-prompt`／`agy-title` からの移行時は初回実行時にロック状態・使用量・設定を自動引き継ぎします（旧ディレクトリは削除しません）。

### 2. サイドバーパネル（MCP App）
Antigravity の右サイドバーで **Next Prompt**（ツール `open_next_prompt`）を開きます：
- **ワンクリック送信**：公式 `app.sendMessage()` で現在の会話へ直接送信します。
- **編集して送信**：テキスト欄を展開して微調整し、`Cmd/Ctrl + Enter` で送信します（パネル内で `Tab` を押すと第 1 候補を素早く編集できます）。
- **ワンクリックコピー**：クリップボードへコピーして入力欄で編集できます。
- **会話切り替えと設定ドロワー**：自動予測、統合タイトル維持、すりガラス効果、CLI サポート、表示言語、モデル、クォータ更新間隔、グローバルショートカットおよび候補件数（1～3 件）を切り替えられます。

### 3. macOS ネイティブ独立フローティングウィンドウ（`NextPrompt.app`）
Antigravity の Overview サイドバーに馴染むフラットなインディゴグレー調ガラススタイルと、フォーカスを奪わないパネル（`NonActivatingPanel`）を採用し、個別に位置を記憶する 2 つのウィンドウで構成されます：
- **常駐ボーダーレス・ピクセルデスクトップペット**：カニ（火蟹）、紫ネコ、白ドラゴン、青クジラの 4 種類のピクセルマスコットと多彩なモーションを内蔵。右クリックメニューから種類切り替え・ポーズプレビュー・終了が可能で、状態変化時に頭上へ 3 秒間ステータス吹き出しを表示します。クリックで提案パネルを開閉、ドラッグでパネル縁へ吸着または任意の位置に配置できます。
- **独立提案ウィンドウ**：
  - **上部ツールバー**：左側にステータス連動ミニロゴ、履歴の戻る／進むボタン、ページ表示（例：`1/4`）、履歴消去ボタンを配置。右側にアクセシビリティ権限アラート（未許可時）、一時停止／再開、再生成、コンパクトモード、テーマ切り替え、横／縦レイアウト切り替え、最前面ピン留め、ドラッグロック、設定画面、折りたたみ、終了ボタンを備えています。
  - **履歴タイトル一覧**：`APP / CLI / IDE` ごとに会話タイトルと時刻（`たった今`、`2分前`、`21:47` など）を表示。生成中は元のタイトルを維持したままオレンジ太字で強調し、失敗時は右側に再試行・削除ボタンを表示します（サブエージェント会話は自動除外）。
  - **クイック操作**：カード本文クリックで入力欄へワンクリック入力、長文で省略（`...`）されたプロンプトはホバー時に全文ツールチップを表示します。右側のボタンで「入力して即送信（`Cmd+V` + `Return`）」またはコピーが可能。送信後はパネルが滑らかに折りたたまれ、コピー／入力のみの場合は開いたまま維持されます。新しい予測が完了すると自動的に展開して最新会話へ切り替わります。
  - **内蔵設定画面**：表示言語、候補件数、予測モデル、クォータ更新間隔、フォーカス中 APP 会話の同期、すりガラス効果と透明度、UI スケール（80%～120%）、Antigravity プラグイン導入状態、履歴全消去、カスタムグローバルショートカット録音に対応し、最下部にソフトウェアバージョンを表示します。
  - **単体配布とワンクリック・オフライン導入**：ビルド時に `node_modules` 不要の `plugin-bundle`（単一ファイル化された `dist/mcp-server.mjs` と `dist/panel.html` を同梱）を `NextPrompt.app/Contents/Resources/` に組み込みます。`NextPrompt.app` のみ導入してプラグイン未導入の場合、ウィンドウおよび設定画面から `~/.gemini/config/plugins/next-prompt` へワンクリックでオフライン導入できます（安定した `node` 絶対パスを自動検出して `mcp_config.json` へ反映）。

#### グローバルショートカット（macOS フローティングウィンドウ）

Quartz `CGEvent.tapCreate` により左右のハードウェア `Command` キーを識別します。下記はデフォルト設定であり、すべて設定画面から自由に録音・変更可能です。デフォルトでは `1 / 2 / 3` は**左右どちらの `Command`** でも動作し、その他の制御キーは**右 `Command` のみ**をフックするため、左 `Command + A / C / I / R / H` などの標準ショートカットを妨げません：

| ショートカット | 対象 Command | 動作 | 非フック側の挙動 |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **左または右 `Command`** | 候補 `1 / 2 / 3` を入力欄へ挿入（自動送信せず開いたまま維持） | — |
| `右 Cmd + A / C / I` | 右 `Command` のみ | `APP / CLI / IDE` タブへ切替（折りたたみ時は自動展開） | 左 `Cmd + A / C / I` は通常通り |
| `右 Cmd + ← / →` | 右 `Command` のみ | 現在のタブで過去／新しい履歴を移動 | 左 `Cmd + ← / →` は行頭／行末 |
| `右 Cmd + Delete (⌫)` | 右 `Command` のみ | 現在タブの履歴消去確認吹き出しを表示 | 左 `Cmd + ⌫` は行削除 |
| `右 Cmd + P` | 右 `Command` のみ | バックグラウンド自動予測の一時停止／再開 | 左 `Cmd + P` は印刷／コマンドパレット |
| `右 Cmd + R` | 右 `Command` のみ | 現在の会話の候補を再生成 | 左 `Cmd + R` は再読み込み |
| `右 Cmd + M` | 右 `Command` のみ | コンパクトモード切替（1 件のみ／全件表示） | 左 `Cmd + M` は最小化 |
| `右 Cmd + L` | 右 `Command` のみ | 横／縦レイアウト切替 | 左 `Cmd + L` はアドレスバー選択 |
| `右 Cmd + D` | 右 `Command` のみ | 外観モード循環（システム／ライト／ダーク） | 左 `Cmd + D` はブックマーク／マルチカーソル |
| `右 Cmd + T` | 右 `Command` のみ | 最前面ピン留め切替（全操作スペース常駐／Antigravity 追従） | 左 `Cmd + T` は新規タブ |
| `右 Cmd + H` | 右 `Command` のみ | フローティングウィンドウの折りたたみ／展開 | 左 `Cmd + H` はアプリ非表示 |

> 注：`×`（終了）は誤操作防止のため、グローバルショートカットを割り当てていません。

> 補足：
> - グローバルキー監視には「アクセシビリティ」権限が必要です（一部 macOS バージョンでは「入力監視」権限も必要な場合があります）。アクセシビリティ許可は再起動不要で即反映され、入力監視を追加した場合はフローティングウィンドウを一度再起動してください。
> - 入力実行時は物理 `Command` キーの解放を待機（最大 `250ms`）し、後続の `Cmd+A / Cmd+V` との干渉や長押し連打を防ぎます。

### 4. 多言語インターフェース対応（8 言語）
- macOS フローティングウィンドウ、サイドバー MCP App パネル、CLI、`tmux` コンパニオン TUI のすべてで **英語 (`en`)、簡体字中国語 (`zh-CN`)、繁体字中国語 (`zh-TW`)、日本語 (`ja`)、韓国語 (`ko`)、スペイン語 (`es`)、フランス語 (`fr`)、ドイツ語 (`de`)** の 8 言語に対応しています。
- デフォルトは `language: "auto"` でシステムロケールを自動検出し（非対応言語時は英語へフォールバック）、サイドバー設定ドロワー、macOS フローティング設定画面、CLI（`config --language <コード>`）、または `tmux` TUI の `L` キーから再起動なしで即座に切り替えられます。

## 動作要件とインストール

動作要件：
- **Node.js `>= 22.13.0`**（フラグ不要で組み込み `node:sqlite` を利用）
- **対応環境**：macOS／POSIX シェル環境（ネイティブフローティングウィンドウは macOS 12.0+ Apple Silicon / Intel Universal 対応）
- ログイン済みの **`agy` CLI** と Antigravity
- ソースから macOS アプリをビルドする場合は Xcode Command Line Tools（`/usr/bin/swiftc`、`/usr/bin/codesign`）

### 方法 A：GitHub Releases のオフラインパッケージを使う（推奨）

[GitHub Releases](https://github.com/wchaojie/NextPrompt/releases) から該当パッケージをダウンロードします：

- **macOS（Apple Silicon & Intel Universal）**：
  1. `NextPrompt-v0.2.0-macos-universal.dmg`（または `.zip`）をダウンロードし、`NextPrompt.app` を `/Applications` へドラッグします。
  2. オープンソース版は Apple 公証（Notarization）未取得のため、初回起動時に Gatekeeper でブロックされた場合は検疫属性を削除してから起動してください：
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. 起動後、画面の **「ワンクリックインストール」** を押すと、`node_modules` 不要の同梱プラグインが `~/.gemini/config/plugins/next-prompt` へ自動配置されます。Antigravity を再起動／リロードすると有効になります。

- **Linux / Debian（`tmux`）または手動オフライン配置**：
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### 方法 B：ソースコードからビルドしてインストール

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # macOS のみ。/Applications/NextPrompt.app へインストールしオフラインプラグインを同梱
```

Antigravity のグローバルプラグインディレクトリへ導入（いずれかを選択）：

```bash
# 方法 1：CLI からインストール
agy plugin install .
# 方法 2：ディレクトリ一式をコピー（ビルド済み dist/ と node_modules/ を含む）
cp -R . ~/.gemini/config/plugins/next-prompt
# 方法 3（macOS 推奨）：/Applications/NextPrompt.app を起動し画面ボタンからオフライン導入（node_modules 不要）
```

### Node パスに関する注意（`fnm` / `nvm` 利用者）

GUI から起動した Antigravity はシェル初期化で設定される `fnm`／`nvm` の PATH を引き継がない場合があります。MCP Server が起動しない場合は、導入先 `mcp_config.json` の `"command": "node"` を安定した絶対パス（例：`~/.local/share/fnm/aliases/default/bin/node`、一時的な multishell パスは避ける）へ書き換えてください。macOS ワンクリック導入では自動的に設定されます。

### macOS アクセシビリティ権限（自動入力／自動送信）

1. 未許可時は安全にクリップボードコピーへフォールバックし、ツールバーにオレンジ色の盾アイコンが表示されます。
2. 「システム設定 → プライバシーとセキュリティ → アクセシビリティ」（必要に応じて「入力監視」）に `/Applications/NextPrompt.app` を追加して有効化してください。
3. ビルドスクリプトはローカルの固定コード署名証明書 `"NextPrompt Local Code Signing"`（または `OVERLAY_CODESIGN_IDENTITY`）を優先使用し、再ビルド後も権限が維持されるようにします。未設定時は ad-hoc 署名へフォールバックします。

## 主な CLI コマンド

統一エントリーポイントは `src/cli.mjs` です（従来の `src/hook.mjs` 経由のサブコマンド呼び出しも後方互換を維持しています）：

```bash
node ./src/cli.mjs doctor               # 環境（sqliteOk、旧プラグイン残存）、設定、tmux、フローティング状態を確認
node ./src/cli.mjs status               # 最近の会話、予測および追跡中タイトルの状態を表示
node ./src/cli.mjs suggest <会話ID> --force   # 指定会話の候補を強制再生成
node ./src/cli.mjs config --overlay false  # Linux/Debian ターミナル環境向けにフローティングウィンドウを無効化
node ./src/cli.mjs config --language ja # 表示言語を設定（auto|zh-CN|zh-TW|en|ja|ko|es|fr|de）
node ./src/cli.mjs tui                  # ターミナル用コンパニオン TUI を起動（常駐分割モード）
node ./src/cli.mjs tui --popup --pane %3 # 対象 tmux ペインに紐づけてポップアップ起動
node ./src/cli.mjs inject 1 --pane %3   # 第 1 候補を対象 tmux ペインへ安全に挿入（--send で同時送信）
node ./src/cli.mjs overlay start        # macOS フローティングウィンドウを起動
node ./src/cli.mjs overlay stop         # macOS フローティングウィンドウを停止
node ./src/cli.mjs overlay status       # フローティングウィンドウの稼働状態を確認

# 会話タイトル自動命名管理（内蔵 skills/agy-title から自然言語でも操作可能）
node ./src/cli.mjs title status         # 命名設定、追跡件数、直近 5 件の監査ログを表示
node ./src/cli.mjs title usage          # 過去 30 日間の軽量モデル使用量を合計・モデル別・用途別に集計
node ./src/cli.mjs title rename         # 現在の会話の新タイトルをプレビュー（--apply で書き戻し）
node ./src/cli.mjs title lock           # 現在の会話タイトルを固定（unlock で解除）
node ./src/cli.mjs title pause          # 全クライアントで自動命名を一時停止（resume で再開）
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian ターミナル向け `tmux` コンパニオン TUI

デスクトップ環境のない Debian／Linux サーバーや SSH 環境でも、ネイティブビルド不要で利用できます：

1. CLI 自動予測を有効化し、macOS フローティングウィンドウを無効化：
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. 常駐分割またはホットキーポップアップ（`tmux >= 3.2`、`~/.tmux.conf` に追記して再読み込み）：
   ```bash
   # 下部常駐分割
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # 画面を占有しないポップアップとフォーカス非移動インジェクト
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **表示言語の切り替え**：TUI 内で `L` キーを押すと対応言語を順番に切り替えられます。
   - **安全保護とフォールバック**：挿入前に対象ペインの生存とフォアグラウンドプロセスが `agy` であることを検証します（`AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` で拡張、または `--force-pane` でスキップ可能）。条件を満たさない場合は OSC 52（SSH 越しのクリップボード転送対応）または `wl-copy`／`xclip` へ自動フォールバックします。

## ディレクトリ構成

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 ライセンス
├── README.md               # デフォルトドキュメント（英語）
├── README.zh-CN.md         # 簡体字中国語ドキュメント
├── README.zh-TW.md         # 繁体字中国語ドキュメント
├── README.ja.md            # 日本語ドキュメント
├── README.ko.md            # 韓国語ドキュメント
├── README.es.md            # スペイン語ドキュメント
├── README.fr.md            # フランス語ドキュメント
├── README.de.md            # ドイツ語ドキュメント
├── plugin.json             # プラグインマニフェスト
├── hooks.json              # Stop ライフサイクルフック設定
├── mcp_config.json         # MCP Server 設定（サービス名 next-prompt_next_prompt）
├── package.json            # 依存関係・ビルド／テストスクリプト
├── assets/logo.png         # プラグインアイコン
├── locales/                # 8 言語共通の単一ソース JSON 辞書（zh-CN/zh-TW/en/ja/ko/es/fr/de）
├── prompts/
│   ├── combined.md         # タイトル + 次の一手予測の統合プロンプト規則
│   ├── suggest.md          # 予測のみモードの規則
│   └── naming.md           # タイトルのみモードの命名規則
├── skills/
│   └── agy-title/          # 内蔵タイトル自動命名管理 Skill
├── src/
│   ├── config.mjs          # 統合フラット設定、部分同期、モデル許可リスト
│   ├── i18n.mjs            # ロケール検出・フォールバック・翻訳エンジン
│   ├── migration.mjs       # 安全なべき等マイグレーションと旧 agy-title 競合回避
│   ├── usage-ledger.mjs    # 軽量モデル使用量台帳
│   ├── hook.mjs            # Stop Hook、3 モードルーター、バックグラウンドワーカー
│   ├── cli.mjs             # 統合 CLI エントリーポイント（title サブコマンド群を含む）
│   ├── predictor.mjs       # サンドボックス隔離 agy CLI ランナー（3 モード + 独立フォールバック）
│   ├── title-sync.mjs      # タイトル保護エンジン、title_states/ 分離、デュアル書き戻し
│   ├── storage.mjs         # 会話インデックス（最大 20 件）、ファイルロック、アトミック保存
│   ├── transcript.mjs      # transcript.jsonl 解析、重複排除指紋、サブエージェント除外
│   ├── overlay.mjs         # macOS フローティングウィンドウのプロセス管理
│   ├── tmux.mjs            # Linux/Debian tmux 安全インジェクトとクリップボード降格
│   ├── tui.mjs             # ターミナル用コンパニオン TUI（常駐分割／ポップアップ）
│   └── mcp-server.mjs      # MCP stdio サーバーおよび ui:// リソースホスト
├── ui/
│   ├── build.mjs           # esbuild 単一ファイルバンドラ -> dist/panel.html
│   └── src/                # サイドバー MCP App フロントエンド（HTML/CSS/TS、i18n 対応）
├── overlay/
│   ├── build.mjs           # Swift ビルド、オフライン plugin-bundle 同梱、コード署名 -> NextPrompt.app
│   ├── assets/             # 4 匹集合アプリアイコン（AppIcon.icns）およびテンプレートロゴ
│   └── src/                # macOS ネイティブ二重フローティング（main.swift + Core/（I18n・PluginInstaller 含む）+ Views/ + Controller/）
└── tests/
    ├── backend.test.mjs        # バックエンド主フロー、フローティング同期、MCP stdio テスト
    ├── i18n.test.mjs           # 8 言語キー整合性、静的参照スキャン、フォールバック、UI/TUI i18n テスト
    ├── title-engine.test.mjs   # タイトルエンジン、3 モード制御、移行、サブエージェント除外テスト
    ├── tui-tmux.test.mjs       # ターミナル TUI および tmux 安全インジェクトテスト
    └── usage-ledger.test.mjs   # 使用量台帳の記録・集計テスト
```

## 開発とテスト

```bash
npm run build:ui
npm run build:overlay
npm test
```

テスト実行時は `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1` が自動設定されるため、実デスクトップウィンドウは起動しません。実行時設定とキャッシュは `~/.gemini/antigravity/plugin_data/next-prompt/` に保存されます。

## ライセンスと謝辞

- 本プロジェクトは [GNU General Public License v3.0](./LICENSE)（GPL-3.0）の下で公開されています。
- macOS フローティングウィンドウの 4 種類のピクセルマスコットおよびモーションデータは [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism)（GPL-3.0）に由来しています。深く感謝申し上げます。
