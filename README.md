# Next Prompt

**English** | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | [한국어](./README.ko.md) | [Español](./README.es.md) | [Français](./README.fr.md) | [Deutsch](./README.de.md)

A unified assistant plugin for Antigravity Desktop, IDE, and `agy` CLI (Plugin ID: `next-prompt`, `v0.2.0`). It combines **next-prompt suggestion prediction** and **background conversation auto-naming** (including usage ledger and the built-in `agy-title` skill) into a single Node.js plugin. After each conversation turn, a single `Stop` hook routes dynamically between **combined mode (suggestions + title)**, **suggestions-only mode**, and **title-only mode**, paired with a sidebar MCP App panel, a native macOS dual floating overlay (`NextPrompt.app`), and a terminal `tmux` companion TUI.

## Key Features

### 1. Unified `Stop` Hook Routing & Physical State Separation
- **Orthogonal master/slave toggles**: Prompt suggestions (`enabled`, covering Desktop, IDE, and CLI automatically) and conversation auto-naming (`titleEnabled` + `titleEnableCli`) are controlled independently. By default, Desktop, IDE, and CLI all use **single-call combined mode** (`prompts/combined.md` + `gemini-helium-low`). Pausing suggestions seamlessly degrades to **title-only mode** (`prompts/naming.md` + `gemini-helium-low`, without writing suggestion cache or launching the overlay).
- **Full title protection engine**: Includes 8-category emoji format validation, automatic locking when renamed externally, zero-model skipping for trivial acknowledgments/greetings, legacy title migration, 3-source duplicate avoidance with retry (writing `ready` suggestions first in `combined` mode to avoid blocking the UI), cross-client RPC gating, SQLite `fail-closed` safety, dual-channel write-back, and dual-layer subagent filtering in both Hook and Worker.
- **Volatile vs. persistent storage separation**: Suggestion cache lives in `threads/` and `index.json` (safe to clear with one click from the overlay), while manual title locks and baselines are stored separately in `title_states/` so clearing history never unlocks pinned titles.
- **Unified usage ledger & idempotent migration**: Every standalone lightweight model call is recorded by UTC date in `usage/YYYY-MM-DD.jsonl` (never storing conversation bodies). Existing users upgrading from legacy `agy-next-prompt` / `agy-title` automatically inherit locks, usage, and configuration on first run without deleting old directories.

### 2. Sidebar Panel (MCP App)
Open **Next Prompt** in Antigravity's right auxiliary pane (`open_next_prompt`):
- **One-click send**: Calls `app.sendMessage()` to send directly into the active conversation.
- **Edit & send**: Expand inline editing and press `Cmd/Ctrl + Enter` to send (press `Tab` inside the panel to quickly tweak the top suggestion).
- **One-click copy**: Copy to clipboard for manual editing.
- **Thread switcher & settings drawer**: Toggle auto-prediction, combined title maintenance, overlay frosted glass, CLI support, interface language, model selection, quota refresh interval, global hotkeys, and suggestion count (`1–3`).

### 3. Native macOS Dual Floating Overlay (`NextPrompt.app`)
Built with a flat indigo-gray glass aesthetic matching Antigravity's Overview sidebar and non-activating panels (`NonActivatingPanel`), composed of two independently positioned windows:
- **Standalone borderless pixel desktop pet**: Features 4 selectable pixel mascots (Fire Crab, Purple Cat, White Dragon, Blue Whale) with rich animated poses. Right-click to switch mascots, preview poses, or quit; shows a 3-second status bubble above the pet on state transitions; click to expand/collapse the panel, or drag to dock/save its position.
- **Standalone suggestion overlay panel**:
  - **Top toolbar**: Left side shows status-synced mini logo, back/forward history navigation, persistent page indicator (e.g. `1/4`), and clear button; right side provides Accessibility permission alert (when missing), pause/resume, regenerate, compact mode, theme switch, horizontal/vertical layout toggle, pin-on-top toggle, drag lock, settings view, minimize, and close.
  - **History title list**: Groups sessions by `APP / CLI / IDE` with relative/clock timestamps (e.g. `Just now`, `2m ago`, `21:47`). Keeps the original title highlighted in bold orange while generating, exposes retry/delete buttons on failure, and automatically filters subagent threads.
  - **Quick interactions**: Click card body to fill into the input box; hover over truncated long prompts to view the full prompt in a multi-line floating tooltip; use the right action buttons to fill-and-send (`Cmd+V` + `Return`) or copy. Sending collapses the panel smoothly, while copy/fill keeps it open; newly generated suggestions automatically expand and switch to the latest thread.
  - **Built-in settings view**: Configure interface language, suggestion count, prediction model, quota refresh interval, active APP conversation sync, live frosted glass & opacity, UI scale (`80%–120%`), Antigravity plugin installation status, history cleanup, custom global hotkey recording, and displays the app version at the bottom.
  - **Standalone distribution & one-click offline install**: Bundles a zero-`node_modules` `plugin-bundle` (including single-file `dist/mcp-server.mjs` and `dist/panel.html`) inside `NextPrompt.app/Contents/Resources/`. When running `NextPrompt.app` without the plugin installed, both the overlay and settings view prompt you to install offline to `~/.gemini/config/plugins/next-prompt` in one click (automatically resolving a stable absolute `node` path into `mcp_config.json`).

