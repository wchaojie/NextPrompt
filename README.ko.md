# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | **한국어** | [Español](./README.es.md) | [Français](./README.fr.md) | [Deutsch](./README.de.md)

Antigravity 데스크톱 앱, IDE 및 `agy` CLI를 위한 통합 어시스턴트 플러그인(플러그인 ID: `next-prompt`, `v0.2.0`)입니다. **다음 프롬프트 제안 예측**과 **백그라운드 대화 제목 자동 지정 엔진**(사용량 원장 및 내장 `agy-title` Skill 포함)을 단일 Node.js 플러그인으로 통합했습니다. 각 대화 턴이 끝날 때마다 단일 `Stop` Hook이 토글 설정에 따라 **통합 모드(제안 + 제목)**, **제안 전용 모드**, **제목 전용 모드**로 자동 라우팅되며, 사이드바 MCP App 패널, macOS 네이티브 듀얼 플로팅 오버레이(`NextPrompt.app`), 터미널용 `tmux` 컴패니언 TUI를 제공합니다.

## 주요 기능

### 1. 단일 `Stop` Hook 3모드 라우팅 및 물리적 상태 분리
- **독립적인 주/종 토글 제어**: 프롬프트 제안(`enabled`, 데스크톱/IDE/CLI를 항상 함께 감지)과 대화 자동 제목 지정(`titleEnabled` + `titleEnableCli`)을 서로 독립적으로 제어합니다. 기본값에서는 데스크톱/IDE/CLI 모두 **단일 통합 호출**(`prompts/combined.md` + `gemini-helium-low`)을 사용하며, 제안을 일시 중지하면 자동 제목 지정이 끊김 없이 **제목 전용 모드**(`prompts/naming.md` + `gemini-helium-low`, 제안 캐시 기록 및 오버레이 실행 없음)로 전환됩니다.
- **완전한 제목 보호 엔진**: 8개 카테고리 이모지 형식 검증, 외부 이름 변경 시 자동 잠금, 단순 응답/인사에 대한 모델 호출 건너뛰기, 구버전 제목 마이그레이션, 3개 소스 중복 회피 및 재시도(`combined` 모드에서는 제안을 먼저 `ready`로 저장해 UI 대기를 해제), 크로스 클라이언트 RPC 게이팅, SQLite `fail-closed` 보호, 이중 채널 쓰기, Hook/Worker 이중 계층 서브에이전트 자동 필터링을 포함합니다.
- **휘발성 데이터와 영구 데이터의 물리적 분리**: 제안 캐시는 `threads/`와 `index.json`에 저장되어 오버레이에서 원클릭으로 비울 수 있으며, 수동 제목 잠금과 기준선 데이터는 `title_states/`에 분리 저장되므로 기록을 삭제해도 고정된 제목 잠금은 해제되지 않습니다.
- **통합 사용량 원장 및 멱등 마이그레이션**: 모든 독립 경량 모델 호출은 UTC 날짜별로 `usage/YYYY-MM-DD.jsonl`에 기록됩니다(대화 본문은 저장하지 않음). 기존 `agy-next-prompt` / `agy-title` 사용자는 업그레이드 후 첫 실행 시 잠금 상태, 사용량, 설정을 자동으로 인계받으며 기존 디렉터리는 삭제되지 않습니다.

### 2. 사이드바 패널 (MCP App)
Antigravity 오른쪽 보조 패널에서 **Next Prompt**(`open_next_prompt`)를 열 수 있습니다.
- **원클릭 전송**: 공식 `app.sendMessage()`를 호출해 현재 대화로 바로 전송합니다.
- **수정 후 전송**: 인라인 편집창을 열어 다듬은 뒤 `Cmd/Ctrl + Enter`로 전송합니다(패널 내에서 `Tab` 키를 누르면 첫 번째 제안을 빠르게 편집할 수 있습니다).
- **원클릭 복사**: 클립보드에 복사해 메인 입력창에서 수정할 수 있습니다.
- **대화 전환 및 설정 드로어**: 자동 예측, 통합 제목 유지, 오버레이 반투명 유리, CLI 지원, 인터페이스 언어, 모델 선택, 할당량 새로고침 주기, 전역 단축키, 제안 개수(`1–3`)를 언제든 조정할 수 있습니다.

