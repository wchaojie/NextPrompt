# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | [한국어](./README.ko.md) | [Español](./README.es.md) | [Français](./README.fr.md) | **Deutsch**

Ein einheitliches Assistenten-Plugin für Antigravity Desktop, IDE und `agy` CLI (Plugin-ID: `next-prompt`, `v0.2.0`). Es vereint **Vorschlagsvorhersage für den nächsten Prompt** und **automatische Konversationsbenennung im Hintergrund** (einschließlich Nutzungsprotokoll und integrierter `agy-title`-Skill) in einem einzigen Node.js-Plugin. Nach jedem Gesprächszug routet ein einziger `Stop`-Hook dynamisch zwischen **Kombimodus (Vorschläge + Titel)**, **Nur-Vorschläge-Modus** und **Nur-Titel-Modus**, ergänzt durch ein Seitenleisten-Panel (MCP App), ein natives macOS-Dual-Overlay (`NextPrompt.app`) und eine Terminal-Begleit-TUI für `tmux`.

## Hauptfunktionen

### 1. Einheitliches `Stop`-Hook-Routing & physische Zustandstrennung
- **Orthogonale Haupt-/Nebenschalter**: Prompt-Vorschläge (`enabled`, überwacht automatisch Desktop, IDE und CLI) und automatische Titelvergabe (`titleEnabled` + `titleEnableCli`) lassen sich unabhängig steuern. Standardmäßig nutzen Desktop, IDE und CLI den **Kombimodus in einem Aufruf** (`prompts/combined.md` + `gemini-helium-low`). Beim Pausieren der Vorschläge wechselt die Titelautomatik nahtlos in den **Nur-Titel-Modus** (`prompts/naming.md` + `gemini-helium-low`, ohne Vorschlags-Cache oder Overlay-Start).
- **Vollständige Titelschutz-Engine**: Beinhaltet Emoji-Formatprüfung in 8 Kategorien, automatische Sperrung nach externem Umbenennen, Überspringen trivialer Bestätigungen/Begrüßungen ohne Modellaufruf, Migration älterer Titelformate, Duplikatsvermeidung aus 3 Quellen mit Wiederholungsversuch (schreibt im `combined`-Modus zuerst `ready`-Vorschläge, um die UI nicht zu blockieren), clientübergreifendes RPC-Gating, SQLite-`fail-closed`-Schutz, Zweikanal-Rückschreibung sowie zweistufige Subagent-Filterung in Hook und Worker.
- **Physische Trennung flüchtiger und persistenter Daten**: Der Vorschlags-Cache liegt in `threads/` und `index.json` (per Klick im Overlay leerbar), während manuelle Titelsperren und Basisdaten getrennt in `title_states/` gespeichert werden – das Leeren des Verlaufs entsperrt niemals angepinnte Titel.
- **Einheitliches Nutzungsprotokoll & idempotente Migration**: Jeder eigenständige Leichtgewichts-Modellaufruf wird nach UTC-Datum in `usage/YYYY-MM-DD.jsonl` protokolliert (ohne Gesprächsinhalte zu speichern). Bestehende Nutzer der Vorgänger-Plugins `agy-next-prompt` / `agy-title` übernehmen beim ersten Start automatisch Sperren, Nutzungsdaten und Konfiguration, ohne alte Verzeichnisse zu löschen.

### 2. Seitenleisten-Panel (MCP App)
Öffne **Next Prompt** in der rechten Seitenleiste von Antigravity (`open_next_prompt`):
- **Ein-Klick-Senden**: Ruft `app.sendMessage()` auf und sendet direkt in die aktive Konversation.
- **Bearbeiten & Senden**: Klappe die Inline-Bearbeitung auf und sende mit `Cmd/Ctrl + Enter` (drücke `Tab` im Panel, um den ersten Vorschlag schnell anzupassen).
- **Ein-Klick-Kopieren**: Kopiert den Text zur manuellen Nachbearbeitung in die Zwischenablage.
- **Thread-Wechsler & Einstellungsbereich**: Konfiguriere automatische Vorhersage, kombinierte Titelpflege, Milchglas-Effekt, CLI-Unterstützung, Oberflächensprache, Modellwahl, Kontingent-Aktualisierungsintervall, globale Tastenkürzel und Vorschlagsanzahl (`1–3`).