#### Global Shortcuts (macOS Overlay)

The overlay uses Quartz `CGEvent.tapCreate` to distinguish left vs. right hardware `Command` modifiers. Defaults below can all be customized via live recording in the overlay settings view. By default, `1 / 2 / 3` accept **either Left or Right `Command`**, while control shortcuts only intercept **Right `Command`**, leaving standard Left `Command + A / C / I / R / H` shortcuts untouched:

| Shortcut | Active Command | Action | Unintercepted Side Behavior |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **Left or Right `Command`** | Fill suggestion `1 / 2 / 3` (keeps overlay open, does not auto-send) | — |
| `Right Cmd + A / C / I` | Right `Command` only | Switch to `APP / CLI / IDE` tab (auto-expands if collapsed) | Left `Cmd + A / C / I` unchanged |
| `Right Cmd + ← / →` | Right `Command` only | Browse older / newer history in the current tab | Left `Cmd + ← / →` line start/end |
| `Right Cmd + Delete (⌫)` | Right `Command` only | Open confirmation bubble to clear current tab history | Left `Cmd + ⌫` delete line |
| `Right Cmd + P` | Right `Command` only | Pause / resume background auto-prediction | Left `Cmd + P` print / command palette |
| `Right Cmd + R` | Right `Command` only | Regenerate suggestions for current conversation | Left `Cmd + R` refresh |
| `Right Cmd + M` | Right `Command` only | Toggle compact mode (1 item / full list) | Left `Cmd + M` minimize |
| `Right Cmd + L` | Right `Command` only | Toggle horizontal / vertical layout | Left `Cmd + L` focus address bar |
| `Right Cmd + D` | Right `Command` only | Cycle appearance (System / Light / Dark) | Left `Cmd + D` bookmark / multi-cursor |
| `Right Cmd + T` | Right `Command` only | Toggle pin-on-top (all Spaces / follow Antigravity) | Left `Cmd + T` new tab |
| `Right Cmd + H` | Right `Command` only | Collapse / expand overlay window | Left `Cmd + H` hide app |

> Note: `×` (quit overlay) is intentionally unbound to prevent accidental exits.

> Tips:
> - Global key interception requires **Accessibility** permission (and on some macOS versions, **Input Monitoring** for active `.keyDown` taps). Accessibility takes effect immediately without restart; granting Input Monitoring requires restarting the overlay once.
> - Fill actions wait for physical `Command` release (up to `250ms`) to avoid interfering with `Cmd+A / Cmd+V`, and swallow key-repeat events.

### 4. Multi-Language Interface (8 Languages)
- Supports 8 interface languages across the macOS overlay, Sidecar MCP App panel, CLI, and `tmux` companion TUI: **English (`en`), Simplified Chinese (`zh-CN`), Traditional Chinese (`zh-TW`), Japanese (`ja`), Korean (`ko`), Spanish (`es`), French (`fr`), and German (`de`)**.
- Defaults to `language: "auto"`, automatically detecting the OS/locale language (falling back to English when unmatched), and supports live hot-switching without restarting via the sidebar settings drawer, macOS overlay settings view, CLI (`config --language <code>`), or pressing `L` in the `tmux` TUI.

## Requirements & Installation