### 3. macOS 네이티브 듀얼 플로팅 오버레이 (`NextPrompt.app`)
Antigravity Overview 사이드바와 조화를 이루는 플랫 인디고 그레이 글래스 스타일과 포커스를 빼앗지 않는 패널(`NonActivatingPanel`)로 구현되었으며, 위치를 개별 기억하는 두 개의 독립 창으로 구성됩니다.
- **독립 테두리 없는 픽셀 데스크톱 펫**: 불게, 보라 고양이, 흰 용, 파란 고래 등 4종의 픽셀 마스코트와 다양한 애니메이션 포즈를 제공합니다. 우클릭 메뉴에서 마스코트 변경, 포즈 미리보기, 종료가 가능하며 상태가 바뀔 때 머리 위에 3초간 상태 말풍선이 표시됩니다. 클릭하면 제안 패널을 펼치거나 접고, 드래그해 패널 가장자리에 붙이거나 원하는 위치에 저장할 수 있습니다.
- **독립 제안 오버레이 패널**:
  - **상단 툴바**: 왼쪽에 상태 연동 미니 로고, 이전/다음 기록 이동 버튼, 상시 페이지 표시(예: `1/4`), 기록 비우기 버튼을 배치했습니다. 오른쪽에는 손쉬운 사용 권한 알림(미허용 시 표시), 자동 예측 일시 중지/재개, 재생성, 컴팩트 모드, 테마 전환, 가로/세로 레이아웃 전환, 항상 위 고정 핀, 드래그 잠금, 설정 화면, 접기, 닫기 버튼이 있습니다.
  - **기록 대화 목록**: `APP / CLI / IDE` 탭별로 대화 제목과 상대/시각 타임스탬프(예: `방금`, `2분 전`, `21:47`)를 표시합니다. 생성 중에는 기존 제목을 주황색 굵은 글씨로 강조 표시하고, 실패 시 오른쪽에 재시도/삭제 버튼을 제공하며 서브에이전트 스레드는 자동 제외합니다.
  - **빠른 상호작용**: 카드 본문을 클릭하면 입력창에 원클릭으로 채워지며, 길어서 줄임표(`...`) 처리된 프롬프트는 마우스를 올리면 여러 줄 툴팁으로 전문을 확인할 수 있습니다. 오른쪽 버튼으로 채우기 후 즉시 전송(`Cmd+V` + `Return`)하거나 복사할 수 있습니다. 전송하면 패널이 부드럽게 접히고, 복사/채우기만 수행하면 열린 상태를 유지하며, 새 제안이 완료되면 자동으로 펼쳐져 최신 대화로 전환됩니다.
  - **내장 설정 화면**: 인터페이스 언어, 제안 개수, 예측 모델, 할당량 새로고침 주기, 활성 APP 대화 동기화, 실시간 반투명 블러 및 투명도, UI 배율(`80%–120%`), Antigravity 플러그인 설치 상태, 기록 전체 삭제, 사용자 지정 전역 단축키 녹화를 지원하며 하단에 앱 버전을 표시합니다.
  - **단독 배포 및 원클릭 오프라인 설치**: 빌드 시 `node_modules`가 필요 없는 `plugin-bundle`(단일 번들 `dist/mcp-server.mjs` 및 `dist/panel.html` 포함)을 `NextPrompt.app/Contents/Resources/`에 내장합니다. 플러그인 없이 `NextPrompt.app`만 실행한 경우 오버레이와 설정 화면에서 `~/.gemini/config/plugins/next-prompt`로 원클릭 오프라인 설치를 안내합니다(안정적인 절대 `node` 경로를 자동 탐색해 `mcp_config.json`에 기록).

#### 전역 단축키 (macOS 오버레이)