### 3. Natives macOS-Dual-Overlay (`NextPrompt.app`)
Gestaltet im flachen Indigograu-Glasstil passend zur Antigravity-Overview-Seitenleiste mit nicht-fokussierenden Fenstern (`NonActivatingPanel`), bestehend aus zwei unabhängig positionierbaren Fenstern:
- **Eigenständiges rahmenloses Pixel-Desktop-Maskottchen**: 4 wählbare Pixel-Maskottchen (Feuerkrabbe, Lila Katze, Weißer Drache, Blauer Wal) mit animierten Posen. Rechtsklick zum Wechseln des Maskottchens, für die Posenvorschau oder zum Beenden; zeigt bei Statuswechseln eine 3-Sekunden-Statusblase über dem Maskottchen; Klick klappt das Panel auf/zu, Ziehen dockt es an oder speichert seine Position.
- **Eigenständiges Vorschlags-Overlay-Panel**:
  - **Obere Werkzeugleiste**: Links statussynchrones Mini-Logo, Verlauf zurück/vor, dauerhafte Seitenanzeige (z. B. `1/4`) und Leeren-Schaltfläche; rechts Bedienungshilfen-Hinweis (falls Berechtigung fehlt), Pause/Fortsetzen, Neu generieren, Kompaktmodus, Designwechsel, horizontales/vertikales Layout, Immer-im-Vordergrund-Pin, Zieh-Sperre, Einstellungsansicht, Minimieren und Schließen.
  - **Verlaufsliste**: Gruppiert Sitzungen nach `APP / CLI / IDE` mit relativen/Uhrzeit-Zeitstempeln (z. B. `Gerade eben`, `Vor 2 Min.`, `21:47`). Hält den ursprünglichen Titel während der Generierung fett orange hervorgehoben, bietet bei Fehlern Schaltflächen zum Wiederholen/Löschen und filtert Subagent-Threads automatisch heraus.
  - **Schnellinteraktionen**: Klick auf den Kartentext fügt ihn direkt in das Eingabefeld ein; beim Überfahren gekürzter langer Prompts zeigt ein mehrzeiliger Tooltip den vollständigen Text; rechte Schaltflächen fügen ein und senden (`Cmd+V` + `Return`) oder kopieren. Nach dem Senden klappt das Panel sanft ein, während Kopieren/Einfügen es geöffnet lässt; neu erzeugte Vorschläge klappen das Panel automatisch auf und wechseln zum neuesten Thread.
  - **Integrierte Einstellungsansicht**: Konfiguriert Oberflächensprache, Vorschlagsanzahl, Vorhersagemodell, Kontingent-Aktualisierungsintervall, Synchronisation mit der aktiven APP-Konversation, Live-Milchglas & Transparenz, UI-Skalierung (`80%–120%`), Antigravity-Plugin-Installationsstatus, Verlaufsbereinigung, benutzerdefinierte globale Tastenkürzel-Aufnahme und zeigt unten die App-Version an.
  - **Eigenständige Verteilung & Ein-Klick-Offline-Installation**: Integriert ein `node_modules`-freies `plugin-bundle` (inkl. Einzeldatei-`dist/mcp-server.mjs` und `dist/panel.html`) in `NextPrompt.app/Contents/Resources/`. Läuft `NextPrompt.app` ohne installiertes Plugin, bieten Overlay und Einstellungen die Ein-Klick-Offline-Installation nach `~/.gemini/config/plugins/next-prompt` an (inkl. automatischer Auflösung eines stabilen absoluten `node`-Pfads in `mcp_config.json`).

#### Globale Tastenkürzel (macOS-Overlay)