Requirements:
- **Node.js `>= 22.13.0`** (built-in `node:sqlite` without flags for subagent filtering, duplicate checks, IDE detection, and temp session cleanup)
- **Platform**: macOS / POSIX shell environments (macOS 12.0+ Universal for the native overlay)
- Authenticated **`agy` CLI** and Antigravity
- Building the macOS overlay from source requires Xcode Command Line Tools (`/usr/bin/swiftc`, `/usr/bin/codesign`)

### Option A: Prebuilt Offline Packages (Recommended)

Download from [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases):

- **macOS (Apple Silicon & Intel Universal)**:
  1. Download `NextPrompt-v0.2.0-macos-universal.dmg` (or `.zip`) and drag `NextPrompt.app` into `/Applications`.
  2. Since the open-source build is not Apple-notarized, remove the quarantine attribute on first launch if Gatekeeper blocks it:
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. Click **One-Click Install** inside the overlay to deploy the embedded zero-`node_modules` plugin to `~/.gemini/config/plugins/next-prompt`, then reload/restart Antigravity.

- **Linux / Debian (`tmux`) or Manual Offline Deployment**:
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### Option B: Build from Source

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # macOS only; installs to /Applications/NextPrompt.app with embedded plugin-bundle
```

Install the plugin to Antigravity's global plugin directory (choose one):

```bash
# Method 1: CLI install
agy plugin install .
# Method 2: Copy full directory (including built dist/ and node_modules/)
cp -R . ~/.gemini/config/plugins/next-prompt
# Method 3 (macOS): Open /Applications/NextPrompt.app and click One-Click Install (zero node_modules)
```

### Node Path Note (`fnm` / `nvm` Users)

GUI-launched Antigravity hosts may not inherit shell-initialized `fnm` / `nvm` paths. If the MCP Server fails to start, replace `"command": "node"` in the installed `mcp_config.json` with a stable absolute `node` path (e.g. `~/.local/share/fnm/aliases/default/bin/node`, avoiding ephemeral multishell paths). macOS one-click installation configures this automatically.

### macOS Accessibility Permission (Fill / Auto-Send)

1. Without permission, clicking a suggestion safely falls back to clipboard copy, and an orange shield alert appears in the toolbar.
2. Add and enable `/Applications/NextPrompt.app` under **System Settings → Privacy & Security → Accessibility** (and **Input Monitoring** if needed for global shortcuts).
3. `overlay/build.mjs` automatically prefers a local fixed code-signing certificate named `"NextPrompt Local Code Signing"` (or `OVERLAY_CODESIGN_IDENTITY`) so permissions persist across rebuilds; otherwise it falls back to ad-hoc signing.

## Common CLI Commands

Unified entry point: `src/cli.mjs` (`src/hook.mjs` remains backward-compatible for all legacy subcommands):

```bash
node ./src/cli.mjs doctor               # Check environment (sqliteOk, legacy conflicts), config, tmux & overlay
node ./src/cli.mjs status               # Show recent conversations, predictions & tracked titles
node ./src/cli.mjs suggest <CID> --force # Force-regenerate suggestions for a conversation
node ./src/cli.mjs config --overlay false  # Disable macOS overlay on headless Linux/Debian
node ./src/cli.mjs config --language en # Set UI language (auto|zh-CN|zh-TW|en|ja|ko|es|fr|de)
node ./src/cli.mjs tui                  # Launch terminal companion TUI (persistent split)
node ./src/cli.mjs tui --popup --pane %3 # Launch TUI in tmux popup bound to target pane
node ./src/cli.mjs inject 1 --pane %3   # Safely fill suggestion #1 into target tmux pane (add --send to submit)
node ./src/cli.mjs overlay start        # Start macOS native overlay
node ./src/cli.mjs overlay stop         # Stop macOS native overlay
node ./src/cli.mjs overlay status       # Check overlay process status

# Auto-naming management (also invocable via built-in skills/agy-title)
node ./src/cli.mjs title status         # Show naming config, tracked count & recent 5 audit logs
node ./src/cli.mjs title usage          # Summarize 30-day lightweight model usage by total, model & purpose
node ./src/cli.mjs title rename         # Preview new title for active thread (add --apply to write back)
node ./src/cli.mjs title lock           # Pin current thread title (unlock to unpin)
node ./src/cli.mjs title pause          # Pause auto-naming globally (resume preserves CLI preference)
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian `tmux` Companion TUI

For headless Debian / Linux servers or SSH workflows (zero native build dependencies):