오버레이는 Quartz `CGEvent.tapCreate`를 사용해 왼쪽/오른쪽 하드웨어 `Command` 키를 구분합니다. 아래 기본 단축키는 모두 오버레이 설정 화면에서 직접 녹화해 변경할 수 있습니다. 기본적으로 `1 / 2 / 3`은 **왼쪽 또는 오른쪽 `Command`** 모두 허용하며, 나머지 제어 단축키는 **오른쪽 `Command`만** 가로채므로 왼쪽 `Command + A / C / I / R / H` 같은 표준 시스템 단축키와 충돌하지 않습니다.

| 단축키 | 적용 Command | 동작 | 미가로채기 쪽 동작 |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **왼쪽 또는 오른쪽 `Command`** | 제안 `1 / 2 / 3` 입력(자동 전송 안 함, 오버레이 유지) | — |
| `오른쪽 Cmd + A / C / I` | 오른쪽 `Command`만 | `APP / CLI / IDE` 탭 전환(접혀 있으면 자동 펼침) | 왼쪽 `Cmd + A / C / I` 유지 |
| `오른쪽 Cmd + ← / →` | 오른쪽 `Command`만 | 현재 탭의 이전/최신 기록 탐색 | 왼쪽 `Cmd + ← / →` 줄 처음/끝 |
| `오른쪽 Cmd + Delete (⌫)` | 오른쪽 `Command`만 | 현재 탭 기록 비우기 확인 말풍선 열기 | 왼쪽 `Cmd + ⌫` 줄 삭제 |
| `오른쪽 Cmd + P` | 오른쪽 `Command`만 | 백그라운드 자동 예측 일시 중지/재개 | 왼쪽 `Cmd + P` 인쇄/명령 팔레트 |
| `오른쪽 Cmd + R` | 오른쪽 `Command`만 | 현재 대화 제안 재생성 | 왼쪽 `Cmd + R` 새로고침 |
| `오른쪽 Cmd + M` | 오른쪽 `Command`만 | 컴팩트 모드 전환(1개 / 전체 목록) | 왼쪽 `Cmd + M` 최소화 |
| `오른쪽 Cmd + L` | 오른쪽 `Command`만 | 가로/세로 레이아웃 전환 | 왼쪽 `Cmd + L` 주소창 포커스 |
| `오른쪽 Cmd + D` | 오른쪽 `Command`만 | 외관 모드 순환(시스템 / 라이트 / 다크) | 왼쪽 `Cmd + D` 북마크/다중 커서 |
| `오른쪽 Cmd + T` | 오른쪽 `Command`만 | 항상 위 고정 전환(모든 데스크톱 / Antigravity 추종) | 왼쪽 `Cmd + T` 새 탭 |
| `오른쪽 Cmd + H` | 오른쪽 `Command`만 | 오버레이 창 접기/펼치기 | 왼쪽 `Cmd + H` 앱 숨기기 |

> 참고: `×`(오버레이 종료)는 실수로 종료되는 것을 방지하기 위해 의도적으로 전역 단축키를 지정하지 않았습니다.

> 팁:
> - 전역 키 감지는 **손쉬운 사용** 권한이 필요합니다(일부 macOS 버전에서는 활성 `.keyDown` 탭을 위해 **입력 모니터링** 권한도 필요할 수 있습니다). 손쉬운 사용 권한은 재시작 없이 즉시 적용되며, 입력 모니터링 권한을 추가한 경우 오버레이를 한 번 재시작해야 합니다.
> - 입력 동작 시 물리 `Command` 키가 놓일 때까지(최대 `250ms`) 대기해 `Cmd+A / Cmd+V` 간섭을 방지하고, 길게 누를 때 발생하는 반복 키 이벤트를 차단합니다.