Das Overlay nutzt Quartz `CGEvent.tapCreate`, um die linke und rechte Hardware-`Command`-Taste zu unterscheiden. Alle Standardbelegungen lassen sich in den Overlay-Einstellungen per Live-Aufnahme anpassen. Standardmäßig akzeptieren `1 / 2 / 3` **sowohl linkes als auch rechtes `Command`**, während Steuerkürzel nur **rechtes `Command`** abfangen – gewohnte Kürzel mit linkem `Command + A / C / I / R / H` bleiben unangetastet:

| Tastenkürzel | Aktives Command | Aktion | Verhalten der nicht abgefangenen Seite |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **Linkes oder rechtes `Command`** | Vorschlag `1 / 2 / 3` einfügen (Overlay bleibt offen, kein Auto-Senden) | — |
| `Rechtes Cmd + A / C / I` | Nur rechtes `Command` | Zu Tab `APP / CLI / IDE` wechseln (klappt bei Bedarf auf) | Linkes `Cmd + A / C / I` unverändert |
| `Rechtes Cmd + ← / →` | Nur rechtes `Command` | Im aktuellen Tab zu älterem / neuerem Verlauf blättern | Linkes `Cmd + ← / →` Zeilenanfang/-ende |
| `Rechtes Cmd + Delete (⌫)` | Nur rechtes `Command` | Bestätigungsblase zum Leeren des aktuellen Tab-Verlaufs öffnen | Linkes `Cmd + ⌫` Zeile löschen |
| `Rechtes Cmd + P` | Nur rechtes `Command` | Automatische Hintergrundvorhersage pausieren / fortsetzen | Linkes `Cmd + P` Drucken / Befehlspalette |
| `Rechtes Cmd + R` | Nur rechtes `Command` | Vorschläge für aktuelle Konversation neu generieren | Linkes `Cmd + R` Neu laden |
| `Rechtes Cmd + M` | Nur rechtes `Command` | Kompaktmodus umschalten (1 Eintrag / volle Liste) | Linkes `Cmd + M` Minimieren |
| `Rechtes Cmd + L` | Nur rechtes `Command` | Horizontales / vertikales Layout umschalten | Linkes `Cmd + L` Adressleiste fokussieren |
| `Rechtes Cmd + D` | Nur rechtes `Command` | Erscheinungsbild wechseln (System / Hell / Dunkel) | Linkes `Cmd + D` Lesezeichen / Mehrfachcursor |
| `Rechtes Cmd + T` | Nur rechtes `Command` | Immer-im-Vordergrund umschalten (alle Spaces / Antigravity folgen) | Linkes `Cmd + T` Neuer Tab |
| `Rechtes Cmd + H` | Nur rechtes `Command` | Overlay-Fenster einklappen / aufklappen | Linkes `Cmd + H` App ausblenden |

> Hinweis: `×` (Overlay beenden) ist absichtlich keinem globalen Tastenkürzel zugeordnet, um versehentliches Beenden zu vermeiden.

> Tipps:
> - Das globale Abfangen von Tasten erfordert die Berechtigung **Bedienungshilfen** (und unter manchen macOS-Versionen zusätzlich **Eingabeüberwachung** für aktive `.keyDown`-Taps). Bedienungshilfen wirken sofort ohne Neustart; nach Gewährung der Eingabeüberwachung muss das Overlay einmal neu gestartet werden.
> - Beim Einfügen wird auf das Loslassen der physischen `Command`-Taste gewartet (bis `250ms`), um `Cmd+A / Cmd+V` nicht zu stören, und Tastenwiederholungen werden unterdrückt.

### 4. Mehrsprachige Oberfläche (8 Sprachen)
- Unterstützt 8 Oberflächensprachen im macOS-Overlay, im MCP-App-Seitenpanel, in der CLI und in der `tmux`-TUI: **Englisch (`en`), Chinesisch vereinfacht (`zh-CN`), Chinesisch traditionell (`zh-TW`), Japanisch (`ja`), Koreanisch (`ko`), Spanisch (`es`), Französisch (`fr`) und Deutsch (`de`)**.
- Standardmäßig ist `language: "auto"` aktiv, wodurch die Systemsprache automatisch erkannt wird (Fallback auf Englisch bei nicht unterstützter Sprache). Ein Live-Wechsel ohne Neustart ist über die Seitenleisten-Einstellungen, die macOS-Overlay-Einstellungen, die CLI (`config --language <Code>`) oder die Taste `L` in der `tmux`-TUI möglich.