1. Enable CLI prediction and disable the macOS overlay:
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. Use either a persistent split or hotkeys (`~/.tmux.conf`, requires `tmux >= 3.2` for popup):
   ```bash
   # Persistent bottom split
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # Zero-footprint popup & focus-free injection
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **Language switching**: Press `L` inside the TUI to cycle through supported interface languages.
   - **Safety guard & fallback**: Injection checks that the target pane is alive and running `agy` (extensible via `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS`, or bypass with `--force-pane`); otherwise falls back cleanly to OSC 52 (works over SSH) or `wl-copy`/`xclip`.

## Directory Structure

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 license
├── README.md               # Default documentation (English)
├── README.zh-CN.md         # Simplified Chinese documentation
├── README.zh-TW.md         # Traditional Chinese documentation
├── README.ja.md            # Japanese documentation
├── README.ko.md            # Korean documentation
├── README.es.md            # Spanish documentation
├── README.fr.md            # French documentation
├── README.de.md            # German documentation
├── plugin.json             # Plugin manifest
├── hooks.json              # Stop lifecycle hook configuration
├── mcp_config.json         # MCP Server configuration (next-prompt_next_prompt)
├── package.json            # Dependencies, build & test scripts
├── assets/logo.png         # Plugin icon
├── locales/                # Unified 8-language JSON dictionaries (zh-CN/zh-TW/en/ja/ko/es/fr/de)
├── prompts/
│   ├── combined.md         # Single-call title + next-prompt prediction rules
│   ├── suggest.md          # Suggestions-only prediction rules
│   └── naming.md           # Title-only naming rules
├── skills/
│   └── agy-title/          # Built-in auto-naming management Skill
├── src/
│   ├── config.mjs          # Unified flat config, targeted sync & model allowlist
│   ├── i18n.mjs            # Locale detection, fallback & translation engine
│   ├── migration.mjs       # Safe idempotent migration & legacy agy-title handoff
│   ├── usage-ledger.mjs    # Lightweight model usage ledger
│   ├── hook.mjs            # Stop Hook, 3-mode router, background worker & legacy CLI passthrough
│   ├── cli.mjs             # Unified CLI entry point (including title subcommands)
│   ├── predictor.mjs       # Sandboxed agy CLI runner (3 modes + independent fallback)
│   ├── title-sync.mjs      # Full title engine, title_states/ isolation & dual-channel write-back
│   ├── storage.mjs         # Thread index (up to 20), file locks & atomic state persistence
│   ├── transcript.mjs      # transcript.jsonl parsing, dedupe fingerprints & subagent filtering
│   ├── overlay.mjs         # macOS overlay process lifecycle manager
│   ├── tmux.mjs            # Linux/Debian tmux safe injection & clipboard fallback
│   ├── tui.mjs             # Terminal companion TUI (split / popup)
│   └── mcp-server.mjs      # MCP stdio server & ui:// resource host
├── ui/
│   ├── build.mjs           # esbuild single-file bundler -> dist/panel.html
│   └── src/                # Sidebar MCP App frontend (HTML/CSS/TS, incl. i18n)
├── overlay/
│   ├── build.mjs           # Swift compiler, offline plugin-bundle packer & codesigner -> NextPrompt.app
│   ├── assets/             # 4-pet AppIcon.icns & template logo assets
│   └── src/                # macOS native dual overlay (main.swift + Core/ incl. I18n & PluginInstaller + Views/ + Controller/)
└── tests/
    ├── backend.test.mjs        # Backend flow, overlay sync & MCP stdio protocol tests
    ├── i18n.test.mjs           # 8-locale key parity, static reference scan, fallback & UI/TUI i18n tests
    ├── title-engine.test.mjs   # Title engine, 3-mode gating, migration & subagent filtering tests
    ├── tui-tmux.test.mjs       # Terminal companion TUI & tmux safe injection tests
    └── usage-ledger.test.mjs   # Usage ledger recording & aggregation tests
```

## Development & Testing

```bash
npm run build:ui
npm run build:overlay
npm test
```

Tests automatically set `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1` so no desktop overlay window is launched during test runs. Runtime configuration and cache are stored under `~/.gemini/antigravity/plugin_data/next-prompt/`.

## License & Acknowledgments

- Licensed under the [GNU General Public License v3.0](./LICENSE) (GPL-3.0).
- The 4-mascot pixel sprites and pose rigs in the macOS overlay are adapted from [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism) (GPL-3.0).