### 4. 다국어 인터페이스 지원 (8개 언어)
- macOS 오버레이, 사이드바 MCP App 패널, CLI, `tmux` 컴패니언 TUI 전반에서 **영어(`en`), 중국어 간체(`zh-CN`), 중국어 번체(`zh-TW`), 일본어(`ja`), 한국어(`ko`), 스페인어(`es`), 프랑스어(`fr`), 독일어(`de`)** 8개 언어를 지원합니다.
- 기본값은 `language: "auto"`로 시스템 로캘을 자동 감지하며(지원되지 않는 언어는 영어로 폴백), 사이드바 설정 드로어, macOS 오버레이 설정 화면, CLI(`config --language <코드>`), 또는 `tmux` TUI의 `L` 키로 재시작 없이 즉시 전환할 수 있습니다.

## 요구 사항 및 설치

요구 사항:
- **Node.js `>= 22.13.0`**(플래그 없이 내장 `node:sqlite` 사용: 서브에이전트 필터링, 중복 검사, IDE 감지, 임시 세션 정리)
- **플랫폼**: macOS / POSIX 셸 환경(네이티브 오버레이는 macOS 12.0+ Universal 지원)
- 인증된 **`agy` CLI** 및 Antigravity
- 소스에서 macOS 오버레이를 빌드하려면 Xcode Command Line Tools(`/usr/bin/swiftc`, `/usr/bin/codesign`) 필요

### 방법 A: 사전 빌드된 오프라인 패키지 사용 (권장)