## Voraussetzungen & Installation

Voraussetzungen:
- **Node.js `>= 22.13.0`** (integriertes `node:sqlite` ohne Flags für Subagent-Filterung, Duplikatsprüfung, IDE-Erkennung und Bereinigung temporärer Sitzungen)
- **Plattform**: macOS / POSIX-Shell-Umgebungen (macOS 12.0+ Universal für das native Overlay)
- Authentifizierte **`agy` CLI** und Antigravity
- Für den Build des macOS-Overlays aus den Quellen sind Xcode Command Line Tools (`/usr/bin/swiftc`, `/usr/bin/codesign`) erforderlich

### Option A: Vorgefertigte Offline-Pakete (empfohlen)

Download über [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases):

- **macOS (Apple Silicon & Intel Universal)**:
  1. Lade `NextPrompt-v0.2.0-macos-universal.dmg` (oder `.zip`) herunter und ziehe `NextPrompt.app` in `/Applications`.
  2. Da der Open-Source-Build nicht von Apple notarisiert ist, entferne beim ersten Start das Quarantäne-Attribut, falls Gatekeeper die App blockiert:
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. Klicke im Overlay auf **1-Klick-Installation**, um das integrierte `node_modules`-freie Plugin nach `~/.gemini/config/plugins/next-prompt` zu installieren, und lade/starte Antigravity anschließend neu.

- **Linux / Debian (`tmux`) oder manuelle Offline-Installation**:
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### Option B: Aus dem Quellcode bauen

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # Nur macOS; installiert nach /Applications/NextPrompt.app inkl. integriertem plugin-bundle
```

Installiere das Plugin im globalen Antigravity-Plugin-Verzeichnis (eine Option wählen):

```bash
# Methode 1: Installation per CLI
agy plugin install .
# Methode 2: Vollständiges Verzeichnis kopieren (inkl. gebautem dist/ und node_modules/)
cp -R . ~/.gemini/config/plugins/next-prompt
# Methode 3 (macOS empfohlen): /Applications/NextPrompt.app öffnen und 1-Klick-Installation wählen (ohne node_modules)
```

### Hinweis zum Node-Pfad (`fnm`- / `nvm`-Nutzer)

Grafisch gestartete Antigravity-Hosts übernehmen unter Umständen keine per Shell initialisierten `fnm`-/`nvm`-Pfade. Falls der MCP-Server nicht startet, ersetze `"command": "node"` in der installierten `mcp_config.json` durch einen stabilen absoluten `node`-Pfad (z. B. `~/.local/share/fnm/aliases/default/bin/node`, keine flüchtigen Multishell-Pfade). Die macOS-1-Klick-Installation erledigt dies automatisch.

### macOS-Bedienungshilfen-Berechtigung (Einfügen / Auto-Senden)

1. Ohne Berechtigung greift ein Klick auf einen Vorschlag sicher auf das Kopieren in die Zwischenablage zurück, und ein orangefarbenes Schildsymbol erscheint in der Werkzeugleiste.
2. Füge `/Applications/NextPrompt.app` unter **Systemeinstellungen → Datenschutz & Sicherheit → Bedienungshilfen** (und bei Bedarf **Eingabeüberwachung**) hinzu und aktiviere den Eintrag.
3. `overlay/build.mjs` bevorzugt automatisch ein lokales festes Code-Signing-Zertifikat namens `"NextPrompt Local Code Signing"` (oder `OVERLAY_CODESIGN_IDENTITY`), damit Berechtigungen über Rebuilds hinweg erhalten bleiben; andernfalls wird Ad-hoc-Signierung verwendet.

## Häufige CLI-Befehle

Einheitlicher Einstiegspunkt: `src/cli.mjs` (`src/hook.mjs` bleibt für alle bisherigen Unterbefehle abwärtskompatibel):

```bash
node ./src/cli.mjs doctor               # Umgebung (sqliteOk, Alt-Konflikte), Konfiguration, tmux & Overlay prüfen
node ./src/cli.mjs status               # Letzte Konversationen, Vorhersagen & verfolgte Titel anzeigen
node ./src/cli.mjs suggest <CID> --force # Vorschläge für eine Konversation neu generieren erzwingen
node ./src/cli.mjs config --overlay false  # Overlay auf Headless-Linux/Debian deaktivieren
node ./src/cli.mjs config --language de # Oberflächensprache festlegen (auto|zh-CN|zh-TW|en|ja|ko|es|fr|de)
node ./src/cli.mjs tui                  # Terminal-Begleit-TUI starten (dauerhafter Split)
node ./src/cli.mjs tui --popup --pane %3 # TUI im tmux-Popup gebunden an Ziel-Pane starten
node ./src/cli.mjs inject 1 --pane %3   # Vorschlag #1 sicher in Ziel-tmux-Pane einfügen (--send zum Senden)
node ./src/cli.mjs overlay start        # Natives macOS-Overlay starten
node ./src/cli.mjs overlay stop         # Natives macOS-Overlay stoppen
node ./src/cli.mjs overlay status       # Status des Overlay-Prozesses prüfen

# Verwaltung der automatischen Titelvergabe (auch über die integrierte Skill skills/agy-title nutzbar)
node ./src/cli.mjs title status         # Titelkonfiguration, verfolgte Anzahl & letzte 5 Audit-Logs anzeigen
node ./src/cli.mjs title usage          # 30-Tage-Nutzung leichter Modelle nach Gesamt, Modell & Zweck zusammenfassen
node ./src/cli.mjs title rename         # Neuen Titel für aktiven Thread vorschauen (--apply zum Schreiben)
node ./src/cli.mjs title lock           # Aktuellen Thread-Titel fixieren (unlock zum Entsperren)
node ./src/cli.mjs title pause          # Automatische Benennung global pausieren (resume behält CLI-Einstellung)
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### Linux / Debian `tmux`-Begleit-TUI

Für Headless-Debian-/Linux-Server oder SSH-Workflows (ohne native Build-Abhängigkeiten):

1. CLI-Vorhersage aktivieren und macOS-Overlay deaktivieren:
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. Dauerhaften Split oder Tastenkürzel nutzen (`~/.tmux.conf`, `tmux >= 3.2` für Popup erforderlich):
   ```bash
   # Dauerhafter unterer Split
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # Platzsparendes Popup & Einfügen ohne Fokuswechsel
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **Sprachwechsel**: Drücke `L` in der TUI, um durch die unterstützten Sprachen zu wechseln.
   - **Sicherheitsprüfung & Fallback**: Vor dem Einfügen wird geprüft, ob das Ziel-Pane aktiv ist und `agy` im Vordergrund läuft (erweiterbar über `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` oder überspringbar mit `--force-pane`); ansonsten erfolgt ein sauberer Fallback auf OSC 52 (funktioniert über SSH) oder `wl-copy`/`xclip`.

## Verzeichnisstruktur

```text
NextPrompt/
├── LICENSE                 # GNU GPL-3.0 Lizenz
├── README.md               # Standarddokumentation (Englisch)
├── README.zh-CN.md         # Dokumentation (Chinesisch vereinfacht)
├── README.zh-TW.md         # Dokumentation (Chinesisch traditionell)
├── README.ja.md            # Dokumentation (Japanisch)
├── README.ko.md            # Dokumentation (Koreanisch)
├── README.es.md            # Dokumentation (Spanisch)
├── README.fr.md            # Dokumentation (Französisch)
├── README.de.md            # Dokumentation (Deutsch)
├── plugin.json             # Plugin-Manifest
├── hooks.json              # Stop-Lifecycle-Hook-Konfiguration
├── mcp_config.json         # MCP-Server-Konfiguration (next-prompt_next_prompt)
├── package.json            # Abhängigkeiten, Build- & Test-Skripte
├── assets/logo.png         # Plugin-Symbol
├── locales/                # Einheitliche JSON-Sprachdateien für 8 Sprachen (zh-CN/zh-TW/en/ja/ko/es/fr/de)
├── prompts/
│   ├── combined.md         # Regeln für kombinierte Titel- + Prompt-Vorhersage
│   ├── suggest.md          # Regeln für Nur-Vorschläge-Vorhersage
│   └── naming.md           # Regeln für Nur-Titel-Benennung
├── skills/
│   └── agy-title/          # Integrierte Skill zur Verwaltung der automatischen Benennung
├── src/
│   ├── config.mjs          # Einheitliche flache Konfiguration, gezielte Synchronisation & Modell-Allowlist
│   ├── i18n.mjs            # Spracherkennung, Fallback- und Übersetzungs-Engine
│   ├── migration.mjs       # Sichere idempotente Migration & Übernahme von altem agy-title
│   ├── usage-ledger.mjs    # Nutzungsprotokoll für leichte Modelle
│   ├── hook.mjs            # Stop-Hook, 3-Modi-Router, Hintergrund-Worker & Legacy-CLI-Durchleitung
│   ├── cli.mjs             # Einheitlicher CLI-Einstiegspunkt (inkl. title-Unterbefehle)
│   ├── predictor.mjs       # Sandbox-isolierter agy-CLI-Runner (3 Modi + unabhängiger Fallback)
│   ├── title-sync.mjs      # Vollständige Titel-Engine, title_states/-Trennung & Zweikanal-Rückschreibung
│   ├── storage.mjs         # Thread-Index (bis 20), Dateisperren & atomare Persistenz
│   ├── transcript.mjs      # transcript.jsonl-Parser, Deduplizierungs-Fingerprints & Subagent-Filterung
│   ├── overlay.mjs         # Prozess-Lebenszyklusmanager für das macOS-Overlay
│   ├── tmux.mjs            # Sicheres Linux/Debian-tmux-Einfügen & Zwischenablage-Fallback
│   ├── tui.mjs             # Terminal-Begleit-TUI (Split / Popup)
│   └── mcp-server.mjs      # MCP-stdio-Server & ui://-Ressourcen-Host
├── ui/
│   ├── build.mjs           # esbuild-Einzeldatei-Bundler -> dist/panel.html
│   └── src/                # Seitenleisten-MCP-App-Frontend (HTML/CSS/TS, inkl. i18n)
├── overlay/
│   ├── build.mjs           # Swift-Compiler, Offline-plugin-bundle-Packer & Code-Signing -> NextPrompt.app
│   ├── assets/             # 4-Maskottchen-AppIcon.icns & Logo-Assets
│   └── src/                # Natives macOS-Dual-Overlay (main.swift + Core/ inkl. I18n & PluginInstaller + Views/ + Controller/)
└── tests/
    ├── backend.test.mjs        # Tests für Backend-Ablauf, Overlay-Sync & MCP-stdio-Protokoll
    ├── i18n.test.mjs           # Tests für 8-Sprachen-Schlüsselparität, statischen Scan, Fallback & UI/TUI-i18n
    ├── title-engine.test.mjs   # Tests für Titel-Engine, 3-Modi-Gating, Migration & Subagent-Filterung
    ├── tui-tmux.test.mjs       # Tests für Terminal-TUI & sicheres tmux-Einfügen
    └── usage-ledger.test.mjs   # Tests für Nutzungsprotokollierung & Auswertung
```

## Entwicklung & Tests

```bash
npm run build:ui
npm run build:overlay
npm test
```

Tests setzen automatisch `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1`, sodass während der Testläufe kein Desktop-Overlay geöffnet wird. Laufzeitkonfiguration und Cache liegen unter `~/.gemini/antigravity/plugin_data/next-prompt/`.

## Lizenz & Danksagung

- Veröffentlicht unter der [GNU General Public License v3.0](./LICENSE) (GPL-3.0).
- Die Pixel-Sprites und Posen-Rigs der 4 Maskottchen im macOS-Overlay basieren auf [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism) (GPL-3.0).