[GitHub Releases](https://github.com/wchaojie/NextPrompt/releases)에서 플랫폼에 맞는 패키지를 다운로드합니다.

- **macOS (Apple Silicon & Intel Universal)**:
  1. `NextPrompt-v0.2.0-macos-universal.dmg`(또는 `.zip`)를 다운로드해 `NextPrompt.app`을 `/Applications`로 드래그합니다.
  2. 오픈소스 빌드는 Apple 공증이 되어 있지 않으므로 첫 실행 시 Gatekeeper가 차단하면 격리 속성을 제거한 뒤 실행합니다.
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. 오버레이 화면에서 **원클릭 설치**를 클릭하면 `node_modules` 없는 내장 플러그인이 `~/.gemini/config/plugins/next-prompt`에 배포됩니다. 이후 Antigravity를 재시작하거나 새로고침하세요.

- **Linux / Debian (`tmux`) 또는 수동 오프라인 배포**:
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### 방법 B: 소스에서 빌드 및 설치

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # macOS 전용; /Applications/NextPrompt.app 설치 및 오프라인 plugin-bundle 내장
```

Antigravity 전역 플러그인 디렉터리에 설치합니다(하나 선택):

```bash
# 방법 1: CLI 설치
agy plugin install .
# 방법 2: 전체 디렉터리 복사(빌드된 dist/ 및 node_modules/ 포함)
cp -R . ~/.gemini/config/plugins/next-prompt
# 방법 3(macOS 권장): /Applications/NextPrompt.app 실행 후 원클릭 설치 클릭(node_modules 불필요)
```

### Node 경로 안내 (`fnm` / `nvm` 사용자)

GUI로 실행된 Antigravity 호스트는 셸 초기화에서 주입되는 `fnm` / `nvm` PATH를 상속하지 못할 수 있습니다. MCP Server가 시작되지 않으면 설치된 `mcp_config.json`의 `"command": "node"`를 안정적인 절대 `node` 경로(예: `~/.local/share/fnm/aliases/default/bin/node`, 임시 multishell 경로 제외)로 변경하세요. macOS 원클릭 설치는 이를 자동으로 구성합니다.

### macOS 손쉬운 사용 권한 (입력 / 자동 전송)

1. 권한이 없으면 제안 클릭 시 안전하게 클립보드 복사로 폴백되며, 툴바에 주황색 방패 알림이 표시됩니다.
2. **시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용**(전역 단축키 필요 시 **입력 모니터링** 포함)에 `/Applications/NextPrompt.app`을 추가하고 활성화합니다.
3. `overlay/build.mjs`는 재빌드 후에도 권한이 유지되도록 로컬 고정 코드 서명 인증서 `"NextPrompt Local Code Signing"`(또는 `OVERLAY_CODESIGN_IDENTITY`)을 우선 사용하며, 없으면 ad-hoc 서명으로 폴백합니다.

## 주요 CLI 명령어

통합 진입점은 `src/cli.mjs`입니다(`src/hook.mjs`도 모든 기존 하위 명령에 대해 하위 호환을 유지합니다).

```bash
node ./src/cli.mjs doctor               # 환경(sqliteOk, 구 플러그인 잔여), 설정, tmux 및 오버레이 상태 점검
node ./src/cli.mjs status               # 최근 대화, 예측 및 추적 중인 제목 상태 조회
node ./src/cli.mjs suggest <CID> --force # 지정 대화의 제안 강제 재생성
node ./src/cli.mjs config --overlay false  # 헤드리스 Linux/Debian에서 오버레이 비활성화
node ./src/cli.mjs config --language ko # 인터페이스 언어 설정 (auto|zh-CN|zh-TW|en|ja|ko|es|fr|de)
node ./src/cli.mjs tui                  # 터미널 컴패니언 TUI 실행 (상시 분할 모드)
node ./src/cli.mjs tui --popup --pane %3 # 대상 tmux pane에 바인딩된 팝업 모드로 TUI 실행
node ./src/cli.mjs inject 1 --pane %3   # 제안 1번을 대상 tmux pane에 안전하게 입력 (--send 추가 시 전송)
node ./src/cli.mjs overlay start        # macOS 네이티브 오버레이 시작
node ./src/cli.mjs overlay stop         # macOS 네이티브 오버레이 중지
node ./src/cli.mjs overlay status       # 오버레이 프로세스 상태 확인

# 대화 제목 자동 지정 관리 (내장 skills/agy-title로도 자연어 실행 가능)
node ./src/cli.mjs title status         # 제목 설정, 추적 개수 및 최근 5건 감사 로그 확인
node ./src/cli.mjs title usage          # 최근 30일 경량 모델 사용량 집계(합계/모델/용도별)
node ./src/cli.mjs title rename         # 현재 대화 새 제목 미리보기 (--apply 추가 시 반영)
node ./src/cli.mjs title lock           # 현재 대화 제목 고정 (unlock으로 해제)
node ./src/cli.mjs title pause          # 전역 자동 제목 지정 일시 중지 (resume으로 재개)
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian `tmux` 컴패니언 TUI

데스크톱 환경이 없는 Debian / Linux 서버나 SSH 환경에서도 네이티브 빌드 의존성 없이 사용할 수 있습니다.

1. CLI 예측을 켜고 macOS 오버레이를 끕니다.
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. 상시 분할 또는 단축키 팝업(`~/.tmux.conf`, 팝업은 `tmux >= 3.2` 필요)을 설정합니다.
   ```bash
   # 하단 상시 분할
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # 화면 점유 없는 팝업 및 포커스 이동 없는 입력
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **언어 전환**: TUI 화면에서 `L` 키를 누르면 지원 언어를 순환 전환할 수 있습니다.
   - **안전 가드 및 폴백**: 입력 전 대상 pane이 살아 있고 포그라운드 프로세스가 `agy`인지 확인합니다(`AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS`로 허용 목록 확장 또는 `--force-pane`으로 우회 가능). 조건에 맞지 않으면 OSC 52(SSH 환경 지원) 또는 `wl-copy`/`xclip` 클립보드 복사로 안전하게 폴백합니다.

## 디렉터리 구조

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 라이선스
├── README.md               # 기본 문서 (English)
├── README.zh-CN.md         # 중국어 간체 문서
├── README.zh-TW.md         # 중국어 번체 문서
├── README.ja.md            # 일본어 문서
├── README.ko.md            # 한국어 문서
├── README.es.md            # 스페인어 문서
├── README.fr.md            # 프랑스어 문서
├── README.de.md            # 독일어 문서
├── plugin.json             # 플러그인 매니페스트
├── hooks.json              # Stop 라이프사이클 훅 설정
├── mcp_config.json         # MCP Server 설정 (next-prompt_next_prompt)
├── package.json            # 의존성, 빌드 및 테스트 스크립트
├── assets/logo.png         # 플러그인 아이콘
├── locales/                # 8개 언어 단일 소스 로캘 사전 JSON (zh-CN/zh-TW/en/ja/ko/es/fr/de)
├── prompts/
│   ├── combined.md         # 단일 호출 제목 + 다음 프롬프트 예측 규칙
│   ├── suggest.md          # 제안 전용 예측 규칙
│   └── naming.md           # 제목 전용 지정 규칙
├── skills/
│   └── agy-title/          # 내장 대화 자동 제목 관리 Skill
├── src/
│   ├── config.mjs          # 통합 플랫 설정, 타깃 동기화 및 모델 허용 목록
│   ├── i18n.mjs            # 로캘 감지, 폴백 및 번역 엔진
│   ├── migration.mjs       # 안전한 멱등 마이그레이션 및 기존 agy-title 인계
│   ├── usage-ledger.mjs    # 경량 모델 사용량 원장
│   ├── hook.mjs            # Stop Hook, 3모드 라우터, 백그라운드 워커 및 레거시 CLI 패스스루
│   ├── cli.mjs             # 통합 CLI 진입점 (title 하위 명령 포함)
│   ├── predictor.mjs       # 샌드박스 격리 agy CLI 실행기 (3모드 + 독립 폴백)
│   ├── title-sync.mjs      # 전체 제목 엔진, title_states/ 분리 및 이중 채널 쓰기
│   ├── storage.mjs         # 대화 인덱스(최대 20개), 파일 잠금 및 원자적 상태 저장
│   ├── transcript.mjs      # transcript.jsonl 파싱, 중복 방지 지문 및 서브에이전트 필터링
│   ├── overlay.mjs         # macOS 오버레이 프로세스 라이프사이클 관리
│   ├── tmux.mjs            # Linux/Debian tmux 안전 입력 및 클립보드 폴백
│   ├── tui.mjs             # 터미널 컴패니언 TUI (분할 / 팝업)
│   └── mcp-server.mjs      # MCP stdio 서버 및 ui:// 리소스 호스트
├── ui/
│   ├── build.mjs           # esbuild 단일 파일 번들러 -> dist/panel.html
│   └── src/                # 사이드바 MCP App 프론트엔드 (HTML/CSS/TS, i18n 포함)
├── overlay/
│   ├── build.mjs           # Swift 컴파일러, 오프라인 plugin-bundle 패키저 및 코드 서명 -> NextPrompt.app
│   ├── assets/             # 4마스코트 AppIcon.icns 및 템플릿 로고 리소스
│   └── src/                # macOS 네이티브 듀얼 오버레이 (main.swift + Core/ incl. I18n & PluginInstaller + Views/ + Controller/)
└── tests/
    ├── backend.test.mjs        # 백엔드 흐름, 오버레이 동기화 및 MCP stdio 프로토콜 테스트
    ├── i18n.test.mjs           # 8개 언어 키 정합성, 정적 참조 검사, 폴백 및 UI/TUI i18n 테스트
    ├── title-engine.test.mjs   # 제목 엔진, 3모드 게이팅, 마이그레이션 및 서브에이전트 필터링 테스트
    ├── tui-tmux.test.mjs       # 터미널 컴패니언 TUI 및 tmux 안전 입력 테스트
    └── usage-ledger.test.mjs   # 사용량 원장 기록 및 집계 테스트
```

## 개발 및 테스트

```bash
npm run build:ui
npm run build:overlay
npm test
```

테스트는 자동으로 `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1`을 설정하므로 실행 중 실제 데스크톱 오버레이 창이 뜨지 않습니다. 런타임 설정과 캐시는 `~/.gemini/antigravity/plugin_data/next-prompt/`에 저장됩니다.

## 라이선스 및 감사의 글

- 본 프로젝트는 [GNU General Public License v3.0](./LICENSE)(GPL-3.0) 라이선스를 따릅니다.
- macOS 오버레이의 4종 픽셀 마스코트 스프라이트와 포즈 리그는 [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism)(GPL-3.0)에서 각색했습니다.
